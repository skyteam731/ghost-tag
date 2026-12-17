package main

import (
	"slices"
	"testing"
)

func manualCardRoom(t *testing.T) (*fixture, string, joinReply, joinReply, string) {
	t.Helper()
	f := newFixture(t)
	path := "/" + parse[roomReply](t, f.expect("POST", "", testGM, createInput{Name: "用卡验收", DurationMinutes: 30, GhostCount: 1, RulesVersion: 2}, newKey(), 200)).Code
	p, other := f.join(path, "玩家甲"), f.join(path, "玩家乙")
	f.action(path+"/v2/cards", testGM, marketplaceCard{Title: "换题券", Status: "blocked"}, 200)
	s := f.state(path, testGM)
	if !s.ManualCardReview {
		t.Fatal("missing card review capability")
	}
	card := s.Cards[0].ID
	two := 2
	f.action(path+"/v2/players/"+p.PlayerID, testGM, playerChange{CardID: card, CardOperation: "add", CardQuantity: &two, Reason: "测试发放"}, 200)
	f.action(path+"/control", testGM, controlInput{Action: "start"}, 200)
	return f, path, p, other, card
}

func redemptionIn(s snapshot) (reviewRecord, bool) {
	for _, r := range s.Reviews {
		if r.Kind == "redeem" {
			return r, true
		}
	}
	return reviewRecord{}, false
}

func TestManualCardReviewAndConcurrency(t *testing.T) {
	f, path, p, other, card := manualCardRoom(t)
	route := path + "/v2/reviews"
	text := "申请换到下一题"
	request := reviewEdit{Kind: "redeem", Action: "draft", CardID: card, Answer: &text}
	f.action(route, p.Token, request, 200)
	draft, ok := redemptionIn(f.state(path, p.Token))
	if !ok || draft.Answer != text || draft.Status != "draft" {
		t.Fatal("draft was not saved")
	}
	if _, ok := redemptionIn(f.state(path, testGM)); ok {
		t.Fatal("GM saw private draft")
	}
	request.ID = draft.ID
	request.Action = "submit"
	f.action(route, other.Token, request, 404)
	invalidRequest := request
	invalidRequest.CardID = "other"
	f.action(route, p.Token, invalidRequest, 400)
	invalidRequest = request
	invalidRequest.Photo = &text
	f.action(route, p.Token, invalidRequest, 400)
	f.action(route, p.Token, request, 200)
	if _, ok := redemptionIn(f.state(path, other.Token)); ok {
		t.Fatal("cross-player note leak")
	}
	submitted, ok := redemptionIn(f.state(path, testGM))
	if !ok || submitted.Answer != text || submitted.Status != pending || submitted.ID != draft.ID {
		t.Fatal("review not visible to GM")
	}
	f.action(route, p.Token, reviewEdit{Kind: "redeem", Action: "submit", CardID: card}, 409)
	f.action(path+"/v2/players/"+p.PlayerID, testGM, playerChange{CardID: card, CardOperation: "use", Reason: "不应重复处理"}, 409)
	decide := route + "/" + draft.ID + "/decision"
	text = "更正为兑换线索"
	f.action(route, p.Token, request, 200)
	f.action(decide, testGM, reviewInput{Decision: "approve", ExpectedRevision: &submitted.Revision}, 409)
	current, _ := redemptionIn(f.state(path, testGM))
	f.action(decide, testGM, reviewInput{Decision: "reject", ExpectedRevision: &current.Revision, Note: "请说明具体任务"}, 200)
	if f.state(path, p.Token).Inventory[0].Quantity != 2 {
		t.Fatal("rejection consumed a card")
	}
	request.Action = "draft"
	f.action(route, p.Token, request, 200)
	request.Action = "submit"
	f.action(route, p.Token, request, 200)
	current, _ = redemptionIn(f.state(path, testGM))
	approval := reviewInput{Decision: "approve", ExpectedRevision: &current.Revision}
	results := make(chan int, 2)
	for range 2 {
		go func() { code, _, _ := f.request("POST", decide, testGM, approval, newKey(), ""); results <- code }()
	}
	statuses := []int{<-results, <-results}
	slices.Sort(statuses)
	if !slices.Equal(statuses, []int{200, 409}) {
		t.Fatalf("concurrent approvals %v", statuses)
	}
	state := f.state(path, p.Token)
	if state.Inventory[0].Quantity != 1 || state.Scores != (scores{}) || len(state.Captures) != 0 || len(state.Submissions) != 0 {
		t.Fatal("approval did not consume exactly one card or changed unrelated state")
	}
	admin := f.state(path, testGM)
	index := slices.IndexFunc(admin.PlayerSettings, func(v playerSettingsView) bool { return v.PlayerID == p.PlayerID })
	if index < 0 || admin.PlayerSettings[index].Inventory[0].UsedQuantity != 1 {
		t.Fatal("missing used inventory")
	}
	f.action(path+"/control", testGM, controlInput{Action: "end"}, 200)
	if r, _ := redemptionIn(f.state(path, p.Token)); r.Answer != "" {
		t.Fatal("personal note survived settlement")
	}
}

func TestManualCardInventoryAndEndBoundaries(t *testing.T) {
	f, path, p, q, card := manualCardRoom(t)
	route := path + "/v2/reviews"
	in := reviewEdit{Kind: "redeem", CardID: card, Action: "submit"}
	f.action(route, q.Token, in, 409)
	effect := "taskHint"
	f.action(path+"/v2/cards", testGM, marketplaceCard{Title: "提示", Status: "available", Effect: &effect}, 200)
	for _, c := range f.state(path, testGM).Cards {
		if c.Effect != nil {
			f.action(path+"/v2/cards/"+c.ID+"/purchase", p.Token, emptyInput{}, 200)
			f.action(route, p.Token, reviewEdit{Kind: "redeem", CardID: c.ID, Action: "submit"}, 400)
		}
	}
	f.action(path+"/control", testGM, controlInput{Action: "pause"}, 200)
	f.action(route, p.Token, in, 409)
	in.Action = "draft"
	f.action(route, p.Token, in, 200)
	draft, _ := redemptionIn(f.state(path, p.Token))
	in.ID = draft.ID
	f.action(path+"/control", testGM, controlInput{Action: "resume"}, 200)
	in.Action = "submit"
	key := newKey()
	for range 2 {
		f.expect("POST", route, p.Token, in, key, 200)
	}
	f.action(path+"/v2/players/"+p.PlayerID, testGM, playerChange{CardID: card, CardOperation: "delete", CardStatus: "available", Reason: "回收"}, 200)
	current, _ := redemptionIn(f.state(path, testGM))
	f.action(route+"/"+draft.ID+"/decision", testGM, reviewInput{Decision: "approve", ExpectedRevision: &current.Revision}, 409)
	in.Action = "draft"
	f.action(route, p.Token, in, 200)
	in.Action = "delete"
	f.action(route, p.Token, in, 200)
	if _, ok := redemptionIn(f.state(path, p.Token)); ok {
		t.Fatal("draft was not deleted")
	}
	one := 1
	f.action(path+"/v2/players/"+p.PlayerID, testGM, playerChange{CardID: card, CardOperation: "add", CardQuantity: &one, Reason: "发卡"}, 200)
	f.action(route, p.Token, reviewEdit{Kind: "redeem", CardID: card, Action: "submit"}, 200)
	f.action(path+"/control", testGM, controlInput{Action: "end"}, 200)
	if r, ok := redemptionIn(f.state(path, testGM)); !ok || r.Status != closed {
		t.Fatal("unresolved card review not closed")
	}
}
