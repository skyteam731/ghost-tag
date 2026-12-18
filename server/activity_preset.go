package main

import (
	"slices"
	"strconv"
	"time"
)

// A file never supplies room IDs, players, permissions, absolute times, zones,
// private GM notes, or position consent. Only these fields cross rooms.
type presetCard struct {
	Ref         string  `json:"ref"`
	Title       string  `json:"title"`
	Description string  `json:"description"`
	Price       *int    `json:"price"`
	Status      string  `json:"status"`
	Effect      *string `json:"effect,omitempty"`
}

type presetTask struct {
	Ref              string   `json:"ref"`
	Title            string   `json:"title"`
	Category         string   `json:"category"`
	Prompt           string   `json:"prompt"`
	Points           *int     `json:"points"`
	Tags             []string `json:"tags,omitempty"`
	RewardRef        string   `json:"rewardRef,omitempty"`
	DurationMinutes  int      `json:"durationMinutes,omitempty"`
	EstimatedMinutes *int     `json:"estimatedMinutes,omitempty"`
	Hint             *string  `json:"hint,omitempty"`
	TeamOnce         *bool    `json:"teamOnce,omitempty"`
}

type presetEvent struct {
	Kind        string   `json:"kind"`
	Minute      int      `json:"minute"`
	Title       string   `json:"title,omitempty"`
	PublicNote  string   `json:"publicNote,omitempty"`
	ShowDetails bool     `json:"showDetails,omitempty"`
	TaskIDs     []string `json:"taskIds,omitempty"`
}

func presetRef(ref string, prefix byte, max int) bool {
	if len(ref) < 2 || len(ref) > 4 || ref[0] != prefix {
		return false
	}
	n, err := strconv.Atoi(ref[1:])
	return err == nil && n > 0 && n <= max && strconv.Itoa(n) == ref[1:]
}

// Compile against a new, unpersisted waiting room. A bad reference cannot
// partially create a room or publish a task from an incomplete schedule.
func (a *api) prepareOpening(g *room, p *openingPreset) error {
	if p == nil || p.Version == 1 {
		p.apply(g)
		return nil
	}
	base := *p
	base.TaskIDs = nil
	base.apply(g)
	cardIDs := make(map[string]string, len(p.Cards))
	for _, c := range p.Cards {
		if !presetRef(c.Ref, 'c', 100) || cardIDs[c.Ref] != "" || c.Price == nil {
			return invalid("卡片缺少价格，或编号无效、重复。")
		}
		card := marketplaceCard{Title: c.Title, Description: c.Description, Price: *c.Price, Status: c.Status, Effect: c.Effect}
		if err := g.saveCard(&card); err != nil {
			return err
		}
		cardIDs[c.Ref] = card.ID
	}

	// Imported durations start at publication, never when reading the file.
	var now time.Time
	taskIDs := make(map[string]string, len(p.Tasks)+len(a.cards))
	// Allocate custom tasks before overlays, independent of input order.
	for _, builtin := range []bool{false, true} {
		for _, t := range p.Tasks {
			_, catalog := a.cards[t.Ref]
			if catalog != builtin {
				continue
			}
			if (!builtin && !presetRef(t.Ref, 'q', 150)) || taskIDs[t.Ref] != "" {
				return invalid("任务编号无效或重复。")
			}
			if t.Title == "" || t.Category == "" || t.Prompt == "" || t.Points == nil {
				return invalid("请填写任务名、分类、题面和奖励分数。")
			}
			if t.RewardRef != "" && cardIDs[t.RewardRef] == "" {
				return invalid("任务引用了预设中不存在的奖励卡片。")
			}
			cfg := taskConfig{Title: t.Title, Category: t.Category, Prompt: t.Prompt, Points: t.Points,
				Tags: t.Tags, RewardCardID: cardIDs[t.RewardRef], DurationMinutes: t.DurationMinutes,
				EstimatedMinutes: t.EstimatedMinutes, Hint: t.Hint, TeamOnce: t.TeamOnce}
			if builtin {
				cfg.ID = t.Ref
			}
			if err := a.saveTask(g, now, &cfg); err != nil {
				return err
			}
			taskIDs[t.Ref] = cfg.ID
		}
	}
	for id := range a.cards {
		taskIDs[id] = id
	}
	assigned := make(map[string]bool)
	resolve := func(refs []string) ([]string, error) {
		ids := make([]string, 0, len(refs))
		for _, ref := range refs {
			id := taskIDs[ref]
			if id == "" || assigned[id] {
				return nil, invalid("开场和各次放题中的任务不能重复或缺失。")
			}
			assigned[id] = true
			ids = append(ids, id)
		}
		return ids, nil
	}
	opening, err := resolve(p.TaskIDs)
	if err != nil {
		return err
	}
	for _, id := range opening {
		g.Published[id] = true
	}
	seen := make(map[string]bool, len(p.Events))
	for _, e := range p.Events {
		key := slotKey(e.Kind, e.Minute)
		if seen[key] {
			return invalid("同一时刻不能重复安排同类事件。")
		}
		seen[key] = true
		ids, err := resolve(e.TaskIDs)
		if err != nil {
			return err
		}
		in := planInput{Kind: e.Kind, Minute: e.Minute, Title: e.Title, Note: e.PublicNote,
			ShowNote: e.PublicNote != "", ShowDetails: e.ShowDetails, TaskIDs: ids}
		if e.Kind == "location" {
			if !slices.Contains(p.ScheduleMinutes, e.Minute) {
				return invalid("共享预告须与共享时刻表一致。")
			}
			in.PreviousMinute = &e.Minute
		}
		if err := a.writePlan(g, now, in); err != nil {
			return err
		}
	}
	return nil
}
