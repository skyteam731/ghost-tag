package main

import (
	"fmt"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

// A public command is the barrier: unrelated sockets must get that revision
// without getting the private update first. No arbitrary sleep or read timeout.
func TestPrivatePositionSubscribers(t *testing.T) {
	f := newFixture(t)
	path := "/" + parse[roomReply](t, f.expect("POST", "", testGM, createInput{Name: "隔离测试", DurationMinutes: 45, GhostCount: 10, RulesVersion: 2}, newKey(), 200)).Code
	const n = 50
	tokens := make([]string, n+1)
	tokens[n] = testGM
	ip := func(i int) string { return fmt.Sprintf("192.0.2.%d", i+1) }
	post := func(i int, endpoint string, body any) []byte {
		t.Helper()
		status, data, err := f.request("POST", path+endpoint, tokens[i], body, newKey(), ip(i))
		if err != nil || status != 200 {
			t.Fatalf("%s: %d %v", endpoint, status, err)
		}
		return data
	}
	for i := range n {
		tokens[i] = parse[joinReply](t, post(i, "/join", joinInput{Nickname: fmt.Sprintf("模拟%02d", i)})).Token
		post(i, "/v2/location/consent", locationConsent{Scope: "liveAuto", Enabled: true})
	}
	for i := 1; i <= 8; i++ {
		post(n, fmt.Sprintf("/tasks/t%02d/publish", i), emptyInput{})
	}
	cfg := locationSettings{Enabled: true, PublicationMode: "manual", IntervalMinutes: 5}
	post(n, "/v2/location/settings", cfg)
	post(n, "/control", controlInput{Action: "start"})
	rev := f.state(path, testGM).Revision
	sockets := make([]*websocket.Conn, n+1)
	read := func(i int, want int) {
		t.Helper()
		var event revisionEvent
		_ = sockets[i].SetReadDeadline(time.Now().Add(5 * time.Second))
		if err := sockets[i].ReadJSON(&event); err != nil || event.Revision != want {
			t.Fatalf("client %d got %d, want %d: %v", i, event.Revision, want, err)
		}
	}
	for i, token := range tokens {
		c, err := f.connect(path, token, ip(i))
		if err != nil {
			t.Fatal(err)
		}
		defer c.Close()
		sockets[i] = c
		read(i, rev)
	}
	lat, lon, acc := 1., 1., 10.
	now := time.Now().UTC()
	post(0, "/v2/location", locationInput{Mode: "background", SampledAt: &now, Latitude: &lat, Longitude: &lon, Accuracy: &acc})
	events, size, seen := 0, 0, 0
	for _, i := range []int{0, n} {
		read(i, rev+1)
		events++
		status, raw, err := f.request("GET", path, tokens[i], nil, "", ip(i))
		if err != nil || status != 200 {
			t.Fatal("snapshot failed")
		}
		size += len(raw)
		if len(parse[snapshot](t, raw).Positions) > 0 {
			seen++
		}
	}
	if seen != 2 || len(f.state(path, tokens[1]).Positions) != 0 {
		t.Fatal("wrong private position audience")
	}
	cfg.PublicActive = true
	post(n, "/v2/location/settings", cfg)
	for i := range sockets {
		read(i, rev+2)
	}
	now = time.Now().UTC()
	post(0, "/v2/location", locationInput{Mode: "live", SampledAt: &now, Latitude: &lat, Longitude: &lon, Accuracy: &acc})
	for i := range sockets {
		read(i, rev+3)
	}
	if len(f.state(path, tokens[1]).Positions) != 1 {
		t.Fatal("public point did not reach others")
	}
	t.Logf("private events=%d, one GET per notified client=%d bytes, viewers=%d; next public events=%d", events, size, seen, len(sockets))
}

func TestLiveSignalsCoalesceWithoutDelayingControls(t *testing.T) {
	done := make(chan struct{})
	defer close(done)
	hub := newHub(done)
	var channels []chan int
	for i := 0; i < 8; i++ {
		ch, stop := hub.listen("ABCDEF", fmt.Sprint(i))
		defer stop()
		channels = append(channels, ch)
	}
	read := func(ch chan int, want int, limit time.Duration) {
		t.Helper()
		select {
		case got := <-ch:
			if got != want {
				t.Fatalf("signal %d, want %d", got, want)
			}
		case <-time.After(limit):
			t.Fatal("no signal")
		}
	}
	hub.publishLive("ABCDEF", 1)
	hub.publishLive("ABCDEF", 2)
	hub.publish("ABCDEF", 3, "1")
	read(channels[1], 3, 100*time.Millisecond)
	read(channels[0], 2, time.Second)
	hub.publishLive("ABCDEF", 4)
	hub.publish("ABCDEF", 5, "")
	for _, ch := range channels {
		read(ch, 5, 100*time.Millisecond)
	}
	hub.mu.Lock()
	queued := len(hub.live)
	hub.mu.Unlock()
	if queued != 0 {
		t.Fatal("control did not consume old pending batch")
	}
}
