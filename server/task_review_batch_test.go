package main

import (
	"bytes"
	"encoding/base64"
	"image"
	"image/jpeg"
	"net/http"
	"slices"
	"strings"
	"testing"
)

func taskReviewBatchRoom(t *testing.T) (*fixture, string, joinReply, joinReply, string) {
	t.Helper()
	f := newFixture(t)
	path := planAPIRoom(f, nil)
	one, two := f.join(path, "甲"), f.join(path, "乙")
	f.action(path+"/v2/cards", testGM, marketplaceCard{Title: "审核奖励卡", Status: "blocked"}, http.StatusOK)
	f.action(path+"/v2/cards", testGM, marketplaceCard{Title: "候补卡", Status: "waitlist"}, http.StatusOK)
	reward := batchCardID(t, f.state(path, testGM), "审核奖励卡")
	publish, points := true, 7
	f.action(path+"/v2/tasks", testGM, taskConfig{ID: "t01", Points: &points, Published: &publish}, http.StatusOK)
	f.action(path+"/v2/tasks", testGM, taskConfig{ID: "t02", RewardCardID: reward, Published: &publish}, http.StatusOK)
	for _, id := range []string{"t03", "t04"} {
		f.action(path+"/tasks/"+id+"/publish", testGM, emptyInput{}, http.StatusOK)
	}
	f.action(path+"/control", testGM, controlInput{Action: "start"}, http.StatusOK)
	ghost, humans := f.team(path, one, two)
	return f, path, humans[0], ghost, reward
}

func batchCardID(t *testing.T, state snapshot, title string) string {
	t.Helper()
	for _, card := range state.Cards {
		if card.Title == title {
			return card.ID
		}
	}
	t.Fatalf("missing card %q", title)
	return ""
}

func batchFindReview(t *testing.T, state snapshot, kind, taskID, playerID string) reviewRecord {
	t.Helper()
	index := slices.IndexFunc(state.Reviews, func(r reviewRecord) bool {
		return r.Kind == kind && (taskID == "" || r.TaskID == taskID) && (playerID == "" || r.PlayerID == playerID)
	})
	if index < 0 {
		t.Fatalf("missing %s review for task %s", kind, taskID)
	}
	return state.Reviews[index]
}

func batchSubmitTask(f *fixture, path string, player joinReply, taskID string, photo *string, legacy bool) reviewRecord {
	f.t.Helper()
	f.action(path+"/tasks/"+taskID+"/claim", player.Token, emptyInput{}, http.StatusOK)
	answer := "任务完成，凭证：" + taskID
	if legacy {
		f.action(path+"/submissions", player.Token, submitInput{TaskID: taskID, Answer: answer}, http.StatusOK)
	} else {
		f.action(path+"/v2/reviews", player.Token, reviewEdit{Kind: "task", Action: "submit", TaskID: taskID, Answer: &answer, Photo: photo}, http.StatusOK)
	}
	review := batchFindReview(f.t, f.state(path, testGM), "task", taskID, player.PlayerID)
	if review.Status != pending || review.Answer != answer || review.HasPhoto != (photo != nil) {
		f.t.Fatalf("wrong submitted task: %+v", review)
	}
	return review
}

func batchReviewPhoto(t *testing.T) string {
	t.Helper()
	var jpg bytes.Buffer
	if err := jpeg.Encode(&jpg, image.NewRGBA(image.Rect(0, 0, 8, 8)), nil); err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(jpg.Bytes())
}

func batchDecision(planVersion, decision, note string, reviews ...reviewRecord) map[string]any {
	items := make([]map[string]any, 0, len(reviews))
	for _, r := range reviews {
		items = append(items, map[string]any{"id": r.ID, "expectedRevision": r.Revision})
	}
	return map[string]any{"decision": decision, "note": note, "expectedPlanVersion": planVersion, "items": items}
}

func assertBatchStatus(t *testing.T, state snapshot, id, status, note string) {
	t.Helper()
	for _, review := range state.Reviews {
		if review.ID == id {
			if review.Status != status || review.Note != note {
				t.Fatalf("review %s: got %s / %q, want %s / %q", id, review.Status, review.Note, status, note)
			}
			return
		}
	}
	t.Fatalf("missing review %s", id)
}

func assertBatchRewards(t *testing.T, state snapshot, reward string, points, quantity int) {
	t.Helper()
	if state.Viewer.Score != points || state.Scores.Human != points || state.Scores.Ghost != 0 {
		t.Fatalf("unexpected scores: %+v, player %d, want %d", state.Scores, state.Viewer.Score, points)
	}
	if quantity == 0 {
		if len(state.Inventory) != 0 {
			t.Fatalf("unexpected inventory: %+v", state.Inventory)
		}
		return
	}
	if len(state.Inventory) != 1 || state.Inventory[0].CardID != reward || state.Inventory[0].Quantity != quantity {
		t.Fatalf("unexpected inventory: %+v, want %d reward cards", state.Inventory, quantity)
	}
}

func TestTaskReviewBatchRewardsAndReplay(t *testing.T) {
	f, path, human, _, reward := taskReviewBatchRoom(t)
	route := path + "/v2/reviews/batch"
	photo := batchReviewPhoto(t)
	points := batchSubmitTask(f, path, human, "t01", nil, true)
	card := batchSubmitTask(f, path, human, "t02", &photo, false)
	reject1 := batchSubmitTask(f, path, human, "t03", nil, false)
	reject2 := batchSubmitTask(f, path, human, "t04", nil, false)
	if points.Revision != 0 {
		t.Fatal("legacy test review should have implicit revision zero")
	}
	before := f.state(path, testGM)
	body := batchDecision(before.PlanVersion, "approve", "凭证通过", points, card)
	f.action(route, "", body, http.StatusUnauthorized)
	f.action(route, human.Token, body, http.StatusForbidden)
	for _, r := range []reviewRecord{points, card} {
		assertBatchStatus(t, f.state(path, testGM), r.ID, pending, "")
	}
	assertBatchRewards(t, f.state(path, human.Token), reward, 0, 0)

	key := newKey()
	first := f.expect(http.MethodPost, route, testGM, body, key, http.StatusOK)
	next := f.state(path, testGM)
	assertBatchStatus(t, next, points.ID, approved, "凭证通过")
	assertBatchStatus(t, next, card.ID, approved, "凭证通过")
	assertBatchRewards(t, f.state(path, human.Token), reward, 7, 1)
	f.expect(http.MethodGet, path+"/v2/reviews/"+card.ID+"/photo", testGM, nil, "", http.StatusOK)
	if len(next.Submissions) != 4 || next.Revision <= before.Revision {
		t.Fatal("batch did not persist the review results")
	}
	f.restart()
	if replay := f.expect(http.MethodPost, route, testGM, body, key, http.StatusOK); !bytes.Equal(replay, first) {
		t.Fatal("batch retry did not replay its original response")
	}
	if after := f.state(path, testGM); after.Revision != next.Revision {
		t.Fatal("batch retry advanced the room revision")
	}
	assertBatchRewards(t, f.state(path, human.Token), reward, 7, 1)
	f.expect(http.MethodPost, route, testGM, batchDecision(before.PlanVersion, "reject", "changed", points, card), key, http.StatusConflict)
	f.action(route, testGM, body, http.StatusConflict)

	f.action(path+"/control", testGM, controlInput{Action: "pause"}, http.StatusOK)
	paused := f.state(path, testGM)
	score := batchFindReview(t, paused, "score", "", human.PlayerID)
	status, raw, err := f.request(http.MethodPost, route, testGM,
		batchDecision(paused.PlanVersion, "reject", "不能撤销分数", reject1, score), newKey(), "")
	if err != nil || (status != http.StatusBadRequest && status != http.StatusConflict) {
		t.Fatalf("mixed score and task batch got %d: %s (%v)", status, raw, err)
	}
	assertBatchStatus(t, f.state(path, testGM), reject1.ID, pending, "")
	assertBatchStatus(t, f.state(path, testGM), score.ID, pending, "")
	assertBatchRewards(t, f.state(path, human.Token), reward, 7, 1)
	denial := batchDecision(paused.PlanVersion, "reject", "请补充证据", reject1, reject2)
	f.action(route, testGM, denial, http.StatusOK)
	afterDenial := f.state(path, testGM)
	assertBatchStatus(t, afterDenial, reject1.ID, rejected, "请补充证据")
	assertBatchStatus(t, afterDenial, reject2.ID, rejected, "请补充证据")
	assertBatchRewards(t, f.state(path, human.Token), reward, 7, 1)

	f.action(path+"/control", testGM, controlInput{Action: "end"}, http.StatusOK)
	ended := f.state(path, testGM)
	if replay := f.expect(http.MethodPost, route, testGM, body, key, http.StatusOK); !bytes.Equal(replay, first) {
		t.Fatal("settlement changed a successful idempotent replay")
	}
	f.action(route, testGM, body, http.StatusConflict)
	assertBatchRewards(t, f.state(path, human.Token), reward, 7, 1)
	if got := f.state(path, testGM); got.Status != ended.Status || got.Revision != ended.Revision {
		t.Fatal("settled-room replay or rejection modified the room")
	}
}

func TestTaskReviewBatchRejectsWholeSelection(t *testing.T) {
	f, path, human, ghost, reward := taskReviewBatchRoom(t)
	route := path + "/v2/reviews/batch"
	one := batchSubmitTask(f, path, human, "t01", nil, false)
	two := batchSubmitTask(f, path, human, "t02", nil, false)
	body := func(review ...reviewRecord) map[string]any {
		return batchDecision(f.state(path, testGM).PlanVersion, "approve", "核查完成", review...)
	}
	unchanged := func() {
		t.Helper()
		state := f.state(path, testGM)
		assertBatchStatus(t, state, one.ID, pending, "")
		assertBatchStatus(t, state, two.ID, pending, "")
		assertBatchRewards(t, f.state(path, human.Token), reward, 0, 0)
	}
	f.action(route, testGM, body(), http.StatusBadRequest)
	f.action(route, testGM, body(one, one), http.StatusBadRequest)
	tooMany := make([]reviewRecord, 51)
	for i := range tooMany {
		tooMany[i].ID = newKey()
	}
	f.action(route, testGM, body(tooMany...), http.StatusBadRequest)
	missingRevision := body(one, two)
	delete(missingRevision["items"].([]map[string]any)[1], "expectedRevision")
	f.action(route, testGM, missingRevision, http.StatusBadRequest)
	missingPlan := body(one, two)
	delete(missingPlan, "expectedPlanVersion")
	f.action(route, testGM, missingPlan, http.StatusBadRequest)
	f.action(route, testGM, batchDecision(f.state(path, testGM).PlanVersion, "confirm", "", one, two), http.StatusBadRequest)
	f.action(route, testGM, batchDecision(f.state(path, testGM).PlanVersion, "approve", strings.Repeat("字", 251), one, two), http.StatusBadRequest)
	unchanged()

	// A modified answer invalidates a selection even when the unchanged
	// record (with a points reward) appears first.
	stale := body(one, two)
	answer := "修正后的任务凭证"
	f.action(path+"/v2/reviews", human.Token, reviewEdit{ID: two.ID, Kind: "task", Action: "submit", Answer: &answer}, http.StatusOK)
	f.action(route, testGM, stale, http.StatusConflict)
	unchanged()
	two = batchFindReview(t, f.state(path, testGM), "task", "t02", human.PlayerID)
	if two.Revision == 0 || two.Answer != answer {
		t.Fatal("updated answer did not change the review revision")
	}
	// A withdrawal must also invalidate the entire batch.
	withdrawn := body(one, two)
	f.action(path+"/v2/reviews", human.Token, reviewEdit{ID: two.ID, Kind: "task", Action: "draft"}, http.StatusOK)
	f.action(route, testGM, withdrawn, http.StatusConflict)
	assertBatchStatus(t, f.state(path, testGM), one.ID, pending, "")
	assertBatchStatus(t, f.state(path, human.Token), two.ID, "draft", "")
	assertBatchRewards(t, f.state(path, human.Token), reward, 0, 0)
	f.action(path+"/v2/reviews", human.Token, reviewEdit{ID: two.ID, Kind: "task", Action: "submit"}, http.StatusOK)
	two = batchFindReview(t, f.state(path, testGM), "task", "t02", human.PlayerID)

	stalePlan := body(one, two)
	changed := 9
	f.action(path+"/v2/tasks", testGM, taskConfig{ID: "t01", Points: &changed}, http.StatusOK)
	f.action(route, testGM, stalePlan, http.StatusConflict)
	unchanged()

	photo := batchReviewPhoto(t)
	f.action(path+"/v2/reviews", ghost.Token, reviewEdit{Kind: "capture", Action: "submit", TargetID: human.PlayerID, Photo: &photo}, http.StatusOK)
	capture := batchFindReview(t, f.state(path, testGM), "capture", "", ghost.PlayerID)
	shop := batchCardID(t, f.state(path, testGM), "候补卡")
	f.action(path+"/v2/cards/"+shop+"/purchase", human.Token, emptyInput{}, http.StatusOK)
	purchase := batchFindReview(t, f.state(path, testGM), "purchase", "", human.PlayerID)
	for _, wrong := range []reviewRecord{capture, purchase, {ID: newKey()}} {
		status, response, err := f.request(http.MethodPost, route, testGM, body(one, two, wrong), newKey(), "")
		if err != nil || (status != http.StatusBadRequest && status != http.StatusConflict) {
			t.Fatalf("mixed batch got %d: %s (%v)", status, response, err)
		}
		unchanged()
		assertBatchStatus(t, f.state(path, testGM), capture.ID, pending, "")
		assertBatchStatus(t, f.state(path, testGM), purchase.ID, pending, "")
	}
	// A correctly refreshed selection remains usable after all failed attempts.
	f.action(route, testGM, body(one, two), http.StatusOK)
	assertBatchRewards(t, f.state(path, human.Token), reward, changed, 1)
}

func TestTaskReviewBatchConcurrentSingleReview(t *testing.T) {
	f, path, human, _, reward := taskReviewBatchRoom(t)
	one := batchSubmitTask(f, path, human, "t01", nil, false)
	two := batchSubmitTask(f, path, human, "t02", nil, false)
	route := path + "/v2/reviews/batch"
	body := batchDecision(f.state(path, testGM).PlanVersion, "approve", "", one, two)
	type outcome struct {
		batch  bool
		status int
		raw    []byte
		err    error
	}
	start := make(chan struct{})
	results := make(chan outcome, 2)
	go func() {
		<-start
		status, raw, err := f.request(http.MethodPost, route, testGM, body, newKey(), "")
		results <- outcome{true, status, raw, err}
	}()
	go func() {
		<-start
		status, raw, err := f.request(http.MethodPost, path+"/v2/reviews/"+one.ID+"/decision", testGM,
			reviewInput{Decision: "approve", ExpectedRevision: &one.Revision}, newKey(), "")
		results <- outcome{false, status, raw, err}
	}()
	close(start)
	var batchStatus, singleStatus int
	for range 2 {
		result := <-results
		if result.err != nil || (result.status != http.StatusOK && result.status != http.StatusConflict) {
			t.Fatalf("concurrent decision got %d: %s (%v)", result.status, result.raw, result.err)
		}
		if result.batch {
			batchStatus = result.status
		} else {
			singleStatus = result.status
		}
	}
	if batchStatus == singleStatus {
		t.Fatalf("expected one winner: batch %d, single %d", batchStatus, singleStatus)
	}
	state := f.state(path, testGM)
	assertBatchStatus(t, state, one.ID, approved, "")
	if batchStatus == http.StatusOK {
		assertBatchStatus(t, state, two.ID, approved, "")
		assertBatchRewards(t, f.state(path, human.Token), reward, 7, 1)
	} else {
		assertBatchStatus(t, state, two.ID, pending, "")
		assertBatchRewards(t, f.state(path, human.Token), reward, 7, 0)
		f.action(route, testGM, batchDecision(state.PlanVersion, "approve", "", two), http.StatusOK)
		assertBatchRewards(t, f.state(path, human.Token), reward, 7, 1)
	}
}

func TestTaskReviewBatchFiftyRecords(t *testing.T) {
	f := newFixture(t)
	path := planAPIRoom(f, nil)
	one, two := f.join(path, "甲"), f.join(path, "乙")
	opening := f.state(path, testGM).Tasks[:50]
	ids := make([]string, 0, len(opening))
	points := 0
	for _, task := range opening {
		ids = append(ids, task.ID)
		points += task.Points
	}
	f.action(path+"/v2/tasks/publish-batch", testGM, map[string]any{"taskIds": ids}, http.StatusOK)
	f.action(path+"/control", testGM, controlInput{Action: "start"}, http.StatusOK)
	_, humans := f.team(path, one, two)
	human := humans[0]
	for _, id := range ids {
		f.action(path+"/tasks/"+id+"/claim", human.Token, emptyInput{}, http.StatusOK)
		f.action(path+"/submissions", human.Token, submitInput{TaskID: id, Answer: "上限测试"}, http.StatusOK)
	}
	pending := f.state(path, testGM)
	if len(pending.Reviews) != 50 {
		t.Fatalf("expected 50 pending task reviews, found %d", len(pending.Reviews))
	}
	f.action(path+"/v2/reviews/batch", testGM, batchDecision(pending.PlanVersion, "approve", "", pending.Reviews...), http.StatusOK)
	after := f.state(path, testGM)
	for _, review := range pending.Reviews {
		assertBatchStatus(t, after, review.ID, approved, "")
	}
	assertBatchRewards(t, f.state(path, human.Token), "", points, 0)
}
