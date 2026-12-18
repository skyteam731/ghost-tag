package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"testing"
	"time"
)

func activityCreateBody(preset map[string]any) map[string]any {
	return map[string]any{
		"name": "活动预设接口验收", "durationMinutes": 15, "ghostCount": 1, "rulesVersion": 2, "preset": preset,
	}
}

func activityPreset() map[string]any {
	return map[string]any{
		"version": 2, "locationMode": "timetable", "scheduleMinutes": []int{3, 5},
		"audienceRule": "reciprocal", "retainLastPoint": true,
		"taskIds": []string{"t01", "t02"},
		"cards": []map[string]any{
			{"ref": "c1", "title": "积分补给奖励", "description": "通过指定任务获得", "price": 0, "status": "blocked", "effect": "bonus3"},
			{"ref": "c2", "title": "手动卡片", "description": "候补兑换", "price": 12, "status": "waitlist"},
		},
		"tasks": []map[string]any{
			{"ref": "t01", "title": "改编内置题", "category": "观察", "prompt": "开场观察题干", "points": 9, "tags": []string{"街区", "观察"}, "durationMinutes": 7, "estimatedMinutes": 2, "hint": "仅完成提示解锁后可看"},
			{"ref": "q1", "title": "定时奖励题", "category": "探索", "prompt": "公开预告的题干", "points": 0, "rewardRef": "c1", "durationMinutes": 4, "estimatedMinutes": 3, "teamOnce": true, "hint": "定时题专用提示"},
			{"ref": "q2", "title": "备用题", "category": "探索", "prompt": "暂未发布", "points": 4},
		},
		"events": []map[string]any{
			{"kind": "location", "minute": 3, "title": "位置共享预告", "publicNote": "参与者互见"},
			{"kind": "tasks", "minute": 3, "title": "定时放题", "publicNote": "三分钟后放题", "showDetails": true, "taskIds": []string{"q1", "t03"}},
			{"kind": "notice", "minute": 3, "title": "公开提醒", "publicNote": "注意比赛时间"},
			{"kind": "tasks", "minute": 8, "title": "备用放题时刻", "taskIds": []string{}},
		},
	}
}

func activityTask(t *testing.T, state snapshot, title string) taskView {
	t.Helper()
	index := slices.IndexFunc(state.Tasks, func(task taskView) bool { return task.Title == title })
	if index < 0 {
		t.Fatalf("missing task %q", title)
	}
	return state.Tasks[index]
}

func activityCard(t *testing.T, state snapshot, title string) marketplaceCard {
	t.Helper()
	index := slices.IndexFunc(state.Cards, func(card marketplaceCard) bool { return card.Title == title })
	if index < 0 {
		t.Fatalf("missing card %q", title)
	}
	return state.Cards[index]
}

func checkActivityPreset(t *testing.T, view planAPIView) (taskView, marketplaceCard) {
	t.Helper()
	if view.RulesVersion != 2 || view.Status != waiting || view.Deadline != nil || len(view.Positions) != 0 ||
		len(view.Players) != 0 || len(view.Inventory) != 0 || len(view.Announcements) != 0 {
		t.Fatal("preset imported live game state")
	}
	location := view.LocationSharing
	if location.PublicationMode != "timetable" || !location.Enabled || location.PublicActive ||
		!slices.Equal(location.ScheduleMinutes, []int{3, 5}) ||
		location.AudienceRule != "reciprocal" || location.RetainLastPoint == nil || !*location.RetainLastPoint {
		t.Fatalf("wrong preset location configuration: %+v", location)
	}
	if len(view.Tasks) != 54 || len(view.Cards) != 2 {
		t.Fatalf("wrong task or card count: %d / %d", len(view.Tasks), len(view.Cards))
	}
	changed := activityTask(t, view.snapshot, "改编内置题")
	if changed.ID != "t01" || !changed.Published || changed.ReleaseMinute != 0 ||
		changed.Category != "观察" || changed.Prompt != "开场观察题干" || changed.Points != 9 ||
		!slices.Equal(changed.Tags, []string{"街区", "观察"}) || changed.Hint != "仅完成提示解锁后可看" ||
		changed.DurationMinutes != 7 || changed.EstimatedMinutes != 2 || changed.EndsAt != nil {
		t.Fatalf("wrong opening task: %+v", changed)
	}
	two := slices.IndexFunc(view.Tasks, func(task taskView) bool { return task.ID == "t02" })
	three := slices.IndexFunc(view.Tasks, func(task taskView) bool { return task.ID == "t03" })
	if two < 0 || !view.Tasks[two].Published || three < 0 || view.Tasks[three].Published || view.Tasks[three].ReleaseMinute != 3 {
		t.Fatal("unchanged built-in references did not restore opening and planned placement")
	}
	reward := activityCard(t, view.snapshot, "积分补给奖励")
	if reward.ID == "" || reward.ID == "c1" || reward.Price != 0 || reward.Status != "blocked" ||
		reward.Description != "通过指定任务获得" || reward.Effect == nil || *reward.Effect != "bonus3" {
		t.Fatalf("wrong reward card: %+v", reward)
	}
	manual := activityCard(t, view.snapshot, "手动卡片")
	if manual.ID == "" || manual.ID == "c2" || manual.Status != "waitlist" || manual.Price != 12 || manual.Description != "候补兑换" {
		t.Fatalf("wrong manually configured card: %+v", manual)
	}
	future := activityTask(t, view.snapshot, "定时奖励题")
	if future.ID == "" || future.ID == "q1" || future.Published || future.ReleaseMinute != 3 ||
		future.RewardCardID != reward.ID || future.Points != 0 || future.Category != "探索" ||
		future.Prompt != "公开预告的题干" || future.DurationMinutes != 4 || future.EstimatedMinutes != 3 ||
		!future.TeamOnce || future.Hint != "定时题专用提示" || future.EndsAt != nil {
		t.Fatalf("wrong future task: %+v", future)
	}
	if spare := activityTask(t, view.snapshot, "备用题"); spare.ID == "" || spare.ID == "q2" || spare.Published || spare.ReleaseMinute != 0 {
		t.Fatalf("wrong unpublished task: %+v", spare)
	}
	if len(view.PlanEvents) != 5 {
		t.Fatalf("wrong imported event count: %d", len(view.PlanEvents))
	}
	for _, expected := range []struct {
		kind, title, note string
		minute            int
	}{
		{"location", "位置共享预告", "参与者互见", 3},
		{"tasks", "定时放题", "三分钟后放题", 3},
		{"notice", "公开提醒", "注意比赛时间", 3},
		{"tasks", "备用放题时刻", "", 8},
		{"location", "", "", 5},
	} {
		event := requirePlanEvent(t, view, expected.kind, expected.minute)
		if event.InSeconds != expected.minute*60 || event.StartsAt != nil || event.Title != expected.title || event.Note != expected.note ||
			(expected.note != "" && (event.ShowNote == nil || !*event.ShowNote)) {
			t.Fatalf("wrong imported %s event: %+v", expected.kind, event)
		}
	}
	wave := requirePlanEvent(t, view, "tasks", 3)
	if wave.TaskCount != 2 || wave.ShowDetails == nil || !*wave.ShowDetails || len(wave.Details) != 2 {
		t.Fatalf("wrong imported task preview: %+v", wave)
	}
	return future, reward
}

func TestActivityPresetRoundTripAndIsolation(t *testing.T) {
	f := newFixture(t)
	body := activityCreateBody(activityPreset())
	key := newKey()
	first := f.expect(http.MethodPost, "", testGM, body, key, http.StatusOK)
	path := "/" + parse[roomReply](t, first).Code
	before := readPlanAPI(f, path, testGM)
	future, reward := checkActivityPreset(t, before)

	replay := f.expect(http.MethodPost, "", testGM, body, key, http.StatusOK)
	if !bytes.Equal(first, replay) {
		t.Fatal("preset creation retry changed the room code")
	}
	replayed := readPlanAPI(f, path, testGM)
	replayedTask, replayedCard := checkActivityPreset(t, replayed)
	if replayed.Revision != before.Revision || replayed.PlanVersion != before.PlanVersion || replayedTask.ID != future.ID || replayedCard.ID != reward.ID {
		t.Fatal("preset creation retry changed room configuration or IDs")
	}
	altered := activityCreateBody(activityPreset())
	altered["name"] = "同键不同预设"
	f.expect(http.MethodPost, "", testGM, altered, key, http.StatusConflict)

	second := f.expect(http.MethodPost, "", testGM, body, newKey(), http.StatusOK)
	otherPath := "/" + parse[roomReply](t, second).Code
	other := readPlanAPI(f, otherPath, testGM)
	otherFuture, otherReward := checkActivityPreset(t, other)
	if otherPath == path || otherFuture.ID == future.ID || otherReward.ID == reward.ID ||
		activityTask(t, other.snapshot, "备用题").ID == activityTask(t, before.snapshot, "备用题").ID ||
		activityCard(t, other.snapshot, "手动卡片").ID == activityCard(t, before.snapshot, "手动卡片").ID {
		t.Fatal("different rooms share imported task or card IDs")
	}
	// Persisted IDs must not be accepted in a new preset, even if they name a real task/card.
	crossRoom := activityPreset()
	crossRoom["taskIds"] = []string{future.ID}
	f.expect(http.MethodPost, "", testGM, activityCreateBody(crossRoom), newKey(), http.StatusBadRequest)
	crossRoom = activityPreset()
	crossRoom["tasks"].([]map[string]any)[1]["rewardRef"] = reward.ID
	f.expect(http.MethodPost, "", testGM, activityCreateBody(crossRoom), newKey(), http.StatusBadRequest)

	one, _ := f.join(path, "甲"), f.join(path, "乙")
	preview := readPlanAPI(f, path, one.Token)
	if len(preview.Tasks) != 2 || requirePlanEvent(t, preview, "notice", 3).Note != "注意比赛时间" ||
		requirePlanEvent(t, preview, "location", 3).Note != "参与者互见" {
		t.Fatal("player did not receive the opening tasks and public notes")
	}
	wave := requirePlanEvent(t, preview, "tasks", 3)
	foundReward := false
	for _, detail := range wave.Details {
		if parse[string](t, detail["title"]) == future.Title {
			foundReward = parse[string](t, detail["rewardCardTitle"]) == reward.Title
		}
		for _, forbidden := range []string{"id", "taskId", "rewardCardId", "hint", "penalty", "releaseMinute"} {
			if _, ok := detail[forbidden]; ok {
				t.Errorf("imported planned task leaks %q", forbidden)
			}
		}
	}
	if wave.TaskCount != 2 || wave.Note != "三分钟后放题" || !foundReward {
		t.Fatalf("wrong player task preview: %+v", wave)
	}
	f.action(path+"/control", testGM, controlInput{Action: "start"}, http.StatusOK)
	f.action(path+"/tasks/"+future.ID+"/claim", one.Token, emptyInput{}, http.StatusNotFound)
	started := f.state(path, testGM)
	if opening := activityTask(t, started, "改编内置题"); opening.EndsAt == nil || !opening.EndsAt.Equal(started.Deadline.Add(-8*time.Minute)) {
		t.Fatal("imported opening task did not start its relative deadline")
	}
	setPlanAPIElapsed(f, path, 3*time.Minute+2*time.Second)
	f.restart()
	running := readPlanAPI(f, path, one.Token)
	released := activityTask(t, running.snapshot, future.Title)
	if !released.Published || released.ID != future.ID || released.EndsAt == nil ||
		!released.EndsAt.Equal(running.Deadline.Add(-8*time.Minute)) || !running.LocationSharing.PublicActive {
		t.Fatalf("imported plan did not execute: %+v", released)
	}
	if len(running.Announcements) != 1 || running.Announcements[0].Message != "公开提醒\n注意比赛时间" {
		t.Fatalf("wrong public scheduled announcement: %+v", running.Announcements)
	}
	f.action(path+"/tasks/"+otherFuture.ID+"/claim", one.Token, emptyInput{}, http.StatusNotFound)
	f.action(path+"/tasks/"+future.ID+"/claim", one.Token, emptyInput{}, http.StatusOK)
	f.action(path+"/submissions", one.Token, submitInput{TaskID: future.ID, Answer: "已完成定时题"}, http.StatusOK)
	submissions := f.state(path, testGM).Submissions
	if len(submissions) != 1 || submissions[0].TaskID != future.ID {
		t.Fatal("wrong reward task submission")
	}
	f.action(path+"/submissions/"+submissions[0].ID+"/review", testGM, reviewInput{Decision: "approve"}, http.StatusOK)
	got := f.state(path, one.Token)
	if len(got.Inventory) != 1 || got.Inventory[0].CardID != reward.ID || got.Inventory[0].Quantity != 1 || got.Viewer.Score != 0 {
		t.Fatalf("imported reward was not granted to the correct player: %+v", got.Inventory)
	}
	afterOther := readPlanAPI(f, otherPath, testGM)
	checkActivityPreset(t, afterOther)
	if afterOther.Revision != other.Revision || afterOther.PlanVersion != other.PlanVersion {
		t.Fatal("running and claiming a reward in one imported room modified the other")
	}
}

func TestActivityPresetRejectsInvalidReferencesAndPrivateFields(t *testing.T) {
	f := newFixture(t)
	tests := []struct {
		name string
		edit func(map[string]any)
	}{
		{"missing opening array", func(p map[string]any) { delete(p, "taskIds") }},
		{"missing cards array", func(p map[string]any) { delete(p, "cards") }},
		{"missing tasks array", func(p map[string]any) { delete(p, "tasks") }},
		{"missing events array", func(p map[string]any) { delete(p, "events") }},
		{"null opening array", func(p map[string]any) { p["taskIds"] = nil }},
		{"null cards array", func(p map[string]any) { p["cards"] = nil }},
		{"null tasks array", func(p map[string]any) { p["tasks"] = nil }},
		{"null events array", func(p map[string]any) { p["events"] = nil }},
		{"duplicate opening placement", func(p map[string]any) { p["taskIds"] = []string{"t01", "t01"} }},
		{"duplicate opening and wave placement", func(p map[string]any) { p["taskIds"] = []string{"t01", "q1"} }},
		{"duplicate in wave", func(p map[string]any) { p["events"].([]map[string]any)[1]["taskIds"] = []string{"q1", "q1"} }},
		{"duplicate across waves", func(p map[string]any) { p["events"].([]map[string]any)[3]["taskIds"] = []string{"q1"} }},
		{"unknown built-in task", func(p map[string]any) { p["taskIds"] = []string{"t53"} }},
		{"undeclared custom task", func(p map[string]any) { p["events"].([]map[string]any)[1]["taskIds"] = []string{"q3"} }},
		{"unknown reward card", func(p map[string]any) { p["tasks"].([]map[string]any)[1]["rewardRef"] = "c3" }},
		{"duplicate card alias", func(p map[string]any) { p["cards"].([]map[string]any)[1]["ref"] = "c1" }},
		{"duplicate task alias", func(p map[string]any) { p["tasks"].([]map[string]any)[2]["ref"] = "q1" }},
		{"invalid card alias", func(p map[string]any) { p["cards"].([]map[string]any)[0]["ref"] = "c101" }},
		{"invalid task alias", func(p map[string]any) { p["tasks"].([]map[string]any)[2]["ref"] = "q151" }},
		{"location metadata outside timetable", func(p map[string]any) { p["events"].([]map[string]any)[0]["minute"] = 4 }},
		{"location metadata while disabled", func(p map[string]any) { p["locationMode"] = "off"; delete(p, "scheduleMinutes") }},
		{"event minute at end", func(p map[string]any) { p["events"].([]map[string]any)[2]["minute"] = 15 }},
		{"duplicate event", func(p map[string]any) {
			events := p["events"].([]map[string]any)
			p["events"] = append(events, events[2])
		}},
		{"notice with task placement", func(p map[string]any) { p["events"].([]map[string]any)[2]["taskIds"] = []string{"q2"} }},
		{"points and card reward", func(p map[string]any) { p["tasks"].([]map[string]any)[1]["points"] = 1 }},
		{"private player data", func(p map[string]any) { p["participantIds"] = []string{"player"} }},
		{"persisted card id", func(p map[string]any) { p["cards"].([]map[string]any)[0]["id"] = "live-card" }},
		{"absolute task deadline", func(p map[string]any) { p["tasks"].([]map[string]any)[0]["endsAt"] = "2030-01-01T00:00:00Z" }},
		{"private event note", func(p map[string]any) { p["events"].([]map[string]any)[2]["note"] = "主持人私下备注" }},
		{"private coordinates", func(p map[string]any) {
			p["tasks"].([]map[string]any)[0]["penalty"] = map[string]any{"latitude": 31, "longitude": 121}
		}},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			preset := activityPreset()
			tc.edit(preset)
			status, raw, err := f.request(http.MethodPost, "", testGM, activityCreateBody(preset), newKey(), "")
			if err != nil || status != http.StatusBadRequest {
				t.Fatalf("invalid activity preset got %d: %s (%v)", status, raw, err)
			}
		})
	}

	body := activityCreateBody(map[string]any{
		"version": 2, "locationMode": "off", "taskIds": []string{},
		"cards": []any{}, "tasks": []any{}, "events": []any{},
	})
	key := newKey()
	legacy := activityCreateBody(body["preset"].(map[string]any))
	delete(legacy, "rulesVersion")
	f.expect(http.MethodPost, "", testGM, legacy, key, http.StatusBadRequest)
	path := "/" + parse[roomReply](t, f.expect(http.MethodPost, "", testGM, body, key, http.StatusOK)).Code
	view := readPlanAPI(f, path, testGM)
	if len(view.Cards) != 0 || len(view.PlanEvents) != 0 || len(view.Tasks) != 52 || view.LocationSharing.Enabled {
		t.Fatal("empty activity preset did not restore empty configuration")
	}
	for _, task := range view.Tasks {
		if task.Published {
			t.Fatalf("empty activity preset published %s", task.ID)
		}
	}
}

func TestActivityPresetLargeValidPayload(t *testing.T) {
	f := newFixture(t)
	var cards, tasks []map[string]any
	var opening []string
	for n := 1; n <= 20; n++ {
		cardRef, taskRef := fmt.Sprintf("c%d", n), fmt.Sprintf("q%d", n)
		cards = append(cards, map[string]any{
			"ref": cardRef, "title": fmt.Sprintf("奖励卡 %d", n), "description": strings.Repeat("中文奖励说明", 80),
			"price": 0, "status": "blocked",
		})
		tasks = append(tasks, map[string]any{
			"ref": taskRef, "title": fmt.Sprintf("活动挑战 %d", n), "category": "探索",
			"prompt": strings.Repeat("大容量活动中文题干", 100), "points": 0, "rewardRef": cardRef,
		})
		opening = append(opening, taskRef)
	}
	body := activityCreateBody(map[string]any{
		"version": 2, "locationMode": "manual", "taskIds": opening, "cards": cards, "tasks": tasks, "events": []any{},
	})
	raw, err := json.Marshal(body)
	if err != nil || len(raw) <= 16<<10 {
		t.Fatalf("fixture does not exceed the ordinary command size: %d bytes (%v)", len(raw), err)
	}
	key := newKey()
	first := f.expect(http.MethodPost, "", testGM, body, key, http.StatusOK)
	if replay := f.expect(http.MethodPost, "", testGM, body, key, http.StatusOK); !bytes.Equal(first, replay) {
		t.Fatal("large-preset retry returned a different room")
	}
	path := "/" + parse[roomReply](t, first).Code
	state := f.state(path, testGM)
	if len(state.Cards) != len(cards) || len(state.Tasks) != 52+len(tasks) {
		t.Fatalf("large preset lost entries: %d cards, %d tasks", len(state.Cards), len(state.Tasks))
	}
	for n := 1; n <= len(tasks); n++ {
		task := activityTask(t, state, fmt.Sprintf("活动挑战 %d", n))
		card := activityCard(t, state, fmt.Sprintf("奖励卡 %d", n))
		if !task.Published || task.RewardCardID != card.ID ||
			task.Prompt != strings.Repeat("大容量活动中文题干", 100) || card.Description != strings.Repeat("中文奖励说明", 80) {
			t.Fatalf("large preset lost task/card content or reference at index %d", n)
		}
	}
}

func TestActivityCustomTaskLimitDoesNotCountCatalogEdits(t *testing.T) {
	catalog, err := loadCatalog()
	if err != nil {
		t.Fatal(err)
	}
	a := api{cards: make(map[string]task)}
	for _, c := range catalog {
		a.cards[c.ID] = c
	}
	g := newRoom("ABCDEF", "上限", 30, 1)
	now := time.Now()
	for _, c := range catalog {
		if err := a.saveTask(g, now, &taskConfig{ID: c.ID}); err != nil {
			t.Fatal(err)
		}
	}
	for i := 0; i < 150; i++ {
		if err := a.saveTask(g, now, &taskConfig{Title: "扩展题", Prompt: "保留剩余容量"}); err != nil {
			t.Fatalf("task %d: %v", i+1, err)
		}
	}
	if len(g.TaskConfigs) != 202 {
		t.Fatalf("unexpected number of saved tasks %d", len(g.TaskConfigs))
	}
	if err := a.saveTask(g, now, &taskConfig{Title: "多余题", Prompt: "拒绝第151张"}); err == nil {
		t.Fatal("custom limit not enforced")
	}
}
