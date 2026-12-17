package main

import (
	"net/http"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"github.com/jackc/pgx/v5"
)

type eventHub struct {
	mu       sync.Mutex
	rooms    map[string]map[chan int]string
	presence map[string]map[string]int
	slots    chan struct{}
	done     <-chan struct{}
	live     map[string]*liveSignal
}

type liveSignal struct {
	revision int
	timer    *time.Timer
}

func newHub(done <-chan struct{}) *eventHub {
	return &eventHub{rooms: make(map[string]map[chan int]string), presence: make(map[string]map[string]int), slots: make(chan struct{}, 300), done: done, live: make(map[string]*liveSignal)}
}

func (h *eventHub) connect(code, id string) func() {
	h.mu.Lock()
	if h.presence[code] == nil {
		h.presence[code] = make(map[string]int)
	}
	h.presence[code][id]++
	h.mu.Unlock()
	return func() {
		h.mu.Lock()
		defer h.mu.Unlock()
		h.presence[code][id]--
		if h.presence[code][id] == 0 {
			delete(h.presence[code], id)
		}
		if len(h.presence[code]) == 0 {
			delete(h.presence, code)
		}
	}
}

func (h *eventHub) connected(code string) []string {
	h.mu.Lock()
	defer h.mu.Unlock()
	ids := make([]string, 0, len(h.presence[code]))
	for id := range h.presence[code] {
		ids = append(ids, id)
	}
	return ids
}

func (h *eventHub) listen(code, viewerID string) (chan int, func()) {
	h.mu.Lock()
	defer h.mu.Unlock()
	stream := make(chan int, 1)
	if h.rooms[code] == nil {
		h.rooms[code] = make(map[chan int]string)
	}
	h.rooms[code][stream] = viewerID
	return stream, func() {
		h.mu.Lock()
		defer h.mu.Unlock()
		delete(h.rooms[code], stream)
		if len(h.rooms[code]) == 0 {
			delete(h.rooms, code)
			h.cancelLive(code)
		}
	}
}

func (h *eventHub) publish(code string, revision int, privatePlayer string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	// Send controls and privacy changes immediately. A private notification
	// cannot replace a pending signal owed to the whole room.
	if signal := h.live[code]; privatePlayer == "" && signal != nil && revision >= signal.revision {
		h.cancelLive(code)
	}
	h.send(code, revision, privatePlayer)
}

// One shared IP may host 50 devices. Coalesce only public map fixes, never
// game actions. A non-sliding timer bounds the delay under continuous load.
func (h *eventHub) publishLive(code string, revision int) {
	h.mu.Lock()
	defer h.mu.Unlock()
	n := len(h.rooms[code])
	if n == 0 {
		return
	}
	if pending := h.live[code]; pending != nil {
		pending.revision = max(pending.revision, revision)
		return
	}
	if n <= 5 {
		h.send(code, revision, "")
		return
	}
	delay := min(1800*time.Millisecond, time.Duration(n)*32*time.Millisecond)
	signal := &liveSignal{revision: revision}
	h.live[code] = signal
	signal.timer = time.AfterFunc(delay, func() {
		h.mu.Lock()
		defer h.mu.Unlock()
		if h.live[code] != signal {
			return
		}
		delete(h.live, code)
		select {
		case <-h.done:
		default:
			h.send(code, signal.revision, "")
		}
	})
}

// Call with mu held.
func (h *eventHub) cancelLive(code string) {
	if signal := h.live[code]; signal != nil {
		signal.timer.Stop()
		delete(h.live, code)
	}
}

func (h *eventHub) send(code string, revision int, privatePlayer string) {
	for stream, viewer := range h.rooms[code] {
		if privatePlayer != "" && viewer != gm && viewer != privatePlayer {
			continue
		}
		// Pending signals are coalesced. Readers fetch the latest authoritative state.
		latest := revision
		select {
		case queued := <-stream:
			latest = max(latest, queued)
		default:
		}
		stream <- latest
	}
}

var upgrade = websocket.Upgrader{HandshakeTimeout: 6 * time.Second}

type revisionEvent struct {
	Revision int `json:"revision"`
}

func (a *api) stream(w http.ResponseWriter, r *http.Request) {
	code, err := a.roomCode(r)
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	credential := bearer(r)
	if credential == "" {
		respond(w, r, nil, unauthorized())
		return
	}
	select {
	case a.events.slots <- struct{}{}:
		defer func() { <-a.events.slots }()
	default:
		respond(w, r, nil, failure(503, "stream_capacity", "实时连接已满，请稍后重试。"))
		return
	}
	var updates <-chan int
	var unsubscribe func()
	defer func() {
		if unsubscribe != nil {
			unsubscribe()
		}
	}()
	ctx := r.Context()
	type connection struct {
		revision int
		id       string
	}
	value, err := a.store.withRoom(ctx, code, func(tx pgx.Tx, g *room, _ time.Time) (any, bool, error) {
		viewer, err := a.viewer(ctx, tx, g, credential)
		if err != nil {
			return nil, false, err
		}
		if !viewer.Active {
			return nil, false, unauthorized()
		}
		// Attach after authorization while the room row is still locked. No event
		// can slip between the initial snapshot revision and subscription.
		updates, unsubscribe = a.events.listen(code, viewer.ID)
		return connection{revision: g.Revision, id: viewer.ID}, false, nil
	})
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	socket, err := upgrade.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	defer socket.Close()
	identity := value.(connection)
	if identity.id != gm {
		defer a.events.connect(code, identity.id)()
	}
	const heartbeatInterval = 25 * time.Second
	const idleTimeout = 55 * time.Second
	socket.SetReadLimit(1024)
	_ = socket.SetReadDeadline(time.Now().Add(idleTimeout))
	socket.SetPongHandler(func(string) error { return socket.SetReadDeadline(time.Now().Add(idleTimeout)) })
	disconnected := make(chan struct{})
	go func() {
		defer close(disconnected)
		for {
			if _, _, err := socket.ReadMessage(); err != nil {
				return
			}
		}
	}()
	writeRevision := func(revision int) error {
		if err := socket.SetWriteDeadline(time.Now().Add(6 * time.Second)); err != nil {
			return err
		}
		return socket.WriteJSON(revisionEvent{Revision: revision})
	}
	latest := identity.revision
	if err := writeRevision(latest); err != nil {
		return
	}
	heartbeat := time.NewTicker(heartbeatInterval)
	defer heartbeat.Stop()
	for {
		select {
		case <-a.events.done:
			return
		case <-disconnected:
			return
		case revision := <-updates:
			if revision > latest {
				if err := writeRevision(revision); err != nil {
					return
				}
				latest = revision
			}
		case <-heartbeat.C:
			if err := socket.WriteControl(websocket.PingMessage, nil, time.Now().Add(6*time.Second)); err != nil {
				return
			}
		}
	}
}
