package main

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"golang.org/x/time/rate"
)

func newAPI(ctx context.Context, pool *pgxpool.Pool, gmSecret string, playerSecret []byte) (*api, error) {
	catalog, err := loadCatalog()
	if err != nil {
		return nil, err
	}
	hub := newHub(ctx.Done())
	a := &api{
		store:   &store{pool: pool, onChange: hub.publish, onLive: hub.publishLive},
		catalog: catalog, cards: make(map[string]task), events: hub,
		adminDigest: sha256.Sum256([]byte(gmSecret)), playerKey: playerSecret,
	}
	for _, card := range catalog {
		a.cards[card.ID] = card
	}
	if err := a.store.initialize(ctx); err != nil {
		return nil, err
	}
	return a, nil
}

func main() {
	if err := run(); err != nil {
		log.Fatal(err)
	}
}

func run() error {
	adminSecret := os.Getenv("GM_SECRET")
	playerSecret := os.Getenv("PLAYER_TOKEN_SECRET")
	if len(adminSecret) < 32 || len(adminSecret) > 512 || len(playerSecret) < 32 || playerSecret == adminSecret {
		return errors.New("set different GM_SECRET and PLAYER_TOKEN_SECRET values of at least 32 characters")
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	config, err := pgxpool.ParseConfig(os.Getenv("DATABASE_URL"))
	if err != nil {
		return errors.New("invalid database configuration")
	}
	config.MaxConns = 16
	config.ConnConfig.ConnectTimeout = 5 * time.Second
	pool, err := pgxpool.NewWithConfig(ctx, config)
	if err != nil {
		return errors.New("unable to initialize database connection pool")
	}
	defer pool.Close()
	startup, stopStartup := context.WithTimeout(ctx, 12*time.Second)
	if err := pool.Ping(startup); err != nil {
		stopStartup()
		return errors.New("database unreachable at startup")
	}
	stopStartup()
	a, err := newAPI(ctx, pool, adminSecret, []byte(playerSecret))
	if err != nil {
		return fmt.Errorf("initialize application: %w", err)
	}
	a.owner, err = configureOwner(os.Getenv("GHOST_OWNER_ID"), os.Getenv("GHOST_OWNER_PUBLIC_KEY"))
	if err != nil {
		return err
	}
	go monitorDeadlines(ctx, a.store)
	go monitorUploads(ctx, a.store)
	address := os.Getenv("LISTEN_ADDR")
	if address == "" {
		address = "127.0.0.1:8080"
	}
	handler := protect(a.routes(), os.Getenv("TRUST_LOCAL_PROXY") == "1")
	server := &http.Server{
		Addr: address, Handler: handler, ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout: 25 * time.Second, WriteTimeout: 30 * time.Second, IdleTimeout: 70 * time.Second,
		MaxHeaderBytes: 16 << 10, BaseContext: func(net.Listener) context.Context { return ctx },
	}
	stopped := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			shutdown, cancel := context.WithTimeout(context.Background(), 8*time.Second)
			defer cancel()
			_ = server.Shutdown(shutdown)
		case <-stopped:
		}
	}()
	defer close(stopped)
	log.Printf("listening on %s", address)
	if err := server.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

func monitorDeadlines(ctx context.Context, s *store) {
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			check, stop := context.WithTimeout(ctx, 8*time.Second)
			err := s.checkDeadlines(check)
			stop()
			if err != nil && ctx.Err() == nil {
				log.Printf("deadline check failed (%T)", err)
			}
		}
	}
}

type trafficBucket struct {
	limiter *rate.Limiter
	used    time.Time
}

func protect(next http.Handler, trustProxy bool) http.Handler {
	buckets := make(map[string]*trafficBucket)
	var lock sync.Mutex
	lastSweep := time.Now()
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Content-Type-Options", "nosniff")
		if !strings.HasPrefix(r.URL.Path, "/api/") {
			next.ServeHTTP(w, r)
			return
		}
		ip, _, _ := net.SplitHostPort(r.RemoteAddr)
		if peer, err := netip.ParseAddr(r.Header.Get("X-Real-IP")); trustProxy && err == nil {
			ip = peer.String()
		}
		now := time.Now()
		lock.Lock()
		if now.Sub(lastSweep) >= time.Minute {
			for addr, bucket := range buckets {
				if now.Sub(bucket.used) > 6*time.Minute {
					delete(buckets, addr)
				}
			}
			lastSweep = now
		}
		bucket := buckets[ip]
		if bucket == nil {
			if len(buckets) >= 16000 {
				lock.Unlock()
				respond(w, r, nil, failure(503, "unavailable", "服务器连接较多，请稍后重试。"))
				return
			}
			bucket = &trafficBucket{limiter: rate.NewLimiter(55, 180)}
			buckets[ip] = bucket
		}
		bucket.used = now
		allowed := bucket.limiter.Allow()
		lock.Unlock()
		if !allowed {
			w.Header().Set("Retry-After", "2")
			respond(w, r, nil, failure(429, "rate_limited", "操作太频繁，请稍后再试。"))
			return
		}
		next.ServeHTTP(w, r)
	})
}

func monitorUploads(ctx context.Context, s *store) {
	t := time.NewTicker(time.Hour)
	defer t.Stop()
	for {
		check, cancel := context.WithTimeout(ctx, 10*time.Second)
		_, err := s.pool.Exec(check, "DELETE FROM room_media WHERE NOT announced AND created_at < now() - interval '24 hours'")
		cancel()
		if err != nil && ctx.Err() == nil {
			log.Printf("attachment cleanup failed (%T)", err)
		}
		select {
		case <-t.C:
		case <-ctx.Done():
			return
		}
	}
}
