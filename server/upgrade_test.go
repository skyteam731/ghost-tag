package main

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"image"
	"image/jpeg"
	"io"
	"net/http"
	"slices"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
)

func TestUpgradeRoomWorkflow(t *testing.T) {
	f := newFixture(t)
	created := f.expect("POST", "", testGM, createInput{Name: "新版验收", DurationMinutes: 15, GhostCount: 1, RulesVersion: 2}, newKey(), 200)
	code := "/" + parse[roomReply](t, created).Code
	one, two := f.join(code, "甲"), f.join(code, "乙")
	state := func(token string) snapshot { return f.state(code, token) }
	action := func(route, token string, data any, expected int) { f.action(code+route, token, data, expected) }
	action("/v2/cards", testGM, marketplaceCard{Title: "候补卡", Status: "waitlist", Price: 2}, 200)
	action("/v2/cards", testGM, marketplaceCard{Title: "奖励卡", Status: "blocked"}, 200)
	shops := state(testGM).Cards
	cardID := shops[slices.IndexFunc(shops, func(c marketplaceCard) bool { return c.Status == "waitlist" })].ID
	rewardID := shops[slices.IndexFunc(shops, func(c marketplaceCard) bool { return c.Status == "blocked" })].ID
	publish, points := true, 8
	action("/v2/tasks", testGM, taskConfig{ID: "t01", Tags: []string{"街区", "观察"}, Points: &points, DurationMinutes: 10, Published: &publish}, 200)
	published := state(testGM).Tasks[0]
	if !published.Published || published.EndsAt != nil || published.DurationMinutes != 10 || published.Points != 8 {
		t.Fatalf("bad live task config: %+v", published)
	}
	action("/v2/tasks", testGM, taskConfig{ID: "t02", Title: "获得卡片", RewardCardID: rewardID, Published: &publish}, 200)
	action("/control", testGM, controlInput{Action: "start"}, 200)
	if opening := state(testGM); opening.Tasks[0].EndsAt == nil || !opening.Tasks[0].EndsAt.Equal(opening.Deadline.Add(-5*time.Minute)) {
		t.Fatal("the opening task did not start with the game clock")
	}
	hunter, humans := f.team(code, one, two)
	participant := humans[0]
	action("/tasks/t01/claim", participant.Token, emptyInput{}, 200)
	answer := "已完成观察"
	action("/v2/reviews", participant.Token, reviewEdit{Kind: "task", Action: "draft", TaskID: "t01", Answer: &answer}, 200)
	draft := state(participant.Token).Reviews[0]
	if draft.Status != "draft" || draft.Answer != answer || len(state(testGM).Reviews) > 0 {
		t.Fatal("draft visibility or content incorrect")
	}
	action("/v2/reviews", hunter.Token, reviewEdit{ID: draft.ID, Kind: "task", Action: "submit"}, 404)
	action("/v2/reviews", participant.Token, reviewEdit{ID: draft.ID, Kind: "task", Action: "submit"}, 200)
	action("/v2/reviews", participant.Token, reviewEdit{ID: draft.ID, Kind: "task", Action: "draft"}, 200)
	action("/v2/reviews", participant.Token, reviewEdit{ID: draft.ID, Kind: "task", Action: "submit"}, 200)
	decision := "/v2/reviews/" + draft.ID + "/decision"
	action(decision, testGM, reviewInput{Decision: "approve"}, 409)
	revised := state(testGM).Reviews[0]
	stale := revised.Revision
	answer = "更新后的文字凭证"
	action("/v2/reviews", participant.Token, reviewEdit{ID: draft.ID, Kind: "task", Action: "submit", Answer: &answer}, 200)
	action(decision, testGM, reviewInput{Decision: "approve", ExpectedRevision: &stale}, 409)
	if state(testGM).Scores.Human != 0 {
		t.Fatal("stale review changed score")
	}
	revised = state(testGM).Reviews[0]
	if revised.Answer != answer || revised.Revision <= stale {
		t.Fatal("review content or revision did not advance")
	}
	action(decision, testGM, reviewInput{Decision: "approve", ExpectedRevision: &revised.Revision}, 200)
	if state(testGM).Scores.Human != 8 {
		t.Fatal("missing team score")
	}
	action("/v2/cards/"+rewardID+"/purchase", participant.Token, emptyInput{}, 409)
	action("/v2/cards/"+cardID+"/purchase", participant.Token, emptyInput{}, 200)
	s := state(testGM)
	buy := s.Reviews[slices.IndexFunc(s.Reviews, func(r reviewRecord) bool { return r.Kind == "purchase" })]
	if buy.Status != pending || s.Scores.Human != 8 {
		t.Fatal("candidate purchase changed score before review")
	}
	action("/v2/reviews/"+buy.ID+"/decision", testGM, reviewInput{Decision: "approve"}, 200)
	s = state(participant.Token)
	if s.Scores.Human != 6 || len(s.Inventory) != 1 || s.Inventory[0].Quantity != 1 {
		t.Fatal("incorrect sale")
	}
	delta := 3
	action("/v2/players/"+participant.PlayerID, testGM, playerChange{Delta: &delta}, 400)
	action("/v2/players/"+participant.PlayerID, testGM, playerChange{Delta: &delta, Reason: "现场补分"}, 200)
	if state(testGM).Scores.Human != 9 {
		t.Fatal("incorrect score after adjustment")
	}
	action("/captures", hunter.Token, captureInput{TargetID: participant.PlayerID}, 400)
	action("/v2/reviews", hunter.Token, reviewEdit{Kind: "capture", Action: "submit", TargetID: participant.PlayerID}, 400)
	var jpg bytes.Buffer
	if err := jpeg.Encode(&jpg, image.NewRGBA(image.Rect(0, 0, 8, 8)), nil); err != nil {
		t.Fatal(err)
	}
	photo := base64.StdEncoding.EncodeToString(jpg.Bytes())
	action("/v2/reviews", hunter.Token, reviewEdit{Kind: "capture", Action: "draft", TargetID: participant.PlayerID, Photo: &photo}, 200)
	report := state(hunter.Token).Reviews[0]
	if report.Kind != "capture" || !report.HasPhoto {
		t.Fatal("missing capture draft photo")
	}
	f.expect("GET", code+"/v2/reviews/"+report.ID+"/photo", testGM, nil, "", 404)
	action("/v2/reviews", hunter.Token, reviewEdit{ID: report.ID, Kind: "capture", Action: "submit"}, 200)
	f.expect("GET", code+"/v2/reviews/"+report.ID+"/photo", participant.Token, nil, "", 404)
	f.expect("GET", code+"/v2/reviews/"+report.ID+"/photo", testGM, nil, "", 200)
	photoURL := code + "/v2/reviews/" + report.ID + "/photo"
	f.expect("GET", photoURL+"?revision=0", testGM, nil, "", 409)
	f.expect("GET", photoURL+"?revision=0", participant.Token, nil, "", 404)
	for _, review := range state(testGM).Reviews {
		if review.ID == report.ID {
			report = review
		}
	}
	if report.Revision == 0 {
		t.Fatal("submitted capture has no revision")
	}
	f.expect("GET", fmt.Sprintf("%s?revision=%d", photoURL, report.Revision), testGM, nil, "", 200)
	action("/v2/reviews/"+report.ID+"/decision", testGM, reviewInput{Decision: "confirm", ExpectedRevision: &report.Revision}, 200)
	s = state(hunter.Token)
	if s.Result == nil || s.Result.Winner != ghost {
		t.Fatal("missing capture finish")
	}
	f.expect("GET", code+"/v2/reviews/"+report.ID+"/photo", hunter.Token, nil, "", 404)
}

func TestZoneSamplingCoverage(t *testing.T) {
	now := time.Now().UTC()
	rule := zoneRule{Latitude: 31, Longitude: 121, RadiusMeters: 100, DurationMinutes: 2, Effect: "deductPoints", Points: 5}
	makeRoom := func() *room {
		g := newRoom("ABCDEF", "区域", 15, 1)
		g.beginClock(now, 15*time.Minute)
		g.Players = []player{{ID: "p", Role: human, Score: 10, Active: true}}
		g.startPenalty("t01", "p", rule, now)
		return g
	}
	const id = "t01-p"
	broken := makeRoom()
	for _, after := range []int{1, 16, 51, 65, 78, 90, 103, 115} {
		broken.measureZone(id, broken.Penalties[id], now.Add(time.Duration(after)*time.Second), 31, 121, 5)
	}
	broken.advance(now.Add(2 * time.Minute))
	if broken.Penalties[id].Status != "unverified" || broken.Players[0].Score != 10 {
		t.Fatal("coverage gap should not count as complete")
	}
	inside := makeRoom()
	for _, after := range []int{1, 16, 31, 46, 61, 76, 91, 106, 119} {
		inside.measureZone(id, inside.Penalties[id], now.Add(time.Duration(after)*time.Second), 31, 121, 5)
	}
	inside.advance(now.Add(2 * time.Minute))
	if inside.Penalties[id].Status != "complete" {
		t.Fatal("continuous track should complete")
	}
	outside := makeRoom()
	for _, after := range []int{1, 11, 21, 31, 32} {
		outside.measureZone(id, outside.Penalties[id], now.Add(time.Duration(after)*time.Second), 31.01, 121, 5)
	}
	if outside.Penalties[id].Status != "violated" || outside.Players[0].Score != 5 || len(outside.Reviews) != 1 {
		t.Fatal("no automatic effect after confirmed continuous deviation")
	}
}

type repeatingBytes struct{}

func (repeatingBytes) Read(p []byte) (int, error) {
	for i := range p {
		p[i] = 0xa5
	}
	return len(p), nil
}

func TestLargeMediaAndPublication(t *testing.T) {
	f := newFixture(t)
	code := f.create()
	p := f.join(code, "玩家")
	root := f.server.URL + "/api/v1/rooms" + code + "/v2"
	const size = 201 << 20
	req, err := http.NewRequest("POST", root+"/media?kind=file&name=field.bin", io.LimitReader(repeatingBytes{}, size))
	if err != nil {
		t.Fatal(err)
	}
	req.ContentLength = size
	req.Header.Set("Authorization", "Bearer "+testGM)
	response, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	raw, err := io.ReadAll(response.Body)
	response.Body.Close()
	if err != nil || response.StatusCode != 200 {
		t.Fatalf("upload: %d %s %v", response.StatusCode, raw, err)
	}
	asset := parse[attachment](t, raw)
	if asset.Size != size {
		t.Fatalf("incomplete upload: %d", asset.Size)
	}
	f.expect("GET", code+"/v2/media/"+asset.ID, p.Token, nil, "", 404)
	f.action(code+"/v2/announcements", testGM, announcementInput{Message: "文件测试", Attachments: []attachment{asset}}, 200)
	req, err = http.NewRequest("GET", root+"/media/"+asset.ID, nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+p.Token)
	response, err = http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	first := make([]byte, 32)
	_, err = io.ReadFull(response.Body, first)
	got, copyErr := io.Copy(io.Discard, response.Body)
	if err != nil || copyErr != nil || response.StatusCode != 200 || !bytes.Equal(first, bytes.Repeat([]byte{0xa5}, 32)) || got+32 != size {
		t.Fatalf("incorrect download: status=%d bytes=%d read=%v copy=%v", response.StatusCode, got+32, err, copyErr)
	}
}

func TestLocationScopeAndRevocation(t *testing.T) {
	f := newFixture(t)
	path := f.create()
	one, two, three := f.join(path, "一"), f.join(path, "二"), f.join(path, "三")
	f.action(path+"/control", testGM, controlInput{Action: "start"}, 200)
	hunter, people := f.team(path, one, two, three)
	location := path + "/v2/location"
	save := func(token, mode string, status int) {
		lat, lon, accuracy := 31.123, 121.124, 9.0
		f.action(location, token, locationInput{Latitude: &lat, Longitude: &lon, Accuracy: &accuracy, Mode: mode}, status)
	}
	f.action(location+"/settings", testGM, locationSettings{Enabled: true, IntervalMinutes: 1}, 200)
	save(people[0].Token, "auto", 403)
	f.action(location+"/consent", people[0].Token, locationConsent{Enabled: true}, 200)
	save(people[0].Token, "auto", 200)
	if len(f.state(path, hunter.Token).Positions) != 0 || len(f.state(path, people[1].Token).Positions) != 1 || len(f.state(path, testGM).Positions) != 1 {
		t.Fatal("exact position escaped its team/GM scope or was not visible to teammates")
	}
	f.action(path+"/v2/players/"+people[0].PlayerID, testGM, playerChange{Role: ghost, Reason: "阵营调试"}, 200)
	if len(f.state(path, hunter.Token).Positions) != 0 || f.state(path, people[0].Token).LocationConsent {
		t.Fatal("consent carried over to new team")
	}
	save(people[0].Token, "auto", 403)
	save(people[0].Token, "once", 200)
	if len(f.state(path, hunter.Token).Positions) != 1 {
		t.Fatal("explicit share not visible to the new teammate")
	}
	f.action(location+"/consent", people[0].Token, locationConsent{Enabled: false}, 200)
	if len(f.state(path, hunter.Token).Positions) != 0 {
		t.Fatal("revocation did not remove the last location")
	}
}

func TestZonePenaltySampleDoesNotNotifyWholeRoom(t *testing.T) {
	f := newFixture(t)
	path := f.create()
	one, two := f.join(path, "一"), f.join(path, "二")
	f.action(path+"/control", testGM, controlInput{Action: "start"}, 200)
	_, people := f.team(path, one, two)
	p := people[0]
	_, err := f.app.store.withRoom(f.ctx, path[1:], func(_ pgx.Tx, g *room, now time.Time) (any, bool, error) {
		g.startPenalty("t01", p.PlayerID, zoneRule{Latitude: 31, Longitude: 121, RadiusMeters: 100, DurationMinutes: 2, Effect: "deductPoints", Points: 5}, now.Add(-time.Second))
		return nil, true, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	loc := path + "/v2/location"
	lat, lon, accuracy := 31.0, 121.0, 5.0
	now := time.Now().Add(-100 * time.Millisecond)
	payload := locationInput{Latitude: &lat, Longitude: &lon, Accuracy: &accuracy, SampledAt: &now, Mode: "penalty"}
	f.action(loc, p.Token, payload, 403)
	f.action(loc+"/consent", p.Token, locationConsent{Enabled: true, Scope: "penalty"}, 200)
	revision := f.state(path, testGM).Revision
	f.action(loc, p.Token, payload, 200)
	if s := f.state(path, testGM); s.Revision != revision || len(s.Positions) != 0 {
		t.Fatal("private penalty sample invalidated room or appeared on map")
	}
	f.action(loc+"/consent", p.Token, locationConsent{Enabled: false, Scope: "penalty"}, 200)
	f.action(loc, p.Token, payload, 403)
}

func TestImmediateCardAndPacket(t *testing.T) {
	f := newFixture(t)
	code := f.create()
	one, two := f.join(code, "甲"), f.join(code, "乙")
	action := func(s, token string, body any, expected int) { f.action(code+s, token, body, expected) }
	action("/v2/cards", testGM, marketplaceCard{Title: "现票", Status: "available", Price: 2}, 200)
	cardID := f.state(code, testGM).Cards[0].ID
	action("/control", testGM, controlInput{Action: "start"}, 200)
	action("/v2/cards/"+cardID+"/purchase", one.Token, emptyInput{}, 409)
	action("/v2/announcements", testGM, announcementInput{Message: "游戏红包", Attachments: []attachment{{Kind: "redPacket", Points: 5, CardID: cardID}}}, 200)
	first := f.state(code, one.Token).Announcements[0]
	action("/v2/announcements/"+first.ID+"/claim", one.Token, emptyInput{}, 200)
	action("/v2/announcements/"+first.ID+"/claim", one.Token, emptyInput{}, 409)
	if !f.state(code, one.Token).Announcements[0].PacketClaimed || f.state(code, two.Token).Announcements[0].PacketClaimed {
		t.Fatal("packet claim state is not player-specific")
	}
	action("/v2/cards/"+cardID+"/purchase", one.Token, emptyInput{}, 200)
	s := f.state(code, one.Token)
	if s.Inventory[0].Quantity != 2 || !slices.ContainsFunc(s.Reviews, func(r reviewRecord) bool { return r.Kind == "purchase" && r.Status == approved }) {
		t.Fatal("available card should be purchased immediately")
	}
	debit := s.Reviews[slices.IndexFunc(s.Reviews, func(r reviewRecord) bool { return r.Kind == "score" && r.Delta == -2 })]
	action("/v2/reviews/"+debit.ID+"/decision", testGM, reviewInput{Decision: "reject", Note: "现场撤回购买"}, 200)
	s = f.state(code, one.Token)
	if s.Inventory[0].Quantity != 1 || s.Scores.Human+s.Scores.Ghost != 5 {
		t.Fatal("refund did not unwind purchase and award")
	}
}
