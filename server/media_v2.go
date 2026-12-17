package main

import (
	"context"
	"errors"
	"io"
	"mime"
	"net/http"
	"path"
	"strconv"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

const maxMediaBytes = 256 << 20
const mediaChunkBytes = 512 << 10

var mediaUploads = make(chan struct{}, 3)

type attachment struct {
	Kind      string   `json:"kind"`
	ID        string   `json:"id,omitempty"`
	Name      string   `json:"name,omitempty"`
	Latitude  *float64 `json:"latitude,omitempty"`
	Longitude *float64 `json:"longitude,omitempty"`
	Points    int      `json:"points,omitempty"`
	CardID    string   `json:"cardId,omitempty"`
	Size      int64    `json:"size,omitempty"`
}

func (a *api) mediaViewer(r *http.Request) (string, player, error) {
	code, err := a.roomCode(r)
	if err != nil {
		return "", player{}, err
	}
	v, err := a.store.withRoom(r.Context(), code, func(tx pgx.Tx, g *room, _ time.Time) (any, bool, error) {
		p, err := a.viewer(r.Context(), tx, g, bearer(r))
		if err == nil && !p.Active {
			err = unauthorized()
		}
		return p, false, err
	})
	if err != nil {
		return "", player{}, err
	}
	return code, v.(player), nil
}

func safeName(s string) (string, bool) {
	name, ok := bounded(s, 1, 180)
	return name, ok && !strings.ContainsAny(name, "/\\\r\n\t") && name != "." && name != ".."
}

func (a *api) uploadMedia(w http.ResponseWriter, r *http.Request) {
	code, viewer, err := a.mediaViewer(r)
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	if viewer.Role != gm {
		respond(w, r, nil, failure(403, "forbidden", "仅主持人可上传公告附件。"))
		return
	}
	q := r.URL.Query()
	kind := q.Get("kind")
	name, ok := safeName(q.Get("name"))
	if !ok || (kind != "file" && kind != "photo" && kind != "video") {
		respond(w, r, nil, invalid("请选择有效的附件类型和文件名。"))
		return
	}
	if r.ContentLength > maxMediaBytes {
		respond(w, r, nil, failure(413, "payload_too_large", "单个附件不能超过 256 MiB。"))
		return
	}
	select {
	case mediaUploads <- struct{}{}:
		defer func() { <-mediaUploads }()
	default:
		respond(w, r, nil, failure(503, "upload_busy", "附件上传繁忙，请稍后重试。"))
		return
	}
	deadline := time.Now().Add(12 * time.Minute)
	controller := http.NewResponseController(w)
	_ = controller.SetReadDeadline(deadline)
	_ = controller.SetWriteDeadline(deadline.Add(time.Second))
	ctx, cancel := context.WithDeadline(r.Context(), deadline)
	defer cancel()
	data, err := a.storeMedia(ctx, code, kind, name, http.MaxBytesReader(w, r.Body, maxMediaBytes))
	var tooLarge *http.MaxBytesError
	if errors.As(err, &tooLarge) {
		err = failure(413, "payload_too_large", "单个附件不能超过 256 MiB。")
	}
	respond(w, r, data, err)
}

func (a *api) storeMedia(ctx context.Context, code, kind, name string, reader io.Reader) (attachment, error) {
	var out attachment
	tx, err := a.store.pool.Begin(ctx)
	if err != nil {
		return out, err
	}
	defer tx.Rollback(context.Background())
	if _, err := tx.Exec(ctx, "SELECT pg_advisory_xact_lock(hashtext('ghost-media'),hashtext($1))", code); err != nil {
		return out, err
	}
	var total int64
	var count int
	if err := tx.QueryRow(ctx, "SELECT coalesce(sum(size),0),count(*) FROM room_media WHERE room_code=$1", code).Scan(&total, &count); err != nil {
		return out, err
	}
	if count >= 100 || total >= 1<<30 {
		return out, failure(409, "media_quota", "本房间附件已达到上限。")
	}
	buffer := make([]byte, mediaChunkBytes)
	n, readErr := io.ReadFull(reader, buffer)
	if n == 0 && (readErr == io.EOF || readErr == io.ErrUnexpectedEOF) {
		return out, invalid("附件文件为空。")
	}
	if readErr != nil && readErr != io.ErrUnexpectedEOF && readErr != io.EOF {
		return out, readErr
	}
	content := http.DetectContentType(buffer[:n])
	switch kind {
	case "file":
		content = "application/octet-stream"
	case "photo":
		if content != "image/jpeg" && content != "image/png" && content != "image/webp" && content != "image/gif" {
			return out, invalid("请选择 JPEG、PNG、WebP 或 GIF 照片。")
		}
	case "video":
		if content != "video/mp4" && content != "video/webm" && !(strings.EqualFold(path.Ext(name), ".mov") && n >= 12 && string(buffer[4:8]) == "ftyp") {
			return out, invalid("请选择 MP4、MOV 或 WebM 视频。")
		}
		if content != "video/mp4" && content != "video/webm" {
			content = "video/quicktime"
		}
	}
	id, err := opaqueID()
	if err != nil {
		return out, err
	}
	if _, err := tx.Exec(ctx, "INSERT INTO room_media(room_code,id,kind,name,content_type) VALUES($1,$2,$3,$4,$5)", code, id, kind, name, content); err != nil {
		return out, err
	}
	var size int64
	for index := 0; n > 0; index++ {
		size += int64(n)
		if total+size > 1<<30 {
			return out, failure(409, "media_quota", "本房间附件存储上限为 1 GiB。")
		}
		if _, err := tx.Exec(ctx, "INSERT INTO room_media_chunks(room_code,id,part,data) VALUES($1,$2,$3,$4)", code, id, index, buffer[:n]); err != nil {
			return out, err
		}
		if readErr != nil {
			break
		}
		n, readErr = io.ReadFull(reader, buffer)
		if readErr != nil && readErr != io.EOF && readErr != io.ErrUnexpectedEOF {
			return out, readErr
		}
	}
	if _, err := tx.Exec(ctx, "UPDATE room_media SET size=$3 WHERE room_code=$1 AND id=$2", code, id, size); err != nil {
		return out, err
	}
	return attachment{Kind: kind, ID: id, Name: name, Size: size}, tx.Commit(ctx)
}

func (a *api) downloadMedia(w http.ResponseWriter, r *http.Request) {
	code, viewer, err := a.mediaViewer(r)
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	id := r.PathValue("id")
	ctx := r.Context()
	var name, content string
	var size int64
	err = a.store.pool.QueryRow(ctx, "SELECT name,content_type,size FROM room_media WHERE room_code=$1 AND id=$2 AND (announced OR $3)", code, id, viewer.Role == gm).Scan(&name, &content, &size)
	if errors.Is(err, pgx.ErrNoRows) {
		err = missing()
	}
	if err != nil {
		respond(w, r, nil, err)
		return
	}
	_ = http.NewResponseController(w).SetWriteDeadline(time.Now().Add(12 * time.Minute))
	w.Header().Set("Content-Type", content)
	w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment", map[string]string{"filename": name}))
	w.Header().Set("Cache-Control", "private, no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Length", strconv.FormatInt(size, 10))
	if r.Method == http.MethodHead {
		return
	}
	for index := 0; size > 0; index++ {
		var data []byte
		if err := a.store.pool.QueryRow(ctx, "SELECT data FROM room_media_chunks WHERE room_code=$1 AND id=$2 AND part=$3", code, id, index).Scan(&data); err != nil {
			return
		}
		if _, err := w.Write(data); err != nil {
			return
		}
		size -= int64(len(data))
	}
}

type announcementInput struct {
	Message     string       `json:"message"`
	Attachments []attachment `json:"attachments,omitempty"`
}

func announceWithAttachments(r *http.Request, tx pgx.Tx, g *room, _ player, now time.Time, in announcementInput) error {
	message, ok := bounded(in.Message, 1, 500)
	if !ok || len(in.Attachments) > 8 || g.announcementSlots() >= 150 {
		return invalid("公告需为 1 至 500 字，最多 8 个附件，每局公告和待发提醒共 150 条。")
	}
	var packet bool
	var mediaIDs []string
	for i, item := range in.Attachments {
		switch item.Kind {
		case "location":
			if item.Latitude == nil || item.Longitude == nil || !validCoordinate(*item.Latitude, *item.Longitude) {
				return invalid("请填写有效的位置坐标。")
			}
			label, ok := bounded(item.Name, 1, 120)
			if !ok {
				return invalid("请为位置填写 1 至 120 字的名称。")
			}
			in.Attachments[i] = attachment{Kind: "location", Name: label, Latitude: item.Latitude, Longitude: item.Longitude}
		case "redPacket":
			if g.Status != active || packet || (item.Points <= 0 && item.CardID == "") || item.Points < 0 || item.Points > 1000 {
				return invalid("请在比赛进行中附加一个游戏红包。")
			}
			if item.CardID != "" {
				if _, ok := g.Shop[item.CardID]; !ok {
					return missing()
				}
			}
			in.Attachments[i] = attachment{Kind: "redPacket", Points: item.Points, CardID: item.CardID}
			packet = true
		case "file", "photo", "video":
			var saved attachment
			saved.ID = item.ID
			err := tx.QueryRow(r.Context(), "SELECT kind,name,size FROM room_media WHERE room_code=$1 AND id=$2 FOR UPDATE", g.Code, item.ID).Scan(&saved.Kind, &saved.Name, &saved.Size)
			if errors.Is(err, pgx.ErrNoRows) {
				return missing()
			}
			if err != nil {
				return err
			}
			if saved.Kind != item.Kind {
				return invalid("附件类型不符。")
			}
			in.Attachments[i] = saved
			mediaIDs = append(mediaIDs, item.ID)
		default:
			return invalid("不支持的附件类型。")
		}
	}
	id, err := opaqueID()
	if err != nil {
		return err
	}
	if len(mediaIDs) > 0 {
		if _, err := tx.Exec(r.Context(), "UPDATE room_media SET announced=true WHERE room_code=$1 AND id=ANY($2)", g.Code, mediaIDs); err != nil {
			return err
		}
	}
	g.Announcements = append(g.Announcements, announcement{ID: id, Message: message, CreatedAt: now, Attachments: in.Attachments})
	return nil
}

func claimPacket(r *http.Request, _ pgx.Tx, g *room, viewer player, _ time.Time, _ emptyInput) error {
	if g.Status != active {
		return wrongPhase()
	}
	id := r.PathValue("id")
	if g.PacketClaims[id][viewer.ID] {
		return failure(409, "already_claimed", "你已经领取这份游戏红包。")
	}
	for _, n := range g.Announcements {
		if n.ID != id {
			continue
		}
		for _, a := range n.Attachments {
			if a.Kind != "redPacket" {
				continue
			}
			if g.PacketClaims == nil {
				g.PacketClaims = make(map[string]map[string]bool)
			}
			if g.PacketClaims[id] == nil {
				g.PacketClaims[id] = make(map[string]bool)
			}
			g.PacketClaims[id][viewer.ID] = true
			g.changeScore("packet-"+id+"-"+viewer.ID, viewer.ID, a.Points, "公告红包")
			if a.CardID != "" {
				g.grantCard(viewer.ID, a.CardID, 1)
			}
			return nil
		}
	}
	return missing()
}
