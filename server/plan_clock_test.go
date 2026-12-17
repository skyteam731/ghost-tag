package main

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

type planClock struct {
	t   *testing.T
	a   api
	g   *room
	now time.Time
}

func newPlanClock(t *testing.T) *planClock {
	t.Helper()
	base := time.Date(2026, 12, 17, 8, 0, 0, 0, time.UTC)
	g := cityTestRoom(base)
	g.Status, g.Deadline = waiting, nil
	cards, err := loadCatalog()
	if err != nil {
		t.Fatal(err)
	}
	a := api{catalog: cards, cards: map[string]task{}}
	for _, card := range cards {
		a.cards[card.ID] = card
	}
	return &planClock{t: t, a: a, g: g, now: base}
}

func (c *planClock) apply(in planInput) {
	c.t.Helper()
	in.ExpectedPlanVersion = c.g.planVersion()
	if err := c.a.editPlan(nil, nil, c.g, player{}, c.now, in); err != nil {
		c.t.Fatalf("plan %+v: %v", in, err)
	}
}

func (c *planClock) control(action string) {
	c.t.Helper()
	if err := c.g.control(action, c.now); err != nil {
		c.t.Fatal(err)
	}
}

func (c *planClock) reject(in planInput) {
	c.t.Helper()
	in.ExpectedPlanVersion = c.g.planVersion()
	before, _ := json.Marshal(c.g)
	if err := c.a.editPlan(nil, nil, c.g, player{}, c.now, in); err == nil {
		c.t.Fatalf("accepted %+v", in)
	}
	after, _ := json.Marshal(c.g)
	if !bytes.Equal(before, after) {
		c.t.Fatalf("rejected request mutated plan: %+v", in)
	}
}

func TestPlanClockLateWakeAndPause(t *testing.T) {
	c := newPlanClock(t)
	g := c.g
	if err := c.a.configureTask(nil, nil, g, player{}, c.now, taskConfig{ID: "t01", DurationMinutes: 3}); err != nil {
		t.Fatal(err)
	}
	c.apply(planInput{Kind: "tasks", Minute: 3, TaskIDs: []string{"t01", "t02"}, ShowDetails: true})
	if g.nextDeadline() != nil {
		t.Fatal("pregame timer was armed")
	}
	c.now = c.now.Add(time.Hour)
	c.control("start")
	if err := g.claim("human", "t01"); err == nil {
		t.Fatal("preview was claimable before release")
	}
	c.now = c.now.Add(70 * time.Second)
	c.control("pause")
	c.now = c.now.Add(20 * time.Minute)
	v := g.view(g.Players[0], c.now, c.a.catalog, nil)
	if v.NextWave == nil || v.NextWave.InSeconds != 110 || v.NextWave.Count != 2 || v.PlanEvents[0].StartsAt != nil || g.nextDeadline() != nil {
		t.Fatal("pause moved the wave")
	}
	c.control("resume")
	due := c.now.Add(110 * time.Second)
	if !g.nextDeadline().Equal(due) || g.advance(due.Add(-time.Nanosecond)) {
		t.Fatal("unexpected early release")
	}
	if !g.advance(due.Add(80 * time.Second)) {
		t.Fatal("missing late release")
	}
	wantEnd := due.Add(3 * time.Minute)
	if !g.Published["t01"] || !g.Published["t02"] || !g.TaskConfigs["t01"].EndsAt.Equal(wantEnd) || !g.nextDeadline().Equal(wantEnd) {
		t.Fatal("waking late extended the timer")
	}
	if !g.advance(wantEnd) || !g.Expired["t01"] || g.Expired["t02"] {
		t.Fatal("deadline not applied")
	}
	if g.advance(wantEnd) {
		t.Fatal("wave replayed")
	}
}

func TestPlanClockPlaceholdersAndBoundaries(t *testing.T) {
	c := newPlanClock(t)
	g := c.g
	c.reject(planInput{Kind: "tasks", Minute: 0})
	c.reject(planInput{Kind: "location", Minute: 15})
	c.reject(planInput{Kind: "notice", Minute: 1, Note: "private text"})
	c.reject(planInput{Kind: "tasks", Minute: 1, ShowDetails: true})
	c.reject(planInput{Kind: "notice", Minute: 1, Title: strings.Repeat("题", 61)})
	c.reject(planInput{Kind: "tasks", Minute: 1, Note: strings.Repeat("注", 401)})
	c.reject(planInput{Kind: "location", Minute: 1, TaskIDs: []string{"t01"}})
	c.apply(planInput{Kind: "tasks", Minute: 1, Title: "现场揭晓", Note: "后台"})
	c.apply(planInput{Kind: "tasks", Minute: 2, Title: "开题"})
	c.apply(planInput{Kind: "notice", Minute: 3, Title: "休息", Note: "内部"})
	c.apply(planInput{Kind: "notice", Minute: 4, Title: "补给", Note: "自带饮水", ShowNote: true})
	two := 2
	c.apply(planInput{Kind: "tasks", Minute: 2, PreviousMinute: &two, TaskIDs: []string{"t02"}})
	c.control("start")
	if !g.nextDeadline().Equal(c.now.Add(time.Minute)) {
		t.Fatal("empty slot did not arm")
	}
	c.now = c.now.Add(4 * time.Minute)
	g.advance(c.now)
	if len(g.Announcements) != 3 || !g.Published["t02"] || g.Announcements[0].Message != "现场揭晓" ||
		g.Announcements[1].Message != "休息" || g.Announcements[2].Message != "补给\n自带饮水" {
		t.Fatal("incorrect or private reminder", g.Announcements)
	}
	if g.advance(c.now) || len(g.Plan) != 0 {
		t.Fatal("reminder redelivered")
	}
	c.reject(planInput{Kind: "notice", Minute: 4, Title: "不能追发"})
	c.apply(planInput{Kind: "notice", Minute: 5, Title: "停表后不应出现"})
	c.control("end")
	if len(g.view(g.Players[0], c.now, c.a.catalog, nil).PlanEvents) != 0 || g.advance(c.now.Add(time.Hour)) || len(g.Announcements) != 3 {
		t.Fatal("events leaked after match")
	}
}

func TestPlanClockAtomicEditAndManualRelease(t *testing.T) {
	c := newPlanClock(t)
	g := c.g
	one := 1
	end := c.now.Add(5 * time.Minute)
	if err := c.a.configureTask(nil, nil, g, player{}, c.now, taskConfig{ID: "t03", EndsAt: &end}); err != nil {
		t.Fatal(err)
	}
	c.apply(planInput{Kind: "tasks", Minute: 1, TaskIDs: []string{"t01"}, ShowDetails: true, ShowNote: true, Note: "原有说明"})
	c.reject(planInput{Kind: "tasks", Minute: 2, TaskIDs: []string{"t02", "t03"}})
	c.reject(planInput{Kind: "tasks", Minute: 2, TaskIDs: []string{"t01"}})
	c.reject(planInput{Kind: "tasks", Minute: 2, PreviousMinute: &one, TaskIDs: []string{"t02", "missing"}})
	c.reject(planInput{Kind: "tasks", Minute: 2, TaskIDs: []string{"t02", "t02"}})
	previous := g.planVersion()
	if err := c.a.publishTask(g, "t01", c.now); err != nil {
		t.Fatal(err)
	}
	if len(g.Plan) != 0 || g.taskMinute("t01") != 0 {
		t.Fatal("manual publish retained an empty wave")
	}
	c.apply(planInput{Kind: "tasks", Minute: 1, TaskIDs: []string{"t02"}})
	v := g.view(g.Players[0], c.now, c.a.catalog, nil)
	if len(v.PlanEvents) != 1 || len(v.PlanEvents[0].Details) != 0 || v.PlanEvents[0].Note != "" {
		t.Fatal("old visibility inherited")
	}
	if err := c.a.configureTask(nil, nil, g, player{}, c.now, taskConfig{ID: "t01", ExpectedPlanVersion: previous}); err == nil {
		t.Fatal("stale task editor accepted")
	}
	if err := setLocationSharing(nil, nil, g, player{}, c.now, locationSettings{IntervalMinutes: 1, ExpectedPlanVersion: previous}); err == nil {
		t.Fatal("stale location editor accepted")
	}
	c.apply(planInput{Kind: "tasks", Minute: 1, PreviousMinute: &one, Remove: true})
	if g.Published["t02"] || g.taskMinute("t02") != 0 {
		t.Fatal("cancelled task became available")
	}
	if _, ok := g.effectiveTask("t02", c.a.cards); !ok {
		t.Fatal("cancelling schedule removed task")
	}
}

func TestPlanClockLocationAndDurationProtection(t *testing.T) {
	c := newPlanClock(t)
	g := c.g
	disabled := true
	g.LocationSharing.SharingDisabled = &disabled
	c.reject(planInput{Kind: "location", Minute: 3})
	disabled = false
	ids := []string{"human"}
	g.LocationSharing.ParticipantIDs = &ids
	g.LocationSharing.AudienceRule = "reciprocal"
	g.LocationSharing.RetainLastPoint = &disabled
	c.apply(planInput{Kind: "location", Minute: 3, ShowNote: true, Note: "首轮"})
	if err := setLocationSharing(nil, nil, g, player{}, c.now, locationSettings{PublicationMode: "timetable", IntervalMinutes: 1, Enabled: true, ScheduleMinutes: []int{4}}); err != nil {
		t.Fatal(err)
	}
	c.apply(planInput{Kind: "location", Minute: 3})
	if g.Plan["location-3"].Note != "" {
		t.Fatal("removed timetable entry retained public note")
	}
	c.control("start")
	c.now = c.now.Add(3 * time.Minute)
	g.advance(c.now)
	if !g.liveWindowOpen(c.now) || g.liveEligible("ghost") || g.canViewLive(g.Players[0], c.now) || g.LocationSharing.keepHistory() {
		t.Fatal("scheduling changed the audience or enrolled a player")
	}
	c.control("pause")
	c.apply(planInput{Kind: "notice", Minute: 7, Title: "定时提醒"})
	if err := editPausedMatch(nil, nil, g, player{}, c.now, pausedMatchInput{Name: g.Name, Reason: "缩短", DurationMinutes: 7, ExpectedRevision: g.Revision}); err == nil {
		t.Fatal("plan stranded by shortened duration")
	}
	if err := editPausedMatch(nil, nil, g, player{}, c.now, pausedMatchInput{Name: g.Name, Reason: "缩短", DurationMinutes: 8, ExpectedRevision: g.Revision}); err != nil {
		t.Fatal(err)
	}
	c.control("resume")
	if !g.nextDeadline().Equal(c.now.Add(time.Minute)) {
		t.Fatal("changed duration broke timing")
	}
}
