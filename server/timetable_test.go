package main

import (
	"bytes"
	"encoding/json"
	"sync"
	"testing"
	"time"
)

func TestTimetablePauseAndOverlap(t *testing.T) {
	start := time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC)
	g := cityTestRoom(start)
	g.Status = waiting
	g.Deadline = nil
	g.DurationMinutes = 15
	gmUser := player{ID: gm, Role: gm, Active: true}
	plan := locationSettings{Enabled: true, PublicationMode: "timetable", IntervalMinutes: 1, ScheduleMinutes: []int{1, 2, 5, 10}, AudienceRule: "reciprocal"}
	if err := setLocationSharing(nil, nil, g, gmUser, start, plan); err != nil {
		t.Fatal(err)
	}
	view := g.view(gmUser, start, nil, nil)
	if view.LocationSharing.NextInSeconds == nil || *view.LocationSharing.NextInSeconds != 60 || g.nextDeadline() != nil {
		t.Fatal("wrong pregame countdown")
	}
	if err := g.control("start", start); err != nil {
		t.Fatal(err)
	}
	at := func(d time.Duration) time.Time { return start.Add(d) }
	if g.nextDeadline() == nil || !g.nextDeadline().Equal(at(time.Minute)) {
		t.Fatal("scheduled wake missing")
	}
	if g.advance(at(59 * time.Second)) {
		t.Fatal("premature activation")
	}
	if !g.advance(at(time.Minute)) || !g.liveWindowOpen(at(time.Minute)) {
		t.Fatal("slot did not activate")
	}
	window := g.windowID()
	if err := setLocationSharing(nil, nil, g, gmUser, at(time.Minute), plan); err == nil {
		t.Fatal("edited while active")
	}
	g.advance(at(3 * time.Minute))
	if g.windowID() != window || !g.liveWindowOpen(at(3*time.Minute)) {
		t.Fatal("overlap replaced the open round")
	}
	if err := endLocationWindow(nil, nil, g, gmUser, at(3*time.Minute), endWindowInput{window}); err != nil {
		t.Fatal(err)
	}
	if g.windowID() != "" || !g.nextDeadline().Equal(at(5*time.Minute)) {
		t.Fatal("missed slot replayed")
	}
	if err := g.control("pause", at(4*time.Minute)); err != nil {
		t.Fatal(err)
	}
	if g.nextDeadline() != nil || g.advance(at(time.Hour)) {
		t.Fatal("time advanced while paused")
	}
	plan.AudienceRule = "all"
	if err := setLocationSharing(nil, nil, g, gmUser, at(time.Hour), plan); err == nil {
		t.Fatal("audience rule changed")
	}
	plan.AudienceRule = "reciprocal"
	plan.ScheduleMinutes = []int{1, 2, 3, 6}
	if err := setLocationSharing(nil, nil, g, gmUser, at(time.Hour), plan); err != nil {
		t.Fatal(err)
	}
	if v := g.view(gmUser, at(time.Hour), nil, nil); v.LocationSharing.NextInSeconds == nil || *v.LocationSharing.NextInSeconds != 120 {
		t.Fatal("pause lost remaining seconds")
	}
	resume := at(time.Hour)
	if err := g.control("resume", resume); err != nil {
		t.Fatal(err)
	}
	if !g.nextDeadline().Equal(resume.Add(2 * time.Minute)) {
		t.Fatal("shifted after pause")
	}
	next := resume.Add(2 * time.Minute)
	g.advance(next)
	if g.windowID() == "" || g.windowID() == window {
		t.Fatal("new window missing")
	}
	if err := endLocationWindow(nil, nil, g, gmUser, next, endWindowInput{window}); err == nil {
		t.Fatal("stale end hit new round")
	}
	if err := g.control("pause", next); err != nil || g.windowID() != "" {
		t.Fatal("pause kept sharing")
	}
	if err := g.control("resume", next.Add(time.Minute)); err != nil || g.windowID() != "" {
		t.Fatal("consumed slot reopened")
	}
}

func TestTimetableValidationAndFreeze(t *testing.T) {
	for _, minutes := range [][]int{nil, {0}, {3, 1}, {1, 1}, {15}, {1, 16}} {
		if validateSchedule("timetable", minutes, 15, "all") == nil {
			t.Fatalf("accepted %v", minutes)
		}
	}
	if validateSchedule("manual", []int{1}, 15, "all") == nil || validateSchedule("manual", nil, 15, "any") == nil {
		t.Fatal("malformed plan accepted")
	}
	at := time.Now().UTC()
	g := cityTestRoom(at)
	end := at.Add(2 * time.Minute)
	g.TaskConfigs = map[string]taskConfig{"t": {EndsAt: &end, DurationMinutes: 2}}
	g.Published["t"] = true
	g.StayUntil = map[string]time.Time{"human": end}
	g.Penalties = map[string]zonePenalty{"z": {StartsAt: at, EndsAt: end, Status: active}}
	if err := g.control("pause", at.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	if g.advance(at.Add(time.Hour)) || g.nextDeadline() != nil {
		t.Fatal("paused side timers ran")
	}
	if err := savePosition(nil, nil, g, g.Players[0], at.Add(time.Hour), locationInput{}); err == nil || err.Error() != "wrong_phase" {
		t.Fatal("paused sample accepted")
	}
	resume := at.Add(time.Hour)
	if err := g.control("resume", resume); err != nil {
		t.Fatal(err)
	}
	for _, deadline := range []time.Time{*g.TaskConfigs["t"].EndsAt, g.StayUntil["human"], g.Penalties["z"].EndsAt} {
		if !deadline.Equal(resume.Add(time.Minute)) {
			t.Fatal("lost remaining duration")
		}
	}
}

func TestReciprocityAndRoundConsent(t *testing.T) {
	start := time.Now().UTC()
	g := cityTestRoom(start)
	yes, no := true, false
	g.LocationSharing = locationSettings{Enabled: true, PublicationMode: "manual", PublicActive: true, AudienceRule: "reciprocal", RetainLastPoint: &yes}
	a, b := g.Players[0], g.Players[1]
	g.advance(start)
	consent := func(p player, enabled bool, keep *bool) {
		t.Helper()
		if err := g.setLiveConsent(p, start, locationConsent{Scope: "liveJoin", Enabled: enabled, WindowID: g.windowID(), HistoryConsent: keep}); err != nil {
			t.Fatal(err)
		}
	}
	send := func(p player, seconds int) {
		t.Helper()
		now := start.Add(time.Duration(seconds) * time.Second)
		lat, lon, acc := 22., 111., 5.
		if err := savePosition(nil, nil, g, p, now, locationInput{Mode: "live", SampledAt: &now, Latitude: &lat, Longitude: &lon, Accuracy: &acc}); err != nil {
			t.Fatal(err)
		}
	}
	consent(a, true, &yes)
	send(a, 0)
	consent(b, true, nil)
	if v := g.view(b, start, nil, nil); v.CanViewLive || len(v.Positions) != 0 {
		t.Fatal("joined without contributing")
	}
	send(b, 0)
	if v := g.view(b, start, nil, nil); !v.CanViewLive || len(v.Positions) != 2 || v.HistoryConsent {
		t.Fatal("fresh point did not unlock reciprocal view")
	}
	send(a, 15)
	if v := g.view(b, start.Add(21*time.Second), nil, nil); v.CanViewLive || len(v.Positions) != 0 {
		t.Fatal("expired contribution grants access")
	}
	consent(a, true, &no)
	if len(g.LastPublicPoint) != 0 || !g.liveJoined(a.ID, start) {
		t.Fatal("withdrawing consent should not end live participation")
	}
	consent(a, true, &yes)
	send(a, 21)
	consent(a, false, nil)
	if len(g.LastPublicPoint) > 0 {
		t.Fatal("round exit retained a point")
	}
	if err := g.setLiveConsent(a, start, locationConsent{Scope: "liveAuto", Enabled: true}); err != nil || g.liveJoined(a.ID, start) {
		t.Fatal("auto undid explicit exit")
	}
	g.SkipWindow = map[string]bool{a.ID: true}
	if !g.canViewLive(a, start) || g.liveJoined(a.ID, start) {
		t.Fatal("exemption failed")
	}
	for _, todo := range g.view(a, start, nil, nil).Todos {
		if todo.TargetID == "sharing" {
			t.Fatal("exempt player was invited")
		}
	}
	g.finishLiveWindow(start.Add(time.Minute))
	if len(g.pendingRounds) != 1 || len(g.pendingRounds[0].Positions) > 0 || len(g.HistorySince) != 0 {
		t.Fatal("unauthorized history persisted")
	}
}

func TestLocationHistoryIsolationAndExpiry(t *testing.T) {
	f := newFixture(t)
	yes := true
	preset := openingPreset{Version: 1, LocationMode: "timetable", ScheduleMinutes: []int{1, 15}, TaskIDs: []string{}, RetainLastPoint: &yes}
	input := createInput{Name: "时刻表", DurationMinutes: 15, GhostCount: 1, RulesVersion: 2, Preset: &preset}
	f.action("", testGM, input, 400)
	preset.ScheduleMinutes = []int{1, 3}
	path := "/" + parse[roomReply](t, f.expect("POST", "", testGM, input, newKey(), 200)).Code
	p := f.join(path, "甲")
	q := f.join(path, "乙")
	f.action(path+"/control", testGM, controlInput{Action: "start"}, 200)
	// Advance a test match without waiting a wall-clock minute.
	if _, err := f.pool.Exec(f.ctx, `UPDATE rooms SET state=jsonb_set(jsonb_set(state,'{Deadline}',to_jsonb(clock_timestamp()+interval '13 minutes 59 seconds')),'{LocationSharing,startsAt}',to_jsonb(clock_timestamp()-interval '1 second')) WHERE code=$1`, path[1:]); err != nil {
		t.Fatal(err)
	}
	gmState := f.state(path, testGM)
	id := gmState.LiveWindowID
	if id == "" {
		t.Fatal("timetable did not start")
	}
	post := func(token string, keep bool) {
		f.action(path+"/v2/location/consent", token, locationConsent{WindowID: id, Enabled: true, Scope: "liveJoin", HistoryConsent: &keep}, 200)
		now := time.Now().UTC()
		lat, lon, acc := 31., 121., 9.
		sample := locationInput{Mode: "live", WindowID: "previous", SampledAt: &now, Latitude: &lat, Longitude: &lon, Accuracy: &acc}
		f.action(path+"/v2/location", token, sample, 409)
		sample.WindowID = id
		f.action(path+"/v2/location", token, sample, 200)
	}
	post(p.Token, true)
	post(q.Token, false)
	f.action(path+"/v2/location/end", p.Token, endWindowInput{id}, 403)
	var wg sync.WaitGroup
	statuses := make(chan int, 2)
	for range 2 {
		wg.Go(func() {
			s, _, _ := f.request("POST", path+"/v2/location/end", testGM, endWindowInput{id}, newKey(), "")
			statuses <- s
		})
	}
	wg.Wait()
	a, b := <-statuses, <-statuses
	if !((a == 200 && b == 409) || (a == 409 && b == 200)) {
		t.Fatalf("concurrent end got %d %d", a, b)
	}
	if state := f.state(path, testGM); state.LocationHistoryCount != 1 || len(state.Positions) > 0 {
		t.Fatal("wrong history or live map after seal")
	}
	f.action(path+"/control", testGM, controlInput{Action: "end"}, 200)
	f.restart()
	expiry := f.state(path, testGM).HistoryExpiresAt
	if expiry == nil || time.Until(*expiry) < 23*time.Hour+59*time.Minute || time.Until(*expiry) > 24*time.Hour+time.Second {
		t.Fatal("24h expiry missing")
	}
	history := path + "/v2/location/history"
	f.expect("GET", history, p.Token, nil, "", 401)
	raw := f.expect("GET", history, testGM, nil, "", 200)
	type response struct {
		LocationHistory []locationHistoryRound `json:"locationHistory"`
	}
	rounds := parse[response](t, raw).LocationHistory
	if len(rounds) != 1 || len(rounds[0].Positions) != 1 || rounds[0].Positions[0].PlayerID != p.PlayerID {
		t.Fatal("history included unauthorized point")
	}
	for _, token := range []string{testGM, p.Token, q.Token} {
		state := f.expect("GET", path, token, nil, "", 200)
		if bytes.Contains(state, []byte("latitude")) || (token != testGM && bytes.Contains(state, []byte("historyExpiresAt"))) {
			t.Fatal("history leaked via room")
		}
	}
	if _, err := f.pool.Exec(f.ctx, `UPDATE rooms SET deadline=clock_timestamp()-interval '1 second',state=jsonb_set(state,'{HistoryExpiresAt}',to_jsonb(clock_timestamp()-interval '1 second')) WHERE code=$1`, path[1:]); err != nil {
		t.Fatal(err)
	}
	if err := f.app.store.checkDeadlines(f.ctx); err != nil {
		t.Fatal(err)
	}
	if len(parse[response](t, f.expect("GET", history, testGM, nil, "", 200)).LocationHistory) > 0 {
		t.Fatal("expired history returned")
	}
	var records, reports int
	var report []byte
	if err := f.pool.QueryRow(f.ctx, "SELECT (SELECT count(*) FROM location_rounds), (SELECT count(*) FROM match_reports), (SELECT report FROM match_reports LIMIT 1)").Scan(&records, &reports, &report); err != nil {
		t.Fatal(err)
	}
	if records != 0 || reports != 1 || bytes.Contains(report, []byte("latitude")) || !json.Valid(report) {
		t.Fatal("expiry did not remove points independently of report")
	}
}

func TestEditPausedMatch(t *testing.T) {
	f := newFixture(t)
	path := f.create()
	one := f.join(path, "一")
	f.join(path, "二")
	f.action(path+"/v2/location/settings", testGM, locationSettings{Enabled: true, PublicationMode: "timetable", ScheduleMinutes: []int{3, 10}, IntervalMinutes: 1}, 200)
	f.action(path+"/control", testGM, controlInput{Action: "start"}, 200)
	edit := pausedMatchInput{Name: "延长回合", DurationMinutes: 20, Reason: "天气原因", ExpectedRevision: 1}
	f.action(path+"/v2/match", testGM, edit, 409)
	f.action(path+"/control", testGM, controlInput{Action: "pause"}, 200)
	before := f.state(path, testGM)
	edit.ExpectedRevision = before.Revision
	f.action(path+"/v2/match", one.Token, edit, 403)
	edit.DurationMinutes = 10
	f.action(path+"/v2/match", testGM, edit, 400)
	edit.DurationMinutes = 20
	f.action(path+"/v2/match", testGM, edit, 200)
	f.action(path+"/v2/match", testGM, edit, 409)
	updated := f.state(path, one.Token)
	if updated.Name != edit.Name || updated.Status != paused || updated.RemainingSeconds != before.RemainingSeconds+300 || len(updated.Reviews) > 0 || *updated.LocationSharing.NextInSeconds != *before.LocationSharing.NextInSeconds {
		t.Fatal("paused edit changed game progress or leaked notes")
	}
	if gmState := f.state(path, testGM); len(gmState.Reviews) != 1 || gmState.Reviews[0].Note != edit.Reason {
		t.Fatal("lost referee reason")
	}
}

func TestSameWindowConsentBoundaryAndReceipt(t *testing.T) {
	g := cityTestRoom(time.Now().UTC())
	player := g.Players[0]
	start := g.Deadline.Add(-15 * time.Minute)
	g.LocationSharing = locationSettings{Enabled: true, PublicationMode: "manual", PublicActive: true, IntervalMinutes: 1}
	g.advance(start)
	for _, at := range []int{0, 4, 6} {
		if err := g.setLiveConsent(player, start.Add(time.Duration(at)*time.Second), locationConsent{WindowID: g.windowID(), Scope: "liveJoin", Enabled: at != 4}); err != nil {
			t.Fatal(err)
		}
	}
	late := start.Add(5 * time.Second)
	lat, lon, acc := 21., 109., 7.
	now := start.Add(7 * time.Second)
	if err := savePosition(nil, nil, g, player, now, locationInput{WindowID: g.windowID(), Mode: "live", SampledAt: &late, Latitude: &lat, Longitude: &lon, Accuracy: &acc}); err != nil || len(g.Positions) != 0 {
		t.Fatal("sample from withdrawn period was published")
	}
	f := newFixture(t)
	path := f.create()
	a := f.join(path, "甲")
	f.join(path, "乙")
	f.action(path+"/v2/location/settings", testGM, g.LocationSharing, 200)
	f.action(path+"/control", testGM, controlInput{Action: "start"}, 200)
	state := f.state(path, a.Token)
	f.action(path+"/v2/location/consent", a.Token, locationConsent{WindowID: state.LiveWindowID, Scope: "liveJoin", Enabled: true}, 200)
	at := time.Now().UTC()
	in := locationInput{Mode: "live", WindowID: state.LiveWindowID, SampledAt: &at, Latitude: &lat, Longitude: &lon, Accuracy: &acc}
	for _, want := range []bool{true, false} {
		result := parse[positionReceipt](t, f.expect("POST", path+"/v2/location", a.Token, in, newKey(), 200))
		if !result.OK || result.Accepted != want {
			t.Fatal("duplicate was acknowledged as a new update")
		}
	}
}

func TestHistoryAppliesAtSampleTime(t *testing.T) {
	start := time.Now().UTC()
	g := cityTestRoom(start)
	p := g.Players[0]
	yes := true
	g.LocationSharing = locationSettings{Enabled: true, PublicationMode: "manual", PublicActive: true, RetainLastPoint: &yes}
	g.LiveAutoConsent = map[string]bool{p.ID: true}
	g.advance(start)
	at := func(s int) time.Time { return start.Add(time.Duration(s) * time.Second) }
	consent := func(s int, retain bool) {
		t.Helper()
		if err := g.setLiveConsent(p, at(s), locationConsent{Scope: "liveJoin", WindowID: g.windowID(), Enabled: true, HistoryConsent: &retain}); err != nil {
			t.Fatal(err)
		}
	}
	sample := func(s int, delivered int, saved bool) {
		t.Helper()
		stamp := at(s)
		lat, lon, acc := 1., 1., 5.
		err := savePosition(nil, nil, g, p, at(delivered), locationInput{WindowID: g.windowID(), Mode: "live", Latitude: &lat, Longitude: &lon, Accuracy: &acc, SampledAt: &stamp})
		if err != nil || !g.Positions[p.ID].UpdatedAt.Equal(stamp) {
			t.Fatal("history authorization interfered with live position")
		}
		if _, ok := g.LastPublicPoint[p.ID]; ok != saved {
			t.Fatalf("unexpected history decision for sample at %d delivered at %d", s, delivered)
		}
	}
	consent(5, true)
	sample(4, 6, false)
	sample(9, 10, true)
	consent(11, false)
	consent(15, true)
	sample(14, 16, false)
	consent(20, true)
	sample(19, 21, true)
	g.finishLiveWindow(at(25))
	if len(g.pendingRounds) != 1 || len(g.pendingRounds[0].Positions) != 1 || !g.pendingRounds[0].Positions[0].UpdatedAt.Equal(at(19)) {
		t.Fatal("history included the wrong sample")
	}
}
