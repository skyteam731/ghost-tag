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

type batchReviewItem struct {
	ID               string `json:"id"`
	ExpectedRevision *int   `json:"expectedRevision"`
}

type batchReviewInput struct {
	Decision            string            `json:"decision"`
	Note                string            `json:"note,omitempty"`
	ExpectedPlanVersion string            `json:"expectedPlanVersion"`
	Items               []batchReviewItem `json:"items"`
}

// Check the whole selection under the same room lock. Captures, purchases,
// redemptions and score reversals always require a separate decision.
func (a *api) reviewTaskBatch(_ *http.Request, _ pgx.Tx, g *room, _ player, now time.Time, in batchReviewInput) error {
	if g.Status != active && g.Status != paused {
		return wrongPhase()
	}
	if len(in.Items) < 1 || len(in.Items) > 50 || (in.Decision != "approve" && in.Decision != "reject") {
		return invalid("请选择 1 至 50 条任务申请，再选择通过或驳回。")
	}
	if in.ExpectedPlanVersion == "" {
		return invalid("请核对本批任务的奖励设置。")
	}
	if in.ExpectedPlanVersion != g.planVersion() {
		return failure(409, "plan_changed", "任务、计划或赛况已变。本批未处理，请核对奖励后重选。")
	}
	pendingTasks := make(map[string]bool)
	for _, record := range g.Submissions {
		if record.Status == pending {
			pendingTasks[record.ID] = true
		}
	}
	seen := make(map[string]bool, len(in.Items))
	for _, item := range in.Items {
		if item.ID == "" || seen[item.ID] || item.ExpectedRevision == nil || *item.ExpectedRevision < 0 {
			return invalid("请选择不同的任务审核并提供每条凭证的版本。")
		}
		seen[item.ID] = true
		if !pendingTasks[item.ID] || g.checkReviewRevision(item.ID, item.ExpectedRevision) != nil {
			return failure(409, "review_changed", "只能批量处理未变化的待审任务。本批未处理，请刷新后重新核对。")
		}
	}
	for _, item := range in.Items {
		decision := reviewInput{Decision: in.Decision, Note: in.Note, ExpectedRevision: item.ExpectedRevision}
		if err := a.decideSubmission(g, now, item.ID, decision); err != nil {
			return err
		}
	}
	return nil
}
