package main

import (
	"net/http"
	"slices"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

type reviewEdit struct {
	ID       string  `json:"id,omitempty"`
	Kind     string  `json:"kind"`
	Action   string  `json:"action"`
	TaskID   string  `json:"taskId,omitempty"`
	TargetID string  `json:"targetId,omitempty"`
	CardID   string  `json:"cardId,omitempty"`
	Answer   *string `json:"answer,omitempty"`
	Photo    *string `json:"photo,omitempty"`
}

func (a *api) saveReview(r *http.Request, tx pgx.Tx, g *room, viewer player, now time.Time, in reviewEdit) error {
	if in.Kind == "task" && in.Action == "submit" {
		if err := g.checkStay(viewer.ID, now); err != nil {
			return err
		}
	}
	if !configurable(g) {
		return wrongPhase()
	}
	if in.Action == "submit" && g.Status != active {
		return wrongPhase()
	}
	if in.Action != "submit" && in.Action != "draft" && in.Action != "delete" {
		return invalid("请选择提交、保存草稿或删除草稿。")
	}
	if in.Kind != "purchase" && in.Kind != "task" && in.Kind != "capture" && in.Kind != "redeem" {
		return invalid("未知审核类型。")
	}
	if in.Kind == "redeem" {
		if g.Status != active && g.Status != paused {
			return wrongPhase()
		}
		if in.CardID == "" || in.Photo != nil || in.TaskID != "" || in.TargetID != "" {
			return invalid("用卡申请只需卡片和可选的文字说明。")
		}
	}
	record := reviewRecord{ID: in.ID, Kind: in.Kind, PlayerID: viewer.ID, TaskID: in.TaskID, TargetID: in.TargetID, CardID: in.CardID}
	ctx := r.Context()
	var previousPhoto []byte
	var previousAnswer string
	if record.ID != "" {
		var ok bool
		record, ok = g.Reviews[in.ID]
		if !ok {
			for _, item := range g.Submissions {
				if item.ID == in.ID {
					record = reviewRecord{ID: item.ID, Kind: "task", PlayerID: item.PlayerID, TaskID: item.TaskID, Status: item.Status, Note: item.Note}
					break
				}
			}
			for _, item := range g.Captures {
				if item.ID == in.ID {
					record = reviewRecord{ID: item.ID, Kind: "capture", PlayerID: item.GhostID, TargetID: item.TargetID, Status: item.Status, Note: item.Note}
					break
				}
			}
		}
		if record.ID != in.ID || record.PlayerID != viewer.ID || record.Kind != in.Kind {
			return missing()
		}
		if record.Kind == "redeem" && record.CardID != in.CardID {
			return invalid("原申请不能更换卡片，请另建申请。")
		}
		if record.Status != pending && record.Status != rejected && record.Status != "draft" {
			return failure(409, "review_locked", "该记录已生效，需由主持人处理。")
		}
		if record.Kind == "task" && g.Expired[record.TaskID] && record.Status == pending && in.Action == "draft" {
			return failure(409, "task_expired", "任务已截止，已提交的凭证会留给主持人审核。")
		}
		if in.Action == "delete" {
			if record.Status != "draft" {
				return invalid("只能删除草稿。")
			}
			g.removeReview(record.ID)
			_, err := tx.Exec(ctx, "DELETE FROM task_evidence WHERE room_code=$1 AND id=$2", g.Code, record.ID)
			return err
		}
		err := tx.QueryRow(ctx, "SELECT answer,photo FROM task_evidence WHERE room_code=$1 AND id=$2", g.Code, in.ID).Scan(&previousAnswer, &previousPhoto)
		if err != nil && err != pgx.ErrNoRows {
			return err
		}
	} else {
		if in.Action == "delete" {
			return missing()
		}
		var err error
		record.ID, err = opaqueID()
		if err != nil {
			return err
		}
	}
	if in.ID != "" {
		record.Revision = g.Revision + 1
	}
	if in.TaskID != "" && (record.TaskID == "" || record.TaskID == in.TaskID) {
		record.TaskID = in.TaskID
	}
	if in.TargetID != "" {
		record.TargetID = in.TargetID
	}
	if in.CardID != "" {
		record.CardID = in.CardID
	}
	if record.Kind == "purchase" {
		card, ok := g.Shop[record.CardID]
		if !ok {
			return missing()
		}
		if in.Action == "submit" {
			return g.purchase(record)
		}
		record.Status = "draft"
		record.Title = card.Title
		g.addReview(record)
		return nil
	}
	answer := previousAnswer
	if in.Answer != nil {
		answer = *in.Answer
	}
	var valid bool
	if answer, valid = bounded(answer, 0, 1000); !valid {
		return invalid("凭证最多 1000 字。")
	}
	if in.Photo != nil {
		var err error
		previousPhoto, err = cleanPhoto(*in.Photo)
		if err != nil {
			return err
		}
	}
	record.Status = "draft"
	record.Note = ""
	record.Answer = ""
	record.HasPhoto = len(previousPhoto) > 0
	if in.Action == "submit" {
		record.Status = pending
	}
	if record.Kind == "redeem" {
		if in.Action == "submit" || in.ID == "" {
			if err := g.redeemable(viewer.ID, record.CardID); err != nil {
				return err
			}
		}
		if in.Action == "submit" && g.hasPendingRedemption(viewer.ID, record.CardID, record.ID) {
			return failure(409, "redemption_pending", "这张卡已有待审申请，可直接修改原申请。")
		}
		record.Title = "使用「" + g.Shop[record.CardID].Title + "」"
	} else if record.Kind == "task" {
		card, ok := g.effectiveTask(record.TaskID, a.cards)
		if !ok || !g.Published[record.TaskID] {
			return missing()
		}
		record.Title = card.Title
		if in.Action == "submit" {
			if !g.Claims[viewer.ID][record.TaskID] || !g.eligible(viewer.ID, record.TaskID) || g.Expired[record.TaskID] {
				return failure(409, "task_unavailable", "请领取尚未截止的任务后提交。")
			}
			if answer == "" {
				return invalid("请填写任务凭证。")
			}
			if slices.ContainsFunc(g.Submissions, func(s submission) bool {
				return s.ID != record.ID && s.PlayerID == viewer.ID && s.TaskID == record.TaskID && (s.Status == approved || s.Status == pending)
			}) {
				return failure(409, "already_submitted", "该任务已有待审核或已通过的凭证。")
			}
		}
	} else {
		record.Title = "抓捕报告"
		if in.Action == "submit" {
			target := g.findPlayer(record.TargetID)
			if viewer.Role != ghost || target == nil || !target.Active || target.Role != human {
				return invalid("请由鬼队玩家选择仍在比赛的人队玩家。")
			}
			if !record.HasPhoto {
				return invalid("请附上一张抓捕照片。")
			}
			if slices.ContainsFunc(g.Captures, func(c capture) bool {
				return c.ID != record.ID && c.GhostID == viewer.ID && c.TargetID == record.TargetID && c.Status == pending
			}) {
				return failure(409, "capture_pending", "这位玩家已有一条待核查报告。")
			}
		}
	}
	_, err := tx.Exec(ctx, `INSERT INTO task_evidence(room_code,id,player_id,answer,photo) VALUES($1,$2,$3,$4,$5)
		ON CONFLICT(room_code,id) DO UPDATE SET answer=EXCLUDED.answer,photo=EXCLUDED.photo`, g.Code, record.ID, viewer.ID, answer, previousPhoto)
	if err != nil {
		return err
	}
	team := ""
	if record.Kind == "task" && record.Status == pending && g.teamOnce(record.TaskID) {
		team = viewer.Role
		for _, previous := range g.Submissions {
			if previous.ID == record.ID && previous.Status == pending {
				team = previous.Team
				break
			}
		}
	}
	g.removeReview(record.ID)
	g.addReview(record)
	if record.Kind == "task" {
		g.Submissions = append(g.Submissions, submission{ID: record.ID, Team: team, TaskID: record.TaskID, PlayerID: viewer.ID, Status: record.Status})
	} else if record.Kind == "capture" {
		g.Captures = append(g.Captures, capture{ID: record.ID, GhostID: viewer.ID, TargetID: record.TargetID, Status: record.Status})
	}
	return nil
}

// Untouched records have an implicit revision of zero. Old GM clients may
// decide those records, but must upgrade to decide a revised submission.
func (g *room) checkReviewRevision(id string, expected *int) error {
	revision := g.Reviews[id].Revision
	if expected == nil && revision != 0 {
		return failure(409, "review_revision_required", "这条记录已被修改。请使用新版主持端重新查看后审核。")
	}
	if expected != nil && *expected != revision {
		return failure(409, "review_changed", "这条记录已更新。请重新查看凭证后再审核。")
	}
	return nil
}

func (g *room) removeReview(id string) {
	delete(g.Reviews, id)
	g.Submissions = slices.DeleteFunc(g.Submissions, func(s submission) bool { return s.ID == id })
	g.Captures = slices.DeleteFunc(g.Captures, func(c capture) bool { return c.ID == id })
}

func (a *api) decideReview(r *http.Request, tx pgx.Tx, g *room, viewer player, now time.Time, in reviewInput) error {
	id := r.PathValue("id")
	if slices.ContainsFunc(g.Submissions, func(s submission) bool { return s.ID == id }) {
		return a.reviewSubmission(r, tx, g, viewer, now, in)
	}
	if slices.ContainsFunc(g.Captures, func(c capture) bool { return c.ID == id }) {
		return a.reviewCapture(r, tx, g, viewer, now, in)
	}
	record, ok := g.Reviews[id]
	if !ok {
		return missing()
	}
	if record.Status != pending {
		return failure(409, "already_reviewed", "这项审核已处理。")
	}
	if err := g.checkReviewRevision(id, in.ExpectedRevision); err != nil {
		return err
	}
	note, ok := bounded(in.Note, 0, 250)
	if !ok {
		return invalid("审核说明最多 250 字。")
	}
	if in.Decision != "approve" && in.Decision != "reject" {
		return invalid("请选择通过或驳回。")
	}
	if record.Kind == "redeem" {
		if g.Status != active && g.Status != paused {
			return wrongPhase()
		}
		if in.Decision == "approve" {
			if err := g.redeemable(record.PlayerID, record.CardID); err != nil {
				return err
			}
			g.grantCard(record.PlayerID, record.CardID, -1)
			g.setUsedCardQuantity(record.PlayerID, record.CardID, g.UsedInventory[record.PlayerID][record.CardID]+1)
		}
	} else if record.Kind == "purchase" {
		if g.Status != active && g.Status != paused {
			return wrongPhase()
		}
		if in.Decision == "approve" {
			card := g.Shop[record.CardID]
			if card.Status == "blocked" || cityEffect(card) == "bonus3" || g.findPlayer(record.PlayerID).Score < card.Price {
				return invalid("卡片停售或这名玩家的积分不足。")
			}
			g.grantCard(record.PlayerID, card.ID, 1)
			g.changeScore("score-"+id, record.PlayerID, -card.Price, "购买卡片："+card.Title)
		}
	} else if record.Kind == "score" {
		if in.Decision == "reject" {
			if !configurable(g) {
				return wrongPhase()
			}
			sourceID := strings.TrimPrefix(id, "score-")
			if purchase, exists := g.Reviews[sourceID]; exists && purchase.Kind == "purchase" && purchase.Status == approved {
				if g.Inventory[record.PlayerID][purchase.CardID] == 0 {
					return failure(409, "card_unavailable", "这张卡已不在玩家卡包里，无法撤销购买；请手动调整。")
				}
				g.grantCard(record.PlayerID, purchase.CardID, -1)
				purchase.Status = rejected
				purchase.Note = note
				g.addReview(purchase)
			}
			g.findPlayer(record.PlayerID).Score -= record.Delta
		}
	} else {
		return missing()
	}
	record.Note = note
	record.Status = rejected
	if in.Decision == "approve" {
		record.Status = approved
	}
	g.addReview(record)
	return nil
}
