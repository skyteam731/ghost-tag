package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
)

type planAPIEvent struct {
	Kind        string                       `json:"kind"`
	Minute      int                          `json:"minute"`
	InSeconds   int                          `json:"inSeconds"`
	StartsAt    *time.Time                   `json:"startsAt"`
	Title       string                       `json:"title"`
	Note        string                       `json:"note"`
	TaskCount   int                          `json:"taskCount"`
	Details     []map[string]json.RawMessage `json:"details"`
	ShowNote    *bool                        `json:"showNote"`
	ShowDetails *bool                        `json:"showDetails"`
}

type planAPIView struct {
	snapshot
	PlanVersion string         `json:"planVersion"`
	PlanEvents  []planAPIEvent `json:"planEvents"`
}

func readPlanAPI(f *fixture, path, token string) planAPIView {
	f.t.Helper()
	raw := f.expect(http.MethodGet, path, token, nil, "", http.StatusOK)
	fields := parse[map[string]json.RawMessage](f.t, raw)
	view := parse[planAPIView](f.t, raw)
	if token == testGM && view.PlanVersion == "" {
		f.t.Fatal("host snapshot lacks a plan version")
	}
	if _, ok := fields["planVersion"]; token != testGM && ok {
		f.t.Fatal("player snapshot exposes the host plan version")
	}
	if !slices.IsSortedFunc(view.PlanEvents, func(a, b planAPIEvent) int { return a.Minute - b.Minute }) {
		f.t.Fatalf("plan events are out of order: %+v", view.PlanEvents)
	}
	if token != testGM {
		for _, e := range view.PlanEvents {
			if e.ShowDetails != nil || e.ShowNote != nil {
				f.t.Fatalf("player snapshot exposes host visibility controls: %+v", e)
			}
		}
	}
	return view
}

func requirePlanEvent(t *testing.T, view planAPIView, kind string, minute int) planAPIEvent {
	t.Helper()
	for _, e := range view.PlanEvents {
		if e.Kind == kind && e.Minute == minute {
			return e
		}
	}
	t.Fatalf("missing %s at minute %d in %+v", kind, minute, view.PlanEvents)
	return planAPIEvent{}
}

func rejectPlanEvent(t *testing.T, view planAPIView, kind string, minute int) {
	t.Helper()
	for _, e := range view.PlanEvents {
		if e.Kind == kind && e.Minute == minute {
			t.Fatalf("unexpected %s at minute %d: %+v", kind, minute, e)
		}
	}
}

func planAPIRoom(f *fixture, preset *openingPreset) string {
	f.t.Helper()
	input := createInput{Name: "计划接口验收", DurationMinutes: 15, GhostCount: 1, RulesVersion: 2, Preset: preset}
	return "/" + parse[roomReply](f.t, f.expect(http.MethodPost, "", testGM, input, newKey(), http.StatusOK)).Code
}

func TestPlanAPIVisibilityAndOptimisticEdits(t *testing.T) {
	f := newFixture(t)
	path := planAPIRoom(f, nil)
	plan := path + "/v2/plan"
	const secretHint = "计划专用隐藏提示"
	const secretNote = "计划专用内部备注"
	const blockedTitle = "未对乙开放的任务"
	hint := secretHint
	estimated, teamOnce := 3, true
	f.action(path+"/v2/tasks", testGM, taskConfig{ID: "t01", Title: "开放细节的任务", Prompt: "计划专用题干", Category: "观察",
		DurationMinutes: 4, EstimatedMinutes: &estimated, Hint: &hint,
		Penalty: &zoneRule{Latitude: 31.25, Longitude: 121.75, RadiusMeters: 100, DurationMinutes: 2, Effect: "deductPoints", Points: 5}}, http.StatusOK)
	f.action(path+"/v2/cards", testGM, marketplaceCard{Title: "计划奖励卡", Status: "blocked"}, http.StatusOK)
	cards := f.state(path, testGM).Cards
	cardIndex := slices.IndexFunc(cards, func(c marketplaceCard) bool { return c.Title == "计划奖励卡" })
	if cardIndex < 0 {
		t.Fatal("missing reward card fixture")
	}
	f.action(path+"/v2/tasks", testGM, taskConfig{ID: "t02", Title: blockedTitle, RewardCardID: cards[cardIndex].ID, TeamOnce: &teamOnce}, http.StatusOK)
	before := readPlanAPI(f, path, testGM)
	one, two := f.join(path, "甲"), f.join(path, "乙")
	f.action(path+"/v2/ready", one.Token, map[string]bool{"ready": true}, http.StatusOK)
	if after := readPlanAPI(f, path, testGM); before.PlanVersion != after.PlanVersion || before.Revision >= after.Revision {
		t.Fatal("joining and marking ready changed the plan version or failed to update the room")
	}

	body := map[string]any{"kind": "tasks", "minute": 3, "taskIds": []string{"t01", "t02"}, "title": "公开批次标题", "note": secretNote, "expectedPlanVersion": before.PlanVersion}
	f.action(plan, "", body, http.StatusUnauthorized)
	f.action(plan, one.Token, body, http.StatusForbidden)
	key := newKey()
	first := f.expect(http.MethodPost, plan, testGM, body, key, http.StatusOK)
	after := readPlanAPI(f, path, testGM)
	if after.PlanVersion == before.PlanVersion {
		t.Fatal("accepted plan change did not change the version")
	}
	if replay := f.expect(http.MethodPost, plan, testGM, body, key, http.StatusOK); !bytes.Equal(first, replay) {
		t.Fatal("idempotent replay changed its response")
	}
	f.action(plan, testGM, map[string]any{"kind": "notice", "minute": 3, "title": "过期编辑", "expectedPlanVersion": before.PlanVersion}, http.StatusConflict)
	current := readPlanAPI(f, path, testGM)
	if current.Revision != after.Revision || current.PlanVersion != after.PlanVersion {
		t.Fatal("replay or stale edit modified the room")
	}
	rejectPlanEvent(t, current, "notice", 3)
	host := requirePlanEvent(t, current, "tasks", 3)
	if host.Note != secretNote || host.TaskCount != 2 || len(host.Details) != 0 || host.InSeconds != 180 || host.StartsAt != nil ||
		host.ShowDetails == nil || *host.ShowDetails || host.ShowNote == nil || *host.ShowNote {
		t.Fatalf("incorrect host task wave: %+v", host)
	}
	for _, id := range []string{"t01", "t02"} {
		index := slices.IndexFunc(current.Tasks, func(task taskView) bool { return task.ID == id })
		if index < 0 || current.Tasks[index].ReleaseMinute != 3 || current.Tasks[index].Published {
			t.Fatalf("host task %s lacks the pending release minute", id)
		}
	}

	ineligible := false
	f.action(path+"/v2/players/"+two.PlayerID, testGM, playerChange{TaskID: "t02", Eligible: &ineligible, Reason: "计划可见性测试"}, http.StatusOK)
	state := readPlanAPI(f, path, two.Token)
	hidden := requirePlanEvent(t, state, "tasks", 3)
	if hidden.Title != "公开批次标题" || hidden.Note != "" || len(hidden.Details) != 0 || hidden.TaskCount != 1 || hidden.StartsAt != nil || len(state.Tasks) != 0 {
		t.Fatalf("incorrect private player preview: %+v, visible tasks: %d", hidden, len(state.Tasks))
	}
	body["previousMinute"], body["showDetails"], body["showNote"] = 3, true, true
	body["expectedPlanVersion"] = readPlanAPI(f, path, testGM).PlanVersion
	f.action(plan, testGM, body, http.StatusOK)
	publicHost := requirePlanEvent(t, readPlanAPI(f, path, testGM), "tasks", 3)
	if len(publicHost.Details) != 2 || publicHost.ShowDetails == nil || !*publicHost.ShowDetails || publicHost.ShowNote == nil || !*publicHost.ShowNote {
		t.Fatalf("host snapshot lost disclosure controls or preview: %+v", publicHost)
	}
	for _, participant := range []struct {
		token string
		count int
	}{{one.Token, 2}, {two.Token, 1}} {
		state = readPlanAPI(f, path, participant.token)
		e := requirePlanEvent(t, state, "tasks", 3)
		if e.Note != secretNote || e.TaskCount != participant.count || len(e.Details) != participant.count || len(state.Tasks) != 0 {
			t.Fatalf("incorrect public player preview: %+v", e)
		}
		for _, detail := range e.Details {
			for _, unexpected := range []string{"id", "taskId", "hint", "hintAvailable", "penalty", "rewardCardId", "releaseMinute"} {
				if _, exists := detail[unexpected]; exists {
					t.Errorf("task preview exposes %q: %v", unexpected, detail)
				}
			}
			switch parse[string](t, detail["title"]) {
			case "开放细节的任务":
				if parse[string](t, detail["prompt"]) != "计划专用题干" || parse[string](t, detail["category"]) != "观察" || parse[int](t, detail["points"]) <= 0 ||
					parse[int](t, detail["estimatedMinutes"]) != 3 || parse[int](t, detail["durationMinutes"]) != 4 {
					t.Errorf("preview lost public task fields: %v", detail)
				}
			case blockedTitle:
				if participant.token == two.Token || parse[string](t, detail["rewardCardTitle"]) != "计划奖励卡" || !parse[bool](t, detail["teamOnce"]) {
					t.Errorf("wrong reward task preview or recipient: %v", detail)
				}
			default:
				t.Errorf("unexpected task preview: %v", detail)
			}
		}
	}
	body["showDetails"], body["showNote"] = false, false
	body["expectedPlanVersion"] = readPlanAPI(f, path, testGM).PlanVersion
	f.action(plan, testGM, body, http.StatusOK)
	closed := requirePlanEvent(t, readPlanAPI(f, path, one.Token), "tasks", 3)
	if closed.Note != "" || len(closed.Details) != 0 || closed.TaskCount != 2 {
		t.Fatalf("revoking disclosure left private content visible: %+v", closed)
	}
}

func setPlanAPIElapsed(f *fixture, path string, elapsed time.Duration) {
	f.t.Helper()
	// Skip the wall-clock wait without bypassing the HTTP and database scheduler.
	_, err := f.app.store.withRoom(f.ctx, strings.TrimPrefix(path, "/"), func(_ pgx.Tx, g *room, now time.Time) (any, bool, error) {
		deadline := now.Add(time.Duration(g.DurationMinutes)*time.Minute - elapsed)
		if g.LocationSharing.StartsAt != nil {
			start := g.LocationSharing.StartsAt.Add(deadline.Sub(*g.Deadline))
			g.LocationSharing.StartsAt = &start
		}
		g.Deadline = &deadline
		return nil, true, nil
	})
	if err != nil {
		f.t.Fatal(err)
	}
}

func TestPlanAPIElapsedEventsAndRestart(t *testing.T) {
	f := newFixture(t)
	path := planAPIRoom(f, &openingPreset{Version: 1, TaskIDs: []string{}, LocationMode: "timetable", ScheduleMinutes: []int{2, 5}})
	one, two := f.join(path, "甲"), f.join(path, "乙")
	set := func(body map[string]any, status int) {
		t.Helper()
		body["expectedPlanVersion"] = readPlanAPI(f, path, testGM).PlanVersion
		f.action(path+"/v2/plan", testGM, body, status)
	}
	f.action(path+"/v2/tasks", testGM, taskConfig{ID: "t01", DurationMinutes: 3}, http.StatusOK)
	set(map[string]any{"kind": "notice", "minute": 4, "title": "将删除的公告"}, http.StatusOK)
	set(map[string]any{"kind": "notice", "minute": 2, "title": "同刻公告", "note": "仅供主持人"}, http.StatusOK)
	set(map[string]any{"kind": "tasks", "minute": 2, "taskIds": []string{"t01"}}, http.StatusOK)
	set(map[string]any{"kind": "tasks", "minute": 8, "title": "任务占位"}, http.StatusOK)
	opening := readPlanAPI(f, path, one.Token)
	for _, kind := range []string{"tasks", "location", "notice"} {
		if event := requirePlanEvent(t, opening, kind, 2); event.InSeconds != 120 || event.StartsAt != nil {
			t.Fatalf("wrong pregame time for %s: %+v", kind, event)
		}
	}
	if empty := requirePlanEvent(t, opening, "tasks", 8); empty.TaskCount != 0 || len(empty.Details) != 0 {
		t.Fatalf("empty task slot shows tasks: %+v", empty)
	}

	f.action(path+"/control", testGM, controlInput{Action: "start"}, http.StatusOK)
	started := readPlanAPI(f, path, one.Token)
	for _, kind := range []string{"tasks", "location", "notice"} {
		event := requirePlanEvent(t, started, kind, 2)
		if event.StartsAt == nil || !event.StartsAt.Equal(started.Deadline.Add(-13*time.Minute)) || event.InSeconds != started.RemainingSeconds-13*60 {
			t.Fatalf("wrong running time for %s: %+v", kind, event)
		}
	}
	setPlanAPIElapsed(f, path, 2*time.Minute+3*time.Second)
	f.restart()
	clock := readPlanAPI(f, path, one.Token)
	for _, kind := range []string{"tasks", "location", "notice"} {
		rejectPlanEvent(t, clock, kind, 2)
	}
	if !clock.LocationSharing.PublicActive || clock.LiveWindowID == "" {
		t.Fatal("the timetable did not open its round")
	}
	if len(clock.Tasks) != 1 || clock.Tasks[0].ID != "t01" || !clock.Tasks[0].Published || clock.Tasks[0].EndsAt == nil || !clock.Tasks[0].EndsAt.Equal(clock.Deadline.Add(-10*time.Minute)) {
		t.Fatalf("timed task did not release at its scheduled time: %+v", clock.Tasks)
	}
	if len(clock.Announcements) != 1 || clock.Announcements[0].Message != "同刻公告" {
		t.Fatalf("scheduled announcement missing or exposed its internal note: %+v", clock.Announcements)
	}
	f.restart()
	if again := readPlanAPI(f, path, two.Token); len(again.Announcements) != 1 || again.Announcements[0].ID != clock.Announcements[0].ID {
		t.Fatalf("scheduled announcement was duplicated or changed: %+v", again.Announcements)
	}
	set(map[string]any{"kind": "notice", "minute": 1, "title": "不能补发的提醒"}, http.StatusBadRequest)
	set(map[string]any{"kind": "notice", "minute": 3, "previousMinute": 2, "title": "不能改期的提醒"}, http.StatusConflict)
	set(map[string]any{"kind": "location", "minute": 6, "previousMinute": 5}, http.StatusOK)
	edited := readPlanAPI(f, path, one.Token)
	if !edited.LocationSharing.PublicActive || edited.LiveWindowID != clock.LiveWindowID {
		t.Fatal("editing the future schedule replaced the ongoing location round")
	}
	requirePlanEvent(t, edited, "location", 6)
	rejectPlanEvent(t, edited, "location", 5)

	f.action(path+"/control", testGM, controlInput{Action: "pause"}, http.StatusOK)
	set(map[string]any{"kind": "notice", "minute": 4, "previousMinute": 4, "remove": true}, http.StatusOK)
	set(map[string]any{"kind": "tasks", "minute": 7, "previousMinute": 8, "taskIds": []string{"t02"}}, http.StatusOK)
	set(map[string]any{"kind": "notice", "minute": 6, "title": "新一轮提醒", "note": "公开的提醒正文", "showNote": true}, http.StatusOK)
	pausedView := readPlanAPI(f, path, testGM)
	if pausedView.Status != paused || pausedView.LiveWindowID != "" {
		t.Fatal("pausing did not stop the current location round")
	}
	frozen := requirePlanEvent(t, pausedView, "tasks", 7)
	if frozen.StartsAt != nil || frozen.InSeconds != pausedView.RemainingSeconds-8*60 || frozen.TaskCount != 1 {
		t.Fatalf("paused edit returned incorrect relative time: %+v", frozen)
	}
	rejectPlanEvent(t, pausedView, "tasks", 8)
	rejectPlanEvent(t, pausedView, "notice", 4)
	f.restart()
	recovered := readPlanAPI(f, path, testGM)
	if recovered.PlanVersion != pausedView.PlanVersion || requirePlanEvent(t, recovered, "tasks", 7).InSeconds != frozen.InSeconds {
		t.Fatal("restart changed the paused plan or its countdown")
	}
	f.action(path+"/control", testGM, controlInput{Action: "resume"}, http.StatusOK)
	resumed := readPlanAPI(f, path, one.Token)
	event := requirePlanEvent(t, resumed, "tasks", 7)
	if event.StartsAt == nil || !event.StartsAt.Equal(resumed.Deadline.Add(-8*time.Minute)) || resumed.LiveWindowID != "" {
		t.Fatalf("resuming reopened the consumed round or failed to shift the plan: %+v", event)
	}
	setPlanAPIElapsed(f, path, 6*time.Minute+3*time.Second)
	secondRound := readPlanAPI(f, path, one.Token)
	if !secondRound.LocationSharing.PublicActive || secondRound.LiveWindowID == "" || secondRound.LiveWindowID == clock.LiveWindowID {
		t.Fatal("edited location slot did not start a new round")
	}
	if len(secondRound.Announcements) != 2 || secondRound.Announcements[1].Message != "新一轮提醒\n公开的提醒正文" {
		t.Fatalf("unexpected scheduled announcements after resuming: %+v", secondRound.Announcements)
	}
	requirePlanEvent(t, secondRound, "tasks", 7)
	f.action(path+"/control", testGM, controlInput{Action: "end"}, http.StatusOK)
	endedView := readPlanAPI(f, path, one.Token)
	if endedView.Status != ended || len(endedView.PlanEvents) != 0 {
		t.Fatal("ended match retained upcoming plan events")
	}
}

func TestPlanAPIConcurrentEditors(t *testing.T) {
	f := newFixture(t)
	path := planAPIRoom(f, nil)
	version := readPlanAPI(f, path, testGM).PlanVersion
	type outcome struct {
		minute int
		status int
		body   []byte
		err    error
	}
	start := make(chan struct{})
	results := make(chan outcome, 2)
	for _, minute := range []int{4, 5} {
		go func() {
			<-start
			body := map[string]any{"kind": "notice", "minute": minute, "title": "竞争写入", "expectedPlanVersion": version}
			status, raw, err := f.request(http.MethodPost, path+"/v2/plan", testGM, body, newKey(), "")
			results <- outcome{minute, status, raw, err}
		}()
	}
	close(start)
	var won, lost int
	for range 2 {
		result := <-results
		if result.err != nil {
			t.Fatal(result.err)
		}
		switch result.status {
		case http.StatusOK:
			won = result.minute
		case http.StatusConflict:
			lost = result.minute
		default:
			t.Fatalf("plan edit at minute %d got %d: %s", result.minute, result.status, result.body)
		}
	}
	if won == 0 || lost == 0 {
		t.Fatalf("concurrent edits did not yield one success and one conflict: winner %d loser %d", won, lost)
	}
	view := readPlanAPI(f, path, testGM)
	requirePlanEvent(t, view, "notice", won)
	rejectPlanEvent(t, view, "notice", lost)
}
