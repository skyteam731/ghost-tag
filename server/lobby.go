package main

import (
	"fmt"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"
)

// A preset is configuration only. No identity, grant, clock or location sample is portable.
type openingPreset struct {
	Cards           []presetCard  `json:"cards,omitempty"`
	Tasks           []presetTask  `json:"tasks,omitempty"`
	Events          []presetEvent `json:"events,omitempty"`
	ScheduleMinutes []int         `json:"scheduleMinutes,omitempty"`
	AudienceRule    string        `json:"audienceRule,omitempty"`
	RetainLastPoint *bool         `json:"retainLastPoint,omitempty"`
	Version         int           `json:"version"`
	TaskIDs         []string      `json:"taskIds"`
	LocationMode    string        `json:"locationMode"`
}

func (p *openingPreset) validate(rules int, catalog map[string]task) error {
	if p == nil {
		return nil
	}
	if (p.Version != 1 && p.Version != 2) || rules != 2 {
		return invalid("请用新版房间导入第 1 或第 2 版组局预设。")
	}
	switch p.LocationMode {
	case "off", "automatic", "manual", "timetable":
	default:
		return invalid("请选择有效的位置共享方式。")
	}
	if err := validateSchedule(p.LocationMode, p.ScheduleMinutes, 720, p.AudienceRule); err != nil {
		return err
	}
	if p.Version == 2 {
		if p.TaskIDs == nil || p.Tasks == nil || p.Cards == nil || p.Events == nil {
			return invalid("活动预设缺少开场任务、任务库、卡片或事件列表。")
		}
		if len(p.TaskIDs) > 202 || len(p.Tasks) > 202 || len(p.Cards) > 100 || len(p.Events) > 1071 {
			return invalid("活动预设中的任务、卡片或事件过多。")
		}
		return nil
	}
	if p.Cards != nil || p.Tasks != nil || p.Events != nil {
		return invalid("包含自定义任务、卡片或事件的预设请使用第 2 版。")
	}
	if p.TaskIDs == nil || len(p.TaskIDs) > 52 {
		return invalid("预设需包含任务列表，最多 52 张。")
	}
	seen := make(map[string]bool, len(p.TaskIDs))
	for i, id := range p.TaskIDs {
		if _, ok := catalog[id]; !ok || seen[id] {
			return invalid(fmt.Sprintf("预设中第 %d 张任务不存在或重复。", i+1))
		}
		seen[id] = true
	}
	return nil
}

func (p *openingPreset) apply(g *room) {
	if p == nil {
		return
	}
	for _, id := range p.TaskIDs {
		g.Published[id] = true
	}
	disabled := p.LocationMode == "off"
	mode := p.LocationMode
	if disabled {
		mode = "manual"
	}
	g.LocationSharing = locationSettings{AudienceRule: p.AudienceRule, RetainLastPoint: p.RetainLastPoint, ScheduleMinutes: p.ScheduleMinutes, Enabled: !disabled, IntervalMinutes: 1, PublicationMode: mode, SharingDisabled: &disabled}
}

type readyInput struct {
	Ready *bool `json:"ready"`
}

func setReady(_ *http.Request, _ pgx.Tx, g *room, viewer player, _ time.Time, input readyInput) error {
	if g.Status != waiting {
		return wrongPhase()
	}
	if input.Ready == nil {
		return invalid("请指定是否准备就绪。")
	}
	if !viewer.Active || viewer.Role == gm {
		return unauthorized()
	}
	if *input.Ready {
		if g.Ready == nil {
			g.Ready = make(map[string]bool)
		}
		g.Ready[viewer.ID] = true
	} else {
		delete(g.Ready, viewer.ID)
	}
	return nil
}
