package main

import (
	"fmt"
	"testing"
	"time"
)

func BenchmarkRoomView(b *testing.B) {
	for _, n := range []int{0, 260, 2600} {
		b.Run(fmt.Sprint(n), func(b *testing.B) {
			now := time.Now()
			g := cityTestRoom(now)
			g.TaskConfigs = map[string]taskConfig{}
			g.Claims["human"] = map[string]bool{}
			once, points := true, 1
			for i := 0; i < 52; i++ {
				id := fmt.Sprint(i)
				g.TaskConfigs[id] = taskConfig{ID: id, Points: &points, TeamOnce: &once}
				g.Published[id] = true
				g.Claims["human"][id] = true
			}
			for i := 0; i < n; i++ {
				g.Submissions = append(g.Submissions, submission{ID: fmt.Sprint(i), TaskID: fmt.Sprint(i % 52), PlayerID: fmt.Sprint(i / 52), Status: rejected})
			}
			b.ResetTimer()
			for i := 0; i < b.N; i++ {
				if len(g.view(g.Players[0], now, nil, nil).Tasks) != 52 {
					b.Fatal("tasks")
				}
			}
		})
	}
}

func TestSnapshotTaskProjection(t *testing.T) {
	now := time.Now()
	g := cityTestRoom(now)
	once, pts := true, 1
	g.TaskConfigs = map[string]taskConfig{"q": {ID: "q", TeamOnce: &once, Points: &pts}}
	g.Published["q"] = true
	g.Claims["human"] = map[string]bool{"q": true}
	g.LocationSharing = locationSettings{Enabled: true, PublicationMode: "manual", PublicActive: true}
	g.SkipWindow = map[string]bool{"human": true}
	g.LiveWindowSince = &now
	for _, c := range []struct {
		author, role, status string
		blocked, todo        bool
	}{
		{"mate", human, pending, true, false}, {"mate", human, approved, true, false}, {"mate", human, rejected, false, true},
		{"mate", human, "draft", false, true}, {"ghost", ghost, approved, false, true}, {"human", human, pending, false, false},
	} {
		g.Submissions = []submission{{ID: "s", PlayerID: c.author, Team: c.role, Status: c.status, TaskID: "q"}}
		state := g.view(g.Players[0], now, nil, nil)
		task := state.Tasks[0]
		if task.TeamTaken != c.blocked || task.Eligible != g.eligible("human", "q") {
			t.Fatalf("rule mismatch %+v", c)
		}
		found := false
		for _, item := range state.Todos {
			if item.Kind == "location" && item.TargetID == "sharing" {
				t.Fatal("exempt viewer invited")
			}
			if item.Kind == "task" {
				found = true
			}
		}
		if found != c.todo {
			t.Fatalf("wrong todo %+v", c)
		}
		if c.author != "human" && len(state.Submissions) > 0 {
			t.Fatal("other submission leaked")
		}
	}
}
