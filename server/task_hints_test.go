package main

import (
	"testing"
	"time"
)

func TestTaskHintPilotFlow(t *testing.T) {
	g := newRoom("ABCDEF", "提示卡试玩", 15, 1)
	ali := player{ID: "ali", Role: human, Active: true, Score: 9}
	bo := player{ID: "bo", Role: ghost, Active: true}
	g.Players = []player{ali, bo}
	g.Status = active
	now := time.Now()
	end := now.Add(15 * time.Minute)
	g.Deadline = &end
	hint, effect, points, estimate := "比较两列相邻数字。", taskHintEffect, 2, 4
	g.Published["task"] = true
	g.TaskConfigs = map[string]taskConfig{
		"task": {ID: "task", Title: "数字谜题", Points: &points, Hint: &hint, EstimatedMinutes: &estimate},
	}
	g.Shop = map[string]marketplaceCard{
		"clue":  {ID: "clue", Title: "提示券", Status: "blocked", Effect: &effect},
		"plain": {ID: "plain", Title: "普通卡", Status: "available"},
	}
	g.grantCard(ali.ID, "clue", 2)
	g.grantCard(ali.ID, "plain", 1)
	view := func(p player) taskView { return g.view(p, now, nil, nil).Tasks[0] }
	if item := view(ali); !item.HintAvailable || item.Hint != "" || item.EstimatedMinutes != estimate {
		t.Fatalf("invalid pre-unlock projection: %+v", item)
	}
	if got := view(player{ID: gm, Role: gm, Active: true}).Hint; got != hint {
		t.Fatalf("GM cannot preview hint: %q", got)
	}
	if err := g.unlockTaskHint(ali, "task", "clue"); err == nil {
		t.Fatal("unclaimed task accepted a hint")
	}
	g.Claims[ali.ID] = map[string]bool{"task": true}
	if err := g.unlockTaskHint(ali, "task", "plain"); err == nil {
		t.Fatal("non-hint card was consumed")
	}
	if err := g.submit(ali.ID, "task", "submitted"); err != nil {
		t.Fatal(err)
	}
	if err := g.unlockTaskHint(ali, "task", "clue"); err == nil {
		t.Fatal("pending task accepted a hint")
	}
	if err := g.reviewSubmission("submitted", "reject", "", nil); err != nil {
		t.Fatal(err)
	}
	if err := g.unlockTaskHint(ali, "task", "clue"); err != nil {
		t.Fatal(err)
	}
	if err := g.unlockTaskHint(ali, "task", "clue"); err != nil {
		t.Fatal(err)
	}
	if g.Inventory[ali.ID]["clue"] != 1 || g.UsedInventory[ali.ID]["clue"] != 1 ||
		g.Inventory[ali.ID]["plain"] != 1 || g.tally().Human != ali.Score || len(g.Reviews) != 1 {
		t.Fatal("hint did not consume exactly one card, or changed the score")
	}
	previous := hint
	hint = "新的提示"
	if view(ali).Hint != previous || view(bo).Hint != "" {
		t.Fatal("unlocked hint changed or leaked to opponent")
	}
	if err := g.submit(ali.ID, "task", "resubmitted"); err != nil {
		t.Fatal(err)
	}
	if err := g.reviewSubmission("resubmitted", "approve", "", nil); err != nil {
		t.Fatal(err)
	}
	if err := g.control("end", now); err != nil {
		t.Fatal(err)
	}
	if g.Result == nil || g.Result.Winner != human || g.tally().Human != ali.Score+points {
		t.Fatal("hint use affected normal task rewards or settlement")
	}
}
