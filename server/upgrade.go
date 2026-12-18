package main

import (
	"fmt"
	"net/http"
	"slices"
	"time"

	"github.com/jackc/pgx/v5"
)

type marketplaceCard struct {
	ID          string  `json:"id"`
	Title       string  `json:"title"`
	Description string  `json:"description"`
	Price       int     `json:"price"`
	Status      string  `json:"status"`
	Effect      *string `json:"effect,omitempty"`
}

type reviewRecord struct {
	ID       string `json:"id"`
	Kind     string `json:"kind"`
	Status   string `json:"status"`
	PlayerID string `json:"playerId"`
	Title    string `json:"title"`
	Note     string `json:"note,omitempty"`
	TaskID   string `json:"taskId,omitempty"`
	TargetID string `json:"targetId,omitempty"`
	CardID   string `json:"cardId,omitempty"`
	Answer   string `json:"answer,omitempty"`
	HasPhoto bool   `json:"hasPhoto,omitempty"`
	Delta    int    `json:"delta,omitempty"`
	Revision int    `json:"revision"`
}

type taskConfig struct {
	ExpectedPlanVersion string     `json:"expectedPlanVersion,omitempty"`
	ReleaseMinute       *int       `json:"releaseMinute,omitempty"`
	TeamOnce            *bool      `json:"teamOnce,omitempty"`
	ID                  string     `json:"id,omitempty"`
	Title               string     `json:"title,omitempty"`
	Prompt              string     `json:"prompt,omitempty"`
	Category            string     `json:"category,omitempty"`
	Tags                []string   `json:"tags,omitempty"`
	Points              *int       `json:"points,omitempty"`
	RewardCardID        string     `json:"rewardCardId,omitempty"`
	EndsAt              *time.Time `json:"endsAt,omitempty"`
	DurationMinutes     int        `json:"durationMinutes,omitempty"`
	Penalty             *zoneRule  `json:"penalty,omitempty"`
	Published           *bool      `json:"published,omitempty"`
	EstimatedMinutes    *int       `json:"estimatedMinutes,omitempty"`
	Hint                *string    `json:"hint,omitempty"`
}

type playerSettingsView struct {
	PlayerID       string          `json:"playerId"`
	Inventory      []inventoryItem `json:"inventory"`
	ClaimedTaskIDs []string        `json:"claimedTaskIds"`
	BlockedTaskIDs []string        `json:"blockedTaskIds"`
}

type inventoryItem struct {
	CardID       string `json:"cardId"`
	Quantity     int    `json:"quantity"`
	UsedQuantity int    `json:"usedQuantity,omitempty"`
}

type todoItem struct {
	ID       string `json:"id"`
	Kind     string `json:"kind"`
	Title    string `json:"title"`
	Detail   string `json:"detail"`
	TargetID string `json:"targetId"`
	Priority int    `json:"priority"`
}

func (a *api) upgradeRoutes(m *http.ServeMux) {
	const v = "/api/v1/rooms/{code}/v2"
	m.HandleFunc("POST "+v+"/match", post(a, gm, editPausedMatch))
	m.HandleFunc("POST "+v+"/ready", post(a, "player", setReady))
	m.HandleFunc("POST "+v+"/tasks", post(a, gm, a.configureTask))
	m.HandleFunc("POST "+v+"/tasks/{id}/hint", post(a, "player", useTaskHint))
	m.HandleFunc("POST "+v+"/tasks/publish-batch", post(a, gm, a.publishTaskBatch))
	m.HandleFunc("POST "+v+"/plan", post(a, gm, a.editPlan))
	m.HandleFunc("POST "+v+"/cards", post(a, gm, configureCard))
	m.HandleFunc("POST "+v+"/cards/{id}/activate", post(a, "player", activateCard))
	m.HandleFunc("POST "+v+"/cards/{id}/purchase", post(a, "player", buyCard))
	m.HandleFunc("POST "+v+"/players/{id}", post(a, gm, updatePlayer))
	m.HandleFunc("POST "+v+"/players/batch", post(a, gm, updatePlayerBatch))
	m.HandleFunc("POST "+v+"/reviews", post(a, "player", a.saveReview))
	m.HandleFunc("POST "+v+"/reviews/batch", post(a, gm, a.reviewTaskBatch))
	m.HandleFunc("POST "+v+"/reviews/{id}/decision", post(a, gm, a.decideReview))
	m.HandleFunc("GET "+v+"/reviews/{id}/photo", a.photo)
	m.HandleFunc("GET "+v+"/location/history", a.locationHistory)
	m.HandleFunc("POST "+v+"/location/end", post(a, gm, endLocationWindow))
	m.HandleFunc("POST "+v+"/location/settings", post(a, gm, setLocationSharing))
	m.HandleFunc("POST "+v+"/location/consent", post(a, "either", setLocationConsent))
	m.HandleFunc("POST "+v+"/location", a.receiveLocation)
	m.HandleFunc("POST "+v+"/announcements", post(a, gm, announceWithAttachments))
	m.HandleFunc("POST "+v+"/media", a.uploadMedia)
	m.HandleFunc("GET "+v+"/media/{id}", a.downloadMedia)
	m.HandleFunc("POST "+v+"/announcements/{id}/claim", post(a, "player", claimPacket))
}

func configurable(g *room) bool {
	return g.Status == waiting || g.Status == active || g.Status == paused
}

func (a *api) configureTask(_ *http.Request, _ pgx.Tx, g *room, _ player, now time.Time, input taskConfig) error {
	return a.saveTask(g, now, &input)
}

func (a *api) saveTask(g *room, now time.Time, input *taskConfig) error {
	if !configurable(g) {
		return wrongPhase()
	}
	if input.ExpectedPlanVersion != "" && input.ExpectedPlanVersion != g.planVersion() {
		return failure(409, "plan_changed", "比赛计划已变，请重新打开并确认最新安排。")
	}
	input.ExpectedPlanVersion = ""
	if input.ID == "" {
		customCount := 0
		for id := range g.TaskConfigs {
			if _, builtin := a.cards[id]; !builtin {
				customCount++
			}
		}
		if customCount >= 150 {
			return invalid("自定义任务数量已到上限。")
		}
		id, err := opaqueID()
		if err != nil {
			return err
		}
		input.ID = id
	} else if _, ok := g.effectiveTask(input.ID, a.cards); !ok {
		return missing()
	}
	if g.Expired[input.ID] {
		return failure(409, "task_expired", "已结束的任务不能重开，请新建一张。")
	}
	base, _ := g.effectiveTask(input.ID, a.cards)
	if input.TeamOnce == nil {
		input.TeamOnce = g.TaskConfigs[input.ID].TeamOnce
	}
	if input.TeamOnce != nil && *input.TeamOnce != g.teamOnce(input.ID) {
		for _, s := range g.Submissions {
			if s.TaskID == input.ID && (s.Status == pending || s.Status == approved) {
				return invalid("已有审核中或已通过的答案，不能更改每队限次规则。")
			}
		}
	}
	if input.TeamOnce != nil && *input.TeamOnce && input.Penalty != nil {
		return invalid("每队限次任务不能同时启用个人区域处罚。")
	}
	if input.Title == "" {
		input.Title = base.Title
	}
	if input.Prompt == "" {
		input.Prompt = base.Prompt
	}
	if input.Category == "" {
		input.Category = base.Category
	}
	if input.Category == "" {
		input.Category = "自定义"
	}
	var valid bool
	if input.Title, valid = bounded(input.Title, 1, 80); !valid {
		return invalid("任务名需为 1 至 80 字。")
	}
	if input.Prompt, valid = bounded(input.Prompt, 1, 1200); !valid {
		return invalid("任务说明需为 1 至 1200 字。")
	}
	if input.Category, valid = bounded(input.Category, 1, 24); !valid {
		return invalid("分类需为 1 至 24 字。")
	}
	if len(input.Tags) > 8 {
		return invalid("最多添加 8 个标签。")
	}
	for i := range input.Tags {
		if input.Tags[i], valid = bounded(input.Tags[i], 1, 20); !valid {
			return invalid("每个标签需为 1 至 20 字。")
		}
	}
	if input.Points == nil {
		points := base.Points
		if input.RewardCardID != "" {
			points = 0
		}
		input.Points = &points
	}
	if *input.Points < 0 || *input.Points > 10000 {
		return invalid("奖励分数需在 0 至 10000 之间。")
	}
	if input.RewardCardID != "" {
		if *input.Points != 0 {
			return invalid("卡片奖励和积分奖励只能选择一种。")
		}
		if _, ok := g.Shop[input.RewardCardID]; !ok {
			return invalid("请从主持台已保存的卡片中选择。")
		}
	}
	if input.DurationMinutes < 0 || input.DurationMinutes > 720 || (input.EndsAt != nil && input.DurationMinutes != 0) {
		return invalid("请选择一种结束方式，时长最多 720 分钟。")
	}
	if input.EstimatedMinutes == nil {
		input.EstimatedMinutes = &base.EstimatedMinutes
	}
	if *input.EstimatedMinutes < 0 || *input.EstimatedMinutes > 180 {
		return invalid("预计用时需在 0 至 180 分钟之间。")
	}
	if input.Hint == nil {
		input.Hint = g.TaskConfigs[input.ID].Hint
	}
	if input.Hint != nil {
		hint, ok := bounded(*input.Hint, 0, 400)
		if !ok {
			return invalid("任务提示最多 400 字。")
		}
		input.Hint = &hint
	}
	publish := g.Published[input.ID]
	if input.Published != nil {
		publish = *input.Published
	}
	previousMinute := g.taskMinute(input.ID)
	if input.ReleaseMinute != nil {
		return invalid("请通过比赛计划安排放题时刻。")
	}
	if previousMinute > 0 && !publish && !g.Published[input.ID] {
		if input.EndsAt != nil {
			return invalid("分批放题可选不限时或限时，不能同时指定日历截止时间。")
		}
		input.ReleaseMinute = &previousMinute
	}
	if input.EndsAt != nil && (!input.EndsAt.After(now) || input.EndsAt.After(now.Add(7*24*time.Hour))) {
		return invalid("截止时间须在未来七天内。")
	}
	if input.Penalty != nil {
		if input.EndsAt == nil && input.DurationMinutes == 0 {
			return invalid("区域惩罚需要设置截止时间。")
		}
		if err := input.Penalty.validate(g); err != nil {
			return err
		}
	}
	if publish && g.Status != waiting && input.DurationMinutes > 0 {
		deadline := g.gameNow(now).Add(time.Duration(input.DurationMinutes) * time.Minute)
		if previous := g.TaskConfigs[input.ID]; g.Published[input.ID] && previous.DurationMinutes == input.DurationMinutes && previous.EndsAt != nil {
			deadline = *previous.EndsAt
		}
		input.EndsAt = &deadline
	}
	if g.TaskConfigs == nil {
		g.TaskConfigs = make(map[string]taskConfig)
	}
	g.Expanded = true
	g.TaskConfigs[input.ID] = *input
	g.Published[input.ID] = publish
	if publish {
		g.clearEmptyWave(previousMinute)
	}
	return nil
}

func (g *room) effectiveTask(id string, catalog map[string]task) (task, bool) {
	if c, ok := g.TaskConfigs[id]; ok {
		estimate := 0
		if c.EstimatedMinutes != nil {
			estimate = *c.EstimatedMinutes
		} else if base, ok := catalog[id]; ok {
			estimate = base.EstimatedMinutes
		}
		return task{ID: id, Title: c.Title, Category: c.Category, Prompt: c.Prompt, Points: *c.Points, Tags: c.Tags, EndsAt: c.EndsAt,
			DurationMinutes: c.DurationMinutes, RewardCardID: c.RewardCardID, Penalty: c.Penalty, EstimatedMinutes: estimate}, true
	}
	card, ok := catalog[id]
	return card, ok
}

func (g *room) teamOnce(id string) bool {
	v := g.TaskConfigs[id].TeamOnce
	return v != nil && *v
}

func (s submission) reservesTask() bool {
	return s.Status == pending || s.Status == approved
}

func (s submission) reservesTeamSlot(p player) bool {
	return s.PlayerID != p.ID && s.Team == p.Role && s.reservesTask()
}

func (g *room) teamTaken(id, taskID string) bool {
	if !g.teamOnce(taskID) {
		return false
	}
	p := g.findPlayer(id)
	if p == nil {
		return false
	}
	for _, s := range g.Submissions {
		if s.TaskID == taskID && s.reservesTeamSlot(*p) {
			return true
		}
	}
	return false
}

func (g *room) eligible(playerID, taskID string) bool {
	return !g.TaskBlocks[playerID][taskID] && !g.teamTaken(playerID, taskID)
}

func configureCard(_ *http.Request, _ pgx.Tx, g *room, _ player, _ time.Time, card marketplaceCard) error {
	return g.saveCard(&card)
}

func (g *room) saveCard(card *marketplaceCard) error {
	if !configurable(g) {
		return wrongPhase()
	}
	var ok bool
	if card.Title, ok = bounded(card.Title, 1, 80); !ok {
		return invalid("卡片名需为 1 至 80 字。")
	}
	if card.Description, ok = bounded(card.Description, 0, 600); !ok {
		return invalid("卡片说明最多 600 字。")
	}
	if card.Price < 0 || card.Price > 10000 {
		return invalid("价格需为 0 至 10000 积分。")
	}
	switch card.Status {
	case "available", "waitlist", "blocked":
	default:
		return invalid("请选择有票、候补或候补x。")
	}
	if card.ID == "" {
		if len(g.Shop) >= 100 {
			return invalid("卡片数量已到上限。")
		}
		id, err := opaqueID()
		if err != nil {
			return err
		}
		card.ID = id
	} else if _, ok := g.Shop[card.ID]; !ok {
		return missing()
	}
	if card.Effect == nil {
		card.Effect = g.Shop[card.ID].Effect
	}
	if card.Effect != nil && *card.Effect != "" && *card.Effect != taskHintEffect && cityEffect(*card) == "" {
		return invalid("未知卡片效果。")
	}
	if card.effectName() != g.Shop[card.ID].effectName() {
		for _, p := range g.Players {
			if g.Inventory[p.ID][card.ID] > 0 || g.UsedInventory[p.ID][card.ID] > 0 {
				return invalid("已有玩家持有或使用过这张卡，请新建卡片来改变效果。")
			}
		}
		for _, r := range g.Reviews {
			if (r.Kind == "purchase" || r.Kind == "redeem") && r.CardID == card.ID && r.Status == pending {
				return invalid("请先处理这张卡的候补或用卡申请。")
			}
		}
	}
	if cityEffect(*card) == "bonus3" && card.Status != "blocked" {
		return invalid("积分补给只能作为奖励发放，请设为不可购买。")
	}
	if g.Shop == nil {
		g.Shop = make(map[string]marketplaceCard)
	}
	g.Expanded = true
	g.Shop[card.ID] = *card
	return nil
}

func (g *room) grantCard(playerID, cardID string, change int) {
	if g.Inventory == nil {
		g.Inventory = make(map[string]map[string]int)
	}
	if g.Inventory[playerID] == nil {
		g.Inventory[playerID] = make(map[string]int)
	}
	g.Inventory[playerID][cardID] = max(0, g.Inventory[playerID][cardID]+change)
}

func (g *room) addReview(record reviewRecord) {
	if g.Reviews == nil {
		g.Reviews = make(map[string]reviewRecord)
	}
	g.Reviews[record.ID] = record
}

// Automatic score changes are applied once, and are recorded for GM review.
// A rejection reverses the recorded delta while the match can still be edited.
func (g *room) changeScore(id, playerID string, delta int, reason string) {
	if delta == 0 {
		return
	}
	g.findPlayer(playerID).Score += delta
	g.addReview(reviewRecord{ID: id, Kind: "score", Status: pending, PlayerID: playerID, Title: reason, Delta: delta})
}

type playerChange struct {
	PlayEffect           string  `json:"playEffect,omitempty"`
	TargetID             string  `json:"targetId,omitempty"`
	Nickname             *string `json:"nickname,omitempty"`
	Role                 string  `json:"role,omitempty"`
	Delta                *int    `json:"delta,omitempty"`
	Reason               string  `json:"reason"`
	TaskID               string  `json:"taskId,omitempty"`
	Claim                *bool   `json:"claim,omitempty"`
	Eligible             *bool   `json:"eligible,omitempty"`
	CardID               string  `json:"cardId,omitempty"`
	CardDelta            *int    `json:"cardDelta,omitempty"`
	CardOperation        string  `json:"cardOperation,omitempty"`
	CardStatus           string  `json:"cardStatus,omitempty"`
	CardQuantity         *int    `json:"cardQuantity,omitempty"`
	ExpectedCardQuantity *int    `json:"expectedCardQuantity,omitempty"`
}

func updatePlayer(r *http.Request, _ pgx.Tx, g *room, _ player, now time.Time, in playerChange) error {
	if in.CardOperation == "activate" {
		return g.playCityCard(r.PathValue("id"), in, now)
	}
	return g.changePlayer(r.PathValue("id"), in)
}

func (g *room) changePlayer(playerID string, in playerChange) error {
	if !configurable(g) {
		return wrongPhase()
	}
	member := g.findPlayer(playerID)
	if member == nil {
		return missing()
	}
	note, ok := bounded(in.Reason, 1, 250)
	if !ok {
		return invalid("请填写操作原因，最多 250 字。")
	}
	if in.CardOperation != "" {
		if in.Nickname != nil || in.Role != "" || in.Delta != nil || in.TaskID != "" ||
			in.Claim != nil || in.Eligible != nil || in.CardDelta != nil {
			return invalid("卡片操作需要单独提交。")
		}
		return g.managePlayerCard(member.ID, note, in)
	}
	if in.CardStatus != "" || in.CardQuantity != nil || in.ExpectedCardQuantity != nil {
		return invalid("请选择有效的卡片操作。")
	}
	if in.Nickname != nil {
		if _, ok := bounded(*in.Nickname, 1, 24); !ok {
			return invalid("昵称需为 1 至 24 字。")
		}
		for _, p := range g.Players {
			if p.Active && p.ID != member.ID && p.Nickname == *in.Nickname {
				return invalid("昵称已在使用。")
			}
		}
	}
	if in.Role != "" && (g.Status == waiting || (in.Role != human && in.Role != ghost)) {
		return invalid("开赛后可将玩家调整为人或鬼。")
	}
	if in.Delta != nil && (*in.Delta < -10000 || *in.Delta > 10000) {
		return invalid("单次分数调整不超过 10000。")
	}
	if in.Claim != nil || in.Eligible != nil {
		if _, ok := g.Published[in.TaskID]; !ok {
			return invalid("请选择已配置或已发布的任务。")
		}
		if g.Expired[in.TaskID] {
			return invalid("该任务已结束。")
		}
	}
	if in.CardDelta != nil {
		if _, ok := g.Shop[in.CardID]; !ok || *in.CardDelta < -100 || *in.CardDelta > 100 {
			return invalid("请选择卡片，单次调整最多 100 张。")
		}
	}
	id, err := opaqueID()
	if err != nil {
		return err
	}
	if in.Nickname != nil {
		member.Nickname, _ = bounded(*in.Nickname, 1, 24)
	}
	if in.Role != "" {
		member.Role = in.Role
		delete(g.Positions, member.ID)
		delete(g.LocationConsent, member.ID)
		delete(g.PublicLocationConsent, member.ID)
		delete(g.LiveAutoConsent, member.ID)
		delete(g.LiveParticipation, member.ID)
		g.forgetCurrentPoint(member.ID)
	}
	if in.Claim != nil {
		if g.Claims[member.ID] == nil {
			g.Claims[member.ID] = make(map[string]bool)
		}
		g.Claims[member.ID][in.TaskID] = *in.Claim
	}
	if in.Eligible != nil {
		if g.TaskBlocks == nil {
			g.TaskBlocks = make(map[string]map[string]bool)
		}
		if g.TaskBlocks[member.ID] == nil {
			g.TaskBlocks[member.ID] = make(map[string]bool)
		}
		g.TaskBlocks[member.ID][in.TaskID] = !*in.Eligible
	}
	if in.CardDelta != nil {
		g.grantCard(member.ID, in.CardID, *in.CardDelta)
	}
	g.addReview(reviewRecord{ID: id, Kind: "change", Status: approved, PlayerID: member.ID, Title: "主持人调整了玩家资料", Note: note})
	if in.Delta != nil {
		g.changeScore("score-"+id, member.ID, *in.Delta, note)
	}
	return nil
}

func buyCard(r *http.Request, _ pgx.Tx, g *room, viewer player, _ time.Time, _ emptyInput) error {
	id, err := opaqueID()
	if err != nil {
		return err
	}
	return g.purchase(reviewRecord{ID: id, Kind: "purchase", PlayerID: viewer.ID, CardID: r.PathValue("id")})
}

func (g *room) purchase(record reviewRecord) error {
	if g.Status != active {
		return wrongPhase()
	}
	card, ok := g.Shop[record.CardID]
	if !ok {
		return missing()
	}
	if card.Status == "blocked" || cityEffect(card) == "bonus3" {
		return failure(409, "card_blocked", "这张卡片暂不可购买。")
	}
	for _, existing := range g.Reviews {
		if existing.ID != record.ID && existing.PlayerID == record.PlayerID && existing.CardID == card.ID && existing.Status == pending && existing.Kind == "purchase" {
			return failure(409, "purchase_pending", "这张卡已在候补审核中。")
		}
	}
	if g.findPlayer(record.PlayerID).Score < card.Price {
		return failure(409, "insufficient_score", "个人积分不足。")
	}
	record.Title = card.Title
	record.Status = pending
	record.Note = ""
	if card.Status == "available" {
		record.Status = approved
		g.grantCard(record.PlayerID, card.ID, 1)
		g.changeScore("score-"+record.ID, record.PlayerID, -card.Price, "购买卡片："+card.Title)
	}
	g.addReview(record)
	return nil
}

func (g *room) populateUpgrade(state *snapshot, viewer player, now time.Time, evidence map[string]evidenceSummary, submitted map[string]bool) {
	for _, card := range g.Shop {
		state.Cards = append(state.Cards, card)
	}
	slices.SortFunc(state.Cards, func(a, b marketplaceCard) int { return compareString(a.ID, b.ID) })
	state.Inventory = g.inventoryFor(viewer.ID, false)
	if viewer.Role == gm {
		for _, p := range g.Players {
			item := playerSettingsView{p.ID, g.inventoryFor(p.ID, true), []string{}, []string{}}
			for id, claimed := range g.Claims[p.ID] {
				if claimed {
					item.ClaimedTaskIDs = append(item.ClaimedTaskIDs, id)
				}
			}
			for id, blocked := range g.TaskBlocks[p.ID] {
				if blocked {
					item.BlockedTaskIDs = append(item.BlockedTaskIDs, id)
				}
			}
			slices.Sort(item.ClaimedTaskIDs)
			slices.Sort(item.BlockedTaskIDs)
			state.PlayerSettings = append(state.PlayerSettings, item)
		}
	}
	for _, r := range g.Reviews {
		if (viewer.Role == gm && r.Status != "draft") || viewer.ID == r.PlayerID {
			if proof, ok := evidence[r.ID]; ok {
				r.Answer = proof.Answer
				r.HasPhoto = proof.HasPhoto
			}
			if g.Status == ended {
				r.HasPhoto = false
			}
			state.Reviews = append(state.Reviews, r)
		}
	}
	for _, r := range state.Submissions {
		if _, exists := g.Reviews[r.ID]; exists {
			continue
		}
		state.Reviews = append(state.Reviews, reviewRecord{ID: r.ID, Kind: "task", Status: r.Status, PlayerID: r.PlayerID, TaskID: r.TaskID, Title: taskTitle(state.Tasks, r.TaskID), Note: r.Note, Answer: r.Answer, HasPhoto: r.HasPhoto})
	}
	for _, r := range state.Captures {
		if _, exists := g.Reviews[r.ID]; exists {
			continue
		}
		state.Reviews = append(state.Reviews, reviewRecord{ID: r.ID, Kind: "capture", Status: r.Status, PlayerID: r.GhostID, TargetID: r.TargetID, Title: "抓捕报告", Note: r.Note})
	}
	slices.SortFunc(state.Reviews, func(a, b reviewRecord) int { return compareString(a.ID, b.ID) })
	g.populateLocation(state, viewer, now)
	add := func(kind, id, title, detail string, priority int) {
		state.Todos = append(state.Todos, todoItem{kind + "-" + id, kind, title, detail, id, priority})
	}
	if state.Result != nil {
		add("result", g.Code, "比赛结果", "查看最终计分和胜负。", 120)
	}
	for _, p := range state.Penalties {
		switch p.Status {
		case active:
			add("location", p.ID, "区域任务进行中", "打开位置共享查看指定区域和剩余时间。", 115)
		case "violated":
			add("location", p.ID, "区域任务已判定越界", "打开位置共享查看结果。", 108)
		case "unverified":
			add("location", p.ID, "区域任务定位无法核实", "打开位置共享查看记录。", 75)
		}
	}
	for _, r := range state.Reviews {
		if (viewer.Role == gm && r.Status == pending) || (viewer.Role != gm && (r.Status == rejected || r.Status == "draft") &&
			(r.Kind == "task" || r.Kind == "purchase" || r.Kind == "capture" || r.Kind == "redeem")) {
			if viewer.Role != gm && r.Kind == "task" && slices.ContainsFunc(state.Tasks, func(t taskView) bool { return t.ID == r.TaskID && (t.Expired || !t.Eligible) }) {
				continue
			}
			priority := 95
			detail := "打开审核查看或处理。"
			switch r.Status {
			case approved, confirmed:
				priority = 50
				detail = "已生效 · " + r.Note
			case rejected:
				detail = "已驳回 · " + r.Note
			case "draft":
				detail = "草稿 · 继续编辑"
			}
			if r.Kind == "score" {
				detail = fmt.Sprintf("个人积分 %+d · 查看积分记录", r.Delta)
				priority = 73
			}
			if viewer.Role == gm && r.Kind == "capture" {
				priority = 119
			}
			add("review", r.ID, r.Title, detail, priority)
		}
	}
	if g.Status == active && viewer.Role != gm {
		for _, t := range state.Tasks {
			if t.Published && !t.Expired && t.Eligible && t.Claimed && !submitted[t.ID] {
				priority := 60
				if t.EndsAt != nil && t.EndsAt.Sub(now) <= 5*time.Minute {
					priority = 100
				}
				add("task", t.ID, t.Title, "查看任务说明和提交入口。", priority)
			}
		}
	}
	_, alreadyResponded := g.LiveParticipation[viewer.ID]
	if state.LocationSharing.PublicActive && viewer.Active && viewer.Role != gm && state.LiveLocationEligible &&
		!state.LiveLocationJoined && !alreadyResponded && !g.SkipWindow[viewer.ID] {
		add("location", "sharing", "主持人邀请你加入位置共享", "打开位置共享查看可见范围并选择是否加入。", 90)
	}
	slices.SortStableFunc(state.Todos, func(a, b todoItem) int { return b.Priority - a.Priority })
}

func compareString(a, b string) int {
	if a < b {
		return -1
	}
	if a > b {
		return 1
	}
	return 0
}

func taskTitle(tasks []taskView, id string) string {
	for _, t := range tasks {
		if t.ID == id {
			return t.Title
		}
	}
	return "任务凭证"
}
