package main

import (
	"net/http"
	"slices"
	"testing"
	"time"
)

func TestDecisionsRequireCurrentReviewRevision(t *testing.T) {
	g := newRoom("ABCDEF", "审查", 15, 1)
	g.addReview(reviewRecord{ID: "edited", Revision: 32})
	old, current := 0, 32
	for _, tc := range []struct {
		name     string
		id       string
		revision *int
		code     string
	}{
		{"old client intact record", "original", nil, ""},
		{"new client intact record", "original", &old, ""},
		{"old client edited record", "edited", nil, "review_revision_required"},
		{"stale decision", "edited", &old, "review_changed"},
		{"current decision", "edited", &current, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			err := g.checkReviewRevision(tc.id, tc.revision)
			if tc.code == "" {
				if err != nil {
					t.Fatal(err)
				}
				return
			}
			if e, ok := err.(*apiError); !ok || e.Status != http.StatusConflict || e.Code != tc.code {
				t.Fatalf("want conflict %s, got %v", tc.code, err)
			}
		})
	}
}

func TestUnpublishedTaskRejectsNewLegacySubmission(t *testing.T) {
	g := newRoom("ABCDEF", "审查", 15, 1)
	g.Status = active
	g.Claims["player"] = map[string]bool{"t01": true}
	if err := g.submit("player", "t01", "blocked"); err == nil || len(g.Submissions) != 0 {
		t.Fatal("unpublished task accepted a submission")
	}
	g.Published["t01"] = true
	if err := g.submit("player", "t01", "accepted"); err != nil {
		t.Fatal(err)
	}
	g.Published["t01"] = false
	if g.Submissions[0].Status != pending {
		t.Fatal("unpublishing removed existing review")
	}
}

func TestExpiredTaskReviewRemainsInGMTodos(t *testing.T) {
	g := newRoom("ABCDEF", "审查", 15, 1)
	g.Status = active
	g.Published["t01"] = true
	now := time.Now()
	deadline := now.Add(time.Minute)
	taskDeadline := now.Add(-time.Second)
	points := 2
	g.Deadline = &deadline
	g.Players = []player{{ID: "player", Role: human, Active: true}}
	g.TaskConfigs = map[string]taskConfig{"t01": {ID: "t01", Title: "限时任务", Points: &points, EndsAt: &taskDeadline}}
	g.Submissions = []submission{{ID: "pending-task", PlayerID: "player", TaskID: "t01", Status: pending}}
	if !g.advance(now) || !g.Expired["t01"] || g.Status != active {
		t.Fatal("expected task expiry before match deadline")
	}
	viewer := player{ID: gm, Role: gm, Active: true}
	cards := map[string]task{"t01": {ID: "t01", Title: "限时任务"}}
	s := g.view(viewer, now, []task{cards["t01"]}, nil)
	if !slices.ContainsFunc(s.Todos, func(todo todoItem) bool { return todo.TargetID == "pending-task" }) {
		t.Fatal("GM lost access from todo to a task accepted before expiry")
	}
	if err := g.reviewSubmission("pending-task", "approve", "", cards); err != nil || g.tally().Human != points {
		t.Fatalf("accepted task could not be scored while the match remains active: %v", err)
	}
}

func TestLocationStorageExpiresAndClears(t *testing.T) {
	now := time.Date(2026, 12, 11, 8, 0, 0, 0, time.UTC)
	g := newRoom("ABCDEF", "审查", 15, 1)
	g.Positions = map[string]position{
		"live":   {Mode: "live", UpdatedAt: now.Add(-20 * time.Second)},
		"bg":     {Mode: "background", UpdatedAt: now.Add(-89 * time.Second)},
		"legacy": {Mode: "once", UpdatedAt: now.Add(-3 * time.Minute)},
	}
	if deadline := g.nextDeadline(); deadline == nil || !deadline.Equal(now) {
		t.Fatalf("oldest location must schedule cleanup at %v, got %v", now, deadline)
	}
	if !g.advance(now) || len(g.Positions) != 1 {
		t.Fatalf("expired positions not cleared or fresh position erased: %+v", g.Positions)
	}
	g.PublicLocationConsent = map[string]bool{"bg": true}
	g.stopClock()
	if len(g.Positions) != 0 || len(g.PublicLocationConsent) != 0 || g.Status != ended {
		t.Fatal("settlement failed to clear location data")
	}
}
