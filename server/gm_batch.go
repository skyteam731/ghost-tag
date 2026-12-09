package main

import (
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"
)

type batchPublishInput struct {
	TaskIDs []string `json:"taskIds"`
}

func (a *api) publishTaskBatch(_ *http.Request, _ pgx.Tx, g *room, _ player, now time.Time, in batchPublishInput) error {
	if !validBatchIDs(in.TaskIDs, 100) {
		return invalid("请选择 1 至 100 项不同的任务。")
	}
	for _, id := range in.TaskIDs {
		if err := a.publishTask(g, id, now); err != nil {
			return err
		}
	}
	return nil
}

type batchPlayerInput struct {
	PlayerIDs []string     `json:"playerIds"`
	Change    playerChange `json:"change"`
}

func updatePlayerBatch(_ *http.Request, _ pgx.Tx, g *room, _ player, _ time.Time, in batchPlayerInput) error {
	if !validBatchIDs(in.PlayerIDs, 50) {
		return invalid("请选择 1 至 50 名不同的玩家。")
	}
	change := in.Change
	if change.Nickname != nil || change.Role != "" || change.Delta != nil || change.Claim != nil ||
		change.CardDelta != nil || change.CardStatus != "" || change.ExpectedCardQuantity != nil {
		return invalid("批量操作仅支持发放卡片或调整任务领取资格。")
	}
	cardGrant := change.CardOperation == "add" && change.Eligible == nil && change.TaskID == ""
	taskAccess := change.CardOperation == "" && change.CardID == "" && change.CardQuantity == nil &&
		change.Eligible != nil && change.TaskID != ""
	if !cardGrant && !taskAccess {
		return invalid("请选择一种批量操作。")
	}
	for _, id := range in.PlayerIDs {
		if member := g.findPlayer(id); member == nil || !member.Active {
			return invalid("名单中有玩家已离开，请刷新后重选。")
		}
		if err := g.changePlayer(id, change); err != nil {
			return err
		}
	}
	return nil
}

func validBatchIDs(ids []string, maximum int) bool {
	if len(ids) == 0 || len(ids) > maximum {
		return false
	}
	seen := make(map[string]bool, len(ids))
	for _, id := range ids {
		if id == "" || seen[id] {
			return false
		}
		seen[id] = true
	}
	return true
}
