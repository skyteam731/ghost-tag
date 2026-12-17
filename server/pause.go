package main

import (
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

func (g *room) gameNow(now time.Time) time.Time {
	if g.PausedAt != nil {
		return *g.PausedAt
	}
	return now
}

func (g *room) resumeTimers(now time.Time) {
	if g.PausedAt == nil {
		return
	}
	shift := now.Sub(*g.PausedAt)
	g.PausedAt = nil
	// Explicit calendar deadlines keep their meaning. Elapsed match durations
	// and running restrictions stop with the game clock.
	for id, cfg := range g.TaskConfigs {
		if g.Published[id] && !g.Expired[id] && cfg.DurationMinutes > 0 && cfg.EndsAt != nil {
			end := cfg.EndsAt.Add(shift)
			cfg.EndsAt = &end
			g.TaskConfigs[id] = cfg
		}
	}
	for id, until := range g.StayUntil {
		g.StayUntil[id] = until.Add(shift)
	}
	for id, p := range g.Penalties {
		if p.Status != active {
			continue
		}
		p.StartsAt = p.StartsAt.Add(shift)
		p.EndsAt = p.EndsAt.Add(shift)
		g.Penalties[id] = p
		if sample, ok := g.ZoneSamples[id]; ok {
			if !sample.LastSample.IsZero() {
				sample.LastSample = sample.LastSample.Add(shift)
			}
			if !sample.ContinuousFrom.IsZero() {
				sample.ContinuousFrom = sample.ContinuousFrom.Add(shift)
			}
			sample.OutsideSince = time.Time{}
			g.ZoneSamples[id] = sample
		}
	}
}

type pausedMatchInput struct {
	Name             string `json:"name"`
	DurationMinutes  int    `json:"durationMinutes"`
	Reason           string `json:"reason"`
	ExpectedRevision int    `json:"expectedRevision"`
}

func editPausedMatch(_ *http.Request, _ pgx.Tx, g *room, _ player, now time.Time, in pausedMatchInput) error {
	if g.Status != paused {
		return wrongPhase()
	}
	if in.ExpectedRevision != g.Revision {
		return failure(409, "match_changed", "房间已变化，请刷新后重新编辑。")
	}
	name, ok := bounded(in.Name, 1, 60)
	reason, valid := bounded(in.Reason, 1, 250)
	if !ok || strings.ContainsAny(name, "\n\t") || !valid || in.DurationMinutes < 1 || in.DurationMinutes > 720 {
		return invalid("请填写比赛名称、1 至 720 分钟的时长和修改原因。")
	}
	remaining := time.Duration(in.DurationMinutes)*time.Minute - g.elapsed(now)
	if remaining <= 0 {
		return invalid("总时长须大于已用时间。")
	}
	if slots := g.LocationSharing.ScheduleMinutes; len(slots) > 0 && slots[len(slots)-1] >= in.DurationMinutes {
		return invalid("共享时刻超出新的总时长，请先调整时刻表。")
	}
	for id, cfg := range g.TaskConfigs {
		if !g.Published[id] && !g.Expired[id] && cfg.ReleaseMinute != nil && *cfg.ReleaseMinute >= in.DurationMinutes {
			return invalid("仍有任务安排在新终点之后，请先调整放题计划。")
		}
	}
	for _, e := range g.Plan {
		if e.Minute >= in.DurationMinutes {
			return invalid("仍有事件安排在新终点或之后，请先调整比赛计划。")
		}
	}
	if g.Name == name && g.DurationMinutes == in.DurationMinutes {
		return invalid("比赛内容没有变化。")
	}
	id, err := opaqueID()
	if err != nil {
		return err
	}
	title := fmt.Sprintf("暂停调整 · %s（%d 分钟）→ %s（%d 分钟）", g.Name, g.DurationMinutes, name, in.DurationMinutes)
	g.addReview(reviewRecord{ID: id, Kind: "change", Status: approved, PlayerID: gm, Title: title, Note: reason})
	g.Name, g.DurationMinutes, g.PausedFor = name, in.DurationMinutes, remaining
	return nil
}
