package main

import (
	"net/http/httptest"
	"testing"
	"time"
)

func cityTestRoom(now time.Time) *room {
	g := newRoom("ABCDEF", "城市卡", 15, 1)
	g.Status = active
	g.Players = []player{
		{ID: "human", Nickname: "人队", Role: human, Active: true, Score: 5},
		{ID: "ghost", Nickname: "鬼队", Role: ghost, Active: true, Score: 2},
	}
	end := now.Add(15 * time.Minute)
	g.Deadline = &end
	return g
}

func TestCityBonusCardScoresOnceAndCannotBePurchased(t *testing.T) {
	now := time.Now().UTC()
	g := cityTestRoom(now)
	effect := "bonus3"
	card := marketplaceCard{ID: "bonus", Title: "积分补给", Status: "available", Price: 1, Effect: &effect}
	g.Shop = map[string]marketplaceCard{card.ID: card}
	g.grantCard("human", card.ID, 2)
	one := 2
	in := playerChange{CardID: card.ID, PlayEffect: effect, Reason: "测试积分效果", ExpectedCardQuantity: &one}
	if err := g.playCityCard("human", in, now); err != nil {
		t.Fatal(err)
	}
	if err := g.playCityCard("human", in, now); err == nil {
		t.Fatal("stale quantity activated the same card twice")
	}
	if g.findPlayer("human").Score != 8 || g.Inventory["human"][card.ID] != 1 || g.UsedInventory["human"][card.ID] != 1 {
		t.Fatalf("score/card quantity mismatch: score=%d available=%d used=%d", g.findPlayer("human").Score, g.Inventory["human"][card.ID], g.UsedInventory["human"][card.ID])
	}
	scoreReviews := 0
	for _, review := range g.Reviews {
		if review.Kind == "score" && review.Delta == 3 {
			scoreReviews++
		}
	}
	if scoreReviews != 1 {
		t.Fatalf("score effect was not recorded exactly once: %+v", g.Reviews)
	}
	if err := g.purchase(reviewRecord{ID: "buy", Kind: "purchase", PlayerID: "human", CardID: card.ID}); err == nil {
		t.Fatal("积分效果卡 was purchasable")
	}
}

func TestCityStayTargetsOpponentAndExpiresAfterThreeMinutes(t *testing.T) {
	now := time.Now().UTC()
	g := cityTestRoom(now)
	effect := "stay3"
	card := marketplaceCard{ID: "stay", Title: "滞留", Status: "available", Effect: &effect}
	g.Shop = map[string]marketplaceCard{card.ID: card}
	g.grantCard("human", card.ID, 1)
	quantity := 1
	base := playerChange{CardID: card.ID, PlayEffect: effect, Reason: "测试滞留效果", ExpectedCardQuantity: &quantity}
	base.TargetID = "human"
	if err := g.playCityCard("human", base, now); err == nil {
		t.Fatal("滞留卡 allowed targeting same-team player")
	}
	base.TargetID = "ghost"
	if err := g.playCityCard("human", base, now); err != nil {
		t.Fatal(err)
	}
	if want := now.Add(3 * time.Minute); !g.StayUntil["ghost"].Equal(want) {
		t.Fatalf("stay deadline = %v, want %v", g.StayUntil["ghost"], want)
	}
	if err := g.checkStay("ghost", now.Add(179*time.Second)); err == nil {
		t.Fatal("player was allowed to submit during stay")
	}
	if err := g.checkStay("ghost", now.Add(3*time.Minute)); err != nil {
		t.Fatalf("stay did not expire at three minutes: %v", err)
	}
}

func TestCitySkipShareWaitsForSelectedLiveWindowAndRestoresNextRound(t *testing.T) {
	now := time.Now().UTC()
	g := cityTestRoom(now)
	effect := "skipShare"
	card := marketplaceCard{ID: "skip", Title: "免共享", Status: "available", Effect: &effect}
	g.Shop = map[string]marketplaceCard{card.ID: card}
	g.grantCard("human", card.ID, 1)
	quantity := 1
	if err := g.playCityCard("human", playerChange{CardID: card.ID, PlayEffect: effect, Reason: "测试免共享", ExpectedCardQuantity: &quantity}, now); err != nil {
		t.Fatal(err)
	}
	if len(g.SkipNext) != 1 {
		t.Fatal("skip share was not queued")
	}
	setExcluded := []string{"ghost"}
	g.LocationSharing = locationSettings{Enabled: true, IntervalMinutes: 1, PublicationMode: "automatic", ParticipantIDs: &setExcluded}
	starts, ends := now, now.Add(time.Minute)
	g.LocationSharing.StartsAt, g.LocationSharing.EndsAt = &starts, &ends
	g.advanceLiveWindow(now)
	if len(g.SkipNext) != 1 || len(g.SkipWindow) != 0 {
		t.Fatal("unselected round consumed the queued skip")
	}
	setSelected := []string{"human"}
	g.LocationSharing.ParticipantIDs = &setSelected
	g.Positions = map[string]position{"human": {PlayerID: "human", Latitude: 1, Longitude: 2, UpdatedAt: now, Mode: "live"}}
	g.LocationSharing.StartsAt = nil
	g.LocationSharing.EndsAt = nil
	g.LocationSharing.PublicationMode = "manual"
	g.LocationSharing.PublicActive = true
	g.LiveWindowSince = nil
	g.LiveWindowFinished = false
	// A queued skip applies only when the selected live window opens.
	g.LocationSharing.PublicActive = false
	g.advanceLiveWindow(now.Add(2 * time.Minute))
	g.LocationSharing.PublicActive = true
	g.advanceLiveWindow(now.Add(2 * time.Minute))
	if len(g.SkipNext) != 0 || !g.SkipWindow["human"] {
		t.Fatal("selected round did not consume and apply the skip")
	}
	lat, lon, accuracy := 3.0, 4.0, 5.0
	if err := savePosition(httptest.NewRequest("POST", "/", nil), nil, g, g.Players[0], now.Add(2*time.Minute), locationInput{Latitude: &lat, Longitude: &lon, Accuracy: &accuracy, Mode: "live", SampledAt: ptrTime(now.Add(2 * time.Minute))}); err != nil {
		t.Fatal(err)
	}
	if _, ok := g.Positions["human"]; ok {
		t.Fatal("skipped player retained or uploaded a location")
	}
	g.LocationSharing.PublicActive = false
	g.advanceLiveWindow(now.Add(3 * time.Minute))
	g.LocationSharing.PublicActive = true
	g.LiveWindowSince = nil
	g.advanceLiveWindow(now.Add(4 * time.Minute))
	if g.SkipWindow["human"] {
		t.Fatal("skip incorrectly carried into the next round")
	}
}

func ptrTime(t time.Time) *time.Time { return &t }
