package main

import (
	"crypto/rand"
	_ "embed"
	"encoding/json"
	"errors"
	"math/big"
	"slices"
	"time"
)

const (
	waiting  = "waiting"
	active   = "active"
	paused   = "paused"
	settling = "settling"
	ended    = "ended"

	gm         = "gm"
	human      = "human"
	ghost      = "ghost"
	unassigned = "unassigned"

	pending   = "pending"
	approved  = "approved"
	rejected  = "rejected"
	confirmed = "confirmed"
	closed    = "closed"
)

//go:embed catalog.json
var catalogData []byte

type task struct {
	ID               string     `json:"id"`
	Title            string     `json:"title"`
	Category         string     `json:"category"`
	Prompt           string     `json:"prompt"`
	Points           int        `json:"points"`
	Tags             []string   `json:"tags,omitempty"`
	EndsAt           *time.Time `json:"endsAt,omitempty"`
	DurationMinutes  int        `json:"durationMinutes,omitempty"`
	RewardCardID     string     `json:"rewardCardId,omitempty"`
	EstimatedMinutes int        `json:"estimatedMinutes,omitempty"`
	Penalty          *zoneRule  `json:"penalty,omitempty"`
}

type taskView struct {
	ReleaseMinute int  `json:"releaseMinute,omitempty"`
	TeamOnce      bool `json:"teamOnce,omitempty"`
	TeamTaken     bool `json:"teamTaken,omitempty"`
	task
	Published     bool   `json:"published"`
	Claimed       bool   `json:"claimed"`
	Eligible      bool   `json:"eligible"`
	Expired       bool   `json:"expired"`
	HintAvailable bool   `json:"hintAvailable,omitempty"`
	Hint          string `json:"hint,omitempty"`
}

type player struct {
	ID       string `json:"id"`
	Nickname string `json:"nickname"`
	Role     string `json:"role"`
	Active   bool   `json:"active"`
	Score    int    `json:"score"`
}

type announcement struct {
	ID            string       `json:"id"`
	Message       string       `json:"message"`
	CreatedAt     time.Time    `json:"createdAt"`
	Attachments   []attachment `json:"attachments,omitempty"`
	PacketClaimed bool         `json:"packetClaimed,omitempty"`
}

type submission struct {
	Team     string `json:"team,omitempty"`
	ID       string `json:"id"`
	TaskID   string `json:"taskId"`
	PlayerID string `json:"playerId"`
	Status   string `json:"status"`
	Note     string `json:"note,omitempty"`
}

type submissionView struct {
	submission
	Answer   string `json:"answer,omitempty"`
	HasPhoto bool   `json:"hasPhoto"`
}

type capture struct {
	ID       string `json:"id"`
	GhostID  string `json:"ghostId"`
	TargetID string `json:"targetId"`
	Status   string `json:"status"`
	Note     string `json:"note,omitempty"`
}

type result struct {
	Reason    string `json:"reason"`
	Winner    string `json:"winner"`
	CaptureID string `json:"captureId,omitempty"`
}

type scores struct {
	Human int `json:"human"`
	Ghost int `json:"ghost"`
}

// The compact aggregate is locked per room. Credentials and evidence are stored separately.
type room struct {
	Plan                   map[string]planEntry `json:",omitempty"`
	SkipNext               map[string]time.Time
	SkipWindow             map[string]bool
	StayUntil              map[string]time.Time
	Code                   string
	Name                   string
	Status                 string
	Revision               int
	Deadline               *time.Time
	PausedFor              time.Duration
	PausedAt               *time.Time           `json:",omitempty"`
	ResumedAt              *time.Time           `json:",omitempty"`
	ConsumedThrough        int                  `json:",omitempty"`
	HistorySince           map[string]time.Time `json:",omitempty"`
	LastPublicPoint        map[string]position  `json:",omitempty"`
	LocationHistoryCount   int                  `json:",omitempty"`
	HistoryExpiresAt       *time.Time           `json:",omitempty"`
	pendingRounds          []locationHistoryRound
	finishedAt             *time.Time
	privateUpdate          string
	liveUpdate             bool
	SampleSince            map[string]time.Time `json:",omitempty"`
	deleteHistory          bool
	DurationMinutes        int
	GhostCount             int
	Players                []player
	Ready                  map[string]bool `json:",omitempty"`
	Published              map[string]bool
	Claims                 map[string]map[string]bool
	Announcements          []announcement
	Submissions            []submission
	Captures               []capture
	Expanded               bool
	TaskConfigs            map[string]taskConfig
	TaskBlocks             map[string]map[string]bool
	Expired                map[string]bool
	Shop                   map[string]marketplaceCard
	Inventory              map[string]map[string]int
	UsedInventory          map[string]map[string]int    `json:",omitempty"`
	UnlockedHints          map[string]map[string]string `json:",omitempty"`
	Reviews                map[string]reviewRecord
	LocationSharing        locationSettings
	LiveWindowSince        *time.Time
	LiveWindowFinished     bool
	LiveAutoConsent        map[string]bool
	LiveParticipation      map[string]bool
	PublicLocationConsent  map[string]bool
	LocationConsent        map[string]bool
	PenaltyLocationConsent map[string]bool
	Positions              map[string]position
	Penalties              map[string]zonePenalty
	ZoneSamples            map[string]zoneSample
	PacketClaims           map[string]map[string]bool
	Result                 *result
}

type snapshot struct {
	SupportsReviewBatch    bool                 `json:"supportsReviewBatch,omitempty"`
	PlanEvents             []planEvent          `json:"planEvents"`
	PlanVersion            string               `json:"planVersion,omitempty"`
	NextWave               *taskWave            `json:"nextWave,omitempty"`
	SupportsTaskWaves      bool                 `json:"supportsTaskWaves"`
	CanViewLive            bool                 `json:"canViewLive"`
	HistoryConsent         bool                 `json:"historyConsent"`
	LocationHistoryCount   int                  `json:"locationHistoryCount,omitempty"`
	HistoryExpiresAt       *time.Time           `json:"historyExpiresAt,omitempty"`
	SkipSharePending       bool                 `json:"skipSharePending,omitempty"`
	SkipShareActive        bool                 `json:"skipShareActive,omitempty"`
	StayUntil              *time.Time           `json:"stayUntil,omitempty"`
	StayRemainingSeconds   int                  `json:"stayRemainingSeconds,omitempty"`
	PausedAt               *time.Time           `json:"pausedAt,omitempty"`
	CanEndAutomaticWindow  bool                 `json:"canEndAutomaticWindow"`
	ManualCardReview       bool                 `json:"manualCardReview"`
	RulesVersion           int                  `json:"rulesVersion"`
	Code                   string               `json:"code"`
	Name                   string               `json:"name"`
	Status                 string               `json:"status"`
	Revision               int                  `json:"revision"`
	ServerNow              time.Time            `json:"serverNow"`
	Deadline               *time.Time           `json:"deadline,omitempty"`
	RemainingSeconds       int                  `json:"remainingSeconds"`
	DurationMinutes        int                  `json:"durationMinutes"`
	GhostCount             int                  `json:"ghostCount"`
	Viewer                 player               `json:"viewer"`
	Players                []player             `json:"players"`
	Scores                 scores               `json:"scores"`
	Tasks                  []taskView           `json:"tasks"`
	Announcements          []announcement       `json:"announcements"`
	Submissions            []submissionView     `json:"submissions"`
	Captures               []capture            `json:"captures"`
	Cards                  []marketplaceCard    `json:"cards,omitempty"`
	Inventory              []inventoryItem      `json:"inventory,omitempty"`
	PlayerSettings         []playerSettingsView `json:"playerSettings,omitempty"`
	Reviews                []reviewRecord       `json:"reviews,omitempty"`
	Todos                  []todoItem           `json:"todos,omitempty"`
	Positions              []position           `json:"positions,omitempty"`
	Penalties              []zonePenalty        `json:"penalties,omitempty"`
	LocationSharing        locationSettings     `json:"locationSharing"`
	LiveAutoConsent        bool                 `json:"liveAutoConsent"`
	LiveLocationJoined     bool                 `json:"liveLocationJoined"`
	LiveLocationEligible   bool                 `json:"liveLocationEligible"`
	ReadyPlayerIDs         *[]string            `json:"readyPlayerIds,omitempty"`
	LiveWindowID           string               `json:"liveWindowId,omitempty"`
	ConnectedPlayerIDs     *[]string            `json:"connectedPlayerIds,omitempty"`
	PublicLocationConsent  bool                 `json:"publicLocationConsent"`
	LocationConsent        bool                 `json:"locationConsent"`
	PenaltyLocationConsent bool                 `json:"penaltyLocationConsent"`
	Result                 *result              `json:"result,omitempty"`
}

func loadCatalog() ([]task, error) {
	var tasks []task
	if err := json.Unmarshal(catalogData, &tasks); err != nil {
		return nil, err
	}
	if len(tasks) != 52 {
		return nil, errors.New("catalog must contain 52 cards")
	}
	seen := make(map[string]bool)
	for _, entry := range tasks {
		if entry.ID == "" || entry.Title == "" || entry.Prompt == "" || entry.Category == "" || entry.Points < 1 || seen[entry.ID] {
			return nil, errors.New("invalid or duplicate catalog card")
		}
		seen[entry.ID] = true
	}
	return tasks, nil
}

func newRoom(code, name string, minutes, ghostCount int) *room {
	return &room{
		Code: code, Name: name, Status: waiting, Revision: 1, DurationMinutes: minutes, GhostCount: ghostCount,
		Players: []player{}, Announcements: []announcement{}, Published: make(map[string]bool),
		Claims: make(map[string]map[string]bool),
	}
}

func (g *room) findPlayer(id string) *player {
	for index := range g.Players {
		if g.Players[index].ID == id {
			return &g.Players[index]
		}
	}
	return nil
}

func (g *room) tally() scores {
	var total scores
	for _, member := range g.Players {
		switch member.Role {
		case human:
			total.Human += member.Score
		case ghost:
			total.Ghost += member.Score
		}
	}
	return total
}

func (g *room) remaining(now time.Time) time.Duration {
	switch g.Status {
	case waiting:
		return time.Duration(g.DurationMinutes) * time.Minute
	case paused:
		return g.PausedFor
	case active:
		return max(0, g.Deadline.Sub(now))
	default:
		return 0
	}
}

func (g *room) view(viewer player, now time.Time, catalog []task, evidence map[string]evidenceSummary) snapshot {
	state := snapshot{
		SupportsReviewBatch: viewer.Role == gm,
		SupportsTaskWaves:   true,
		Code:                g.Code, Name: g.Name, Status: g.Status, Revision: g.Revision, RulesVersion: 1,
		ServerNow: now, Deadline: g.Deadline, PausedAt: g.PausedAt, CanEndAutomaticWindow: true, ManualCardReview: true,
		RemainingSeconds: int((g.remaining(now) + time.Second - 1) / time.Second),
		DurationMinutes:  g.DurationMinutes, GhostCount: g.GhostCount, Viewer: viewer,
		Players: g.Players, Announcements: slices.Clone(g.Announcements), Scores: g.tally(), Result: g.Result,
		Tasks: []taskView{}, Submissions: []submissionView{}, Captures: []capture{},
	}
	if g.Status == waiting {
		ids := []string{}
		for _, p := range g.Players {
			if p.Active && g.Ready[p.ID] {
				ids = append(ids, p.ID)
			}
		}
		state.ReadyPlayerIDs = &ids
	}
	g.projectPlan(&state, viewer, now)
	g.cityNotices(&state, viewer, g.gameNow(now))
	for index := range state.Announcements {
		entry := &state.Announcements[index]
		entry.PacketClaimed = g.PacketClaims[entry.ID][viewer.ID]
	}
	// Build only this viewer's occupancy index. Never cache a projection
	// across viewers or expose the author of another person's submission.
	submitted, teamSlots := map[string]bool{}, map[string]bool{}
	for _, record := range g.Submissions {
		if viewer.Role != gm && record.reservesTask() {
			if record.PlayerID == viewer.ID {
				submitted[record.TaskID] = true
			} else if record.reservesTeamSlot(viewer) {
				teamSlots[record.TaskID] = true
			}
		}
		if record.Status != "draft" && (viewer.Role == gm || viewer.ID == record.PlayerID) {
			proof := evidence[record.ID]
			state.Submissions = append(state.Submissions, submissionView{submission: record, Answer: proof.Answer, HasPhoto: proof.HasPhoto})
		}
	}
	addTask := func(card task) {
		if viewer.Role == gm || g.Published[card.ID] {
			hint := g.UnlockedHints[viewer.ID][card.ID]
			configuredHint := g.taskHint(card.ID)
			if viewer.Role == gm {
				hint = configuredHint
			}
			once := g.teamOnce(card.ID)
			taken := once && teamSlots[card.ID]
			release := 0
			if viewer.Role == gm {
				release = g.taskMinute(card.ID)
			}
			state.Tasks = append(state.Tasks, taskView{task: card, ReleaseMinute: release, TeamOnce: once, TeamTaken: taken, Published: g.Published[card.ID], Claimed: g.Claims[viewer.ID][card.ID],
				Eligible: !taken && !g.TaskBlocks[viewer.ID][card.ID], Expired: g.Expired[card.ID], HintAvailable: configuredHint != "", Hint: hint})
		}
	}
	seen := make(map[string]bool)
	for _, card := range catalog {
		if config, ok := g.TaskConfigs[card.ID]; ok {
			estimate := card.EstimatedMinutes
			card, _ = g.effectiveTask(card.ID, nil)
			if config.EstimatedMinutes == nil {
				card.EstimatedMinutes = estimate
			}
		}
		seen[card.ID] = true
		addTask(card)
	}
	var extra []string
	for id := range g.TaskConfigs {
		if !seen[id] {
			extra = append(extra, id)
		}
	}
	slices.Sort(extra)
	for _, id := range extra {
		card, _ := g.effectiveTask(id, nil)
		addTask(card)
	}
	if g.Expanded {
		state.RulesVersion = 2
	}
	for _, record := range g.Captures {
		if record.Status != "draft" && (viewer.Role == gm || viewer.ID == record.GhostID) {
			state.Captures = append(state.Captures, record)
		}
	}
	g.populateUpgrade(&state, viewer, now, evidence, submitted)
	return state
}

func (g *room) advance(now time.Time) bool {
	if g.HistoryExpiresAt != nil && !now.Before(*g.HistoryExpiresAt) {
		g.deleteHistory = true
		g.HistoryExpiresAt = nil
		g.LocationHistoryCount = 0
		return true
	}
	if g.Status == paused {
		// Pre-0.2.10 saved rooms have no pause timestamp. Freeze from the
		// first read, discard stale coordinates and never infer history consent.
		if g.PausedAt != nil {
			return false
		}
		g.PausedAt = &now
		g.HistorySince, g.LastPublicPoint = nil, nil
		g.LiveWindowSince, g.LiveParticipation, g.SkipWindow, g.Positions = nil, nil, nil, nil
		g.LocationSharing.PublicActive = false
		return true
	}
	if g.Status == active && !now.Before(*g.Deadline) {
		g.finishedAt = g.Deadline
		g.sealHistory(*g.Deadline)
		g.stopClock()
		return true
	}
	locationChanged := g.advanceLiveWindow(now)
	released := g.releaseTasks(now)
	planChanged := g.advancePlan(now)
	for id, end := range g.StayUntil {
		if !end.After(now) {
			delete(g.StayUntil, id)
			locationChanged = true
		}
	}
	positionsChanged := g.purgeExpiredPositions(now)
	return g.advanceTasksAndZones(now) || released || planChanged || locationChanged || positionsChanged
}

func (g *room) stopClock() {
	g.Plan = nil
	g.closeTaskAndPurchaseReviews()
	g.Deadline = nil
	g.PausedFor = 0
	g.clearLocationData()
	for _, report := range g.Captures {
		if report.Status == pending {
			g.Status = settling
			return
		}
	}
	g.finishByScore()
}

func (g *room) finishByScore() {
	g.Status = ended
	total := g.tally()
	winner := "tie"
	switch {
	case total.Human > total.Ghost:
		winner = human
	case total.Ghost > total.Human:
		winner = ghost
	}
	g.Result = &result{Reason: "score", Winner: winner}
}

func (g *room) control(action string, now time.Time) error {
	switch action {
	case "start":
		if g.Status != waiting {
			return wrongPhase()
		}
		var roster []*player
		for index := range g.Players {
			if g.Players[index].Active {
				roster = append(roster, &g.Players[index])
			}
		}
		if len(roster) <= g.GhostCount {
			return failure(409, "not_enough_players", "开赛至少需要一名鬼和一名人类。")
		}
		for index := len(roster) - 1; index > 0; index-- {
			pick, err := rand.Int(rand.Reader, big.NewInt(int64(index+1)))
			if err != nil {
				return err
			}
			other := int(pick.Int64())
			roster[index], roster[other] = roster[other], roster[index]
		}
		for index, member := range roster {
			member.Role = human
			if index < g.GhostCount {
				member.Role = ghost
			}
		}
		g.Ready = nil
		g.beginClock(now, time.Duration(g.DurationMinutes)*time.Minute)
		for id, cfg := range g.TaskConfigs {
			if g.Published[id] && !g.Expired[id] && cfg.DurationMinutes > 0 && cfg.EndsAt == nil {
				g.startTaskTimer(id, now)
			}
		}
	case "pause":
		if g.Status != active {
			return wrongPhase()
		}
		g.PausedFor = g.remaining(now)
		g.PausedAt = &now
		g.finishLiveWindow(now)
		g.Positions = nil
		if g.LocationSharing.PublicationMode == "manual" {
			g.LocationSharing.PublicActive = false
		}
		if g.LocationSharing.PublicationMode == "timetable" {
			g.ConsumedThrough = int(g.elapsed(now) / time.Minute)
		}
		g.Deadline = nil
		g.Status = paused
	case "resume":
		if g.Status != paused {
			return wrongPhase()
		}
		g.resumeTimers(now)
		g.ResumedAt = &now
		g.beginClock(now, g.PausedFor)
		g.PausedFor = 0
	case "end":
		if g.Status != active && g.Status != paused {
			return wrongPhase()
		}
		g.sealHistory(now)
		g.stopClock()
	default:
		return invalid("未知比赛操作。")
	}
	if action != "end" {
		g.advanceLiveWindow(now)
	}
	return nil
}

func (g *room) beginClock(now time.Time, duration time.Duration) {
	deadline := now.Add(duration)
	g.Status = active
	g.Deadline = &deadline
}

func (g *room) join(id, nickname string) error {
	if g.Status != waiting {
		return wrongPhase()
	}
	count := 0
	for _, member := range g.Players {
		if !member.Active {
			continue
		}
		if member.Nickname == nickname {
			return failure(409, "nickname_taken", "房间里已有这个昵称，请换一个。")
		}
		count++
	}
	if count >= 50 {
		return failure(409, "room_full", "房间人数已满。")
	}
	g.Players = append(g.Players, player{ID: id, Nickname: nickname, Role: unassigned, Active: true})
	return nil
}

func (g *room) claim(playerID, taskID string) error {
	if g.Status != active {
		return wrongPhase()
	}
	if !g.Published[taskID] || !g.eligible(playerID, taskID) {
		return missing()
	}
	if g.Expired[taskID] {
		return wrongPhase()
	}
	if g.Claims[playerID] == nil {
		g.Claims[playerID] = make(map[string]bool)
	}
	g.Claims[playerID][taskID] = true
	return nil
}

func (g *room) submit(playerID, taskID, id string) error {
	if g.Status != active {
		return wrongPhase()
	}
	if !g.Published[taskID] || !g.Claims[playerID][taskID] || g.Expired[taskID] || !g.eligible(playerID, taskID) {
		return failure(409, "unclaimed_task", "请先领取这张任务卡。")
	}
	for _, record := range g.Submissions {
		if record.PlayerID == playerID && record.TaskID == taskID && (record.Status == pending || record.Status == approved) {
			return failure(409, "already_submitted", "这张卡已有待审核或已通过的提交。")
		}
	}
	entry := submission{ID: id, TaskID: taskID, PlayerID: playerID, Status: pending}
	if g.teamOnce(taskID) {
		entry.Team = g.findPlayer(playerID).Role
	}
	g.Submissions = append(g.Submissions, entry)
	return nil
}

func (g *room) reviewSubmission(id, decision, note string, cards map[string]task) error {
	if g.Status != active && g.Status != paused {
		return wrongPhase()
	}
	index := slices.IndexFunc(g.Submissions, func(record submission) bool { return record.ID == id })
	if index < 0 {
		return missing()
	}
	record := &g.Submissions[index]
	if record.Status != pending {
		return failure(409, "already_reviewed", "这份提交已审核。")
	}
	record.Note = note
	switch decision {
	case "approve":
		record.Status = approved
		card, _ := g.effectiveTask(record.TaskID, cards)
		g.changeScore("score-"+id, record.PlayerID, card.Points, "任务奖励："+card.Title)
		if card.RewardCardID != "" {
			g.grantCard(record.PlayerID, card.RewardCardID, 1)
		}
		g.cancelTaskPenalty(record.PlayerID, record.TaskID)
	case "reject":
		record.Status = rejected
	default:
		return invalid("请选择通过或驳回。")
	}
	if entry, ok := g.Reviews[id]; ok {
		entry.Status = record.Status
		entry.Note = record.Note
		g.addReview(entry)
	}
	return nil
}

func (g *room) report(id string, sender player, targetID string) error {
	if sender.Role != ghost {
		return failure(403, "forbidden", "仅鬼阵营可上报抓人。")
	}
	if g.Status != active {
		return wrongPhase()
	}
	target := g.findPlayer(targetID)
	if target == nil || !target.Active || target.Role != human {
		return invalid("请选择仍在参赛的人类玩家。")
	}
	for _, record := range g.Captures {
		if record.GhostID == sender.ID && record.TargetID == targetID && record.Status == pending {
			return failure(409, "capture_pending", "这位玩家已有一条由你发起的待核查报告。")
		}
	}
	g.Captures = append(g.Captures, capture{ID: id, GhostID: sender.ID, TargetID: targetID, Status: pending})
	return nil
}

func (g *room) reviewCapture(id, decision, note string) error {
	if g.Status != active && g.Status != paused && g.Status != settling {
		return wrongPhase()
	}
	index := slices.IndexFunc(g.Captures, func(report capture) bool { return report.ID == id })
	if index < 0 {
		return missing()
	}
	record := &g.Captures[index]
	if record.Status != pending {
		return failure(409, "already_reviewed", "这条抓人报告已处理。")
	}
	record.Note = note
	switch decision {
	case "confirm":
		record.Status = confirmed
		for index := range g.Captures {
			if g.Captures[index].Status == pending {
				g.Captures[index].Status = closed
			}
		}
		g.Status = ended
		g.Deadline = nil
		g.PausedFor = 0
		g.Result = &result{Reason: "capture", Winner: ghost, CaptureID: id}
	case "reject":
		record.Status = rejected
		if g.Status == settling {
			g.stopClock()
		}
	default:
		return invalid("请选择确认或驳回。")
	}
	for _, capture := range g.Captures {
		if entry, ok := g.Reviews[capture.ID]; ok {
			entry.Status = capture.Status
			entry.Note = capture.Note
			g.addReview(entry)
		}
	}
	return nil
}

func (g *room) closeTaskAndPurchaseReviews() {
	for i, record := range g.Submissions {
		if record.Status == pending {
			g.Submissions[i].Status = closed
		}
	}
	for id, record := range g.Reviews {
		if (record.Kind == "task" || record.Kind == "purchase" || record.Kind == "redeem") && record.Status == pending {
			record.Status = closed
			record.Note = "赛程结束，未完成审核。"
			g.Reviews[id] = record
		}
	}
}
