package main

import (
	"encoding/json"
	"testing"
	"time"
)

func TestWaitingClockStartsWithMatch(t *testing.T) {
	now := time.Now().UTC()
	g := cityTestRoom(now)
	g.Status, g.Deadline = waiting, nil
	a := api{cards: map[string]task{"a": {ID: "a", Title: "第一题", Prompt: "内容", Points: 1}, "b": {ID: "b", Title: "第二题", Prompt: "内容", Points: 2}}}
	yes := true
	for _, id := range []string{"a", "b"} {
		in := taskConfig{ID: id, DurationMinutes: 1}
		if id == "a" {
			in.Published = &yes
		}
		if err := a.configureTask(nil, nil, g, player{}, now, in); err != nil {
			t.Fatal(err)
		}
	}
	if err := a.publishTask(g, "b", now); err != nil {
		t.Fatal(err)
	}
	if g.nextDeadline() != nil {
		t.Error("waiting consumed relative task time")
	}
	calendar := now.Add(time.Second)
	if err := a.configureTask(nil, nil, g, player{}, now, taskConfig{Title: "日历题", Prompt: "日历", EndsAt: &calendar, Published: &yes}); err != nil {
		t.Fatal(err)
	}
	start := now.Add(10 * time.Minute)
	g.advance(start)
	if len(g.Expired) != 1 || g.Expired["a"] || g.Expired["b"] {
		t.Error("calendar and elapsed deadlines were confused")
	}
	if err := g.control("start", start); err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"a", "b"} {
		if g.TaskConfigs[id].EndsAt == nil || !g.TaskConfigs[id].EndsAt.Equal(start.Add(time.Minute)) {
			t.Errorf("missing full post-start duration for %s", id)
		}
	}
	g.advance(start.Add(time.Minute))
	if !g.Expired["a"] || !g.Expired["b"] {
		t.Fatal("tasks never expired")
	}
}

func TestPauseLegacyAndSamplingBoundary(t *testing.T) {
	at := time.Now().UTC()
	g := cityTestRoom(at)
	p := g.Players[0]
	g.Status, g.PausedFor, g.Deadline = paused, 12*time.Minute, nil
	g.LocationSharing = locationSettings{Enabled: true, PublicationMode: "manual", PublicActive: true, IntervalMinutes: 1}
	g.LiveAutoConsent = map[string]bool{p.ID: true}
	g.Positions = map[string]position{p.ID: {PlayerID: p.ID, Mode: "background", UpdatedAt: at}}
	g.LiveWindowSince = &at
	g.advance(at)
	lat, lon, acc := 30.0, 120.0, 3.0
	input := locationInput{Mode: "background", Latitude: &lat, Longitude: &lon, Accuracy: &acc, SampledAt: &at}
	if g.liveWindowOpen(at) || g.windowID() != "" || len(g.view(player{ID: gm, Role: gm}, at, nil, nil).Positions) > 0 || savePosition(nil, nil, g, p, at, input) == nil {
		t.Error("legacy paused room still shares locations")
	}
	resume := at.Add(4 * time.Second)
	if err := g.control("resume", resume); err != nil {
		t.Fatal(err)
	}
	if g.windowID() != "" {
		t.Fatal("manual round reopened")
	}
	if err := savePosition(nil, nil, g, p, resume, input); err != nil || len(g.Positions) != 0 {
		t.Fatal("cached location from pause accepted")
	}
	fresh := resume.Add(time.Second)
	input.SampledAt = &fresh
	if err := savePosition(nil, nil, g, p, fresh, input); err != nil || len(g.Positions) != 1 {
		t.Fatal("new sample not accepted")
	}
}

func TestPausedFixNotReusedAfterResume(t *testing.T) {
	at := time.Now().UTC()
	g := cityTestRoom(at)
	p := g.Players[0]
	g.LocationSharing = locationSettings{Enabled: true, PublicationMode: "manual", IntervalMinutes: 1}
	g.LiveAutoConsent = map[string]bool{p.ID: true}
	g.PenaltyLocationConsent = map[string]bool{p.ID: true}
	g.Penalties = map[string]zonePenalty{"z": {PlayerID: p.ID, Status: active, StartsAt: at.Add(-time.Minute), EndsAt: at.Add(time.Minute)}}
	if err := g.control("pause", at); err != nil {
		t.Fatal(err)
	}
	resume := at.Add(10 * time.Second)
	if err := g.control("resume", resume); err != nil {
		t.Fatal(err)
	}
	lat, lon, acc := 30.0, 120.0, 3.0
	for _, mode := range []string{"background", "once", "penalty"} {
		stamp := resume.Add(-2 * time.Second)
		input := locationInput{Mode: mode, Latitude: &lat, Longitude: &lon, Accuracy: &acc, SampledAt: &stamp}
		_ = savePosition(nil, nil, g, p, resume, input)
		if len(g.Positions) > 0 || len(g.ZoneSamples) > 0 {
			t.Errorf("%s stored paused sample", mode)
		}
	}
}

func TestAutomaticEndDoesNotPauseOrReopen(t *testing.T) {
	now := time.Now().UTC()
	g := cityTestRoom(now)
	g.LocationSharing = locationSettings{Enabled: true, PublicationMode: "automatic", IntervalMinutes: 1}
	g.advanceLiveWindow(now)
	window := g.windowID()
	if err := endLocationWindow(nil, nil, g, player{}, now, endWindowInput{window}); err != nil {
		t.Fatal(err)
	}
	g.advance(now.Add(time.Minute))
	if g.windowID() != "" || g.Status != active || g.remaining(now.Add(time.Minute)) != 14*time.Minute || g.LocationSharing.PublicationMode != "manual" {
		t.Fatal("automatic window reopened or game clock changed")
	}
	if err := endLocationWindow(nil, nil, g, player{}, now, endWindowInput{window}); err == nil {
		t.Fatal("stale close accepted")
	}
}

func TestOldEndedLeaveDoesNotForgeReport(t *testing.T) {
	f := newFixture(t)
	path := f.create()
	p := f.join(path, "游客")
	_, err := f.pool.Exec(f.ctx, `UPDATE rooms SET state=state || '{"Status":"ended","Result":{"reason":"score","winner":"tie"}}'::jsonb WHERE code=$1`, path[1:])
	if err != nil {
		t.Fatal(err)
	}
	f.action(path+"/leave", p.Token, emptyInput{}, 200)
	var count int
	if err := f.pool.QueryRow(f.ctx, "SELECT count(*) FROM match_reports WHERE room_code=$1", path[1:]).Scan(&count); err != nil || count != 0 {
		t.Fatal("a legacy match was reported as ending today", err)
	}
}

func TestDeadlineFailureIsolated(t *testing.T) {
	f := newFixture(t)
	now := time.Now().UTC()
	expired := now.Add(-time.Minute)
	g := cityTestRoom(now)
	g.Deadline = &expired
	data, err := json.Marshal(g)
	if err != nil {
		t.Fatal(err)
	}
	_, err = f.pool.Exec(f.ctx, `INSERT INTO rooms(code,state,deadline) VALUES('AAAAAA','{"Status":31}',now()-interval '1 hour'),('ABCDEF',$1,now()-interval '1 minute')`, data)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.app.store.checkDeadlines(f.ctx); err == nil {
		t.Error("invalid state was not detected")
	}
	var status string
	err = f.pool.QueryRow(f.ctx, "SELECT state->>'Status' FROM rooms WHERE code='ABCDEF'").Scan(&status)
	if err != nil || status != ended {
		t.Fatal("another room blocked settlement", err)
	}
}

func TestPausedStayUsesPlayClock(t *testing.T) {
	at := time.Now().UTC()
	g := cityTestRoom(at)
	member := g.Players[0]
	g.StayUntil = map[string]time.Time{member.ID: at.Add(3 * time.Minute)}
	if err := g.control("pause", at.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	later := at.Add(2 * time.Hour)
	s := g.view(member, later, nil, nil)
	if s.StayRemainingSeconds != 120 || len(s.Announcements) != 1 {
		t.Fatal("paused snapshot lost restriction")
	}
	if other := g.view(g.Players[1], later, nil, nil); other.StayRemainingSeconds != 0 || len(other.Announcements) != 0 {
		t.Fatal("opponent learned about a private effect")
	}
	if err := g.control("resume", later); err != nil {
		t.Fatal(err)
	}
	if g.checkStay(member.ID, later.Add(119*time.Second)) == nil || g.checkStay(member.ID, later.Add(120*time.Second)) != nil {
		t.Fatal("stay clock drifted")
	}
}
