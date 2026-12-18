package main

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"image/jpeg"
	"io"
	"log"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/jackc/pgx/v5"
)

const maxPhoto = 2 << 20

var uuidPattern = regexp.MustCompile("^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$")
var codePattern = regexp.MustCompile("^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{6}$")

type apiError struct {
	Status  int    `json:"-"`
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (e *apiError) Error() string { return e.Code }

func failure(status int, code, message string) *apiError {
	return &apiError{Status: status, Code: code, Message: message}
}

func invalid(message string) *apiError {
	return failure(400, "invalid_input", message)
}

func unauthorized() *apiError {
	return failure(401, "unauthorized", "登录已失效或凭证有误。")
}

func missing() *apiError {
	return failure(404, "not_found", "未找到房间或记录。")
}

func wrongPhase() *apiError {
	return failure(409, "wrong_phase", "比赛当前状态不允许这项操作，请刷新后查看。")
}

type api struct {
	owner       archiveOwner
	store       *store
	catalog     []task
	cards       map[string]task
	adminDigest [32]byte
	playerKey   []byte
	events      *eventHub
}

func (a *api) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", a.health)
	mux.HandleFunc("POST /api/v1/archive", a.archive)
	mux.HandleFunc("POST /api/v1/rooms", a.createRoom)
	mux.HandleFunc("POST /api/v1/rooms/{code}/join", a.join)
	mux.HandleFunc("GET /api/v1/rooms/{code}", a.snapshot)
	mux.HandleFunc("GET /api/v1/rooms/{code}/events", a.stream)
	mux.HandleFunc("POST /api/v1/rooms/{code}/control", post(a, gm, a.control))
	mux.HandleFunc("POST /api/v1/rooms/{code}/tasks/{id}/publish", post(a, gm, a.publish))
	mux.HandleFunc("POST /api/v1/rooms/{code}/tasks/{id}/claim", post(a, "player", a.claim))
	mux.HandleFunc("POST /api/v1/rooms/{code}/submissions", post(a, "player", a.submit))
	mux.HandleFunc("POST /api/v1/rooms/{code}/submissions/{id}/review", post(a, gm, a.reviewSubmission))
	mux.HandleFunc("GET /api/v1/rooms/{code}/submissions/{id}/photo", a.photo)
	mux.HandleFunc("POST /api/v1/rooms/{code}/captures", post(a, "player", a.report))
	mux.HandleFunc("POST /api/v1/rooms/{code}/captures/{id}/review", post(a, gm, a.reviewCapture))
	mux.HandleFunc("POST /api/v1/rooms/{code}/announcements", post(a, gm, a.announce))
	mux.HandleFunc("POST /api/v1/rooms/{code}/leave", post(a, "player", a.leave))
	a.upgradeRoutes(mux)
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) { respond(w, r, nil, missing()) })
	return mux
}

func respond(w http.ResponseWriter, r *http.Request, value any, err error) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	if err != nil {
		var publicError *apiError
		if !errors.As(err, &publicError) {
			// Client content and tokens are deliberately kept out of request logs.
			log.Printf("request failed for %s %s (%T)", r.Method, r.Pattern, err)
			publicError = failure(500, "internal_error", "服务器暂时无法处理，请重试。")
		}
		w.WriteHeader(publicError.Status)
		value = struct {
			Error *apiError `json:"error"`
		}{Error: publicError}
	}
	_ = json.NewEncoder(w).Encode(value)
}

func (a *api) health(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
	defer cancel()
	if err := a.store.pool.Ping(ctx); err != nil {
		respond(w, r, nil, failure(503, "unavailable", "服务正在重连数据库。"))
		return
	}
	respond(w, r, acknowledgement{OK: true}, nil)
}

func bearer(r *http.Request) string {
	const prefix = "Bearer "
	raw := r.Header.Get("Authorization")
	if !strings.HasPrefix(raw, prefix) || len(raw) > len(prefix)+512 {
		return ""
	}
	return strings.TrimPrefix(raw, prefix)
}

func (a *api) isGM(value string) bool {
	hash := sha256.Sum256([]byte(value))
	return value != "" && (hmac.Equal(hash[:], a.adminDigest[:]) || a.validHostingTicket(value, time.Now()))
}

func (a *api) viewer(ctx context.Context, tx pgx.Tx, g *room, credential string) (player, error) {
	if a.isGM(credential) {
		return player{ID: gm, Nickname: "裁判", Role: gm, Active: true}, nil
	}
	return getPlayer(ctx, tx, g, credential)
}

func (a *api) roomCode(r *http.Request) (string, error) {
	code := strings.ToUpper(r.PathValue("code"))
	if !codePattern.MatchString(code) {
		return "", invalid("请输入 6 位房间邀请码。")
	}
	return code, nil
}

func readJSON[T any](w http.ResponseWriter, r *http.Request, secret []byte) (T, requestKey, error) {
	var value T
	key := requestKey{ID: strings.ToLower(r.Header.Get("Idempotency-Key"))}
	if !uuidPattern.MatchString(key.ID) {
		return value, key, invalid("缺少有效的 Idempotency-Key。")
	}
	const commandLimit = 16 << 10
	limit := int64(commandLimit)
	switch any(value).(type) {
	case createInput:
		// Authenticated room creation can include a portable activity file.
		limit += 1 << 20
	case submitInput, reviewEdit, captureInput:
		limit += int64(base64.StdEncoding.EncodedLen(maxPhoto))
	}
	r.Body = http.MaxBytesReader(w, r.Body, limit)
	body, err := io.ReadAll(r.Body)
	if err != nil {
		var limit *http.MaxBytesError
		if errors.As(err, &limit) {
			return value, key, failure(413, "payload_too_large", "照片或提交内容过大。")
		}
		return value, key, invalid("请求内容读取失败。")
	}
	if !utf8.Valid(body) || len(bytes.TrimSpace(body)) == 0 || bytes.TrimSpace(body)[0] != '{' {
		return value, key, invalid("请求数据格式有误。")
	}
	decoder := json.NewDecoder(bytes.NewReader(body))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&value); err != nil || decoder.Decode(new(any)) != io.EOF {
		return value, key, invalid("请求数据格式有误。")
	}
	normalized, err := json.Marshal(value)
	if err != nil {
		return value, key, err
	}
	hasher := hmac.New(sha256.New, secret)
	hasher.Write([]byte("idempotency:"))
	hasher.Write([]byte(r.URL.Path))
	hasher.Write([]byte{0})
	hasher.Write(normalized)
	copy(key.Fingerprint[:], hasher.Sum(nil))
	return value, key, nil
}

func bounded(value string, low, high int) (string, bool) {
	value = strings.TrimSpace(value)
	count := utf8.RuneCountInString(value)
	return value, count >= low && count <= high && strings.IndexFunc(value, func(r rune) bool {
		return unicode.IsControl(r) && r != '\n' && r != '\t'
	}) == -1
}

func opaqueID() (string, error) {
	data := make([]byte, 16)
	_, err := rand.Read(data)
	return base64.RawURLEncoding.EncodeToString(data), err
}

func inviteCode() (string, error) {
	const alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
	data := make([]byte, 6)
	if _, err := rand.Read(data); err != nil {
		return "", err
	}
	for index, value := range data {
		data[index] = alphabet[int(value)%len(alphabet)]
	}
	return string(data), nil
}

type createInput struct {
	Name            string         `json:"name"`
	DurationMinutes int            `json:"durationMinutes"`
	GhostCount      int            `json:"ghostCount"`
	RulesVersion    int            `json:"rulesVersion,omitempty"`
	Preset          *openingPreset `json:"preset,omitempty"`
}

func (a *api) createRoom(w http.ResponseWriter, r *http.Request) {
	if !a.isGM(bearer(r)) {
		respond(w, r, nil, unauthorized())
		return
	}
	input, key, err := readJSON[createInput](w, r, a.playerKey)
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	if input.RulesVersion != 0 && input.RulesVersion != 2 {
		respond(w, r, nil, invalid("不支持此规则版本。"))
		return
	}
	name, valid := bounded(input.Name, 1, 60)
	if !valid || strings.ContainsAny(name, "\n\t") || input.DurationMinutes < 1 || input.DurationMinutes > 720 || input.GhostCount < 1 || input.GhostCount > 49 {
		respond(w, r, nil, invalid("房间名需为 1 到 60 字，时长为 1 到 720 分钟，鬼人数为 1 到 49 人。"))
		return
	}
	if err := input.Preset.validate(input.RulesVersion, a.cards); err != nil {
		respond(w, r, nil, err)
		return
	}
	if p := input.Preset; p != nil {
		if err := validateSchedule(p.LocationMode, p.ScheduleMinutes, input.DurationMinutes, p.AudienceRule); err != nil {
			respond(w, r, nil, err)
			return
		}
	}
	g := newRoom("", name, input.DurationMinutes, input.GhostCount)
	g.Expanded = input.RulesVersion == 2
	if err := a.prepareOpening(g, input.Preset); err != nil {
		respond(w, r, nil, err)
		return
	}
	value, err := a.store.create(r.Context(), g, key)
	respond(w, r, value, err)
}

type joinInput struct {
	Nickname string `json:"nickname"`
}

func (a *api) join(w http.ResponseWriter, r *http.Request) {
	code, err := a.roomCode(r)
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	input, key, err := readJSON[joinInput](w, r, a.playerKey)
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	name, valid := bounded(input.Nickname, 1, 24)
	if !valid || strings.ContainsAny(name, "\n\t") {
		respond(w, r, nil, invalid("昵称需为 1 到 24 字。"))
		return
	}
	mac := hmac.New(sha256.New, a.playerKey)
	mac.Write([]byte("join:" + code + ":" + key.ID))
	token := base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
	ctx := r.Context()
	value, err := a.store.withRoom(ctx, code, func(tx pgx.Tx, g *room, _ time.Time) (any, bool, error) {
		before, err := replay[joinReply](ctx, tx, code, "join", key)
		if err != nil {
			return nil, false, err
		}
		if before != nil {
			before.Token = token
			return before, false, nil
		}
		id, err := opaqueID()
		if err != nil {
			return nil, false, err
		}
		if err := g.join(id, name); err != nil {
			return nil, false, err
		}
		if err := addToken(ctx, tx, code, id, token); err != nil {
			return nil, false, err
		}
		answer := joinReply{PlayerID: id}
		if err := remember(ctx, tx, code, "join", key, answer); err != nil {
			return nil, false, err
		}
		answer.Token = token
		return answer, true, nil
	})
	respond(w, r, value, err)
}

func (a *api) snapshot(w http.ResponseWriter, r *http.Request) {
	code, err := a.roomCode(r)
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	ctx := r.Context()
	value, err := a.store.withRoom(ctx, code, func(tx pgx.Tx, g *room, now time.Time) (any, bool, error) {
		viewer, err := a.viewer(ctx, tx, g, bearer(r))
		if err != nil {
			return nil, false, err
		}
		if !viewer.Active {
			return nil, false, unauthorized()
		}
		evidence, err := readEvidence(ctx, tx, code, viewer)
		if err != nil {
			return nil, false, err
		}
		state := g.view(viewer, now, a.catalog, evidence)
		if viewer.Role == gm {
			ids := a.events.connected(code)
			state.ConnectedPlayerIDs = &ids
		}
		return state, false, nil
	})
	respond(w, r, value, err)
}

type command[T any] func(*http.Request, pgx.Tx, *room, player, time.Time, T) error

func post[T any](a *api, role string, run command[T]) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		code, err := a.roomCode(r)
		if err != nil {
			respond(w, r, nil, err)
			return
		}
		credential := bearer(r)
		if credential == "" {
			respond(w, r, nil, unauthorized())
			return
		}
		input, key, err := readJSON[T](w, r, a.playerKey)
		if err != nil {
			respond(w, r, nil, err)
			return
		}
		ctx := r.Context()
		value, err := a.store.withRoom(ctx, code, func(tx pgx.Tx, g *room, now time.Time) (any, bool, error) {
			viewer, err := a.viewer(ctx, tx, g, credential)
			if err != nil {
				return nil, false, err
			}
			if role != "either" && (role == gm) != (viewer.Role == gm) {
				return nil, false, failure(403, "forbidden", "当前角色无权使用这项操作。")
			}
			previous, err := replay[acknowledgement](ctx, tx, code, viewer.ID, key)
			if previous != nil || err != nil {
				return previous, false, err
			}
			if !viewer.Active {
				return nil, false, unauthorized()
			}
			if err := run(r, tx, g, viewer, now, input); err != nil {
				return nil, false, err
			}
			reply := acknowledgement{OK: true}
			err = remember(ctx, tx, code, viewer.ID, key, reply)
			return reply, true, err
		})
		respond(w, r, value, err)
	}
}

type emptyInput struct{}
type controlInput struct {
	Action           string `json:"action"`
	ExpectedRevision *int   `json:"expectedRevision,omitempty"`
}
type submitInput struct {
	TaskID string `json:"taskId"`
	Answer string `json:"answer"`
	Photo  string `json:"photo,omitempty"`
}
type reviewInput struct {
	Decision         string `json:"decision"`
	Note             string `json:"note,omitempty"`
	ExpectedRevision *int   `json:"expectedRevision,omitempty"`
}
type captureInput struct {
	TargetID string `json:"targetId"`
	Photo    string `json:"photo,omitempty"`
}
type messageInput struct {
	Message string `json:"message"`
}

func (a *api) control(_ *http.Request, _ pgx.Tx, g *room, _ player, now time.Time, input controlInput) error {
	if input.Action == "start" && input.ExpectedRevision != nil && *input.ExpectedRevision != g.Revision {
		return failure(409, "lobby_changed", "房间状态已变化，请刷新并重新确认开赛。")
	}
	return g.control(input.Action, now)
}

func (a *api) publish(r *http.Request, _ pgx.Tx, g *room, _ player, now time.Time, _ emptyInput) error {
	return a.publishTask(g, r.PathValue("id"), now)
}

func (a *api) publishTask(g *room, id string, now time.Time) error {
	if g.Status != waiting && g.Status != active && g.Status != paused {
		return wrongPhase()
	}
	if _, exists := g.effectiveTask(id, a.cards); !exists {
		return missing()
	}
	if g.Expired[id] {
		return wrongPhase()
	}
	if !g.Published[id] {
		if cfg, ok := g.TaskConfigs[id]; ok && cfg.ReleaseMinute != nil {
			previous := *cfg.ReleaseMinute
			cfg.ReleaseMinute = nil
			g.TaskConfigs[id] = cfg
			g.clearEmptyWave(previous)
		}
		if g.Status != waiting {
			g.startTaskTimer(id, g.gameNow(now))
		}
	}
	g.Published[id] = true
	return nil
}

func (g *room) startTaskTimer(id string, at time.Time) {
	cfg := g.TaskConfigs[id]
	if cfg.DurationMinutes > 0 {
		end := at.Add(time.Duration(cfg.DurationMinutes) * time.Minute)
		cfg.EndsAt = &end
		g.TaskConfigs[id] = cfg
	}
}

func (a *api) claim(r *http.Request, _ pgx.Tx, g *room, viewer player, now time.Time, _ emptyInput) error {
	if err := g.checkStay(viewer.ID, now); err != nil {
		return err
	}
	return g.claim(viewer.ID, r.PathValue("id"))
}

func (a *api) submit(r *http.Request, tx pgx.Tx, g *room, viewer player, now time.Time, input submitInput) error {
	if err := g.checkStay(viewer.ID, now); err != nil {
		return err
	}
	answer, valid := bounded(input.Answer, 1, 1000)
	if !valid {
		return invalid("请填写 1 到 1000 字的任务凭证。")
	}
	id, err := opaqueID()
	if err != nil {
		return err
	}
	if err := g.submit(viewer.ID, input.TaskID, id); err != nil {
		return err
	}
	photo, err := cleanPhoto(input.Photo)
	if err != nil {
		return err
	}
	_, err = tx.Exec(r.Context(), "INSERT INTO task_evidence(room_code,id,player_id,answer,photo) VALUES($1,$2,$3,$4,$5)",
		g.Code, id, viewer.ID, answer, photo)
	return err
}

func cleanPhoto(input string) ([]byte, error) {
	if input == "" {
		return nil, nil
	}
	if len(input) > base64.StdEncoding.EncodedLen(maxPhoto) {
		return nil, failure(413, "photo_too_large", "照片须小于或等于 2 MiB。")
	}
	raw, err := base64.StdEncoding.Strict().DecodeString(input)
	if err != nil {
		return nil, invalid("照片格式有误，请选择 JPEG 图片。")
	}
	if len(raw) > maxPhoto {
		return nil, failure(413, "photo_too_large", "照片须小于或等于 2 MiB。")
	}
	imageSpec, err := jpeg.DecodeConfig(bytes.NewReader(raw))
	if err != nil || imageSpec.Width < 1 || imageSpec.Height < 1 || imageSpec.Width > 3000 || imageSpec.Height > 3000 {
		return nil, invalid("请选择长宽均不超过 3000 像素的 JPEG 图片。")
	}
	pixels, err := jpeg.Decode(bytes.NewReader(raw))
	if err != nil {
		return nil, invalid("照片无法读取，请换一张。")
	}
	for _, quality := range []int{82, 60, 42} {
		var cleaned bytes.Buffer
		if err := jpeg.Encode(&cleaned, pixels, &jpeg.Options{Quality: quality}); err != nil {
			return nil, err
		}
		if cleaned.Len() <= maxPhoto {
			return cleaned.Bytes(), nil
		}
	}
	return nil, failure(413, "photo_too_large", "照片压缩后仍超过 2 MiB，请换一张。")
}

func (a *api) reviewSubmission(r *http.Request, _ pgx.Tx, g *room, _ player, now time.Time, input reviewInput) error {
	return a.decideSubmission(g, now, r.PathValue("id"), input)
}

func (a *api) decideSubmission(g *room, now time.Time, id string, input reviewInput) error {
	note, valid := bounded(input.Note, 0, 250)
	if !valid {
		return invalid("审核说明最多 250 字。")
	}
	if err := g.checkReviewRevision(id, input.ExpectedRevision); err != nil {
		return err
	}
	if err := g.reviewSubmission(id, input.Decision, note, a.cards); err != nil {
		return err
	}
	if input.Decision == "reject" {
		for _, record := range g.Submissions {
			if record.ID != id || !g.Expired[record.TaskID] {
				continue
			}
			if cfg := g.TaskConfigs[record.TaskID]; cfg.Penalty != nil && g.Claims[record.PlayerID][record.TaskID] {
				g.startPenalty(record.TaskID, record.PlayerID, *cfg.Penalty, now)
			}
		}
	}
	return nil
}

func (a *api) photo(w http.ResponseWriter, r *http.Request) {
	code, err := a.roomCode(r)
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	ctx := r.Context()
	data, err := a.store.withRoom(ctx, code, func(tx pgx.Tx, g *room, _ time.Time) (any, bool, error) {
		viewer, err := a.viewer(ctx, tx, g, bearer(r))
		if err != nil {
			return nil, false, err
		}
		if !viewer.Active {
			return nil, false, unauthorized()
		}
		var bytes []byte
		if record, ok := g.Reviews[r.PathValue("id")]; ok && record.Status == "draft" && record.PlayerID != viewer.ID {
			return nil, false, missing()
		}
		err = tx.QueryRow(ctx, "SELECT photo FROM task_evidence WHERE room_code=$1 AND id=$2 AND photo IS NOT NULL AND ($3 OR player_id=$4)",
			code, r.PathValue("id"), viewer.Role == gm, viewer.ID).Scan(&bytes)
		if errors.Is(err, pgx.ErrNoRows) {
			err = missing()
		}
		if err == nil {
			if expected := r.URL.Query().Get("revision"); expected != "" && expected != strconv.Itoa(g.Reviews[r.PathValue("id")].Revision) {
				err = failure(409, "review_changed", "凭证已更新。请返回审核查看最新版。")
			}
		}
		return bytes, false, err
	})
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	w.Header().Set("Content-Type", "image/jpeg")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	_, _ = w.Write(data.([]byte))
}

func (a *api) report(r *http.Request, tx pgx.Tx, g *room, viewer player, now time.Time, input captureInput) error {
	if input.Photo != "" || g.Expanded {
		return a.saveReview(r, tx, g, viewer, now, reviewEdit{Kind: "capture", Action: "submit", TargetID: input.TargetID, Photo: &input.Photo})
	}
	id, err := opaqueID()
	if err != nil {
		return err
	}
	return g.report(id, viewer, input.TargetID)
}

func (a *api) reviewCapture(r *http.Request, _ pgx.Tx, g *room, _ player, _ time.Time, input reviewInput) error {
	note, valid := bounded(input.Note, 0, 250)
	if !valid {
		return invalid("审核说明最多 250 字。")
	}
	id := r.PathValue("id")
	if err := g.checkReviewRevision(id, input.ExpectedRevision); err != nil {
		return err
	}
	return g.reviewCapture(id, input.Decision, note)
}

func (a *api) announce(_ *http.Request, _ pgx.Tx, g *room, _ player, now time.Time, input messageInput) error {
	message, valid := bounded(input.Message, 1, 500)
	if g.announcementSlots() >= 150 {
		return invalid("本局公告和待发提醒已达到 150 条。")
	}
	if !valid {
		return invalid("公告需为 1 到 500 字。")
	}
	id, err := opaqueID()
	if err != nil {
		return err
	}
	g.Announcements = append(g.Announcements, announcement{ID: id, Message: message, CreatedAt: now})
	return nil
}

func (a *api) leave(_ *http.Request, _ pgx.Tx, g *room, viewer player, _ time.Time, _ emptyInput) error {
	g.findPlayer(viewer.ID).Active = false
	delete(g.Ready, viewer.ID)
	delete(g.SkipNext, viewer.ID)
	delete(g.SkipWindow, viewer.ID)
	delete(g.StayUntil, viewer.ID)
	delete(g.Positions, viewer.ID)
	delete(g.LocationConsent, viewer.ID)
	delete(g.PublicLocationConsent, viewer.ID)
	delete(g.LiveAutoConsent, viewer.ID)
	delete(g.LiveParticipation, viewer.ID)
	g.forgetCurrentPoint(viewer.ID)
	delete(g.PenaltyLocationConsent, viewer.ID)
	for id, penalty := range g.Penalties {
		if penalty.PlayerID == viewer.ID {
			delete(g.ZoneSamples, id)
		}
	}
	return nil
}
