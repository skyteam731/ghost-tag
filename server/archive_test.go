package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestArchiveAccessLifecycle(t *testing.T) {
	f := newFixture(t)
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	ownerID := newKey()
	configured, err := configureOwner(ownerID, base64.StdEncoding.EncodeToString(pub))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := configureOwner(ownerID, ""); err == nil {
		t.Fatal("public UUID alone granted owner role")
	}
	f.app.owner = configured
	list := archiveInput{Action: "list"}
	sign := func(input archiveInput, timestamp time.Time) string {
		body, _ := json.Marshal(input)
		digest := sha256.Sum256(body)
		fields := []string{ownerID, strconv.FormatInt(timestamp.Unix(), 10), newKey()}
		message := "ghost-archive-v1\n" + strings.TrimPrefix(f.server.URL, "http://") + "\n" + strings.Join(fields, "\n") + "\n" + base64.StdEncoding.EncodeToString(digest[:])
		return "GhostOwner " + strings.Join(fields, ".") + "." + base64.StdEncoding.EncodeToString(ed25519.Sign(priv, []byte(message)))
	}
	call := func(input archiveInput, auth string, status int) archiveReply {
		t.Helper()
		body, _ := json.Marshal(input)
		req, err := http.NewRequest("POST", f.server.URL+"/api/v1/archive", bytes.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		if auth == "" {
			auth = sign(input, time.Now())
		}
		req.Header.Set("Authorization", auth)
		req.Header.Set("Idempotency-Key", newKey())
		resp, err := f.server.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		data, err := io.ReadAll(resp.Body)
		if err != nil || status != resp.StatusCode {
			t.Fatalf("archive %s expected %d got %d %s: %v", input.Action, status, resp.StatusCode, data, err)
		}
		if resp.Header.Get("Cache-Control") != "no-store" {
			t.Fatal("sensitive payload is cacheable")
		}
		if status != 200 {
			return archiveReply{}
		}
		for _, item := range []string{"latitude", "longitude", "digest", "room_code", "captureId", "private-attachment", "private-note", "private-answer", "ghosttag-secret"} {
			if bytes.Contains(data, []byte(item)) {
				t.Fatalf("leaked %s", item)
			}
		}
		return parse[archiveReply](t, data)
	}
	call(list, "Bearer "+ownerID, 401)
	call(list, "Bearer "+testGM, 401)
	call(list, sign(list, time.Now().Add(-time.Hour)), 401)
	auth := sign(list, time.Now())
	if v := call(list, auth, 200); !v.Owner || len(v.Matches) > 0 {
		t.Fatal("empty archive invalid")
	}
	call(list, auth, 401)
	call(archiveInput{Action: "revoke", ID: newKey()}, sign(list, time.Now()), 401)
	ticket := call(archiveInput{Action: "host"}, "", 200).HostTicket
	if !f.app.isGM(ticket) || f.app.isGM(ticket+"x") || f.app.validHostingTicket(ticket, time.Now().Add(25*time.Hour)) {
		t.Fatal("owner hosting ticket invalid")
	}
	call(list, "Bearer "+ticket, 401)
	path := f.create()
	if f.state(path, ticket).Viewer.Role != gm {
		t.Fatal("owner could not host")
	}
	a, b := f.join(path, "甲"), f.join(path, "乙")
	f.action(path+"/control", testGM, controlInput{Action: "start"}, 200)
	ghostPlayer, humans := f.team(path, a, b)
	f.action(path+"/captures", ghostPlayer.Token, map[string]string{"targetId": humans[0].PlayerID}, 200)
	f.action(path+"/control", testGM, controlInput{Action: "end"}, 200)
	if len(call(list, "", 200).Matches) != 0 {
		t.Fatal("archived before pending capture settled")
	}
	id := f.state(path, testGM).Captures[0].ID
	f.action(path+"/captures/"+id+"/review", testGM, map[string]string{"decision": "confirm", "note": "private-note"}, 200)
	first := call(list, "", 200)
	if len(first.Matches) != 1 || first.Matches[0].Result.Reason != "capture" || first.Matches[0].Result.Winner != ghost || len(first.Matches[0].Players) != 2 {
		t.Fatal("capture report incomplete")
	}
	path2 := f.create()
	f.join(path2, "丙")
	f.join(path2, "丁")
	f.action(path2+"/control", testGM, controlInput{Action: "start"}, 200)
	f.action(path2+"/control", testGM, controlInput{Action: "end"}, 200)
	both := call(list, "", 200)
	if len(both.Matches) != 2 || both.Matches[0].Result.Winner != "tie" {
		t.Fatal("tie report missing")
	}
	keyID := newKey()
	value := keyID + ".ghosttag-secret"
	hash := sha256.Sum256([]byte(value))
	grant := archiveInput{Action: "save", ID: keyID, Name: "赛事观察", MatchIDs: []string{first.Matches[0].ID}, Digest: hash[:]}
	if got := call(grant, "", 200); len(got.Keys) != 1 {
		t.Fatal("grant missing")
	}
	reader := "Bearer " + value
	if got := call(list, reader, 200); got.Owner || len(got.Keys) != 0 || len(got.Matches) != 1 || got.Matches[0].ID != first.Matches[0].ID {
		t.Fatal("grant did not scope list")
	}
	call(grant, reader, 403)
	call(archiveInput{Action: "host"}, reader, 403)
	f.expect("GET", path+"/v2/location/history", value, nil, "", 401)
	f.expect("GET", path, value, nil, "", 401)
	f.restart()
	f.app.owner = configured
	edit := grant
	edit.Digest = nil
	edit.MatchIDs = []string{newKey()}
	call(edit, "", 400)
	edit.MatchIDs = []string{both.Matches[0].ID}
	edit.Name = "更改授权"
	call(edit, "", 200)
	if got := call(list, reader, 200); len(got.Matches) != 1 || got.Matches[0].ID != edit.MatchIDs[0] {
		t.Fatal("grant edit failed")
	}
	call(archiveInput{Action: "revoke", ID: keyID}, "", 200)
	call(list, reader, 401)
	call(grant, "", 409)
	if len(call(list, "", 200).Keys) > 0 {
		t.Fatal("revoked key returned")
	}
}
