package main

import (
	"testing"
	"time"
)

func TestLiveLocationAudienceAndCadence(t *testing.T) {
	start := time.Date(2026, 12, 8, 9, 0, 0, 0, time.UTC)
	end := start.Add(time.Minute)
	participant := player{ID: "human-1", Role: human, Active: true}
	opponent := player{ID: "ghost-1", Role: ghost, Active: true}
	host := player{ID: gm, Role: gm, Active: true}
	g := room{Status: active, Players: []player{participant, opponent}}
	settings := locationSettings{Enabled: true, IntervalMinutes: 1, PublicationMode: "automatic", StartsAt: &start, EndsAt: &end}
	before := start.Add(-time.Minute)
	if err := setLocationSharing(nil, nil, &g, host, before, settings); err != nil {
		t.Fatal(err)
	}
	if err := g.setLiveConsent(participant, before, locationConsent{Enabled: true, Scope: "liveAuto"}); err != nil {
		t.Fatal(err)
	}
	lat, lon, accuracy := 31.0, 121.0, 10.0
	send := func(actor player, mode string, at time.Time) error {
		return savePosition(nil, nil, &g, actor, at, locationInput{
			Mode: mode, Latitude: &lat, Longitude: &lon, Accuracy: &accuracy, SampledAt: &at,
		})
	}
	visible := func(actor player, now time.Time) int {
		var state snapshot
		g.populateLocation(&state, actor, now)
		return len(state.Positions)
	}
	if err := send(participant, "background", before); err != nil {
		t.Fatal(err)
	}
	if err := send(participant, "background", before.Add(10*time.Second)); err != nil {
		t.Fatal(err)
	}
	if !g.Positions[participant.ID].UpdatedAt.Equal(before) || visible(opponent, before) != 0 || visible(host, before) != 1 {
		t.Fatal("background timing or audience is incorrect")
	}
	if !g.advanceLiveWindow(start) || !g.liveJoined(participant.ID, start) || visible(opponent, start) != 0 {
		t.Fatal("scheduled start must join the player without publishing the private sample")
	}
	if err := send(participant, "live", start); err != nil {
		t.Fatal(err)
	}
	if err := send(opponent, "live", start); err == nil {
		t.Fatal("live sample accepted from player who did not join")
	}
	if err := send(participant, "live", start.Add(2*time.Second)); err != nil {
		t.Fatal(err)
	}
	if !g.Positions[participant.ID].UpdatedAt.Equal(start) || visible(opponent, start) != 1 {
		t.Fatal("live timing or audience is incorrect")
	}
	editedStart := start.Add(3 * time.Second)
	settings.StartsAt = &editedStart
	if err := setLocationSharing(nil, nil, &g, host, editedStart, settings); err != nil {
		t.Fatal(err)
	}
	if deadline := g.nextDeadline(); deadline == nil || !deadline.Equal(start.Add(20*time.Second)) {
		t.Fatal("a public point must expire before the end of the window")
	}
	if err := g.setLiveConsent(participant, editedStart, locationConsent{Scope: "liveJoin"}); err != nil {
		t.Fatal(err)
	}
	if g.liveJoined(participant.ID, editedStart) || visible(opponent, editedStart) != 0 {
		t.Fatal("leaving live sharing did not immediately hide the position")
	}
	if deadline := g.nextDeadline(); deadline == nil || !deadline.Equal(end) {
		t.Fatal("after removing the last live point the next deadline must be the end boundary")
	}
	if !g.advanceLiveWindow(end) || g.nextDeadline() != nil || !g.LiveAutoConsent[participant.ID] {
		t.Fatal("end of the scheduled window must retain only automatic background authorization")
	}
	if err := send(participant, "background", end); err != nil {
		t.Fatal(err)
	}
	if visible(opponent, end) != 0 || visible(host, end) != 1 {
		t.Fatal("private background position after window end has wrong audience")
	}
}

func TestLiveLocationParticipantSelection(t *testing.T) {
	now := time.Date(2026, 12, 9, 10, 0, 0, 0, time.UTC)
	alice := player{ID: "alice", Role: human, Active: true}
	bob := player{ID: "bob", Role: ghost, Active: true}
	host := player{ID: gm, Role: gm, Active: true}
	g := room{Status: active, Players: []player{alice, bob}, LiveAutoConsent: map[string]bool{alice.ID: true, bob.ID: true}}
	selected := []string{alice.ID}
	settings := locationSettings{Enabled: true, IntervalMinutes: 1, PublicationMode: "manual", PublicActive: true, ParticipantIDs: &selected}
	if err := setLocationSharing(nil, nil, &g, host, now, settings); err != nil {
		t.Fatal(err)
	}
	if !g.liveJoined(alice.ID, now) || g.liveJoined(bob.ID, now) {
		t.Fatal("automatic joining didn't respect the selection")
	}
	if err := g.setLiveConsent(bob, now, locationConsent{Enabled: true, Scope: "liveJoin"}); err == nil {
		t.Fatal("an excluded player could join manually")
	}
	g.Positions = map[string]position{
		alice.ID: {PlayerID: alice.ID, UpdatedAt: now, Mode: "live"},
		bob.ID:   {PlayerID: bob.ID, UpdatedAt: now, Mode: "background"},
	}
	var state snapshot
	g.populateLocation(&state, bob, now)
	if state.LiveLocationEligible || state.LocationSharing.ParticipantIDs != nil || len(state.Positions) != 2 {
		t.Fatal("excluded player should still see permitted public points and their own private point")
	}
	empty := []string{}
	settings.ParticipantIDs = &empty
	if err := setLocationSharing(nil, nil, &g, host, now, settings); err != nil {
		t.Fatal(err)
	}
	settings.ParticipantIDs = nil
	if err := setLocationSharing(nil, nil, &g, host, now, settings); err != nil {
		t.Fatal(err)
	}
	if g.liveJoined(alice.ID, now) || !g.LiveAutoConsent[alice.ID] || len(g.Positions) != 1 {
		t.Fatal("explicit empty selection and an omitted update must keep the allowlist empty and hide old public points")
	}
	settings.AllPlayers = true
	if err := setLocationSharing(nil, nil, &g, host, now, settings); err != nil {
		t.Fatal(err)
	}
	if !g.liveJoined(bob.ID, now) || g.LocationSharing.ParticipantIDs != nil {
		t.Fatal("all players must reset the selection")
	}
}
