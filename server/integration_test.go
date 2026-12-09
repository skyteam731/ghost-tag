package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"image"
	"image/jpeg"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

const testGM = "local-test-courts-do-not-use-in-production"
const testPlayerSecret = "different-stable-local-test-token-key"

type fixture struct {
	t      *testing.T
	ctx    context.Context
	pool   *pgxpool.Pool
	app    *api
	server *httptest.Server
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	dsn := os.Getenv("TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("set TEST_DATABASE_URL to run PostgreSQL integration tests")
	}
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	admin, err := pgxpool.New(ctx, dsn)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(admin.Close)
	id := make([]byte, 8)
	_, _ = rand.Read(id)
	schema := fmt.Sprintf("test_%x", id)
	if _, err := admin.Exec(ctx, "CREATE SCHEMA "+schema); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _, _ = admin.Exec(context.Background(), "DROP SCHEMA "+schema+" CASCADE") })
	config, err := pgxpool.ParseConfig(dsn)
	if err != nil {
		t.Fatal(err)
	}
	config.ConnConfig.RuntimeParams["search_path"] = schema
	config.MaxConns = 16
	pool, err := pgxpool.NewWithConfig(ctx, config)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(pool.Close)
	f := &fixture{t: t, ctx: ctx, pool: pool}
	f.restart()
	go monitorDeadlines(ctx, f.app.store)
	return f
}

func (f *fixture) restart() {
	f.t.Helper()
	if f.server != nil {
		f.server.Close()
	}
	app, err := newAPI(f.ctx, f.pool, testGM, []byte(testPlayerSecret))
	if err != nil {
		f.t.Fatal(err)
	}
	f.app = app
	f.server = httptest.NewServer(protect(app.routes(), true))
	f.t.Cleanup(f.server.Close)
}

func newKey() string {
	raw := make([]byte, 16)
	_, _ = rand.Read(raw)
	return fmt.Sprintf("%x-%x-%x-%x-%x", raw[:4], raw[4:6], raw[6:8], raw[8:10], raw[10:])
}

func (f *fixture) request(method, path, token string, input any, key, ip string) (int, []byte, error) {
	var body io.Reader
	if input != nil {
		encoded, err := json.Marshal(input)
		if err != nil {
			return 0, nil, err
		}
		body = bytes.NewReader(encoded)
	}
	req, err := http.NewRequest(method, f.server.URL+"/api/v1/rooms"+path, body)
	if err != nil {
		return 0, nil, err
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	if method == http.MethodPost {
		req.Header.Set("Idempotency-Key", key)
		req.Header.Set("Content-Type", "application/json")
	}
	if ip != "" {
		req.Header.Set("X-Real-IP", ip)
	}
	res, err := f.server.Client().Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer res.Body.Close()
	data, err := io.ReadAll(res.Body)
	return res.StatusCode, data, err
}

func (f *fixture) expect(method, path, token string, input any, key string, expected int) []byte {
	f.t.Helper()
	status, data, err := f.request(method, path, token, input, key, "")
	if err != nil || status != expected {
		f.t.Fatalf("%s %s got %d, expected %d: %s (%v)", method, path, status, expected, data, err)
	}
	return data
}

func parse[T any](t *testing.T, raw []byte) T {
	t.Helper()
	var value T
	if err := json.Unmarshal(raw, &value); err != nil {
		t.Fatal(err)
	}
	return value
}

func (f *fixture) create() string {
	f.t.Helper()
	key := newKey()
	input := createInput{Name: "城中试跑", DurationMinutes: 15, GhostCount: 1}
	first := f.expect("POST", "", testGM, input, key, 200)
	second := f.expect("POST", "", testGM, input, key, 200)
	if !bytes.Equal(first, second) {
		f.t.Fatal("create did not replay original room")
	}
	input.GhostCount = 2
	f.expect("POST", "", testGM, input, key, 409)
	return "/" + parse[roomReply](f.t, first).Code
}

func (f *fixture) join(path, name string) joinReply {
	f.t.Helper()
	input := joinInput{Nickname: name}
	key := newKey()
	first := f.expect("POST", path+"/join", "", input, key, 200)
	second := f.expect("POST", path+"/join", "", input, key, 200)
	if !bytes.Equal(first, second) {
		f.t.Fatal("join did not replay original identity")
	}
	return parse[joinReply](f.t, first)
}

func (f *fixture) action(path, token string, data any, status int) {
	f.t.Helper()
	f.expect("POST", path, token, data, newKey(), status)
}

func (f *fixture) state(path, token string) snapshot {
	f.t.Helper()
	return parse[snapshot](f.t, f.expect("GET", path, token, nil, "", 200))
}

func (f *fixture) team(path string, players ...joinReply) (joinReply, []joinReply) {
	f.t.Helper()
	roles := f.state(path, testGM).Players
	var ghostPlayer joinReply
	humans := []joinReply{}
	for _, entrant := range players {
		for _, p := range roles {
			if p.ID != entrant.PlayerID {
				continue
			}
			if p.Role == ghost {
				ghostPlayer = entrant
			} else if p.Role == human {
				humans = append(humans, entrant)
			}
		}
	}
	if ghostPlayer.PlayerID == "" || len(humans) != len(players)-1 {
		f.t.Fatal("wrong roster split")
	}
	return ghostPlayer, humans
}

func (f *fixture) connect(path, token, ip string) (*websocket.Conn, error) {
	h := http.Header{"Authorization": {"Bearer " + token}, "X-Real-Ip": {ip}}
	socket, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(f.server.URL, "http")+"/api/v1/rooms"+path+"/events", h)
	return socket, err
}

func awaitRevision(socket *websocket.Conn, min int) error {
	_ = socket.SetReadDeadline(time.Now().Add(12 * time.Second))
	for {
		var event revisionEvent
		if err := socket.ReadJSON(&event); err != nil {
			return err
		}
		if event.Revision >= min {
			return nil
		}
	}
}

func (f *fixture) expire(path string) {
	f.t.Helper()
	// Shorten the real database-backed clock without making the test wait a minute.
	_, err := f.app.store.withRoom(f.ctx, strings.TrimPrefix(path, "/"), func(_ pgx.Tx, g *room, now time.Time) (any, bool, error) {
		deadline := now.Add(-time.Millisecond)
		g.Deadline = &deadline
		return nil, true, nil
	})
	if err != nil {
		f.t.Fatal(err)
	}
}

func TestCaptureSettlementAndEvidence(t *testing.T) {
	f := newFixture(t)
	path := f.create()
	first, second, third := f.join(path, "小桥"), f.join(path, "灯影"), f.join(path, "金鱼")
	f.action(path+"/control", testGM, controlInput{Action: "start"}, 200)
	f.action(path+"/join", "", joinInput{Nickname: "迟到"}, 409)
	hunter, humans := f.team(path, first, second, third)
	h1, h2 := humans[0], humans[1]
	f.action(path+"/tasks/t01/publish", h1.Token, emptyInput{}, 403)
	f.action(path+"/captures", h1.Token, captureInput{TargetID: h2.PlayerID}, 403)
	f.action(path+"/captures", hunter.Token, captureInput{TargetID: hunter.PlayerID}, 400)
	f.action(path+"/tasks/t01/claim", h1.Token, emptyInput{}, 404)
	f.action(path+"/tasks/t01/publish", testGM, emptyInput{}, 200)
	f.action(path+"/tasks/t02/publish", testGM, emptyInput{}, 200)
	f.action(path+"/announcements", testGM, messageInput{Message: "今日任务已发布"}, 200)
	f.action(path+"/tasks/t01/claim", h1.Token, emptyInput{}, 200)

	var encoded bytes.Buffer
	if err := jpeg.Encode(&encoded, image.NewRGBA(image.Rect(0, 0, 16, 16)), nil); err != nil {
		t.Fatal(err)
	}
	raw := encoded.Bytes()
	appOne := append([]byte{0xff, 0xe1, 0, 14}, []byte("Exif\x00\x00hidden")...)
	withMetadata := append(append(append([]byte{}, raw[:2]...), appOne...), raw[2:]...)
	f.action(path+"/submissions", h1.Token, map[string]any{"taskId": "t01", "answer": "第一份", "photo": "malformed"}, 400)
	f.action(path+"/submissions", h1.Token, map[string]any{"taskId": "t01", "answer": "第一份", "photo": withMetadata}, 200)
	firstProof := f.state(path, testGM).Submissions[0]
	photoPath := path + "/submissions/" + firstProof.ID + "/photo"
	if got := f.expect("GET", photoPath, h1.Token, nil, "", 200); bytes.Contains(got, []byte("hidden")) {
		t.Fatal("metadata leaked")
	} else if _, err := jpeg.Decode(bytes.NewReader(got)); err != nil {
		t.Fatal(err)
	}
	f.expect("GET", photoPath, testGM, nil, "", 200)
	f.expect("GET", photoPath, h2.Token, nil, "", 404)
	if len(f.state(path, h2.Token).Submissions) != 0 {
		t.Fatal("private evidence visible to another player")
	}
	f.action(path+"/submissions/"+firstProof.ID+"/review", testGM, reviewInput{Decision: "reject", Note: "请补充观察细节"}, 200)
	f.action(path+"/submissions", h1.Token, submitInput{TaskID: "t01", Answer: "重交补充细节"}, 200)
	proofs := f.state(path, testGM).Submissions
	revPath := path + "/submissions/" + proofs[1].ID + "/review"
	var results [2]int
	var wg sync.WaitGroup
	for i := range results {
		wg.Go(func() {
			results[i], _, _ = f.request("POST", revPath, testGM, reviewInput{Decision: "approve"}, newKey(), "")
		})
	}
	wg.Wait()
	slices.Sort(results[:])
	if results != [2]int{200, 409} || f.state(path, testGM).Scores.Human != f.app.cards["t01"].Points {
		t.Fatalf("duplicate award: %v", results)
	}
	f.action(path+"/tasks/t02/claim", h1.Token, emptyInput{}, 200)
	f.action(path+"/submissions", h1.Token, submitInput{TaskID: "t02", Answer: "需要在截止前审核"}, 200)
	f.action(path+"/control", testGM, controlInput{Action: "pause"}, 200)
	pause := f.state(path, testGM)
	f.action(path+"/captures", hunter.Token, captureInput{TargetID: h1.PlayerID}, 409)
	f.action(path+"/tasks/t02/claim", h2.Token, emptyInput{}, 409)
	if pause.Status != paused || pause.Deadline != nil || pause.RemainingSeconds <= 0 {
		t.Fatalf("timer not frozen: %+v", pause)
	}
	f.action(path+"/control", testGM, controlInput{Action: "resume"}, 200)
	f.action(path+"/captures", hunter.Token, captureInput{TargetID: h1.PlayerID}, 200)
	f.action(path+"/captures", hunter.Token, captureInput{TargetID: h2.PlayerID}, 200)
	f.expire(path)
	state := f.state(path, testGM)
	if state.Status != settling || state.Result != nil || state.RemainingSeconds != 0 {
		t.Fatalf("cutoff did not freeze for reports: %+v", state.Result)
	}
	f.action(path+"/submissions/"+state.Submissions[2].ID+"/review", testGM, reviewInput{Decision: "approve"}, 409)
	f.action(path+"/captures", hunter.Token, captureInput{TargetID: h1.PlayerID}, 409)
	for i := range results {
		wg.Go(func() {
			path := path + "/captures/" + state.Captures[i].ID + "/review"
			results[i], _, _ = f.request("POST", path, testGM, reviewInput{Decision: "confirm"}, newKey(), "")
		})
	}
	wg.Wait()
	slices.Sort(results[:])
	if results != [2]int{200, 409} {
		t.Fatalf("multiple finalizers succeeded: %v", results)
	}
	f.restart()
	final := f.state(path, h1.Token)
	if final.Result == nil || final.Result.Reason != "capture" || final.Result.Winner != ghost || final.Scores.Human <= final.Scores.Ghost {
		t.Fatalf("bad persisted result: %+v %+v", final.Result, final.Scores)
	}
	for _, proof := range final.Submissions {
		if proof.Answer != "" || proof.HasPhoto {
			t.Fatal("evidence visible after end")
		}
	}
	f.expect("GET", photoPath, testGM, nil, "", 404)
	var remaining int
	if err := f.pool.QueryRow(f.ctx, "SELECT count(*) FROM task_evidence").Scan(&remaining); err != nil || remaining != 0 {
		t.Fatalf("evidence was not deleted: %d %v", remaining, err)
	}
}

func TestScoreTieLeaveAndTwoRoomIsolation(t *testing.T) {
	f := newFixture(t)
	path := f.create()
	first, second := f.join(path, "一号"), f.join(path, "二号")
	f.action(path+"/control", testGM, controlInput{Action: "start"}, 200)
	hunter, humans := f.team(path, first, second)
	h1 := humans[0]
	f.action(path+"/tasks/t01/publish", testGM, emptyInput{}, 200)
	f.action(path+"/tasks/t01/claim", h1.Token, emptyInput{}, 200)
	f.action(path+"/submissions", h1.Token, submitInput{TaskID: "t01", Answer: "台阶旁的花纹"}, 200)
	state := f.state(path, testGM)
	f.action(path+"/submissions/"+state.Submissions[0].ID+"/review", testGM, reviewInput{Decision: "approve"}, 200)
	f.action(path+"/captures", hunter.Token, captureInput{TargetID: h1.PlayerID}, 200)
	key := newKey()
	f.expect("POST", path+"/leave", h1.Token, emptyInput{}, key, 200)
	f.expect("POST", path+"/leave", h1.Token, emptyInput{}, key, 200)
	f.expect("GET", path, h1.Token, nil, "", 401)
	f.expire(path)
	state = f.state(path, testGM)
	f.action(path+"/captures/"+state.Captures[0].ID+"/review", testGM, reviewInput{Decision: "reject"}, 200)
	if outcome := f.state(path, hunter.Token).Result; outcome == nil || outcome.Winner != human || outcome.Reason != "score" {
		t.Fatalf("score outcome incorrect: %+v", outcome)
	}
	tie := f.create()
	f.expect("GET", tie, hunter.Token, nil, "", 401)
	f.join(tie, "春")
	f.join(tie, "冬")
	f.action(tie+"/control", testGM, controlInput{Action: "start"}, 200)
	f.action(tie+"/control", testGM, controlInput{Action: "pause"}, 200)
	f.action(tie+"/control", testGM, controlInput{Action: "end"}, 200)
	if outcome := f.state(tie, testGM).Result; outcome == nil || outcome.Winner != "tie" || outcome.Reason != "score" {
		t.Fatalf("tie outcome incorrect: %+v", outcome)
	}
}

func TestFiftyPlayersRealtime(t *testing.T) {
	f := newFixture(t)
	path := f.create()
	const users = 50
	clients := make([]joinReply, users)
	sockets := make([]*websocket.Conn, users)
	elapsed := make([]time.Duration, users)
	failures := make(chan error, users)
	var wg sync.WaitGroup
	for i := range clients {
		wg.Go(func() {
			host := fmt.Sprintf("198.51.100.%d", i+1)
			start := time.Now()
			status, raw, err := f.request("POST", path+"/join", "", joinInput{Nickname: fmt.Sprintf("队员%02d", i+1)}, newKey(), host)
			elapsed[i] = time.Since(start)
			if err != nil || status != 200 {
				failures <- fmt.Errorf("join %d status %d: %s %w", i, status, raw, err)
				return
			}
			if err := json.Unmarshal(raw, &clients[i]); err != nil {
				failures <- err
				return
			}
			socket, err := f.connect(path, clients[i].Token, host)
			if err != nil {
				failures <- err
				return
			}
			sockets[i] = socket
			if err := awaitRevision(socket, 1); err != nil {
				failures <- err
			}
		})
	}
	wg.Wait()
	defer func() {
		for _, c := range sockets {
			if c != nil {
				_ = c.Close()
			}
		}
	}()
	close(failures)
	for err := range failures {
		t.Error(err)
	}
	if t.Failed() {
		return
	}
	f.action(path+"/join", "", joinInput{Nickname: "第51人"}, 409)
	f.action(path+"/tasks/t01/publish", testGM, emptyInput{}, 200)
	change := time.Now()
	f.action(path+"/control", testGM, controlInput{Action: "start"}, 200)
	sequence := f.state(path, testGM).Revision
	updates := make([]time.Duration, users)
	results := make(chan error, users)
	for i, c := range sockets {
		wg.Go(func() {
			if err := awaitRevision(c, sequence); err != nil {
				results <- err
				return
			}
			updates[i] = time.Since(change)
			host := fmt.Sprintf("198.51.100.%d", i+1)
			for _, cmd := range []struct {
				route string
				data  any
			}{
				{"/tasks/t01/claim", emptyInput{}},
				{"/submissions", submitInput{TaskID: "t01", Answer: "并发试玩文字凭证"}},
			} {
				status, raw, err := f.request("POST", path+cmd.route, clients[i].Token, cmd.data, newKey(), host)
				if err != nil || status != 200 {
					results <- fmt.Errorf("player %d %s status %d: %s %w", i, cmd.route, status, raw, err)
					return
				}
			}
		})
	}
	wg.Wait()
	close(results)
	for err := range results {
		t.Error(err)
	}
	final := f.state(path, testGM)
	if len(final.Players) != users || len(final.Submissions) != users {
		t.Fatalf("have %d players and %d submissions", len(final.Players), len(final.Submissions))
	}
	slices.Sort(elapsed)
	slices.Sort(updates)
	t.Logf("50 players: join HTTP p95=%s, start to WebSocket observation p95=%s", elapsed[47].Round(time.Millisecond), updates[47].Round(time.Millisecond))
}

func TestLiveCaptureAndBackgroundDeadline(t *testing.T) {
	f := newFixture(t)
	live := f.create()
	one, two := f.join(live, "松针"), f.join(live, "松果")
	f.action(live+"/control", testGM, controlInput{Action: "start"}, 200)
	hunter, humans := f.team(live, one, two)
	f.action(live+"/captures", hunter.Token, captureInput{TargetID: humans[0].PlayerID}, 200)
	before := f.state(live, testGM)
	if before.Status != active || before.Result != nil {
		t.Fatal("an unconfirmed report stopped the match")
	}
	f.action(live+"/captures/"+before.Captures[0].ID+"/review", testGM, reviewInput{Decision: "confirm"}, 200)
	for _, token := range []string{testGM, hunter.Token, humans[0].Token} {
		final := f.state(live, token)
		if final.Status != ended || final.Result == nil || final.Result.Winner != ghost || final.Deadline != nil {
			t.Fatalf("missing immediate synchronized result: %+v", final.Result)
		}
	}

	timeout := f.create()
	f.join(timeout, "春柳")
	f.join(timeout, "秋叶")
	f.action(timeout+"/control", testGM, controlInput{Action: "start"}, 200)
	before = f.state(timeout, testGM)
	events, err := f.connect(timeout, testGM, "")
	if err != nil {
		t.Fatal(err)
	}
	defer events.Close()
	if err := awaitRevision(events, before.Revision); err != nil {
		t.Fatal(err)
	}
	f.expire(timeout)
	// Expire advances one revision. The next one must come from the timer, before any GET.
	if err := awaitRevision(events, before.Revision+2); err != nil {
		t.Fatal(err)
	}
	final := f.state(timeout, testGM)
	if final.Status != ended || final.Result == nil || final.Result.Reason != "score" || final.Result.Winner != "tie" {
		t.Fatalf("deadline result incorrect: %+v", final.Result)
	}
}
