package main

import (
	"math"
	"net/http"
	"slices"
	"time"

	"github.com/jackc/pgx/v5"
)

type locationSettings struct {
	ExpectedPlanVersion string     `json:"expectedPlanVersion,omitempty"`
	ScheduleMinutes     []int      `json:"scheduleMinutes"`
	AudienceRule        string     `json:"audienceRule,omitempty"`
	RetainLastPoint     *bool      `json:"retainLastPoint,omitempty"`
	NextInSeconds       *int       `json:"nextInSeconds,omitempty"`
	SharingDisabled     *bool      `json:"sharingDisabled,omitempty"`
	Enabled             bool       `json:"enabled"`
	IntervalMinutes     int        `json:"intervalMinutes"`
	PublicationMode     string     `json:"publicationMode,omitempty"`
	PublicActive        bool       `json:"publicActive"`
	LiveTracking        bool       `json:"liveTracking,omitempty"`
	StartsAt            *time.Time `json:"startsAt,omitempty"`
	EndsAt              *time.Time `json:"endsAt,omitempty"`
	ParticipantIDs      *[]string  `json:"participantIds,omitempty"`
	AllPlayers          bool       `json:"allPlayers,omitempty"`
}

type locationConsent struct {
	HistoryConsent *bool  `json:"historyConsent,omitempty"`
	WindowID       string `json:"windowId,omitempty"`
	Enabled        bool   `json:"enabled"`
	Scope          string `json:"scope,omitempty"`
}

type position struct {
	PlayerID  string    `json:"playerId"`
	Nickname  string    `json:"nickname"`
	Latitude  float64   `json:"latitude"`
	Longitude float64   `json:"longitude"`
	Accuracy  float64   `json:"accuracy"`
	UpdatedAt time.Time `json:"updatedAt"`
	Mode      string    `json:"mode,omitempty"`
}

type locationInput struct {
	WindowID  string     `json:"windowId,omitempty"`
	Latitude  *float64   `json:"latitude"`
	Longitude *float64   `json:"longitude"`
	Accuracy  *float64   `json:"accuracy"`
	SampledAt *time.Time `json:"sampledAt,omitempty"`
	Mode      string     `json:"mode"`
}

type zoneRule struct {
	Latitude        float64 `json:"latitude"`
	Longitude       float64 `json:"longitude"`
	RadiusMeters    int     `json:"radiusMeters"`
	DurationMinutes int     `json:"durationMinutes"`
	Effect          string  `json:"effect"`
	Points          int     `json:"points,omitempty"`
	CardID          string  `json:"cardId,omitempty"`
}

type zonePenalty struct {
	zoneRule
	ID       string    `json:"id"`
	TaskID   string    `json:"taskId"`
	PlayerID string    `json:"playerId"`
	Status   string    `json:"status"`
	StartsAt time.Time `json:"startsAt"`
	EndsAt   time.Time `json:"endsAt"`
}

// Sampling metadata is serialized separately from the viewer-facing projection.
type zoneSample struct {
	ContinuousFrom time.Time
	OutsideSince   time.Time
	LastSample     time.Time
}

func validCoordinate(lat, lon float64) bool {
	return lat >= -90 && lat <= 90 && lon >= -180 && lon <= 180
}

func (z zoneRule) validate(g *room) error {
	if !validCoordinate(z.Latitude, z.Longitude) || z.RadiusMeters < 20 || z.RadiusMeters > 20000 ||
		z.DurationMinutes < 1 || z.DurationMinutes > 120 {
		return invalid("检查区域坐标、20 至 20000 米半径和 1 至 120 分钟的限制时长。")
	}
	switch z.Effect {
	case "deductPoints", "grantOpponentPoints":
		if z.Points < 1 || z.Points > 10000 {
			return invalid("请选择 1 至 10000 的分数。")
		}
	case "deductCard", "grantOpponentCard":
		if _, ok := g.Shop[z.CardID]; !ok {
			return invalid("请选择已保存的卡片。")
		}
	default:
		return invalid("请选择越界后的处理方式。")
	}
	return nil
}

func (g *room) startPenalty(taskID, playerID string, rule zoneRule, now time.Time) {
	p := g.findPlayer(playerID)
	if p == nil || !p.Active || !g.eligible(playerID, taskID) {
		return
	}
	id := taskID + "-" + playerID
	if _, ok := g.Penalties[id]; ok {
		return
	}
	if slices.ContainsFunc(g.Submissions, func(r submission) bool {
		return r.TaskID == taskID && r.PlayerID == playerID && (r.Status == approved || r.Status == pending)
	}) {
		return
	}
	if g.Penalties == nil {
		g.Penalties = make(map[string]zonePenalty)
	}
	g.Penalties[id] = zonePenalty{zoneRule: rule, ID: id, TaskID: taskID, PlayerID: playerID, Status: active, StartsAt: now, EndsAt: now.Add(time.Duration(rule.DurationMinutes) * time.Minute)}
}

func (g *room) advanceTasksAndZones(now time.Time) bool {
	if g.Status != waiting && g.Status != active && g.Status != paused {
		return false
	}
	var changed bool
	for id, c := range g.TaskConfigs {
		if c.EndsAt == nil || now.Before(*c.EndsAt) || !g.Published[id] || g.Expired[id] {
			continue
		}
		if g.Expired == nil {
			g.Expired = make(map[string]bool)
		}
		g.Expired[id] = true
		changed = true
		if c.Penalty != nil && g.Status != waiting {
			for _, p := range g.Players {
				if g.Claims[p.ID][id] {
					g.startPenalty(id, p.ID, *c.Penalty, *c.EndsAt)
				}
			}
		}
	}
	for id, p := range g.Penalties {
		if p.Status == active && !now.Before(p.EndsAt) {
			tracking := g.ZoneSamples[id]
			if tracking.ContinuousFrom.IsZero() || tracking.ContinuousFrom.Sub(p.StartsAt) > 20*time.Second ||
				p.EndsAt.Sub(tracking.LastSample) > 20*time.Second {
				p.Status = "unverified"
			} else {
				p.Status = "complete"
			}
			g.Penalties[id] = p
			g.clearPenaltyConsent(p.PlayerID)
			delete(g.ZoneSamples, id)
			changed = true
		}
	}
	return changed
}

func (g *room) nextDeadline() *time.Time {
	if g.Status == ended || g.Status == settling {
		return g.HistoryExpiresAt
	}
	if g.Status == paused {
		return nil
	}
	date := g.Deadline
	choose := func(candidate *time.Time) {
		if candidate != nil && (date == nil || candidate.Before(*date)) {
			date = candidate
		}
	}
	for _, end := range g.StayUntil {
		choose(&end)
	}
	for _, pos := range g.Positions {
		expires := g.positionExpiry(pos)
		choose(&expires)
	}
	if configurable(g) {
		if s := g.LocationSharing; (g.Status == active || g.Status == paused) &&
			s.Enabled && (s.PublicationMode == "automatic" || s.PublicationMode == "rounds" || s.PublicationMode == "timetable") && s.StartsAt != nil {
			if g.LiveWindowSince == nil {
				// Once the end has been processed, no scheduled boundary remains.
				if !g.LiveWindowFinished {
					choose(s.StartsAt)
				}
			} else {
				choose(s.EndsAt)
			}
		}
		if g.Status == active && g.Deadline != nil {
			for _, e := range g.Plan {
				at := g.releaseAt(e.Minute)
				choose(&at)
			}
		}
		for id, t := range g.TaskConfigs {
			if g.Published[id] && !g.Expired[id] {
				choose(t.EndsAt)
			} else if g.Status == active && g.Deadline != nil && !g.Expired[id] && t.ReleaseMinute != nil && *t.ReleaseMinute > 0 {
				at := g.releaseAt(*t.ReleaseMinute)
				choose(&at)
			}
		}
		for _, p := range g.Penalties {
			if p.Status == active {
				choose(&p.EndsAt)
			}
		}
	}
	return date
}

func (g *room) cancelTaskPenalty(playerID, taskID string) {
	id := taskID + "-" + playerID
	if p, ok := g.Penalties[id]; ok && p.Status == active {
		p.Status = "cancelled"
		g.Penalties[id] = p
		g.clearPenaltyConsent(p.PlayerID)
		delete(g.ZoneSamples, id)
	}
}

func (s locationSettings) disabled() bool {
	return s.SharingDisabled != nil && *s.SharingDisabled
}

func (g *room) windowID() string {
	if g.LiveWindowSince == nil {
		return ""
	}
	return g.LiveWindowSince.UTC().Format(time.RFC3339Nano)
}

func setLocationSharing(_ *http.Request, _ pgx.Tx, g *room, _ player, now time.Time, in locationSettings) error {
	if !configurable(g) {
		return wrongPhase()
	}
	if in.ExpectedPlanVersion != "" && in.ExpectedPlanVersion != g.planVersion() {
		return failure(409, "plan_changed", "比赛计划已变，请重新打开并确认最新安排。")
	}
	in.ExpectedPlanVersion = ""
	// Old GM clients cannot silently turn a closed room's location service back on.
	if in.SharingDisabled == nil {
		in.SharingDisabled = g.LocationSharing.SharingDisabled
	}
	if in.disabled() && in.Enabled {
		return invalid("请先在新版主持台开启房间位置回传。")
	}
	if in.IntervalMinutes < 1 || in.IntervalMinutes > 60 {
		return invalid("共享间隔需为 1 至 60 分钟。")
	}
	if err := g.validateLocationPlan(&in); err != nil {
		return err
	}
	switch in.PublicationMode {
	case "", "manual", "automatic", "timetable":
	case "rounds":
		switch in.IntervalMinutes {
		case 5, 10, 20, 30:
		default:
			return invalid("分轮共享可选 5、10、20 或 30 分钟。")
		}
	default:
		return invalid("请选择手动、自动、分轮或按时刻表公开。")
	}
	if g.LocationSharing.PublicationMode != "" && in.PublicationMode == "" {
		return invalid("请使用新版主持台调整实时共享设置。")
	}
	if !in.Enabled || in.PublicationMode != "manual" {
		in.PublicActive = false
	}
	if in.StartsAt != nil || in.EndsAt != nil {
		if in.PublicationMode != "automatic" || in.StartsAt == nil || in.EndsAt == nil || !in.EndsAt.After(*in.StartsAt) {
			return invalid("请填写有效的自动共享开始和结束时间。")
		}
	}
	if in.AllPlayers {
		in.ParticipantIDs = nil
	} else if in.ParticipantIDs == nil {
		in.ParticipantIDs = g.LocationSharing.ParticipantIDs
	} else {
		ids := *in.ParticipantIDs
		if ids == nil {
			in.ParticipantIDs = nil
		} else {
			if len(ids) > 50 {
				return invalid("共享名单最多选择 50 名玩家。")
			}
			slices.Sort(ids)
			ids = slices.Compact(ids)
			for _, id := range ids {
				if member := g.findPlayer(id); member == nil || !member.Active {
					// An already selected player may leave while the settings are open.
					if g.LocationSharing.ParticipantIDs == nil || !slices.Contains(*g.LocationSharing.ParticipantIDs, id) {
						return invalid("共享名单包含当前房间之外的玩家。")
					}
				}
			}
			in.ParticipantIDs = &ids
		}
	}
	in.AllPlayers = false
	if in.PublicationMode == "timetable" && g.Status == paused {
		g.ConsumedThrough = int(g.elapsed(now) / time.Minute)
	}
	if in.disabled() {
		g.finishLiveWindow(now)
		in.ScheduleMinutes = nil
		in.StartsAt, in.EndsAt = nil, nil
		in.PublicationMode = "manual"
		g.LiveAutoConsent = nil
		g.LiveParticipation = nil
		g.Positions = nil
	}
	previousIDs := g.LocationSharing.ParticipantIDs
	old := g.LocationSharing
	if in.Enabled && old.Enabled && in.PublicationMode == "rounds" && old.PublicationMode == "rounds" && old.IntervalMinutes == in.IntervalMinutes {
		in.StartsAt, in.EndsAt = old.StartsAt, old.EndsAt
	}
	g.LocationSharing = in
	for key, e := range g.Plan {
		if e.Kind == "location" && !slices.Contains(in.ScheduleMinutes, e.Minute) {
			delete(g.Plan, key)
		}
	}
	if len(g.Plan) == 0 {
		g.Plan = nil
	}
	for _, p := range g.Players {
		wasEligible := previousIDs == nil || slices.Contains(*previousIDs, p.ID)
		if wasEligible != g.liveEligible(p.ID) {
			g.beginSamplePeriod(p.ID, now)
			g.forgetCurrentPoint(p.ID)
			// An explicit opt-out must survive removal and re-addition in this window.
			if g.LiveParticipation[p.ID] {
				delete(g.LiveParticipation, p.ID)
			}
			if !wasEligible && g.LiveWindowSince != nil && g.liveWindowOpen(now) {
				g.beginExemption(p.ID)
			}
			if g.Positions[p.ID].Mode == "live" {
				delete(g.Positions, p.ID)
			}
		}
	}
	g.LiveWindowFinished = false
	g.advanceLiveWindow(now)
	if !in.Enabled {
		g.PublicLocationConsent = nil
		for id, pos := range g.Positions {
			if pos.Mode == "" || pos.Mode == "auto" || pos.Mode == "once" {
				delete(g.Positions, id)
			}
		}
		g.LocationConsent = nil
	}
	return nil
}

func setLocationConsent(_ *http.Request, _ pgx.Tx, g *room, viewer player, now time.Time, in locationConsent) error {
	if !configurable(g) {
		return wrongPhase()
	}
	if g.LocationSharing.disabled() && in.Enabled && in.Scope != "penalty" {
		return failure(409, "location_disabled", "主持人已关闭本局位置共享。")
	}
	switch in.Scope {
	case "liveAuto", "liveJoin", "liveStop", "liveHistory":
		return g.setLiveConsent(viewer, now, in)
	}
	if viewer.Role == gm {
		return failure(403, "forbidden", "主持人只能调整自己的实时共享。")
	}
	if in.Scope == "penalty" {
		if !in.Enabled {
			delete(g.PenaltyLocationConsent, viewer.ID)
			for id, p := range g.Penalties {
				if p.PlayerID == viewer.ID {
					delete(g.ZoneSamples, id)
				}
			}
			return nil
		}
		hasPenalty := false
		for _, p := range g.Penalties {
			if p.PlayerID == viewer.ID && p.Status == active {
				hasPenalty = true
				break
			}
		}
		if !hasPenalty {
			return missing()
		}
		if g.PenaltyLocationConsent == nil {
			g.PenaltyLocationConsent = make(map[string]bool)
		}
		g.PenaltyLocationConsent[viewer.ID] = true
		return nil
	}
	if in.Scope == "public" {
		if !in.Enabled {
			delete(g.PublicLocationConsent, viewer.ID)
			return nil
		}
		if !g.LocationSharing.Enabled || g.LocationSharing.PublicationMode == "" ||
			(g.Status != active && g.Status != paused) {
			return wrongPhase()
		}
		if g.PublicLocationConsent == nil {
			g.PublicLocationConsent = make(map[string]bool)
		}
		g.PublicLocationConsent[viewer.ID] = true
		return nil
	}
	if in.Scope != "" && in.Scope != "auto" {
		return invalid("未知位置授权方式。")
	}
	if in.Enabled && !g.LocationSharing.Enabled {
		return wrongPhase()
	}
	if !in.Enabled {
		delete(g.LocationConsent, viewer.ID)
		delete(g.PublicLocationConsent, viewer.ID)
		delete(g.Positions, viewer.ID)
		return nil
	}
	if g.LocationConsent == nil {
		g.LocationConsent = make(map[string]bool)
	}
	g.LocationConsent[viewer.ID] = true
	return nil
}

type positionReceipt struct {
	OK       bool `json:"ok"`
	Accepted bool `json:"accepted"`
}

func (a *api) receiveLocation(w http.ResponseWriter, r *http.Request) {
	code, err := a.roomCode(r)
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	input, key, err := readJSON[locationInput](w, r, a.playerKey)
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	ctx := r.Context()
	value, err := a.store.withRoom(ctx, code, func(tx pgx.Tx, g *room, now time.Time) (any, bool, error) {
		p, err := a.viewer(ctx, tx, g, bearer(r))
		if err != nil {
			return nil, false, err
		}
		if !p.Active {
			return nil, false, unauthorized()
		}
		before := g.Positions[p.ID]
		if input.Mode == "live" || input.Mode == "background" {
			if err := savePosition(r, tx, g, p, now, input); err != nil {
				return nil, false, err
			}
			changed := !g.Positions[p.ID].UpdatedAt.Equal(before.UpdatedAt)
			g.liveUpdate = changed && input.Mode == "live"
			if changed && input.Mode == "background" && (before.UpdatedAt.IsZero() || before.Mode == "background") {
				g.privateUpdate = p.ID
			}
			return positionReceipt{OK: true, Accepted: changed}, changed, nil
		}
		if input.Mode != "penalty" {
			previous, err := replay[acknowledgement](ctx, tx, code, p.ID, key)
			if previous != nil || err != nil {
				return previous, false, err
			}
			if input.Mode == "auto" && !before.UpdatedAt.IsZero() && now.Sub(before.UpdatedAt) < time.Duration(max(1, g.LocationSharing.IntervalMinutes))*time.Minute-5*time.Second {
				return acknowledgement{OK: true}, false, nil
			}
		}
		violations := 0
		if input.Mode == "penalty" {
			for _, penalty := range g.Penalties {
				if penalty.PlayerID == p.ID && penalty.Status == "violated" {
					violations++
				}
			}
		}
		if err := savePosition(r, tx, g, p, now, input); err != nil {
			return nil, false, err
		}
		answer := acknowledgement{OK: true}
		if input.Mode == "penalty" {
			after := 0
			for _, penalty := range g.Penalties {
				if penalty.PlayerID == p.ID && penalty.Status == "violated" {
					after++
				}
			}
			if after != violations {
				return answer, true, nil
			}
			// Private samples persist without invalidating all other player snapshots.
			return answer, false, persistRoom(ctx, tx, g)
		}
		err = remember(ctx, tx, code, p.ID, key, answer)
		return answer, !g.Positions[p.ID].UpdatedAt.Equal(before.UpdatedAt), err
	})
	respond(w, r, value, err)
}

func savePosition(_ *http.Request, _ pgx.Tx, g *room, viewer player, now time.Time, in locationInput) error {
	if g.Status != active || g.PausedAt != nil {
		return wrongPhase()
	}
	if in.Mode != "penalty" && g.LocationSharing.disabled() {
		return failure(409, "location_disabled", "主持人已关闭本局位置共享。")
	}
	if in.Latitude == nil || in.Longitude == nil || in.Accuracy == nil || !validCoordinate(*in.Latitude, *in.Longitude) || *in.Accuracy < 0 || *in.Accuracy > 5000 {
		return invalid("定位坐标或精度有误。")
	}
	stamp := now
	if in.SampledAt != nil {
		if now.Sub(*in.SampledAt) > 20*time.Second || in.SampledAt.After(now.Add(5*time.Second)) {
			return invalid("定位已过期，请重新定位。")
		}
		stamp = *in.SampledAt
	}
	if g.ResumedAt != nil && stamp.Before(*g.ResumedAt) {
		if in.Mode == "live" || in.Mode == "background" {
			return nil // accepted=false, the client keeps its previous acknowledgement.
		}
		return invalid("请使用恢复比赛后重新采集的位置。")
	}
	if g.SkipWindow[viewer.ID] && in.Mode != "penalty" {
		return nil
	}
	switch in.Mode {
	case "live", "background":
		if in.SampledAt == nil {
			return invalid("实时位置需要采样时间。")
		}
		if stamp.Before(g.SampleSince[viewer.ID]) {
			return nil
		}
		if in.Mode == "live" {
			if (in.WindowID != "" || g.LocationSharing.PublicationMode == "timetable") && in.WindowID != g.windowID() {
				return failure(409, "window_changed", "该定位来自其他轮次，请刷新后重试。")
			}
			if !g.liveJoined(viewer.ID, now) || g.LiveWindowSince == nil || stamp.Before(*g.LiveWindowSince) {
				return wrongPhase()
			}
		} else if viewer.Role == gm || !g.LiveAutoConsent[viewer.ID] || g.liveJoined(viewer.ID, now) {
			return wrongPhase()
		}
		previous := g.Positions[viewer.ID]
		interval := 30 * time.Second
		if in.Mode == "live" {
			interval = 5 * time.Second
		}
		if previous.Mode == in.Mode && stamp.Sub(previous.UpdatedAt) < interval-time.Second {
			return nil
		}
	case "auto", "once":
		if !g.LocationSharing.Enabled {
			return wrongPhase()
		}
		if in.Mode == "auto" && viewer.Role != gm && !g.LocationConsent[viewer.ID] {
			return failure(403, "location_consent_required", "请先在位置共享页面开启自动共享。")
		}
	case "penalty":
		if !g.PenaltyLocationConsent[viewer.ID] {
			return failure(403, "location_consent_required", "请开启本次区域判定定位。")
		}
		if viewer.Role == gm || g.Status != active || in.SampledAt == nil || stamp.After(now) {
			return wrongPhase()
		}
		found := false
		for id, p := range g.Penalties {
			if p.PlayerID != viewer.ID || p.Status != active || stamp.Before(p.StartsAt) {
				continue
			}
			found = true
			g.measureZone(id, p, stamp, *in.Latitude, *in.Longitude, *in.Accuracy)
		}
		if !found {
			return missing()
		}
		return nil
	default:
		return invalid("未知定位共享方式。")
	}
	if stamp.After(g.Positions[viewer.ID].UpdatedAt) {
		if g.Positions == nil {
			g.Positions = make(map[string]position)
		}
		g.Positions[viewer.ID] = position{viewer.ID, viewer.Nickname, *in.Latitude, *in.Longitude, *in.Accuracy, stamp, in.Mode}
		if in.Mode == "live" && g.mayRetainPoint(viewer.ID, stamp) {
			if g.LastPublicPoint == nil {
				g.LastPublicPoint = make(map[string]position)
			}
			g.LastPublicPoint[viewer.ID] = g.Positions[viewer.ID]
		}
	}
	return nil
}

func (g *room) measureZone(id string, p zonePenalty, stamp time.Time, lat, lon, accuracy float64) {
	sample := g.ZoneSamples[id]
	if !stamp.After(sample.LastSample) {
		return
	}
	if g.ZoneSamples == nil {
		g.ZoneSamples = make(map[string]zoneSample)
	}
	distance := distanceMeters(lat, lon, p.Latitude, p.Longitude)
	if accuracy > 30 {
		sample.ContinuousFrom = time.Time{}
	} else if sample.ContinuousFrom.IsZero() || stamp.Sub(sample.LastSample) > 20*time.Second {
		sample.ContinuousFrom = stamp
	}
	if stamp.Sub(sample.LastSample) > 20*time.Second || accuracy > 30 || distance-accuracy <= float64(p.RadiusMeters)+50 {
		sample.OutsideSince = time.Time{}
	}
	if accuracy <= 30 && distance-accuracy > float64(p.RadiusMeters)+50 {
		if sample.OutsideSince.IsZero() {
			sample.OutsideSince = stamp
		}
		if stamp.Sub(sample.OutsideSince) > 30*time.Second {
			p.Status = "violated"
			g.Penalties[id] = p
			g.clearPenaltyConsent(p.PlayerID)
			g.applyZoneEffect(p)
			delete(g.ZoneSamples, id)
			return
		}
	}
	if accuracy > 30 {
		sample.LastSample = time.Time{}
	} else {
		sample.LastSample = stamp
	}
	g.ZoneSamples[id] = sample
}

func distanceMeters(lat1, lon1, lat2, lon2 float64) float64 {
	const rad = math.Pi / 180
	a := math.Pow(math.Sin((lat2-lat1)*rad/2), 2) + math.Cos(lat1*rad)*math.Cos(lat2*rad)*math.Pow(math.Sin((lon2-lon1)*rad/2), 2)
	return 12742000 * math.Asin(math.Sqrt(min(1, a)))
}

func (g *room) applyZoneEffect(p zonePenalty) {
	switch p.Effect {
	case "deductPoints":
		g.changeScore("zone-"+p.ID, p.PlayerID, -p.Points, "区域限制越界")
	case "deductCard":
		g.grantCard(p.PlayerID, p.CardID, -1)
	case "grantOpponentPoints", "grantOpponentCard":
		// Credit the opposing team through one active member, without multiplying the reward by team size.
		for _, member := range g.Players {
			if !member.Active || member.Role == g.findPlayer(p.PlayerID).Role {
				continue
			}
			if p.Effect == "grantOpponentPoints" {
				g.changeScore("zone-"+p.ID, member.ID, p.Points, "对方未遵守区域限制")
			} else {
				g.grantCard(member.ID, p.CardID, 1)
			}
			break
		}
	}
}

func (g *room) liveWindowOpen(now time.Time) bool {
	s := g.LocationSharing
	if s.disabled() || !s.Enabled || g.PausedAt != nil || g.Status != active {
		return false
	}
	switch s.PublicationMode {
	case "rounds":
		return g.Status == active && s.StartsAt != nil && s.EndsAt != nil && !now.Before(*s.StartsAt) && now.Before(*s.EndsAt)
	case "manual", "timetable":
		return s.PublicActive
	case "automatic":
		return (s.StartsAt == nil || !now.Before(*s.StartsAt)) &&
			(s.EndsAt == nil || now.Before(*s.EndsAt))
	default:
		return false
	}
}

// Keep the cadence anchored to the first round, even after a late wake-up.
// Never replay missed windows or charge a card for a round nobody saw.
func (g *room) advanceRounds(now time.Time) bool {
	s := &g.LocationSharing
	if s.PublicationMode != "rounds" || !s.Enabled {
		return false
	}
	if g.Status != active {
		changed := s.StartsAt != nil || s.EndsAt != nil
		s.StartsAt, s.EndsAt = nil, nil
		return changed
	}
	interval := time.Duration(max(5, s.IntervalMinutes)) * time.Minute
	start := now.Add(interval)
	if s.StartsAt != nil && s.EndsAt != nil {
		if now.Before(*s.EndsAt) {
			return false
		}
		start = s.StartsAt.Add((now.Sub(*s.EndsAt)/interval + 1) * interval)
		g.finishLiveWindow(*s.EndsAt)
	}
	end := start.Add(time.Minute)
	s.StartsAt, s.EndsAt = &start, &end
	return true
}

func (g *room) advanceLiveWindow(now time.Time) bool {
	rolled := g.advanceRounds(now) || g.advanceTimetable(now)
	finished := g.LocationSharing.EndsAt != nil && !now.Before(*g.LocationSharing.EndsAt)
	changed := rolled || finished != g.LiveWindowFinished
	g.LiveWindowFinished = finished
	if g.liveWindowOpen(now) {
		if g.LiveWindowSince != nil {
			return changed
		}
		g.LiveWindowSince = &now
		for id := range g.SkipNext {
			p := g.findPlayer(id)
			if p == nil || !p.Active || !g.liveEligible(id) {
				continue
			}
			g.beginExemption(id)
		}
		return true
	}
	if g.LiveWindowSince == nil {
		return changed
	}
	g.finishLiveWindow(now)
	return true
}

func (g *room) beginExemption(id string) {
	// A card played during this round is reserved for the next one.
	stamp, ok := g.SkipNext[id]
	if !ok || stamp.After(*g.LiveWindowSince) {
		return
	}
	if g.SkipWindow == nil {
		g.SkipWindow = map[string]bool{}
	}
	g.SkipWindow[id] = true
	delete(g.SkipNext, id)
	delete(g.Positions, id)
}

func (g *room) liveJoined(id string, now time.Time) bool {
	if g.SkipWindow[id] || !g.liveWindowOpen(now) || !g.liveEligible(id) {
		return false
	}
	if joined, decided := g.LiveParticipation[id]; decided {
		return joined
	}
	return g.LiveAutoConsent[id]
}

func (g *room) liveEligible(id string) bool {
	ids := g.LocationSharing.ParticipantIDs
	return id == gm || ids == nil || slices.Contains(*ids, id)
}

// Fence delayed fixes captured before consent, including a rejoin in the same window.
func (g *room) beginSamplePeriod(id string, now time.Time) {
	if g.SampleSince == nil {
		g.SampleSince = make(map[string]time.Time)
	}
	g.SampleSince[id] = now
}

func (g *room) setLiveConsent(viewer player, now time.Time, in locationConsent) error {
	id := viewer.ID
	switch in.Scope {
	case "liveHistory":
		// Changing retention is never permission to join or rejoin a round.
		if in.WindowID == "" || in.WindowID != g.windowID() || !g.liveJoined(id, now) {
			return failure(409, "window_changed", "你已退出或本轮已结束，不能更改回看授权。")
		}
		return g.setHistoryConsent(viewer, now, in.WindowID, in.Enabled)
	case "liveAuto":
		if viewer.Role == gm {
			return failure(403, "forbidden", "主持人可手动加入实时共享。")
		}
		if in.Enabled {
			if g.LiveAutoConsent == nil {
				g.LiveAutoConsent = make(map[string]bool)
			}
			if !g.LiveAutoConsent[id] && !g.liveJoined(id, now) {
				g.beginSamplePeriod(id, now)
			}
			g.LiveAutoConsent[id] = true
			// Enabling private updates must not undo a refusal in this window.
			if g.LiveParticipation[id] {
				delete(g.LiveParticipation, id)
			}
			delete(g.LocationConsent, id)
			delete(g.PublicLocationConsent, id)
			return nil
		}
		delete(g.LiveAutoConsent, id)
		if g.LiveParticipation[id] {
			return nil
		}
	case "liveJoin":
		if (in.WindowID != "" || g.LocationSharing.PublicationMode == "timetable") && in.WindowID != g.windowID() {
			if !in.Enabled {
				return nil
			}
			return failure(409, "window_changed", "这次共享已结束，请刷新后重新选择。")
		}
		if !g.liveWindowOpen(now) {
			if !in.Enabled {
				return nil
			}
			return wrongPhase()
		}
		if in.Enabled && g.SkipWindow[id] {
			return invalid("本轮已免共享。")
		}
		if in.Enabled && !g.liveEligible(id) {
			return failure(403, "location_not_selected", "主持人没有将你加入本次共享名单。")
		}
		if in.Enabled && in.HistoryConsent != nil {
			if err := g.setHistoryConsent(viewer, now, in.WindowID, *in.HistoryConsent); err != nil {
				return err
			}
			// Earlier clients reuse liveJoin for a history-only change.
			if g.liveJoined(id, now) {
				return nil
			}
		}
		if in.Enabled && !g.liveJoined(id, now) {
			g.beginSamplePeriod(id, now)
		}
		if g.LiveParticipation == nil {
			g.LiveParticipation = make(map[string]bool)
		}
		g.LiveParticipation[id] = in.Enabled
		if in.Enabled {
			return nil
		}
	case "liveStop":
		if in.Enabled {
			return invalid("停止共享时请关闭授权。")
		}
		delete(g.LiveAutoConsent, id)
		delete(g.LiveParticipation, id)
		delete(g.LocationConsent, id)
		delete(g.PublicLocationConsent, id)
	}
	g.forgetCurrentPoint(id)
	delete(g.Positions, id)
	return nil
}

func (g *room) setHistoryConsent(viewer player, now time.Time, window string, enabled bool) error {
	if !enabled {
		g.forgetCurrentPoint(viewer.ID)
		return nil
	}
	if window == "" || !g.LocationSharing.keepHistory() || viewer.Role == gm {
		return invalid("请在允许回看的当前轮次单独选择授权。")
	}
	if g.HistorySince == nil {
		g.HistorySince = make(map[string]time.Time)
	}
	if g.HistorySince[viewer.ID].IsZero() {
		g.HistorySince[viewer.ID] = now
	}
	return nil
}

func (g *room) clearLocationData() {
	g.PausedAt = nil
	g.ResumedAt = nil
	g.SampleSince = nil
	g.HistorySince, g.LastPublicPoint = nil, nil
	g.SkipWindow = nil
	g.SkipNext = nil
	g.StayUntil = nil
	g.Positions = nil
	g.ZoneSamples = nil
	g.LocationConsent = nil
	g.PublicLocationConsent = nil
	g.LiveAutoConsent = nil
	g.LiveParticipation = nil
	g.LiveWindowSince = nil
	g.PenaltyLocationConsent = nil
}

func (g *room) positionExpiry(pos position) time.Time {
	if pos.Mode == "live" {
		return pos.UpdatedAt.Add(20 * time.Second)
	}
	if pos.Mode == "background" {
		return pos.UpdatedAt.Add(90 * time.Second)
	}
	return pos.UpdatedAt.Add(time.Duration(max(1, g.LocationSharing.IntervalMinutes)+2) * time.Minute)
}

func (g *room) purgeExpiredPositions(now time.Time) bool {
	changed := false
	for id, pos := range g.Positions {
		if !now.Before(g.positionExpiry(pos)) {
			delete(g.Positions, id)
			changed = true
		}
	}
	return changed
}

func (g *room) populateLocation(state *snapshot, viewer player, now time.Time) {
	state.LocationSharing = g.LocationSharing
	disabled := g.LocationSharing.disabled()
	state.LocationSharing.SharingDisabled = &disabled
	state.LocationSharing.LiveTracking = true
	if g.liveWindowOpen(now) {
		state.LiveWindowID = g.windowID()
	}
	state.LocationSharing.PublicActive = g.liveWindowOpen(now)
	g.projectSchedule(state, viewer, now)
	if viewer.Role != gm {
		state.LocationSharing.ParticipantIDs = nil
	}
	if state.LocationSharing.IntervalMinutes == 0 {
		state.LocationSharing.IntervalMinutes = 1
	}
	if g.Status == ended || g.Status == settling {
		return
	}
	state.LocationConsent = g.LocationConsent[viewer.ID]
	state.LiveAutoConsent = g.LiveAutoConsent[viewer.ID]
	state.LiveLocationJoined = g.liveJoined(viewer.ID, now)
	state.LiveLocationEligible = g.liveEligible(viewer.ID)
	state.PublicLocationConsent = g.PublicLocationConsent[viewer.ID]
	state.PenaltyLocationConsent = g.PenaltyLocationConsent[viewer.ID]
	for _, pos := range g.Positions {
		if g.Status != active || disabled || g.SkipWindow[pos.PlayerID] || !now.Before(g.positionExpiry(pos)) {
			continue
		}
		member := g.findPlayer(pos.PlayerID)
		if pos.Mode == "live" || pos.Mode == "background" {
			public := pos.Mode == "live" && viewer.Active && g.liveJoined(pos.PlayerID, now) &&
				g.LiveWindowSince != nil && !pos.UpdatedAt.Before(*g.LiveWindowSince)
			if pos.Mode == "live" && !public {
				continue
			}
			if viewer.Role == gm || viewer.ID == pos.PlayerID || (public && state.CanViewLive) {
				state.Positions = append(state.Positions, pos)
			}
			continue
		}
		if g.LocationSharing.Enabled {
			legacyAudience := g.LocationSharing.audience() == "all" && g.LocationSharing.PublicationMode == "" && (pos.PlayerID == gm ||
				(member != nil && member.Active && member.Role != unassigned && member.Role == viewer.Role))
			publicAudience := g.LocationSharing.audience() == "all" && g.LocationSharing.ParticipantIDs == nil && viewer.Active && state.LocationSharing.PublicActive &&
				(g.LiveWindowSince == nil || !pos.UpdatedAt.Before(*g.LiveWindowSince)) &&
				(pos.PlayerID == gm || (member != nil && member.Active && g.PublicLocationConsent[pos.PlayerID]))
			if viewer.Role == gm || viewer.ID == pos.PlayerID || legacyAudience || publicAudience {
				state.Positions = append(state.Positions, pos)
			}
		}
	}
	for _, p := range g.Penalties {
		if viewer.Role == gm || p.PlayerID == viewer.ID {
			state.Penalties = append(state.Penalties, p)
		}
	}
}

func (g *room) clearPenaltyConsent(playerID string) {
	for _, p := range g.Penalties {
		if p.PlayerID == playerID && p.Status == active {
			return
		}
	}
	delete(g.PenaltyLocationConsent, playerID)
}
