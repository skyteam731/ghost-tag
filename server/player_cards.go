package main

import (
	"fmt"
	"slices"
)

const (
	cardAvailable = "available"
	cardUsed      = "used"
)

func (c marketplaceCard) effectName() string {
	if c.Effect == nil {
		return ""
	}
	return *c.Effect
}

func (g *room) hasPendingRedemption(playerID, cardID, except string) bool {
	for id, r := range g.Reviews {
		if id != except && r.Kind == "redeem" && r.Status == pending && r.PlayerID == playerID && r.CardID == cardID {
			return true
		}
	}
	return false
}

// A request is not a reservation. Approval rechecks ownership while the
// room row is locked. It never runs automatic effects or changes the score.
func (g *room) redeemable(playerID, cardID string) error {
	card, ok := g.Shop[cardID]
	if !ok || card.effectName() != "" {
		return invalid("请选择需要主持人核验的卡片。")
	}
	if p := g.findPlayer(playerID); p == nil || !p.Active || g.Inventory[playerID][cardID] < 1 {
		return failure(409, "card_unavailable", "玩家已退出或已没有这张卡，无法核销。")
	}
	return nil
}

func (g *room) inventoryFor(playerID string, includeUsed bool) []inventoryItem {
	available := g.Inventory[playerID]
	var used map[string]int
	if includeUsed {
		used = g.UsedInventory[playerID]
	}
	items := make([]inventoryItem, 0, len(available))
	for id, quantity := range available {
		if quantity > 0 {
			items = append(items, inventoryItem{CardID: id, Quantity: quantity, UsedQuantity: used[id]})
		}
	}
	for id, quantity := range used {
		if quantity > 0 && available[id] == 0 {
			items = append(items, inventoryItem{CardID: id, UsedQuantity: quantity})
		}
	}
	slices.SortFunc(items, func(a, b inventoryItem) int { return compareString(a.CardID, b.CardID) })
	return items
}

func (g *room) setUsedCardQuantity(playerID, cardID string, quantity int) {
	if quantity == 0 {
		delete(g.UsedInventory[playerID], cardID)
		if len(g.UsedInventory[playerID]) == 0 {
			delete(g.UsedInventory, playerID)
		}
		return
	}
	if g.UsedInventory == nil {
		g.UsedInventory = make(map[string]map[string]int)
	}
	if g.UsedInventory[playerID] == nil {
		g.UsedInventory[playerID] = make(map[string]int)
	}
	g.UsedInventory[playerID][cardID] = quantity
}

func (g *room) managePlayerCard(playerID, note string, in playerChange) error {
	card, ok := g.Shop[in.CardID]
	if !ok {
		return invalid("请从房间的卡片目录选择卡片。")
	}
	if cityEffect(card) != "" && (in.CardOperation == "use" || in.CardOperation == "restore") {
		return invalid("效果卡需单独发动，不能用恢复库存撤销已生效的结果。")
	}
	if in.CardOperation == "use" && g.hasPendingRedemption(playerID, card.ID, "") {
		return failure(409, "redemption_pending", "已有用卡申请，请在审核页核验，避免重复扣卡。")
	}
	available := g.Inventory[playerID][card.ID]
	used := g.UsedInventory[playerID][card.ID]
	status := in.CardStatus
	switch in.CardOperation {
	case "add", "use":
		if status == "" {
			status = cardAvailable
		}
		if status != cardAvailable {
			return invalid("请选择可用卡片。")
		}
	case "restore":
		if status == "" {
			status = cardUsed
		}
		if status != cardUsed {
			return invalid("请选择已使用的卡片。")
		}
	case "edit", "delete":
		if status != cardAvailable && status != cardUsed {
			return invalid("请选择可用或已使用的卡片。")
		}
	default:
		return invalid("请选择有效的卡片操作。")
	}
	current, label := available, "可用"
	if status == cardUsed {
		current, label = used, "已使用"
	}
	if in.ExpectedCardQuantity != nil && *in.ExpectedCardQuantity != current {
		return failure(409, "card_quantity_changed", "卡片数量已变化，请刷新后再操作。")
	}
	quantity := 1
	if in.CardQuantity != nil {
		quantity = *in.CardQuantity
	}
	nextAvailable, nextUsed := available, used
	var title string
	switch in.CardOperation {
	case "add":
		if in.CardQuantity == nil || quantity < 1 || quantity > 100 {
			return invalid("一次可添加 1 至 100 张卡片。")
		}
		nextAvailable += quantity
		title = fmt.Sprintf("主持人添加了 %d 张「%s」", quantity, card.Title)
	case "edit", "delete":
		if current < 1 {
			return failure(409, "card_unavailable", "该状态下已没有这张卡片。")
		}
		if in.CardOperation == "delete" {
			if in.CardQuantity != nil {
				return invalid("删除时无需填写数量。")
			}
			quantity = 0
			title = fmt.Sprintf("主持人删除了 %d 张%s的「%s」", current, label, card.Title)
		} else {
			if in.CardQuantity == nil || quantity < 1 || quantity == current ||
				quantity-current > 100 || current-quantity > 100 {
				return invalid("请填写大于 0 且与原数量不同的数量，单次变化最多 100 张。")
			}
			title = fmt.Sprintf("主持人将「%s」的%s数量从 %d 张改为 %d 张", card.Title, label, current, quantity)
		}
		if status == cardUsed {
			nextUsed = quantity
		} else {
			nextAvailable = quantity
		}
	case "use", "restore":
		if quantity < 1 || quantity > 100 {
			return invalid("一次可调整 1 至 100 张卡片的使用状态。")
		}
		if quantity > current {
			return failure(409, "card_unavailable", "该状态下的卡片数量不足。")
		}
		if in.CardOperation == "use" {
			nextAvailable -= quantity
			nextUsed += quantity
			title = fmt.Sprintf("主持人将 %d 张「%s」标记为已使用", quantity, card.Title)
		} else {
			nextUsed -= quantity
			nextAvailable += quantity
			title = fmt.Sprintf("主持人将 %d 张「%s」恢复为可用", quantity, card.Title)
		}
	}
	id, err := opaqueID()
	if err != nil {
		return err
	}
	if nextAvailable != available {
		g.grantCard(playerID, card.ID, nextAvailable-available)
	}
	if nextUsed != used {
		g.setUsedCardQuantity(playerID, card.ID, nextUsed)
	}
	g.addReview(reviewRecord{ID: id, Kind: "change", Status: approved, PlayerID: playerID, CardID: card.ID, Title: title, Note: note})
	return nil
}
