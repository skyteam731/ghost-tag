package main

import (
	"net/http"
	"slices"
	"time"

	"github.com/jackc/pgx/v5"
)

const taskHintEffect = "taskHint"

type taskHintInput struct {
	CardID string `json:"cardId"`
}

func useTaskHint(r *http.Request, _ pgx.Tx, g *room, viewer player, _ time.Time, input taskHintInput) error {
	return g.unlockTaskHint(viewer, r.PathValue("id"), input.CardID)
}

func (g *room) taskHint(taskID string) string {
	if hint := g.TaskConfigs[taskID].Hint; hint != nil {
		return *hint
	}
	return ""
}

func (g *room) unlockTaskHint(viewer player, taskID, cardID string) error {
	if g.Status != active || !viewer.Active || viewer.Role == gm {
		return wrongPhase()
	}
	if g.UnlockedHints[viewer.ID][taskID] != "" {
		return nil
	}
	hint := g.taskHint(taskID)
	if !g.Published[taskID] || g.Expired[taskID] || !g.Claims[viewer.ID][taskID] || !g.eligible(viewer.ID, taskID) {
		return failure(409, "task_unavailable", "请领取一项尚可完成的任务。")
	}
	if hint == "" {
		return missing()
	}
	if slices.ContainsFunc(g.Submissions, func(s submission) bool {
		return s.PlayerID == viewer.ID && s.TaskID == taskID && (s.Status == pending || s.Status == approved)
	}) {
		return failure(409, "hint_unavailable", "已送审或已通过的任务不能使用提示卡。")
	}
	card := g.Shop[cardID]
	if card.Effect == nil || *card.Effect != taskHintEffect || g.Inventory[viewer.ID][cardID] < 1 {
		return failure(409, "card_unavailable", "卡包里没有可使用的这张提示卡。")
	}
	id, err := opaqueID()
	if err != nil {
		return err
	}
	if g.UnlockedHints == nil {
		g.UnlockedHints = make(map[string]map[string]string)
	}
	if g.UnlockedHints[viewer.ID] == nil {
		g.UnlockedHints[viewer.ID] = make(map[string]string)
	}
	g.UnlockedHints[viewer.ID][taskID] = hint
	g.grantCard(viewer.ID, cardID, -1)
	g.setUsedCardQuantity(viewer.ID, cardID, g.UsedInventory[viewer.ID][cardID]+1)
	g.addReview(reviewRecord{ID: id, Kind: "change", Status: approved, PlayerID: viewer.ID,
		TaskID: taskID, CardID: cardID, Title: "已使用提示卡", Note: card.Title})
	return nil
}
