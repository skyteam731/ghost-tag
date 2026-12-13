package main

import (
	"bytes"
	"encoding/json"
	"os"
	"slices"
	"testing"
	"time"
)

func TestOpeningPresets(t *testing.T) {
	tasks, err := loadCatalog()
	if err != nil {
		t.Fatal(err)
	}
	cards := make(map[string]task)
	for _, c := range tasks {
		cards[c.ID] = c
	}
	raw, err := os.ReadFile("portal/presets.json")
	if err != nil {
		t.Fatal(err)
	}
	var presets []struct {
		openingPreset
		Name            string
		DurationMinutes int
		GhostCount      int
	}
	if err := json.Unmarshal(raw, &presets); err != nil || len(presets) != 3 {
		t.Fatalf("invalid portal presets: %v", err)
	}
	for _, p := range presets {
		if err := p.validate(2, cards); err != nil || p.Name == "" || p.DurationMinutes < 1 || p.GhostCount < 1 {
			t.Fatalf("cannot open %q: %v", p.Name, err)
		}
		g := newRoom("ABCDEF", p.Name, p.DurationMinutes, p.GhostCount)
		p.apply(g)
		if len(g.Published) != len(p.TaskIDs) || g.LocationSharing.disabled() != (p.LocationMode == "off") || g.liveWindowOpen(time.Now()) {
			t.Fatalf("bad opening state for %q", p.Name)
		}
		for _, id := range p.TaskIDs {
			if !g.Published[id] {
				t.Errorf("%q missing %s", p.Name, id)
			}
		}
	}
	for _, p := range []openingPreset{
		{Version: 2, LocationMode: "off", TaskIDs: []string{}},
		{Version: 1, LocationMode: "off"},
		{Version: 1, LocationMode: "off", TaskIDs: []string{"t01", "t01"}},
		{Version: 1, LocationMode: "manual", TaskIDs: []string{"t53"}},
		{Version: 1, LocationMode: "manual", TaskIDs: make([]string, 53)},
		{Version: 1, LocationMode: "always", TaskIDs: []string{"t01"}},
	} {
		if p.validate(2, cards) == nil {
			t.Fatalf("invalid preset accepted: %+v", p)
		}
	}
	empty := openingPreset{Version: 1, LocationMode: "manual", TaskIDs: []string{}}
	if empty.validate(2, cards) != nil || empty.validate(0, cards) == nil {
		t.Fatal("an intentionally empty set is valid only for expanded rooms")
	}
}

func TestReadyRosterAndStartGuard(t *testing.T) {
	now := time.Date(2026, 12, 12, 8, 0, 0, 0, time.UTC)
	one := player{ID: "one", Role: unassigned, Active: true}
	two := player{ID: "two", Role: unassigned, Active: true}
	host := player{Role: gm, ID: gm, Active: true}
	g := newRoom("ABCDEF", "准备", 15, 1)
	g.Players = []player{one, two}
	a := api{}
	if state := g.view(host, now, nil, nil); state.ReadyPlayerIDs == nil || *state.ReadyPlayerIDs == nil || len(*state.ReadyPlayerIDs) != 0 {
		t.Fatal("new clients must distinguish an empty list from a legacy server")
	}
	yes, no := true, false
	if setReady(nil, nil, g, host, now, readyInput{Ready: &yes}) == nil || setReady(nil, nil, g, one, now, readyInput{}) == nil {
		t.Fatal("host or omitted ready field must not change a player")
	}
	for _, op := range []*bool{&yes, &no, &yes, &yes} {
		if err := setReady(nil, nil, g, one, now, readyInput{Ready: op}); err != nil || g.Ready[one.ID] != *op {
			t.Fatalf("set ready: %v", err)
		}
	}
	if !slices.Equal(*g.view(two, now, nil, nil).ReadyPlayerIDs, []string{one.ID}) {
		t.Fatal("wrong ready player")
	}
	stale := g.Revision - 1
	if a.control(nil, nil, g, host, now, controlInput{Action: "start", ExpectedRevision: &stale}) == nil || g.Status != waiting {
		t.Fatal("stale confirmation started a game")
	}
	if err := a.leave(nil, nil, g, one, now, emptyInput{}); err != nil || len(g.Ready) != 0 {
		t.Fatal("leaving did not discard readiness")
	}
	g.Players = append(g.Players, player{ID: "three", Role: unassigned, Active: true})
	if err := a.control(nil, nil, g, host, now, controlInput{Action: "start"}); err != nil {
		t.Fatal(err)
	}
	if g.Ready != nil || g.view(two, now, nil, nil).ReadyPlayerIDs != nil || setReady(nil, nil, g, two, now, readyInput{Ready: &yes}) == nil {
		t.Fatal("ready should be absent and locked after start")
	}
}

func TestSharingWindowOptOutAndRoomStop(t *testing.T) {
	start := time.Date(2026, 12, 12, 8, 0, 0, 0, time.UTC)
	one := player{ID: "one", Role: unassigned, Active: true}
	two := player{ID: "two", Role: unassigned, Active: true}
	host := player{Role: gm, ID: gm, Active: true}
	g := newRoom("ABCDEF", "位置", 15, 1)
	g.Players = []player{one, two}
	auto := openingPreset{LocationMode: "automatic", Version: 1, TaskIDs: []string{}}
	auto.apply(g)
	permit := locationConsent{Scope: "liveAuto", Enabled: true}
	if err := setLocationConsent(nil, nil, g, one, start, permit); err != nil {
		t.Fatal(err)
	}
	if g.liveJoined(one.ID, start) || savePosition(nil, nil, g, one, start, locationInput{Mode: "background"}) == nil {
		t.Fatal("the lobby may grant consent but cannot collect positions")
	}
	if err := g.control("start", start); err != nil {
		t.Fatal(err)
	}
	first := g.windowID()
	if first == "" || !g.liveJoined(one.ID, start) {
		t.Fatal("start did not open an automatic window")
	}
	lat, lon, acc := 31.0, 121.0, 5.0
	sample := locationInput{Mode: "live", Latitude: &lat, Longitude: &lon, Accuracy: &acc, SampledAt: &start}
	if err := savePosition(nil, nil, g, one, start, sample); err != nil {
		t.Fatal(err)
	}
	if len(g.view(two, start, nil, nil).Positions) != 1 {
		t.Fatal("joined player missing from public view")
	}
	skip := locationConsent{Scope: "liveJoin", WindowID: first, Enabled: false}
	if err := setLocationConsent(nil, nil, g, one, start, skip); err != nil {
		t.Fatal(err)
	}
	change := func(in locationSettings, at time.Time) {
		if err := setLocationSharing(nil, nil, g, host, at, in); err != nil {
			t.Fatal(err)
		}
	}
	exclude := []string{two.ID}
	s := g.LocationSharing
	s.ParticipantIDs = &exclude
	change(s, start)
	s.AllPlayers = true
	change(s, start)
	if g.liveJoined(one.ID, start) || len(g.Positions) != 0 || !g.LiveAutoConsent[one.ID] {
		t.Fatal("editing the list reset a public opt-out or private grant")
	}
	s.Enabled = false
	change(s, start)
	s.Enabled = true
	next := start.Add(10 * time.Second)
	change(s, next)
	if g.windowID() == first || !g.liveJoined(one.ID, next) {
		t.Fatal("subsequent automatic window failed")
	}
	if err := setLocationConsent(nil, nil, g, one, next, skip); err != nil || !g.liveJoined(one.ID, next) {
		t.Fatal("late exit stopped a later window")
	}
	skip.Enabled = true
	if setLocationConsent(nil, nil, g, one, next, skip) == nil {
		t.Fatal("late join entered a later window")
	}
	sample.SampledAt = &next
	if err := savePosition(nil, nil, g, one, next, sample); err != nil {
		t.Fatal(err)
	}
	s.Enabled = false
	change(s, next)
	if len(g.view(host, next, nil, nil).Positions) != 0 {
		t.Fatal("closed window retained a public point")
	}
	sample.Mode = "background"
	if err := savePosition(nil, nil, g, one, next, sample); err != nil {
		t.Fatal(err)
	}
	if len(g.view(host, next, nil, nil).Positions) != 1 || len(g.view(two, next, nil, nil).Positions) != 0 {
		t.Fatal("only the host and the submitting player should see a private point")
	}
	g.PenaltyLocationConsent = map[string]bool{one.ID: true}
	off := true
	s.SharingDisabled = &off
	change(s, next)
	if len(g.Positions) > 0 || g.LiveAutoConsent[one.ID] || !g.PenaltyLocationConsent[one.ID] ||
		setLocationConsent(nil, nil, g, one, next, permit) == nil || savePosition(nil, nil, g, one, next, sample) == nil {
		t.Fatal("master stop must discard map grants and points but preserve independent zone consent")
	}
	s.SharingDisabled = nil
	s.Enabled = true
	if setLocationSharing(nil, nil, g, host, next, s) == nil {
		t.Fatal("legacy client reopened a disabled room")
	}
	on := false
	s.SharingDisabled = &on
	change(s, next)
	if g.LiveAutoConsent[one.ID] || g.liveJoined(one.ID, next) {
		t.Fatal("re-enabling restored revoked consent")
	}
}

func TestLobbyAPIAndRecovery(t *testing.T) {
	f := newFixture(t)
	cfg := &openingPreset{Version: 1, LocationMode: "automatic", TaskIDs: []string{"t01", "t12"}}
	input := createInput{Name: "城市短赛", DurationMinutes: 15, GhostCount: 1, RulesVersion: 2, Preset: cfg}
	key := newKey()
	first := f.expect("POST", "", testGM, input, key, 200)
	if !bytes.Equal(first, f.expect("POST", "", testGM, input, key, 200)) {
		t.Fatal("duplicate setup returned another room")
	}
	code := "/" + parse[roomReply](t, first).Code
	cfg.TaskIDs = []string{"t54"}
	f.expect("POST", "", testGM, input, newKey(), 400)
	one, two := f.join(code, "小叶"), f.join(code, "小陈")
	state := f.state(code, two.Token)
	if len(state.Tasks) != 2 || state.ReadyPlayerIDs == nil || len(*state.ReadyPlayerIDs) != 0 || state.LocationSharing.PublicActive {
		t.Fatal("new room missing its pending opening setup")
	}
	path := code + "/v2/ready"
	body := map[string]bool{"ready": true}
	f.action(path, testGM, body, 403)
	f.action(path, one.Token, emptyInput{}, 400)
	f.action(path, one.Token, map[string]any{"ready": true, "playerId": two.PlayerID}, 400)
	key = newKey()
	f.expect("POST", path, one.Token, body, key, 200)
	after := f.state(code, testGM)
	f.expect("POST", path, one.Token, body, key, 200)
	if f.state(code, testGM).Revision != after.Revision || !slices.Equal(*after.ReadyPlayerIDs, []string{one.PlayerID}) {
		t.Fatal("duplicate ready event or wrong member changed")
	}
	f.action(code+"/control", testGM, controlInput{Action: "start", ExpectedRevision: &state.Revision}, 409)
	f.action(code+"/v2/location/consent", one.Token, locationConsent{Scope: "liveAuto", Enabled: true}, 200)
	f.restart()
	fresh := f.state(code, testGM)
	if !slices.Equal(*fresh.ReadyPlayerIDs, []string{one.PlayerID}) {
		t.Fatal("readiness lost on restart")
	}
	f.action(code+"/control", testGM, controlInput{Action: "start", ExpectedRevision: &fresh.Revision}, 200)
	f.action(path, two.Token, body, 409)
	current := f.state(code, one.Token)
	if current.Status != active || current.ReadyPlayerIDs != nil || !current.LiveLocationJoined || current.LiveWindowID == "" || len(current.Positions) > 0 {
		t.Fatal("start should publish roles, clear readiness, and open location without any old point")
	}
}
