package main

import (
	"fmt"
	"net/http"
	"time"

	"github.com/jackc/pgx/v5"
)

type activation struct {
	PlayEffect           string `json:"playEffect"`
	TargetID             string `json:"targetId,omitempty"`
	ExpectedCardQuantity *int   `json:"expectedCardQuantity"`
}

func activateCard(r *http.Request, _ pgx.Tx, g *room, viewer player, now time.Time, in activation) error {
	return g.playCityCard(viewer.ID, playerChange{
		CardID: r.PathValue("id"), Reason: "玩家主动使用", PlayEffect: in.PlayEffect,
		TargetID: in.TargetID, ExpectedCardQuantity: in.ExpectedCardQuantity,
	}, now)
}

func cityEffect(card marketplaceCard) string {
	if card.Effect != nil {
		switch *card.Effect {
		case "skipShare", "bonus3", "stay3":
			return *card.Effect
		}
	}
	return ""
}

func (g *room) playCityCard(owner string, in playerChange, now time.Time) error {
	p := g.findPlayer(owner)
	if g.Status != active || p == nil || !p.Active || (p.Role != human && p.Role != ghost) {
		return wrongPhase()
	}
	card := g.Shop[in.CardID]
	effect := cityEffect(card)
	count := g.Inventory[owner][in.CardID]
	note, ok := bounded(in.Reason, 1, 250)
	if !ok || effect == "" || (effect != "stay3" && in.TargetID != "") || effect != in.PlayEffect || count < 1 || in.ExpectedCardQuantity == nil || *in.ExpectedCardQuantity != count {
		return invalid("请核对卡片效果、数量和操作原因后重试。")
	}
	id, err := opaqueID()
	if err != nil {
		return err
	}
	var title string
	switch effect {
	case "bonus3":
		title = "积分补给 +3"
		g.changeScore("score-"+id, owner, 3, title)
	case "skipShare":
		if !g.SkipNext[owner].IsZero() || g.SkipWindow[owner] {
			return invalid("已有免共享效果，不能叠加。")
		}
		if g.SkipNext == nil {
			g.SkipNext = map[string]time.Time{}
		}
		g.SkipNext[owner] = now
		title = "免除下一轮入选的公开位置共享"
	case "stay3":
		target := g.findPlayer(in.TargetID)
		if target == nil || !target.Active || target.Role == p.Role || (target.Role != human && target.Role != ghost) {
			return invalid("请选择在场的对方玩家。")
		}
		if g.StayUntil[target.ID].After(now) {
			return invalid("该玩家仍在滞留中。")
		}
		if g.StayUntil == nil {
			g.StayUntil = map[string]time.Time{}
		}
		g.StayUntil[target.ID] = now.Add(3 * time.Minute)
		title = "原地滞留 · " + target.Nickname + " 暂停接交任务 3 分钟"
	}
	g.grantCard(owner, card.ID, -1)
	g.setUsedCardQuantity(owner, card.ID, g.UsedInventory[owner][card.ID]+1)
	g.addReview(reviewRecord{ID: id, Kind: "change", Status: approved, PlayerID: owner, CardID: card.ID, Title: title, Note: note})
	return nil
}

func (g *room) checkStay(id string, now time.Time) error {
	if left := g.StayUntil[id].Sub(now); left > 0 {
		return failure(409, "stay_active", fmt.Sprintf("滞留中，%d 秒后可接交任务。安全移动不受限。", (left+time.Second-1)/time.Second))
	}
	return nil
}

// Only the affected player and the host see these temporary notices.
func (g *room) cityNotices(s *snapshot, viewer player, now time.Time) {
	if g.Status != active && g.Status != paused {
		return
	}
	for _, p := range g.Players {
		if !p.Active || (viewer.Role != gm && viewer.ID != p.ID) {
			continue
		}
		add := func(key, msg string, stamp time.Time) {
			s.Announcements = append(s.Announcements, announcement{ID: fmt.Sprintf("%s-%s-%d", key, p.ID, stamp.UnixNano()), Message: p.Nickname + " · " + msg, CreatedAt: stamp})
		}
		if p.ID == viewer.ID {
			s.SkipSharePending = !g.SkipNext[p.ID].IsZero()
			s.SkipShareActive = g.SkipWindow[p.ID]
			if end := g.StayUntil[p.ID]; end.After(now) {
				s.StayUntil = &end
				s.StayRemainingSeconds = int((end.Sub(now) + time.Second - 1) / time.Second)
			}
		}
		if stamp := g.SkipNext[p.ID]; !stamp.IsZero() {
			add("next", "下一轮入选时免共享位置。", stamp)
		}
		if g.SkipWindow[p.ID] && g.LiveWindowSince != nil {
			add("skip", "本轮免共享，不展示位置。", *g.LiveWindowSince)
		}
		if end := g.StayUntil[p.ID]; end.After(now) {
			message := "原地滞留至北京时间 " + end.UTC().Add(8*time.Hour).Format("15:04:05")
			if g.Status == paused {
				message = fmt.Sprintf("滞留计时已暂停，恢复后剩余 %d 秒", (end.Sub(now)+time.Second-1)/time.Second)
			}
			add("stay", message+"，暂不能接交任务。可随时移动到安全处。", end.Add(-3*time.Minute))
		}
	}
}
