package main

import (
	"testing"
	"time"
)

func TestRoundsBoundariesPauseAndConsent(t *testing.T) {
	now := time.Date(2026, 12, 14, 1, 0, 0, 0, time.UTC)
	g := cityTestRoom(now)
	g.Status = waiting
	g.Deadline = nil
	cfg := locationSettings{Enabled: true, IntervalMinutes: 5, PublicationMode: "rounds"}
	if err := setLocationSharing(nil, nil, g, player{}, now, cfg); err != nil {
		t.Fatal(err)
	}
	if g.nextDeadline() != nil {
		t.Fatal("scheduled before start")
	}
	if err := g.control("start", now); err != nil {
		t.Fatal(err)
	}
	p := g.Players[0]
	one := now.Add(5 * time.Minute)
	if err := g.setLiveConsent(p, now, locationConsent{Scope: "liveAuto", Enabled: true}); err != nil {
		t.Fatal(err)
	}
	if !g.nextDeadline().Equal(one) || g.liveJoined(p.ID, one.Add(-time.Second)) {
		t.Fatal("round started early")
	}
	g.advance(one)
	if !g.liveJoined(p.ID, one) || !g.nextDeadline().Equal(one.Add(time.Minute)) {
		t.Fatal("start boundary")
	}
	g.SkipNext = map[string]time.Time{p.ID: one}
	if err := setLocationSharing(nil, nil, g, player{}, one.Add(time.Second), cfg); err != nil {
		t.Fatal(err)
	}
	if len(g.SkipNext) != 1 || !g.liveJoined(p.ID, one.Add(time.Second)) {
		t.Fatal("saving settings reopened the round")
	}
	g.advance(one.Add(time.Minute))
	two := one.Add(5 * time.Minute)
	if g.liveWindowOpen(one.Add(time.Minute)) || !g.nextDeadline().Equal(two) {
		t.Fatal("end boundary")
	}
	g.advance(two)
	if g.liveJoined(p.ID, two) || !g.SkipWindow[p.ID] || !g.LiveAutoConsent[p.ID] {
		t.Fatal("skip changed consent")
	}
	if err := g.setLiveConsent(p, two, locationConsent{Scope: "liveStop"}); err != nil {
		t.Fatal(err)
	}
	if err := g.control("pause", two.Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if g.liveWindowOpen(two) || g.nextDeadline() != nil || g.SkipWindow[p.ID] {
		t.Fatal("paused round not cleared")
	}
	resume := two.Add(time.Minute)
	if err := g.control("resume", resume); err != nil {
		t.Fatal(err)
	}
	if !g.LocationSharing.StartsAt.Equal(resume.Add(5*time.Minute)) || g.LiveAutoConsent[p.ID] {
		t.Fatal("resume timing or consent")
	}
}

func TestRoundsLateWakeAndPrivateEffects(t *testing.T) {
	now := time.Now().UTC()
	g := cityTestRoom(now)
	cfg := locationSettings{Enabled: true, PublicationMode: "rounds", IntervalMinutes: 5}
	if err := setLocationSharing(nil, nil, g, player{}, now, cfg); err != nil {
		t.Fatal(err)
	}
	p := g.Players[0]
	g.SkipNext = map[string]time.Time{p.ID: now}
	g.StayUntil = map[string]time.Time{p.ID: now.Add(time.Minute)}
	own := g.view(p, now, nil, nil)
	other := g.view(g.Players[1], now, nil, nil)
	if !own.SkipSharePending || own.StayUntil == nil || other.SkipSharePending || other.StayUntil != nil || len(other.Announcements) > 0 {
		t.Fatal("private status projection")
	}
	late := now.Add(9 * time.Minute)
	g.advance(late)
	if len(g.SkipNext) != 1 || len(g.StayUntil) > 0 || !g.nextDeadline().Equal(now.Add(10*time.Minute)) {
		t.Fatal("missed round consumed skip or drifted")
	}
	g.advance(late.Add(time.Minute))
	if !g.view(p, late.Add(time.Minute), nil, nil).SkipShareActive {
		t.Fatal("missing active skip")
	}
	g.advance(late.Add(2 * time.Minute))
	if len(g.SkipWindow) > 0 || g.liveWindowOpen(late.Add(2*time.Minute)) {
		t.Fatal("skip carried over")
	}
}

func TestTeamTaskSubmissionReleaseAndApproval(t *testing.T) {
	g := cityTestRoom(time.Now().UTC())
	g.Players = append(g.Players, player{ID: "mate", Role: human, Active: true})
	once, points := true, 4
	g.TaskConfigs = map[string]taskConfig{"q": {TeamOnce: &once, Points: &points}}
	g.Published["q"] = true
	for _, id := range []string{"human", "mate", "ghost"} {
		if err := g.claim(id, "q"); err != nil {
			t.Fatal(err)
		}
	}
	if err := g.submit("human", "q", "a"); err != nil {
		t.Fatal(err)
	}
	if g.submit("mate", "q", "b") == nil || !g.teamTaken("mate", "q") {
		t.Fatal("duplicate teammate")
	}
	if err := g.submit("ghost", "q", "c"); err != nil {
		t.Fatal(err)
	}
	if err := g.reviewSubmission("a", "reject", "", nil); err != nil {
		t.Fatal(err)
	}
	if err := g.submit("mate", "q", "d"); err != nil {
		t.Fatal(err)
	}
	if err := g.reviewSubmission("d", "approve", "", nil); err != nil {
		t.Fatal(err)
	}
	g.findPlayer("mate").Role = ghost
	if g.submit("human", "q", "e") == nil || g.findPlayer("mate").Score != 4 {
		t.Fatal("transfer reopened approved slot")
	}
}

func TestCityHTTPRetryDraftWithdrawalAndRestart(t *testing.T) {
	f := newFixture(t)
	path := f.create()
	a, b, c := f.join(path, "甲"), f.join(path, "乙"), f.join(path, "丙")
	f.action(path+"/control", testGM, controlInput{Action: "start"}, 200)
	ghostPlayer, h := f.team(path, a, b, c)
	p, mate := h[0], h[1]
	act := func(route, token string, in any, status int) { f.action(path+route, token, in, status) }
	yes, one := true, 1
	act("/v2/tasks", testGM, taskConfig{ID: "t01", TeamOnce: &yes, Published: &yes}, 200)
	for _, pl := range h {
		act("/tasks/t01/claim", pl.Token, emptyInput{}, 200)
	}
	answer := "证据"
	submit := reviewEdit{Kind: "task", TaskID: "t01", Answer: &answer, Action: "submit"}
	act("/v2/reviews", p.Token, submit, 200)
	if !f.state(path, mate.Token).Tasks[0].TeamTaken {
		t.Fatal("teammate missing lock")
	}
	act("/v2/reviews", mate.Token, submit, 409)
	draft := reviewEdit{ID: f.state(path, p.Token).Reviews[0].ID, Kind: "task", TaskID: "t01", Action: "draft"}
	act("/v2/reviews", p.Token, draft, 200)
	act("/v2/reviews", mate.Token, submit, 200)
	grant := func(effect string, recipient joinReply) string {
		act("/v2/cards", testGM, marketplaceCard{Title: effect, Status: "blocked", Effect: &effect}, 200)
		for _, card := range f.state(path, testGM).Cards {
			if cityEffect(card) == effect {
				act("/v2/players/"+recipient.PlayerID, testGM, playerChange{CardID: card.ID, CardOperation: "add", CardQuantity: &one, Reason: "奖励"}, 200)
				return "/v2/cards/" + card.ID + "/activate"
			}
		}
		t.Fatal("card not created")
		return ""
	}
	bonus := grant("bonus3", p)
	use := activation{PlayEffect: "bonus3", ExpectedCardQuantity: &one}
	act(bonus, mate.Token, use, 400)
	key := newKey()
	for i := 0; i < 2; i++ {
		f.expect("POST", path+bonus, p.Token, use, key, 200)
	}
	act(bonus, p.Token, use, 400)
	if f.state(path, p.Token).Viewer.Score != 3 {
		t.Fatal("duplicate points")
	}
	stay := grant("stay3", ghostPlayer)
	act(stay, ghostPlayer.Token, activation{PlayEffect: "stay3", ExpectedCardQuantity: &one, TargetID: p.PlayerID}, 200)
	f.restart()
	if f.state(path, p.Token).StayUntil == nil || f.state(path, mate.Token).StayUntil != nil {
		t.Fatal("stay after restart")
	}
	act("/tasks/t02/publish", testGM, emptyInput{}, 200)
	act("/tasks/t02/claim", p.Token, emptyInput{}, 409)
	act("/submissions", p.Token, map[string]string{"taskId": "t01", "answer": "证据"}, 409)
	submit.ID = draft.ID
	act("/v2/reviews", p.Token, submit, 409)
	act("/v2/reviews", p.Token, draft, 200)
}

func TestLiveSelectionEditDoesNotRevealOrRejoin(t *testing.T) {
	now := time.Now().UTC()
	g := cityTestRoom(now)
	p := g.Players[0]
	g.LiveAutoConsent = map[string]bool{p.ID: true}
	ids := []string{g.Players[1].ID}
	cfg := locationSettings{Enabled: true, IntervalMinutes: 1, PublicationMode: "manual", PublicActive: true, ParticipantIDs: &ids}
	update := func(at int, all bool) {
		cfg.AllPlayers = all
		if err := setLocationSharing(nil, nil, g, player{}, now.Add(time.Duration(at)*time.Second), cfg); err != nil {
			t.Fatal(err)
		}
	}
	g.SkipNext = map[string]time.Time{p.ID: now.Add(-time.Second)}
	update(0, false)
	if len(g.SkipNext) == 0 {
		t.Fatal("not listed")
	}
	update(1, true)
	if !g.SkipWindow[p.ID] || g.liveJoined(p.ID, now) {
		t.Fatal("mid-window addition bypassed skip")
	}
	cfg.PublicActive = false
	update(2, true)
	cfg.PublicActive = true
	update(3, true)
	if !g.liveJoined(p.ID, now.Add(3*time.Second)) {
		t.Fatal("existing authorization not restored")
	}
	if err := g.setLiveConsent(p, now.Add(4*time.Second), locationConsent{Scope: "liveJoin"}); err != nil {
		t.Fatal(err)
	}
	update(5, false)
	update(6, true)
	if g.liveJoined(p.ID, now.Add(6*time.Second)) {
		t.Fatal("editing selection overwrote opt-out")
	}
}

func TestLiveOldCoordinatesNotRepublished(t *testing.T) {
	now := time.Now().UTC()
	g := cityTestRoom(now)
	p := g.Players[0]
	g.PublicLocationConsent = map[string]bool{p.ID: true}
	g.Positions = map[string]position{p.ID: {Mode: "once", PlayerID: p.ID, UpdatedAt: now.Add(-time.Second)}}
	cfg := locationSettings{Enabled: true, IntervalMinutes: 1, PublicationMode: "manual", PublicActive: true}
	if err := setLocationSharing(nil, nil, g, player{}, now, cfg); err != nil {
		t.Fatal(err)
	}
	if len(g.view(g.Players[1], now, nil, nil).Positions) > 0 {
		t.Fatal("public viewer received stale private location")
	}
}
