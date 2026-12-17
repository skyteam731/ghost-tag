package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

// Reports are immutable and intentionally independent of both room state and
// short-lived round history. Never serialize the game aggregate into a report.
type matchReport struct {
	ID              string    `json:"id"`
	Name            string    `json:"name"`
	FinishedAt      time.Time `json:"finishedAt"`
	DurationMinutes int       `json:"durationMinutes"`
	Scores          scores    `json:"scores"`
	Result          result    `json:"result"`
	Players         []player  `json:"players"`
	TaskCount       int       `json:"taskCount"`
}

func archiveMatch(ctx context.Context, tx pgx.Tx, g *room, now time.Time) error {
	if g.Result == nil {
		return errors.New("cannot archive an unfinished match")
	}
	report := matchReport{Name: g.Name, FinishedAt: now, DurationMinutes: g.DurationMinutes, Scores: g.tally(),
		Result: result{Reason: g.Result.Reason, Winner: g.Result.Winner}, Players: []player{}}
	for i, p := range g.Players {
		if p.Role == unassigned {
			continue
		}
		report.Players = append(report.Players, player{ID: strconv.Itoa(i + 1), Nickname: p.Nickname, Role: p.Role, Active: p.Active, Score: p.Score})
	}
	for _, published := range g.Published {
		if published {
			report.TaskCount++
		}
	}
	body, err := json.Marshal(report)
	if err != nil {
		return err
	}
	_, err = tx.Exec(ctx, "INSERT INTO match_reports(room_code,finished_at,report) VALUES($1,$2,$3) ON CONFLICT (room_code) DO NOTHING", g.Code, now, body)
	return err
}

type archiveOwner struct {
	id  string
	key ed25519.PublicKey
}

func configureOwner(id, encoded string) (archiveOwner, error) {
	if id == "" && encoded == "" {
		return archiveOwner{}, nil
	}
	key, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil || len(key) != ed25519.PublicKeySize || !uuidPattern.MatchString(id) {
		return archiveOwner{}, errors.New("set GHOST_OWNER_ID and a valid Ed25519 GHOST_OWNER_PUBLIC_KEY together")
	}
	return archiveOwner{strings.ToLower(id), ed25519.PublicKey(key)}, nil
}

type archiveInput struct {
	Action   string   `json:"action"`
	ID       string   `json:"id,omitempty"`
	Name     string   `json:"name,omitempty"`
	MatchIDs []string `json:"matchIds,omitempty"`
	Digest   []byte   `json:"digest,omitempty"`
}
type reportAccess struct {
	ID       string   `json:"id"`
	Name     string   `json:"name"`
	MatchIDs []string `json:"matchIds"`
}
type archiveReply struct {
	HostTicket string         `json:"hostTicket,omitempty"`
	Owner      bool           `json:"owner"`
	Matches    []matchReport  `json:"matches"`
	Keys       []reportAccess `json:"keys"`
}

func (owner archiveOwner) verify(ctx context.Context, tx pgx.Tx, host, header string, body []byte) error {
	if owner.id == "" {
		return failure(403, "unbound_owner", "服务器尚未绑定本机管理员公钥。")
	}
	fields := strings.Split(strings.TrimPrefix(header, "GhostOwner "), ".")
	if len(fields) != 4 || fields[0] != owner.id || !uuidPattern.MatchString(fields[2]) {
		return unauthorized()
	}
	stamp, err := strconv.ParseInt(fields[1], 10, 64)
	if err != nil {
		return unauthorized()
	}
	signature, err := base64.StdEncoding.DecodeString(fields[3])
	if err != nil {
		return unauthorized()
	}
	hash := sha256.Sum256(body)
	message := strings.Join([]string{"ghost-archive-v1", strings.TrimSuffix(strings.ToLower(host), ":443"), fields[0], fields[1], fields[2], base64.StdEncoding.EncodeToString(hash[:])}, "\n")
	if !ed25519.Verify(owner.key, []byte(message), signature) {
		return unauthorized()
	}
	var now time.Time
	if err := tx.QueryRow(ctx, "SELECT clock_timestamp()").Scan(&now); err != nil {
		return err
	}
	if stamp < now.Unix()-90 || stamp > now.Unix()+90 {
		return failure(401, "clock_skew", "请校准本机时间后重试。")
	}
	if _, err := tx.Exec(ctx, "DELETE FROM owner_nonces WHERE expires_at < $1", now); err != nil {
		return err
	}
	tag, err := tx.Exec(ctx, "INSERT INTO owner_nonces(nonce,expires_at) VALUES($1,$2) ON CONFLICT DO NOTHING", fields[2], now.Add(4*time.Minute))
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return unauthorized()
	}
	return nil
}

func (a *api) archive(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	var raw bytes.Buffer
	r.Body = io.NopCloser(io.TeeReader(r.Body, &raw))
	in, key, err := readJSON[archiveInput](w, r, a.playerKey)
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	ctx := r.Context()
	tx, err := a.store.pool.Begin(ctx)
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	defer tx.Rollback(ctx)
	result, err := a.accessReports(ctx, tx, r, raw.Bytes(), in, key)
	if err == nil {
		err = tx.Commit(ctx)
	}
	respond(w, r, result, err)
}

func (a *api) accessReports(ctx context.Context, tx pgx.Tx, r *http.Request, raw []byte, in archiveInput, key requestKey) (archiveReply, error) {
	result := archiveReply{Keys: []reportAccess{}, Matches: []matchReport{}}
	var allowed []string
	header := r.Header.Get("Authorization")
	if strings.HasPrefix(header, "GhostOwner ") {
		if err := a.owner.verify(ctx, tx, r.Host, header, raw); err != nil {
			return result, err
		}
		result.Owner = true
		if in.Action == "host" {
			// Personal report readers and the shared GM secret cannot obtain owner signatures.
			nonce, err := opaqueID()
			if err != nil {
				return result, err
			}
			prefix := "gto." + strconv.FormatInt(time.Now().Add(24*time.Hour).Unix(), 10) + "." + nonce
			result.HostTicket = prefix + "." + a.hostingMAC(prefix)
			return result, nil
		}
		if in.Action != "list" {
			// Concurrent retries must not create another grant or resurrect a revoked one.
			if _, err := tx.Exec(ctx, "SELECT pg_advisory_xact_lock(hashtext('ghost-archive'),hashtext($1))", key.ID); err != nil {
				return result, err
			}
			prev, err := replay[acknowledgement](ctx, tx, "archive", a.owner.id, key)
			if err != nil {
				return result, err
			}
			if prev == nil {
				if err := editReportAccess(ctx, tx, in); err != nil {
					return result, err
				}
				if err := remember(ctx, tx, "archive", a.owner.id, key, acknowledgement{true}); err != nil {
					return result, err
				}
			}
		}
		rows, err := tx.Query(ctx, "SELECT id::text,name,match_ids FROM archive_keys WHERE NOT revoked ORDER BY name,id")
		if err != nil {
			return result, err
		}
		keys, err := pgx.CollectRows(rows, pgx.RowToStructByPos[reportAccess])
		if err != nil {
			return result, err
		}
		result.Keys = append(result.Keys, keys...)
	} else {
		token := bearer(r)
		id, _, ok := strings.Cut(token, ".")
		if !ok || !uuidPattern.MatchString(id) {
			return result, unauthorized()
		}
		hash := sha256.Sum256([]byte(token))
		err := tx.QueryRow(ctx, "SELECT match_ids FROM archive_keys WHERE id=$1 AND digest=$2 AND NOT revoked FOR SHARE", id, hash[:]).Scan(&allowed)
		if errors.Is(err, pgx.ErrNoRows) {
			return result, unauthorized()
		}
		if err != nil {
			return result, err
		}
		if in.Action != "list" {
			return result, failure(403, "forbidden", "只有本机管理员可以管理密钥。")
		}
	}
	rows, err := tx.Query(ctx, "SELECT id,report FROM match_reports WHERE $1::boolean OR id=ANY($2::text[]) ORDER BY finished_at DESC,id", result.Owner, allowed)
	if err != nil {
		return result, err
	}
	defer rows.Close()
	for rows.Next() {
		var id string
		var report matchReport
		if err := rows.Scan(&id, &report); err != nil {
			return result, err
		}
		report.ID = id
		result.Matches = append(result.Matches, report)
	}
	return result, rows.Err()
}

func editReportAccess(ctx context.Context, tx pgx.Tx, in archiveInput) error {
	if !uuidPattern.MatchString(in.ID) {
		return invalid("请选择有效的个人密钥。")
	}
	if in.Action == "revoke" {
		tag, err := tx.Exec(ctx, "UPDATE archive_keys SET revoked=true,match_ids='{}' WHERE id=$1", in.ID)
		if err != nil {
			return err
		}
		if tag.RowsAffected() != 1 {
			return missing()
		}
		return nil
	}
	name, ok := bounded(in.Name, 1, 60)
	if in.Action != "save" || !ok || strings.ContainsAny(name, "\n\t") || !validBatchIDs(in.MatchIDs, 300) {
		return invalid("请输入持有人名称并勾选要授权的比赛，最多 300 场。")
	}
	var count int
	if err := tx.QueryRow(ctx, "SELECT count(*) FROM match_reports WHERE id=ANY($1::text[])", in.MatchIDs).Scan(&count); err != nil {
		return err
	}
	if count != len(in.MatchIDs) {
		return invalid("部分比赛不存在，请刷新后重试。")
	}
	if in.Digest == nil {
		tag, err := tx.Exec(ctx, "UPDATE archive_keys SET name=$2,match_ids=$3 WHERE id=$1 AND NOT revoked", in.ID, name, in.MatchIDs)
		if err != nil {
			return err
		}
		if tag.RowsAffected() != 1 {
			return missing()
		}
		return nil
	}
	if len(in.Digest) != sha256.Size {
		return invalid("请生成新的个人密钥。")
	}
	tag, err := tx.Exec(ctx, `INSERT INTO archive_keys(id,name,match_ids,digest) VALUES($1,$2,$3,$4)
        ON CONFLICT(id) DO UPDATE SET name=$2, match_ids=$3
        WHERE NOT archive_keys.revoked AND archive_keys.digest=$4`, in.ID, name, in.MatchIDs, in.Digest)
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return failure(409, "key_conflict", "密钥已撤销或身份冲突，请重新创建。")
	}
	return nil
}

// An owner can host without revealing the shared GM secret. These credentials
// authorize room operations only and expire on rotation of the owner or GM key.
func (a *api) hostingMAC(prefix string) string {
	h := hmac.New(sha256.New, a.adminDigest[:])
	h.Write([]byte("ghost-host-v1\n" + a.owner.id + "\n" + prefix + "\n"))
	h.Write(a.owner.key)
	return base64.RawURLEncoding.EncodeToString(h.Sum(nil))
}

func (a *api) validHostingTicket(value string, now time.Time) bool {
	if a.owner.id == "" || !strings.HasPrefix(value, "gto.") {
		return false
	}
	parts := strings.Split(value, ".")
	if len(parts) != 4 {
		return false
	}
	expiry, err := strconv.ParseInt(parts[1], 10, 64)
	if err != nil || expiry <= now.Unix() {
		return false
	}
	return hmac.Equal([]byte(parts[3]), []byte(a.hostingMAC(strings.Join(parts[:3], "."))))
}
