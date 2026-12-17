package main

import (
	"net/http"
	"slices"
	"time"

	"github.com/jackc/pgx/v5"
)

func (s locationSettings) keepHistory() bool { return s.RetainLastPoint != nil && *s.RetainLastPoint }
func (s locationSettings) audience() string {
	if s.AudienceRule == "" {
		return "all"
	}
	return s.AudienceRule
}

func validateSchedule(mode string, minutes []int, duration int, audience string) error {
	if audience != "" && audience != "all" && audience != "reciprocal" {
		return invalid("请在全场可看和参与者互见中选择。")
	}
	if (mode == "timetable") != (len(minutes) > 0) {
		return invalid("时刻表模式至少需要一个开赛后的共享时刻，其他模式请清空时刻表。")
	}
	previous := 0
	for _, m := range minutes {
		if m <= previous || m >= duration {
			return invalid("共享时刻须按分钟递增，不可重复，且须早于比赛结束。")
		}
		previous = m
	}
	return nil
}

func (g *room) validateLocationPlan(in *locationSettings) error {
	old := g.LocationSharing
	if in.AudienceRule == "" {
		in.AudienceRule = old.audience()
	}
	if in.RetainLastPoint == nil {
		in.RetainLastPoint = old.RetainLastPoint
	}
	if in.NextInSeconds != nil {
		return invalid("倒计时由服务器计算。")
	}
	if err := validateSchedule(in.PublicationMode, in.ScheduleMinutes, g.DurationMinutes, in.AudienceRule); err != nil {
		return err
	}
	if g.Status != waiting && (in.audience() != old.audience() || in.keepHistory() != old.keepHistory()) {
		return failure(409, "location_rules_locked", "观看与回看规则在开赛后锁定。")
	}
	if g.Status == active && (old.PublicationMode == "timetable" || in.PublicationMode == "timetable") && !in.disabled() {
		return failure(409, "pause_required", "暂停比赛后才能调整时刻表或名单。")
	}
	if in.PublicationMode == "timetable" && !in.Enabled {
		return invalid("启用公开共享后才能使用时刻表。")
	}
	return nil
}

func (g *room) elapsed(now time.Time) time.Duration {
	return max(0, time.Duration(g.DurationMinutes)*time.Minute-g.remaining(now))
}

// Slot numbers are elapsed match minutes. A slot that passes inside an open
// window never opens a second window or spends the next exemption.
func (g *room) nextSlot(now time.Time) (int, bool) {
	for _, minute := range g.LocationSharing.ScheduleMinutes {
		if minute > g.ConsumedThrough && time.Duration(minute)*time.Minute > g.elapsed(now) {
			return minute, true
		}
	}
	return 0, false
}

func (g *room) advanceTimetable(now time.Time) bool {
	s := &g.LocationSharing
	if s.PublicationMode != "timetable" || !s.Enabled {
		return false
	}
	if g.Status != active {
		changed := s.PublicActive || s.StartsAt != nil
		s.PublicActive, s.StartsAt = false, nil
		return changed
	}
	if s.PublicActive {
		return false
	}
	if s.StartsAt != nil && now.Before(*s.StartsAt) {
		return false
	}
	elapsed := int(g.elapsed(now) / time.Minute)
	if slices.ContainsFunc(s.ScheduleMinutes, func(minute int) bool { return minute > g.ConsumedThrough && minute <= elapsed }) {
		g.ConsumedThrough = elapsed
		s.PublicActive, s.StartsAt = true, nil
		return true
	}
	if minute, ok := g.nextSlot(now); ok {
		start := g.Deadline.Add(time.Duration(minute-g.DurationMinutes) * time.Minute)
		s.StartsAt = &start
		return true
	}
	return false
}

type endWindowInput struct {
	WindowID string `json:"windowId"`
}

func endLocationWindow(_ *http.Request, _ pgx.Tx, g *room, _ player, now time.Time, in endWindowInput) error {
	if g.Status != active || in.WindowID == "" || in.WindowID != g.windowID() || !g.liveWindowOpen(now) {
		return failure(409, "window_changed", "该轮已结束，请刷新后再操作。")
	}
	s := &g.LocationSharing
	switch s.PublicationMode {
	case "timetable":
		g.ConsumedThrough = int(g.elapsed(now) / time.Minute)
		s.PublicActive = false
	case "manual":
		s.PublicActive = false
	case "automatic":
		// A one-shot automatic window has no future slots. Explicitly ending
		// it leaves the host able to start a new round, without auto-reopening.
		s.PublicationMode, s.PublicActive = "manual", false
		s.StartsAt, s.EndsAt = nil, nil
	case "rounds":
		start := s.StartsAt.Add(time.Duration(s.IntervalMinutes) * time.Minute)
		end := start.Add(time.Minute)
		s.StartsAt, s.EndsAt = &start, &end
	default:
		return wrongPhase()
	}
	g.finishLiveWindow(now)
	g.advanceLiveWindow(now)
	return nil
}

func (g *room) canViewLive(viewer player, now time.Time) bool {
	if !viewer.Active || !g.liveWindowOpen(now) || g.LiveWindowSince == nil {
		return false
	}
	if viewer.Role == gm || g.LocationSharing.audience() == "all" {
		return true
	}
	if !g.liveEligible(viewer.ID) {
		return false
	}
	if g.SkipWindow[viewer.ID] {
		return true
	}
	p := g.Positions[viewer.ID]
	return g.liveJoined(viewer.ID, now) && p.Mode == "live" && !p.UpdatedAt.Before(*g.LiveWindowSince) && now.Before(g.positionExpiry(p))
}

func (g *room) projectSchedule(state *snapshot, viewer player, now time.Time) {
	s := &state.LocationSharing
	if s.ScheduleMinutes == nil {
		s.ScheduleMinutes = []int{}
	}
	s.AudienceRule = s.audience()
	keep := s.keepHistory()
	s.RetainLastPoint = &keep
	if s.Enabled && s.PublicationMode == "timetable" && !s.PublicActive && configurable(g) {
		if slot, ok := g.nextSlot(now); ok {
			seconds := int((time.Duration(slot)*time.Minute - g.elapsed(now) + time.Second - 1) / time.Second)
			s.NextInSeconds = &seconds
		}
	}
	state.CanViewLive = g.canViewLive(viewer, now)
	state.HistoryConsent = !g.HistorySince[viewer.ID].IsZero()
	if viewer.Role == gm && (g.HistoryExpiresAt == nil || now.Before(*g.HistoryExpiresAt)) {
		state.LocationHistoryCount = g.LocationHistoryCount
		state.HistoryExpiresAt = g.HistoryExpiresAt
	}
}
