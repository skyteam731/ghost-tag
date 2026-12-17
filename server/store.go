package main

import (
	"context"
	"crypto/sha256"
	_ "embed"
	"encoding/json"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

//go:embed schema.sql
var schemaSQL string

type store struct {
	pool     *pgxpool.Pool
	onChange func(code string, revision int, privatePlayer string)
	onLive   func(code string, revision int)
}

type evidenceSummary struct {
	Answer   string
	HasPhoto bool
}

type acknowledgement struct {
	OK bool `json:"ok"`
}

type roomReply struct {
	Code string `json:"code"`
}

type joinReply struct {
	PlayerID string `json:"playerId"`
	Token    string `json:"token,omitempty"`
}

func (s *store) initialize(ctx context.Context) error {
	_, err := s.pool.Exec(ctx, schemaSQL)
	return err
}

func (s *store) withRoom(
	ctx context.Context, code string, visit func(pgx.Tx, *room, time.Time) (any, bool, error),
) (any, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)
	var encoded []byte
	err = tx.QueryRow(ctx, "SELECT state FROM rooms WHERE code=$1 FOR UPDATE", code).Scan(&encoded)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, missing()
	}
	if err != nil {
		return nil, err
	}
	var g room
	if err := json.Unmarshal(encoded, &g); err != nil {
		return nil, err
	}
	if g.Code != code || (g.Status == active && g.Deadline == nil) {
		return nil, errors.New("invalid stored match state")
	}
	// Read the wall clock once the row lock is held. A delayed request cannot extend play.
	var now time.Time
	if err := tx.QueryRow(ctx, "SELECT clock_timestamp()").Scan(&now); err != nil {
		return nil, err
	}
	now = now.UTC()
	previousStatus := g.Status
	advanced := g.advance(now)
	if advanced {
		if err := saveRoom(ctx, tx, &g, now, previousStatus); err != nil {
			return nil, err
		}
	}
	previousStatus = g.Status
	value, changed, err := visit(tx, &g, now)
	var visibleError *apiError
	if err != nil && !errors.As(err, &visibleError) {
		return nil, err
	}
	if err == nil && changed {
		if saveErr := saveRoom(ctx, tx, &g, now, previousStatus); saveErr != nil {
			return nil, saveErr
		}
	}
	if commitErr := tx.Commit(ctx); commitErr != nil {
		return nil, commitErr
	}
	if advanced || (err == nil && changed) {
		// A simultaneous game transition must reach every player.
		privatePlayer := ""
		if !advanced {
			privatePlayer = g.privateUpdate
		}
		if !advanced && g.liveUpdate && s.onLive != nil {
			s.onLive(code, g.Revision)
		} else {
			s.onChange(code, g.Revision, privatePlayer)
		}
	}
	return value, err
}

func saveRoom(ctx context.Context, tx pgx.Tx, g *room, now time.Time, previousStatus string) error {
	g.Revision++
	if g.Status == ended && previousStatus != ended {
		finished := now
		if previousStatus == active && g.finishedAt != nil {
			finished = *g.finishedAt
		}
		if err := archiveMatch(ctx, tx, g, finished); err != nil {
			return err
		}
		g.sealHistory(now)
		g.closeTaskAndPurchaseReviews()
		g.clearLocationData()
		if _, err := tx.Exec(ctx, "DELETE FROM task_evidence WHERE room_code=$1", g.Code); err != nil {
			return err
		}
	}
	if err := saveLocationRounds(ctx, tx, g); err != nil {
		return err
	}
	if g.deleteHistory || (g.HistoryExpiresAt != nil && !now.Before(*g.HistoryExpiresAt)) {
		if _, err := tx.Exec(ctx, "DELETE FROM location_rounds WHERE room_code=$1", g.Code); err != nil {
			return err
		}
		g.HistoryExpiresAt = nil
		g.LocationHistoryCount = 0
		g.deleteHistory = false
	}
	return persistRoom(ctx, tx, g)
}

func persistRoom(ctx context.Context, tx pgx.Tx, g *room) error {
	payload, err := json.Marshal(g)
	if err != nil {
		return err
	}
	_, err = tx.Exec(ctx, "UPDATE rooms SET state=$2, deadline=$3 WHERE code=$1", g.Code, payload, g.nextDeadline())
	return err
}

func (s *store) create(ctx context.Context, name string, minutes, ghosts int, expanded bool, preset *openingPreset, key requestKey) (any, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, "SELECT pg_advisory_xact_lock(hashtext('ghost-tag-create'), hashtext($1))", key.ID); err != nil {
		return nil, err
	}
	if existing, err := replay[roomReply](ctx, tx, "create", gm, key); existing != nil || err != nil {
		return existing, err
	}
	for range 6 {
		code, err := inviteCode()
		if err != nil {
			return nil, err
		}
		g := newRoom(code, name, minutes, ghosts)
		g.Expanded = expanded
		preset.apply(g)
		payload, err := json.Marshal(g)
		if err != nil {
			return nil, err
		}
		tag, err := tx.Exec(ctx, "INSERT INTO rooms(code,state) VALUES($1,$2) ON CONFLICT DO NOTHING", code, payload)
		if err != nil {
			return nil, err
		}
		if tag.RowsAffected() == 0 {
			continue
		}
		response := roomReply{Code: code}
		if err := remember(ctx, tx, "create", gm, key, response); err != nil {
			return nil, err
		}
		return response, tx.Commit(ctx)
	}
	return nil, errors.New("failed to allocate an invite code")
}

func getPlayer(ctx context.Context, tx pgx.Tx, g *room, token string) (player, error) {
	if token == "" {
		return player{}, unauthorized()
	}
	hash := sha256.Sum256([]byte(token))
	var id string
	err := tx.QueryRow(ctx, "SELECT player_id FROM room_tokens WHERE room_code=$1 AND digest=$2", g.Code, hash[:]).Scan(&id)
	if errors.Is(err, pgx.ErrNoRows) {
		return player{}, unauthorized()
	}
	if err != nil {
		return player{}, err
	}
	member := g.findPlayer(id)
	if member == nil {
		return player{}, unauthorized()
	}
	return *member, nil
}

func addToken(ctx context.Context, tx pgx.Tx, code, playerID, token string) error {
	hash := sha256.Sum256([]byte(token))
	_, err := tx.Exec(ctx, "INSERT INTO room_tokens(room_code,digest,player_id) VALUES($1,$2,$3)", code, hash[:], playerID)
	return err
}

func readEvidence(ctx context.Context, tx pgx.Tx, code string, viewer player) (map[string]evidenceSummary, error) {
	var playerID *string
	if viewer.Role != gm {
		playerID = &viewer.ID
	}
	rows, err := tx.Query(ctx,
		"SELECT id,answer,photo IS NOT NULL FROM task_evidence WHERE room_code=$1 AND ($2::text IS NULL OR player_id=$2)", code, playerID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	data := make(map[string]evidenceSummary)
	for rows.Next() {
		var id string
		var proof evidenceSummary
		if err := rows.Scan(&id, &proof.Answer, &proof.HasPhoto); err != nil {
			return nil, err
		}
		data[id] = proof
	}
	return data, rows.Err()
}

type requestKey struct {
	ID          string
	Fingerprint [32]byte
}

func replay[T any](ctx context.Context, tx pgx.Tx, scope, actor string, key requestKey) (*T, error) {
	var digest, response []byte
	err := tx.QueryRow(ctx, "SELECT fingerprint,response FROM idempotency WHERE scope=$1 AND actor=$2 AND request_id=$3",
		scope, actor, key.ID).Scan(&digest, &response)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if len(digest) != 32 || [32]byte(digest) != key.Fingerprint {
		return nil, failure(409, "key_reused", "操作编号已使用，请重新发起操作。")
	}
	var value T
	err = json.Unmarshal(response, &value)
	return &value, err
}

func remember(ctx context.Context, tx pgx.Tx, scope, actor string, key requestKey, response any) error {
	payload, err := json.Marshal(response)
	if err != nil {
		return err
	}
	_, err = tx.Exec(ctx, "INSERT INTO idempotency(scope,actor,request_id,fingerprint,response) VALUES($1,$2,$3,$4,$5)",
		scope, actor, key.ID, key.Fingerprint[:], payload)
	return err
}

func (s *store) checkDeadlines(ctx context.Context) error {
	// A broken room must not starve healthy rooms or keep location history
	// past its expiry. The JSON contains the authoritative clock; deadline is
	// only the next wake-up for the worker.
	rows, err := s.pool.Query(ctx, "SELECT code, deadline FROM rooms WHERE deadline <= clock_timestamp() ORDER BY deadline,code LIMIT 64 FOR UPDATE SKIP LOCKED")
	if err != nil {
		return err
	}
	type due struct {
		Code     string
		Deadline time.Time
	}
	items, err := pgx.CollectRows(rows, pgx.RowToStructByPos[due])
	if err != nil {
		return err
	}
	var firstError error
	for _, item := range items {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		_, err := s.withRoom(ctx, item.Code, func(pgx.Tx, *room, time.Time) (any, bool, error) { return nil, false, nil })
		if err != nil {
			if firstError == nil {
				firstError = err
			}
			// Only defer the exact failed wake-up, never a concurrent edit.
			_, _ = s.pool.Exec(ctx, "UPDATE rooms SET deadline=clock_timestamp()+interval '5 seconds' WHERE code=$1 AND deadline=$2", item.Code, item.Deadline)
		}
	}
	return firstError
}
