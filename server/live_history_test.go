package main

import (
	"testing"
	"time"
)

func TestHistoryChangeNeverEnrollsOrPinsAParticipant(t *testing.T) {
	now := time.Now().UTC()
	g := cityTestRoom(now)
	actor := g.Players[0]
	yes := true
	g.LocationSharing = locationSettings{Enabled: true, PublicationMode: "manual", PublicActive: true, RetainLastPoint: &yes}
	g.advance(now)
	window := g.windowID()
	if window == "" {
		t.Fatal("no active window")
	}
	change := func(scope string, enabled bool, windowID string, history *bool) error {
		return setLocationConsent(nil, nil, g, actor, now, locationConsent{Scope: scope, Enabled: enabled, WindowID: windowID, HistoryConsent: history})
	}
	if change("liveHistory", true, window, nil) == nil || g.liveJoined(actor.ID, now) {
		t.Fatal("retention request must not enroll")
	}
	if err := change("liveAuto", true, "", nil); err != nil {
		t.Fatal(err)
	}
	if change("liveHistory", true, "previous", nil) == nil {
		t.Fatal("stale change accepted")
	}
	if err := change("liveHistory", true, window, nil); err != nil {
		t.Fatal(err)
	}
	if g.HistorySince[actor.ID].IsZero() || !g.liveJoined(actor.ID, now) {
		t.Fatal("consent or participation missing")
	}
	if err := change("liveHistory", false, window, nil); err != nil {
		t.Fatal(err)
	}
	if !g.HistorySince[actor.ID].IsZero() || !g.liveJoined(actor.ID, now) {
		t.Fatal("revocation must affect retention alone")
	}
	if err := change("liveJoin", true, window, &yes); err != nil {
		t.Fatal(err)
	}
	if _, manual := g.LiveParticipation[actor.ID]; manual {
		t.Fatal("legacy history action converted auto participation to explicit join")
	}
	if err := change("liveAuto", false, "", nil); err != nil {
		t.Fatal(err)
	}
	if g.liveJoined(actor.ID, now) || !g.HistorySince[actor.ID].IsZero() {
		t.Fatal("disable auto failed to stop automatic participation")
	}
	if err := change("liveJoin", true, window, nil); err != nil {
		t.Fatal(err)
	}
	if err := change("liveHistory", true, window, nil); err != nil {
		t.Fatal(err)
	}
	if !g.LiveParticipation[actor.ID] {
		t.Fatal("history action removed explicit join")
	}
	if err := change("liveJoin", false, window, nil); err != nil {
		t.Fatal(err)
	}
	if change("liveHistory", true, window, nil) == nil || g.liveJoined(actor.ID, now) || !g.HistorySince[actor.ID].IsZero() {
		t.Fatal("delayed permission rejoined a withdrawn player")
	}
}
