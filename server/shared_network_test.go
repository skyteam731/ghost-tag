package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

const (
	sharedBenchIP       = "198.51.100.42"
	sharedBenchPlayers  = 50
	sharedBenchPeriod   = 5 * time.Second
	sharedBenchDuration = 30 * time.Second
	sharedBenchRefresh  = 500 * time.Millisecond
	sharedBenchNotice   = "同网压测期间的主持人公告"
)

type sharedBenchResponse struct {
	status     int
	body       []byte
	retryAfter time.Duration
	finished   time.Time
	err        error
}

func sharedBenchRequest(ctx context.Context, f *fixture, method, path, token, key string, value any) (r sharedBenchResponse) {
	defer func() { r.finished = time.Now() }()
	var body io.Reader
	if value != nil {
		encoded, err := json.Marshal(value)
		if err != nil {
			r.err = err
			return
		}
		body = bytes.NewReader(encoded)
	}
	req, err := http.NewRequestWithContext(ctx, method, f.server.URL+"/api/v1/rooms"+path, body)
	if err != nil {
		r.err = err
		return
	}
	req.Header.Set("X-Real-IP", sharedBenchIP)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	if method == http.MethodPost {
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Idempotency-Key", key)
	}
	res, err := f.server.Client().Do(req)
	if err != nil {
		r.err = err
		return
	}
	defer res.Body.Close()
	r.status = res.StatusCode
	r.body, r.err = io.ReadAll(res.Body)
	if seconds, _ := strconv.Atoi(res.Header.Get("Retry-After")); seconds > 0 {
		r.retryAfter = time.Duration(seconds) * time.Second
	}
	return
}

func sharedBenchWait(ctx context.Context, until time.Time) bool {
	timer := time.NewTimer(time.Until(until))
	defer timer.Stop()
	select {
	case <-timer.C:
		return true
	case <-ctx.Done():
		return false
	}
}

type sharedBenchPeer struct {
	token          string
	socket         *websocket.Conn
	initial        int
	wsRevision     atomic.Int64
	wsEvents       atomic.Int64
	wsConnected    atomic.Bool
	snapshotStatus map[int]int
	snapshotBytes  int
	snapshotTimes  []time.Duration
	seen           map[string]map[int64]time.Time
	noticeSeen     time.Time
	lastSnapshot   int
}

func (p *sharedBenchPeer) readEvents() {
	defer p.wsConnected.Store(false)
	for {
		var event revisionEvent
		if p.socket.ReadJSON(&event) != nil {
			return
		}
		p.wsRevision.Store(int64(event.Revision))
		p.wsEvents.Add(1)
	}
}

func (p *sharedBenchPeer) refresh(ctx context.Context, f *fixture, path string, first time.Time) {
	p.lastSnapshot = p.initial
	next := first
	pollAfter := first.Add(6 * time.Second)
	for sharedBenchWait(ctx, next) {
		next = next.Add(sharedBenchRefresh)
		if int(p.wsRevision.Load()) <= p.lastSnapshot && time.Now().Before(pollAfter) {
			continue
		}
		start := time.Now()
		response := sharedBenchRequest(ctx, f, http.MethodGet, path, p.token, "", nil)
		if ctx.Err() != nil {
			return
		}
		p.snapshotStatus[response.status]++
		if response.status == http.StatusTooManyRequests {
			next = maxTime(next, response.finished.Add(max(2*time.Second, response.retryAfter)))
			continue
		}
		if response.err != nil || response.status != http.StatusOK {
			continue
		}
		var state snapshot
		if json.Unmarshal(response.body, &state) != nil {
			p.snapshotStatus[http.StatusOK]--
			p.snapshotStatus[0]++
			continue
		}
		p.snapshotBytes += len(response.body)
		p.snapshotTimes = append(p.snapshotTimes, response.finished.Sub(start))
		p.lastSnapshot = max(p.lastSnapshot, state.Revision)
		pollAfter = response.finished.Add(6 * time.Second)
		for _, pos := range state.Positions {
			if pos.Mode != "live" {
				continue
			}
			if p.seen[pos.PlayerID] == nil {
				p.seen[pos.PlayerID] = make(map[int64]time.Time)
			}
			stamp := pos.UpdatedAt.UnixMicro()
			if p.seen[pos.PlayerID][stamp].IsZero() {
				p.seen[pos.PlayerID][stamp] = response.finished
			}
		}
		if p.noticeSeen.IsZero() && slices.ContainsFunc(state.Announcements, func(a announcement) bool {
			return a.Message == sharedBenchNotice
		}) {
			p.noticeSeen = response.finished
		}
		next = maxTime(next, response.finished)
	}
}

func maxTime(a, b time.Time) time.Time {
	if a.Before(b) {
		return b
	}
	return a
}

type sharedBenchSample struct {
	player   string
	stamp    time.Time
	latency  time.Duration
	status   int
	accepted bool
	invalid  bool
}

func sharedBenchP95(values []time.Duration) time.Duration {
	if len(values) == 0 {
		return 0
	}
	slices.Sort(values)
	return values[(95*len(values)+99)/100-1].Round(time.Millisecond)
}

// Run only against a disposable PostgreSQL database. The production protection
// wrapper, socket authorization, room mutations and reads all go through HTTP.
func TestSharedNetworkLocationLoad(t *testing.T) {
	if os.Getenv("GHOSTTAG_SHARED_NETWORK_LOAD") != "1" {
		t.Skip("set GHOSTTAG_SHARED_NETWORK_LOAD=1 and TEST_DATABASE_URL for the 50-player same-network load test")
	}
	f := newFixture(t)
	ctx, cancel := context.WithTimeout(f.ctx, 75*time.Second)
	defer cancel()
	setup := func(method, path, token string, body any) []byte {
		t.Helper()
		response := sharedBenchRequest(ctx, f, method, path, token, newKey(), body)
		if response.err != nil || response.status != http.StatusOK {
			t.Fatalf("setup %s %s: status %d, %v", method, path, response.status, response.err)
		}
		return response.body
	}
	path := "/" + parse[roomReply](t, setup("POST", "", testGM,
		createInput{Name: "同网位置同步测试", DurationMinutes: 3, GhostCount: 7, RulesVersion: 2})).Code
	setup("POST", path+"/v2/location/settings", testGM, locationSettings{
		Enabled: true, LiveTracking: true, PublicationMode: "manual", PublicActive: true, IntervalMinutes: 1, AudienceRule: "all",
	})
	players := make([]joinReply, sharedBenchPlayers)
	for i := range players {
		players[i] = parse[joinReply](t, setup("POST", path+"/join", "", joinInput{Nickname: fmt.Sprintf("同网玩家%02d", i+1)}))
		setup("POST", path+"/v2/location/consent", players[i].Token, locationConsent{Scope: "liveAuto", Enabled: true})
		time.Sleep(40 * time.Millisecond)
	}
	setup("POST", path+"/control", testGM, controlInput{Action: "start"})
	state := parse[snapshot](t, setup("GET", path, testGM, nil))
	if state.Status != active || state.LiveWindowID == "" || len(state.Players) != sharedBenchPlayers {
		t.Fatalf("missing active room or sharing window: status=%s players=%d", state.Status, len(state.Players))
	}

	peers := make([]*sharedBenchPeer, sharedBenchPlayers+1)
	var listeners sync.WaitGroup
	defer func() {
		for _, peer := range peers {
			if peer != nil {
				_ = peer.socket.Close()
			}
		}
		listeners.Wait()
	}()
	for i := range peers {
		token := testGM
		if i < len(players) {
			token = players[i].Token
		}
		socket, err := f.connect(path, token, sharedBenchIP)
		if err != nil {
			t.Fatalf("open socket %d: %v", i, err)
		}
		peer := &sharedBenchPeer{token: token, socket: socket, snapshotStatus: make(map[int]int),
			seen: make(map[string]map[int64]time.Time)}
		peers[i] = peer
		if err := awaitRevision(socket, state.Revision); err != nil {
			t.Fatalf("establish socket %d: %v", i, err)
		}
		if err := socket.SetReadDeadline(time.Time{}); err != nil {
			t.Fatal(err)
		}
		peer.initial = state.Revision
		peer.wsRevision.Store(int64(peer.initial))
		peer.wsConnected.Store(true)
		listeners.Go(peer.readEvents)
		time.Sleep(20 * time.Millisecond)
	}

	// Leave the startup requests out of the steady state, with enough time to
	// refill the baseline bucket from empty. Every measured request uses the
	// same address, including the GM and all snapshot readers.
	start := time.Now().Add(4 * time.Second)
	cutoff := start.Add(sharedBenchDuration + 3*time.Second)
	refreshCtx, stopRefresh := context.WithDeadline(ctx, cutoff)
	defer stopRefresh()

	var refreshers, senders sync.WaitGroup
	for i, peer := range peers {
		offset := sharedBenchRefresh * time.Duration((i*17)%len(peers)) / time.Duration(len(peers))
		refreshers.Go(func() { peer.refresh(refreshCtx, f, path, start.Add(offset)) })
	}
	samples := make(chan sharedBenchSample, sharedBenchPlayers*int(sharedBenchDuration/sharedBenchPeriod))
	for i, player := range players {
		senders.Go(func() {
			first := start.Add(sharedBenchPeriod * time.Duration(i) / sharedBenchPlayers)
			for slot := time.Duration(0); slot < sharedBenchDuration; slot += sharedBenchPeriod {
				if !sharedBenchWait(ctx, first.Add(slot)) {
					return
				}
				stamp := time.Now().UTC().Truncate(time.Microsecond)
				lat, lon, accuracy := 1+float64(i)*0.00001, 1+float64(slot/sharedBenchPeriod)*0.00001, 5.0
				requestCtx, done := context.WithTimeout(ctx, 4*time.Second)
				r := sharedBenchRequest(requestCtx, f, http.MethodPost, path+"/v2/location", player.Token, newKey(),
					locationInput{Mode: "live", WindowID: state.LiveWindowID, SampledAt: &stamp,
						Latitude: &lat, Longitude: &lon, Accuracy: &accuracy})
				done()
				var ack positionReceipt
				invalid := r.err != nil || (r.status == http.StatusOK && (json.Unmarshal(r.body, &ack) != nil || !ack.OK))
				samples <- sharedBenchSample{player.PlayerID, stamp, r.finished.Sub(stamp), r.status, ack.Accepted, invalid}
			}
		})
	}

	noticeAt := start.Add(sharedBenchDuration / 2)
	sharedBenchWait(ctx, noticeAt)
	noticeKey := newKey()
	var noticeStatus []int
	var noticeDone time.Time
	for range 3 {
		r := sharedBenchRequest(ctx, f, http.MethodPost, path+"/announcements", testGM, noticeKey, messageInput{Message: sharedBenchNotice})
		noticeStatus = append(noticeStatus, r.status)
		if r.status == http.StatusOK && r.err == nil {
			noticeDone = r.finished
			break
		}
		if r.status != http.StatusTooManyRequests || !sharedBenchWait(ctx, r.finished.Add(max(2*time.Second, r.retryAfter))) {
			break
		}
	}
	senders.Wait()
	close(samples)
	refreshers.Wait()

	postStatus, readStatus := make(map[int]int), make(map[int]int)
	var reportTimes, readTimes, positionTimes, noticeTimes []time.Duration
	var accepted, acceptedWithoutObservation, observations, badAck, affectedPeers, bytes, wsOnline int
	var wsEvents int64
	latest := make(map[string]int64)
	for sent := range samples {
		postStatus[sent.status]++
		if sent.invalid {
			badAck++
		}
		if !sent.accepted {
			continue
		}
		accepted++
		reportTimes = append(reportTimes, sent.latency)
		stamp := sent.stamp.UnixMicro()
		latest[sent.player] = max(latest[sent.player], stamp)
		var seen int
		for _, p := range peers {
			if observed := p.seen[sent.player][stamp]; !observed.IsZero() {
				positionTimes = append(positionTimes, observed.Sub(sent.stamp))
				seen++
			}
		}
		observations += seen
		if seen == 0 {
			acceptedWithoutObservation++
		}
	}
	var latestSeen, latestComplete int
	for _, p := range peers {
		for status, count := range p.snapshotStatus {
			readStatus[status] += count
		}
		if p.snapshotStatus[http.StatusTooManyRequests] > 0 {
			affectedPeers++
		}
		latestInPeer := 0
		for id, stamp := range latest {
			if !p.seen[id][stamp].IsZero() {
				latestInPeer++
			}
		}
		latestSeen += latestInPeer
		if len(latest) == sharedBenchPlayers && latestInPeer == len(latest) {
			latestComplete++
		}
		if !p.noticeSeen.IsZero() {
			noticeTimes = append(noticeTimes, p.noticeSeen.Sub(noticeAt))
		}
		if p.wsConnected.Load() {
			wsOnline++
		}
		bytes += p.snapshotBytes
		readTimes = append(readTimes, p.snapshotTimes...)
		wsEvents += p.wsEvents.Load()
	}
	noticeLatency := time.Duration(0)
	if !noticeDone.IsZero() {
		noticeLatency = noticeDone.Sub(noticeAt).Round(time.Millisecond)
	}
	t.Logf("same network %d players + GM, %s flood, %s per player, %s snapshot coalescing, 3s tail",
		sharedBenchPlayers, sharedBenchDuration, sharedBenchPeriod, sharedBenchRefresh)
	t.Logf("position POST statuses=%v accepted=%d senders=%d invalid=%d accepted HTTP p95=%s",
		postStatus, accepted, len(latest), badAck, sharedBenchP95(reportTimes))
	t.Logf("snapshot GET statuses=%v peers_with_429=%d bytes=%d success HTTP p95=%s WS events=%d online=%d/%d",
		readStatus, affectedPeers, bytes, sharedBenchP95(readTimes), wsEvents, wsOnline, len(peers))
	t.Logf("location deliveries (exact timestamp)=%d/%d unobserved_accepted_samples=%d capture-to-read p95=%s latest=%d/%d complete_peers=%d/%d",
		observations, accepted*len(peers), acceptedWithoutObservation, sharedBenchP95(positionTimes), latestSeen, sharedBenchPlayers*len(peers), latestComplete, len(peers))
	t.Logf("GM announce statuses=%v acknowledged_after=%s seen=%d/%d schedule-to-read p95=%s",
		noticeStatus, noticeLatency, len(noticeTimes), len(peers), sharedBenchP95(noticeTimes))

	// The authoritative final read is outside the pressure period. It checks
	// stored state without counting an extra fallback read as observed coverage.
	time.Sleep(2 * time.Second)
	final := parse[snapshot](t, setup("GET", path, testGM, nil))
	pos := make(map[string]int64, len(final.Positions))
	for _, p := range final.Positions {
		if p.Mode == "live" {
			pos[p.PlayerID] = p.UpdatedAt.UnixMicro()
		}
	}
	confirmed := 0
	for id, stamp := range latest {
		if pos[id] == stamp {
			confirmed++
		}
	}
	announcementCount := 0
	for _, n := range final.Announcements {
		if strings.EqualFold(n.Message, sharedBenchNotice) {
			announcementCount++
		}
	}
	t.Logf("final status=%s players=%d visible_locations=%d accepted_latest_matched=%d/%d announcement_copies=%d",
		final.Status, len(final.Players), len(pos), confirmed, len(latest), announcementCount)
	if final.Status != active || len(final.Players) != sharedBenchPlayers || confirmed != len(latest) ||
		len(latest) == 0 || badAck != 0 || wsOnline != len(peers) ||
		(!noticeDone.IsZero() && announcementCount != 1) {
		t.Fatal("unexpected integrity failure; see measurements above")
	}
	if os.Getenv("GHOSTTAG_SHARED_NETWORK_STRICT") == "1" {
		want := sharedBenchPlayers * int(sharedBenchDuration/sharedBenchPeriod)
		if accepted != want || observations != want*len(peers) || latestComplete != len(peers) ||
			len(noticeTimes) != len(peers) || announcementCount != 1 || len(readStatus) != 1 ||
			readStatus[http.StatusOK] == 0 || !slices.Equal(noticeStatus, []int{http.StatusOK}) {
			t.Fatal("not all clients converged without retries; see measurements above")
		}
	}
}
