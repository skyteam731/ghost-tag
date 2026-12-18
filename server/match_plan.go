package main

import (
	"cmp"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

// Task release minutes and the existing location timetable drive the clock.
// Extras only describe previews, reminders and empty slots awaiting tasks.
type planEntry struct {
	Kind        string
	Minute      int
	Title       string
	Note        string
	ShowNote    bool
	ShowDetails bool
	Placeholder bool
}

type planInput struct {
	Kind                string   `json:"kind"`
	Minute              int      `json:"minute"`
	PreviousMinute      *int     `json:"previousMinute,omitempty"`
	Remove              bool     `json:"remove,omitempty"`
	TaskIDs             []string `json:"taskIds,omitempty"`
	Title               string   `json:"title,omitempty"`
	Note                string   `json:"note,omitempty"`
	ShowNote            bool     `json:"showNote,omitempty"`
	ShowDetails         bool     `json:"showDetails,omitempty"`
	ExpectedPlanVersion string   `json:"expectedPlanVersion"`
}

// Only explicitly public fields belong here. Do not embed task, taskConfig,
// planEntry or the location settings in a player's preview.
type planTaskPreview struct {
	Title            string `json:"title"`
	Category         string `json:"category"`
	Prompt           string `json:"prompt"`
	Points           int    `json:"points"`
	EstimatedMinutes int    `json:"estimatedMinutes,omitempty"`
	DurationMinutes  int    `json:"durationMinutes,omitempty"`
	RewardCardTitle  string `json:"rewardCardTitle,omitempty"`
	TeamOnce         bool   `json:"teamOnce,omitempty"`
}

type planEvent struct {
	Kind        string            `json:"kind"`
	Minute      int               `json:"minute"`
	InSeconds   int               `json:"inSeconds"`
	StartsAt    *time.Time        `json:"startsAt,omitempty"`
	Title       string            `json:"title,omitempty"`
	Note        string            `json:"note,omitempty"`
	TaskCount   int               `json:"taskCount,omitempty"`
	Details     []planTaskPreview `json:"details,omitempty"`
	ShowNote    *bool             `json:"showNote,omitempty"`
	ShowDetails *bool             `json:"showDetails,omitempty"`
}

func slotKey(kind string, minute int) string { return kind + "-" + strconv.Itoa(minute) }

// Player joins, readiness, positions and score changes must not invalidate
// an in-progress edit. A changed task, sharing rule or plan must invalidate it.
func (g *room) planVersion() string {
	s := g.LocationSharing
	data, _ := json.Marshal([]any{g.Code, g.Status, g.DurationMinutes, g.Plan,
		g.TaskConfigs, g.Published, g.Expired, g.Shop, s.ScheduleMinutes, s.PublicationMode,
		s.Enabled, s.disabled(), s.audience(), s.keepHistory(), s.ParticipantIDs})
	hash := sha256.Sum256(data)
	return hex.EncodeToString(hash[:])
}

func (g *room) futureMinute(m int, now time.Time) bool {
	return m > 0 && m < g.DurationMinutes && time.Duration(m)*time.Minute > g.elapsed(now)
}

func (g *room) taskSlots() map[int][]string {
	var slots map[int][]string
	for id, cfg := range g.TaskConfigs {
		if cfg.ReleaseMinute != nil && *cfg.ReleaseMinute > 0 && !g.Published[id] && !g.Expired[id] {
			if slots == nil {
				slots = make(map[int][]string)
			}
			m := *cfg.ReleaseMinute
			slots[m] = append(slots[m], id)
		}
	}
	return slots
}

func (g *room) projectPlan(state *snapshot, viewer player, now time.Time) {
	state.PlanEvents = []planEvent{}
	if !configurable(g) {
		return
	}
	host := viewer.Role == gm
	if host {
		state.PlanVersion = g.planVersion()
	}
	appendEvent := func(kind string, minute int, ids []string) {
		if !g.futureMinute(minute, now) {
			return
		}
		meta := g.Plan[slotKey(kind, minute)]
		until := time.Duration(minute)*time.Minute - g.elapsed(now)
		event := planEvent{Kind: kind, Minute: minute, Title: meta.Title,
			InSeconds: int((until + time.Second - 1) / time.Second)}
		if g.Status == active {
			at := g.releaseAt(minute)
			event.StartsAt = &at
		}
		if host || meta.ShowNote {
			event.Note = meta.Note
		}
		if host {
			event.ShowNote, event.ShowDetails = &meta.ShowNote, &meta.ShowDetails
		}
		slices.Sort(ids)
		for _, id := range ids {
			if !host && g.TaskBlocks[viewer.ID][id] {
				continue
			}
			event.TaskCount++
			if meta.ShowDetails {
				t, _ := g.effectiveTask(id, nil)
				event.Details = append(event.Details, planTaskPreview{
					Title: t.Title, Category: t.Category, Prompt: t.Prompt, Points: t.Points,
					EstimatedMinutes: t.EstimatedMinutes, DurationMinutes: t.DurationMinutes,
					RewardCardTitle: g.Shop[t.RewardCardID].Title, TeamOnce: g.teamOnce(id),
				})
			}
		}
		if len(ids) > 0 && event.TaskCount == 0 {
			return
		}
		if event.TaskCount > 0 && (state.NextWave == nil || minute < state.NextWave.Minute) {
			state.NextWave = &taskWave{Minute: minute, Count: event.TaskCount, InSeconds: event.InSeconds}
		}
		state.PlanEvents = append(state.PlanEvents, event)
	}
	for m, ids := range g.taskSlots() {
		appendEvent("tasks", m, ids)
	}
	if s := g.LocationSharing; s.Enabled && s.PublicationMode == "timetable" && !s.disabled() {
		for _, m := range s.ScheduleMinutes {
			if m > g.ConsumedThrough {
				appendEvent("location", m, nil)
			}
		}
	}
	for _, meta := range g.Plan {
		if meta.Kind == "notice" || meta.Placeholder {
			appendEvent(meta.Kind, meta.Minute, nil)
		}
	}
	slices.SortFunc(state.PlanEvents, func(a, b planEvent) int {
		if n := cmp.Compare(a.Minute, b.Minute); n != 0 {
			return n
		}
		return cmp.Compare(a.Kind, b.Kind)
	})
}

func (a *api) editPlan(_ *http.Request, _ pgx.Tx, g *room, _ player, now time.Time, in planInput) error {
	if !configurable(g) {
		return wrongPhase()
	}
	if in.ExpectedPlanVersion != g.planVersion() {
		return failure(409, "plan_changed", "计划、任务或共享设置已变化，请核对最新内容再保存。")
	}
	return a.writePlan(g, now, in)
}

func (a *api) writePlan(g *room, now time.Time, in planInput) error {
	if !g.futureMinute(in.Minute, now) {
		return invalid("请设置比赛尚未到达且早于终点的分钟数。")
	}
	old := 0
	if in.PreviousMinute != nil {
		old = *in.PreviousMinute
		if !g.futureMinute(old, now) {
			return failure(409, "event_started", "原事件已到点，无法再调整。")
		}
	}
	if in.Remove && (old == 0 || in.Minute != old) {
		return invalid("请指定要删除的原时刻。")
	}
	if in.Kind != "location" && in.Kind != "tasks" && in.Kind != "notice" {
		return invalid("请选择事件类型。")
	}
	if in.Kind != "tasks" && (len(in.TaskIDs) > 0 || in.ShowDetails) {
		return invalid("仅放题事件能关联任务。")
	}
	slots := g.taskSlots()
	exists := func(m int) bool {
		switch in.Kind {
		case "tasks":
			return len(slots[m]) > 0 || g.Plan[slotKey("tasks", m)].Placeholder
		case "location":
			return slices.Contains(g.LocationSharing.ScheduleMinutes, m)
		default:
			_, ok := g.Plan[slotKey("notice", m)]
			return ok
		}
	}
	if old != 0 && !exists(old) {
		return failure(409, "plan_changed", "原事件已被修改或移除。")
	}
	if in.Minute != old && exists(in.Minute) {
		return failure(409, "slot_taken", "同一时刻已有此类事件，请编辑已有事件。")
	}
	title, okTitle := bounded(in.Title, 0, 60)
	note, okNote := bounded(in.Note, 0, 400)
	if !okTitle || strings.ContainsAny(title, "\n\t") || !okNote {
		return invalid("标题限 60 字且不可换行，备注限 400 字。")
	}
	entry := planEntry{Kind: in.Kind, Minute: in.Minute, Title: title, Note: note, ShowNote: in.ShowNote, ShowDetails: in.ShowDetails}
	oldKey := slotKey(in.Kind, old)
	if !in.Remove {
		if in.Kind == "notice" && title == "" {
			return invalid("定时提醒需要公开标题。")
		}
		entry.Placeholder = in.Kind == "tasks" && len(in.TaskIDs) == 0
		if entry.Placeholder && entry.ShowDetails {
			return invalid("请选择公开详情的任务，或关闭公开题面。")
		}
		if entry.postsNotice() && !g.Plan[oldKey].postsNotice() && g.announcementSlots() >= 150 {
			return invalid("本局公告和待发提醒已达到 150 条。")
		}
	}
	switch in.Kind {
	case "tasks":
		if in.Remove {
			in.TaskIDs = nil
		}
		if err := a.setTaskSlot(g, now, old, in.Minute, slots[old], in.TaskIDs); err != nil {
			return err
		}
	case "location":
		if err := g.setLocationSlot(now, old, in.Minute, in.Remove); err != nil {
			return err
		}
	}
	delete(g.Plan, oldKey)
	if len(g.Plan) == 0 {
		g.Plan = nil
	}
	if !in.Remove {
		if g.Plan == nil {
			g.Plan = make(map[string]planEntry)
		}
		g.Plan[slotKey(in.Kind, in.Minute)] = entry
	}
	return nil
}

// Editing only future slots must never reopen or close a current round,
// change its roster, or opt a player in to sharing.
func (g *room) setLocationSlot(now time.Time, old, minute int, remove bool) error {
	s := &g.LocationSharing
	if s.disabled() {
		return invalid("本局已关闭位置共享，请先在位置共享设置中开启。")
	}
	if s.PublicationMode != "timetable" && s.PublicationMode != "manual" && s.PublicationMode != "" {
		return failure(409, "location_mode", "请先在位置共享设置中切换为手动或时刻表模式。")
	}
	minutes := slices.DeleteFunc(slices.Clone(s.ScheduleMinutes), func(m int) bool { return m == old })
	if !remove {
		minutes = append(minutes, minute)
		slices.Sort(minutes)
	}
	s.ScheduleMinutes = minutes
	s.Enabled = true
	s.IntervalMinutes = max(1, s.IntervalMinutes)
	s.PublicationMode = "timetable"
	s.StartsAt, s.EndsAt = nil, nil
	if len(minutes) == 0 {
		s.PublicationMode = "manual"
	}
	g.ConsumedThrough = int(g.elapsed(now) / time.Minute)
	g.advanceLiveWindow(now)
	return nil
}

func (e planEntry) postsNotice() bool { return e.Kind == "notice" || e.Placeholder }
func (g *room) announcementSlots() int {
	count := len(g.Announcements)
	for _, e := range g.Plan {
		if e.postsNotice() {
			count++
		}
	}
	return count
}

// Saved in the same locked room transaction as the clock transition.
// Removing delivered entries prevents duplicates after restart or retries.
func (g *room) advancePlan(now time.Time) bool {
	if g.Status != active || len(g.Plan) == 0 {
		return false
	}
	changed := false
	var due []planEntry
	for key, e := range g.Plan {
		if time.Duration(e.Minute)*time.Minute > g.elapsed(now) {
			continue
		}
		delete(g.Plan, key)
		changed = true
		if e.postsNotice() {
			due = append(due, e)
		}
	}
	slices.SortFunc(due, func(a, b planEntry) int {
		if n := cmp.Compare(a.Minute, b.Minute); n != 0 {
			return n
		}
		return cmp.Compare(a.Kind, b.Kind)
	})
	for _, e := range due {
		msg := e.Title
		if msg == "" {
			msg = "任务预告 · 请留意主持人安排"
		}
		if e.ShowNote && e.Note != "" {
			msg += "\n" + e.Note
		}
		g.Announcements = append(g.Announcements, announcement{ID: "plan-" + slotKey(e.Kind, e.Minute), Message: msg, CreatedAt: g.releaseAt(e.Minute)})
	}
	if len(g.Plan) == 0 {
		g.Plan = nil
	}
	return changed
}
