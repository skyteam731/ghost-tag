package main

import (
	"context"
	"encoding/json"
	"net/http"
	"slices"
	"time"

	"github.com/jackc/pgx/v5"
)

type locationHistoryRound struct {
	ID        string     `json:"id"`
	StartedAt time.Time  `json:"startedAt"`
	EndedAt   time.Time  `json:"endedAt"`
	Positions []position `json:"positions"`
}

// A live fix may arrive after the player opts in. Only retain samples taken
// within the current, uninterrupted period of explicit history consent.
func (g *room) mayRetainPoint(id string, sampled time.Time) bool {
	since := g.HistorySince[id]
	return g.LocationSharing.keepHistory() && !since.IsZero() && !sampled.Before(since)
}

func (g *room) forgetCurrentPoint(id string) {
	delete(g.HistorySince, id)
	delete(g.LastPublicPoint, id)
}

func (g *room) finishLiveWindow(now time.Time) {
	if g.LiveWindowSince == nil {
		return
	}
	if g.LocationSharing.keepHistory() {
		round := locationHistoryRound{g.windowID(), *g.LiveWindowSince, now, []position{}}
		for id, p := range g.LastPublicPoint {
			if p.Mode == "live" && g.mayRetainPoint(id, p.UpdatedAt) && !p.UpdatedAt.Before(*g.LiveWindowSince) {
				round.Positions = append(round.Positions, p)
			}
		}
		slices.SortFunc(round.Positions, func(a, b position) int { return compareString(a.PlayerID, b.PlayerID) })
		g.LocationHistoryCount++
		g.pendingRounds = append(g.pendingRounds, round)
	}
	g.HistorySince, g.LastPublicPoint = nil, nil
	g.LiveWindowSince, g.LiveParticipation, g.SkipWindow = nil, nil, nil
	for id, p := range g.Positions {
		if p.Mode == "live" {
			delete(g.Positions, id)
		}
	}
}

func saveLocationRounds(ctx context.Context, tx pgx.Tx, g *room) error {
	for _, round := range g.pendingRounds {
		data, err := json.Marshal(round)
		if err != nil {
			return err
		}
		if _, err = tx.Exec(ctx, "INSERT INTO location_rounds(room_code,started_at,record) VALUES($1,$2,$3)", g.Code, round.StartedAt, data); err != nil {
			return err
		}
	}
	g.pendingRounds = nil
	return nil
}

func (a *api) locationHistory(w http.ResponseWriter, r *http.Request) {
	if !a.isGM(bearer(r)) {
		respond(w, r, nil, unauthorized())
		return
	}
	code, err := a.roomCode(r)
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	ctx := r.Context()
	value, err := a.store.withRoom(ctx, code, func(tx pgx.Tx, g *room, now time.Time) (any, bool, error) {
		result := struct {
			LocationHistory  []json.RawMessage `json:"locationHistory"`
			HistoryExpiresAt *time.Time        `json:"historyExpiresAt,omitempty"`
		}{[]json.RawMessage{}, g.HistoryExpiresAt}
		if g.LocationHistoryCount == 0 || (g.HistoryExpiresAt != nil && !now.Before(*g.HistoryExpiresAt)) {
			return result, false, nil
		}
		rows, err := tx.Query(ctx, "SELECT record FROM location_rounds WHERE room_code=$1 ORDER BY started_at", code)
		if err != nil {
			return nil, false, err
		}
		defer rows.Close()
		for rows.Next() {
			var payload []byte
			if err := rows.Scan(&payload); err != nil {
				return nil, false, err
			}
			result.LocationHistory = append(result.LocationHistory, payload)
		}
		return result, false, rows.Err()
	})
	respond(w, r, value, err)
}

// The clock stops even if a pending capture postpones settlement. Reviewing it
// or replaying an idempotent command must never extend the retention period.
func (g *room) sealHistory(stop time.Time) {
	g.finishLiveWindow(stop)
	if g.LocationHistoryCount > 0 && g.HistoryExpiresAt == nil {
		expiry := stop.Add(24 * time.Hour)
		g.HistoryExpiresAt = &expiry
	}
}
