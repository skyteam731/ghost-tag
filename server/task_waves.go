package main

import (
	"maps"
	"time"
)

// Release minutes are elapsed game time, independent of location-sharing
// windows. Only the host sees the mapping to unpublished tasks.
type taskWave struct {
	Minute    int `json:"minute"`
	Count     int `json:"count"`
	InSeconds int `json:"inSeconds"`
}

func (g *room) taskMinute(id string) int {
	if m := g.TaskConfigs[id].ReleaseMinute; m != nil {
		return *m
	}
	return 0
}

// Validate the entire selection on a copy. Replacing a wave does not
// change the contents, time limit or reward of any selected task.
func (a *api) setTaskSlot(g *room, now time.Time, old, minute int, before, after []string) error {
	if len(after) > 0 && !validBatchIDs(after, 100) {
		return invalid("每次最多关联 100 项不同的任务。")
	}
	stage := *g
	stage.TaskConfigs = maps.Clone(g.TaskConfigs)
	stage.Published = maps.Clone(g.Published)
	for _, id := range before {
		cfg := stage.TaskConfigs[id]
		cfg.ReleaseMinute = nil
		stage.TaskConfigs[id] = cfg
	}
	for _, id := range after {
		t, ok := g.effectiveTask(id, a.cards)
		if !ok || g.Published[id] || g.Expired[id] {
			return invalid("只能安排未发布且未截止的任务。")
		}
		if planned := g.taskMinute(id); planned != 0 && planned != old {
			return invalid("「" + t.Title + "」已在其他时刻安排，请先从原事件中移除。")
		}
		if t.EndsAt != nil && t.DurationMinutes == 0 {
			return invalid("「" + t.Title + "」有日历截止时间，请改用限时或不限时。")
		}
		if _, ok := stage.TaskConfigs[id]; !ok {
			if err := a.configureTask(nil, nil, &stage, player{}, now, taskConfig{ID: id}); err != nil {
				return err
			}
		}
		cfg := stage.TaskConfigs[id]
		cfg.ReleaseMinute = &minute
		stage.TaskConfigs[id] = cfg
	}
	g.TaskConfigs, g.Published, g.Expanded = stage.TaskConfigs, stage.Published, stage.Expanded
	return nil
}

// Publishing outside the plan removes the preview when the last attached
// task is published. Reusing that minute must never inherit old visibility.
func (g *room) clearEmptyWave(minute int) {
	if minute <= 0 {
		return
	}
	for id, c := range g.TaskConfigs {
		if !g.Published[id] && !g.Expired[id] && c.ReleaseMinute != nil && *c.ReleaseMinute == minute {
			return
		}
	}
	delete(g.Plan, slotKey("tasks", minute))
	if len(g.Plan) == 0 {
		g.Plan = nil
	}
}

func (g *room) releaseAt(minute int) time.Time {
	return g.Deadline.Add(time.Duration(minute-g.DurationMinutes) * time.Minute)
}

func (g *room) releaseTasks(now time.Time) bool {
	if g.Status != active || g.Deadline == nil {
		return false
	}
	changed := false
	for id, cfg := range g.TaskConfigs {
		if cfg.ReleaseMinute == nil || *cfg.ReleaseMinute <= 0 || g.Published[id] || g.Expired[id] {
			continue
		}
		start := g.releaseAt(*cfg.ReleaseMinute)
		if now.Before(start) {
			continue
		}
		g.Published[id] = true
		// Recovery after an outage must not extend a timed task.
		g.startTaskTimer(id, start)
		changed = true
	}
	return changed
}
