package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func writeTempFile(t *testing.T, dir, name, content string) string {
	t.Helper()
	p := filepath.Join(dir, name)
	if err := os.WriteFile(p, []byte(content), 0o600); err != nil {
		t.Fatalf("write %s: %v", name, err)
	}
	return p
}

func makeTestKeys(t *testing.T, dir string) string {
	return writeTempFile(t, dir, "guest-keys.json", `{
		"version": 1,
		"keys": [
			{"name": "brother", "key": "gbguest_111111111111111111111111", "enabled": true, "max_tokens": 1024},
			{"name": "revoked", "key": "gbguest_222222222222222222222222", "enabled": false}
		]
	}`)
}

func TestAuthAndStaticUI(t *testing.T) {
	dir := t.TempDir()
	keysPath := makeTestKeys(t, dir)
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/health" {
			_, _ = w.Write([]byte(`{"busy":false,"model":"qwen3.8-uncensored"}`))
			return
		}
		_, _ = w.Write([]byte(`{"data":[{"id":"qwen3.8-uncensored"}]}`))
	}))
	defer up.Close()

	p := newGuestProxy(proxyConfig{
		UpstreamURL:  up.URL,
		KeysPath:     keysPath,
		CS2PausePath: filepath.Join(dir, "cs2-pause.json"),
	})
	srv := httptest.NewServer(p)
	defer srv.Close()

	// Root UI works without key and sets strict security headers
	res, err := http.Get(srv.URL + "/")
	if err != nil {
		t.Fatalf("GET /: %v", err)
	}
	body, _ := io.ReadAll(res.Body)
	res.Body.Close()
	if res.StatusCode != 200 || !strings.Contains(string(body), "Private GPU Chat") {
		t.Fatalf("unexpected UI response: status=%d", res.StatusCode)
	}
	if res.Header.Get("X-Frame-Options") != "DENY" {
		t.Fatalf("missing X-Frame-Options DENY")
	}

	// Missing key -> 401
	res, _ = http.Get(srv.URL + "/api/guest/status")
	res.Body.Close()
	if res.StatusCode != 401 {
		t.Fatalf("expected 401 without key, got %d", res.StatusCode)
	}

	// Revoked key -> 401
	req, _ := http.NewRequest("GET", srv.URL+"/api/guest/status", nil)
	req.Header.Set("Authorization", "Bearer gbguest_222222222222222222222222")
	res, _ = http.DefaultClient.Do(req)
	res.Body.Close()
	if res.StatusCode != 401 {
		t.Fatalf("expected 401 for revoked key, got %d", res.StatusCode)
	}

	// Valid key -> 200 ready
	req, _ = http.NewRequest("GET", srv.URL+"/api/guest/status", nil)
	req.Header.Set("Authorization", "Bearer gbguest_111111111111111111111111")
	res, _ = http.DefaultClient.Do(req)
	var st map[string]any
	_ = json.NewDecoder(res.Body).Decode(&st)
	res.Body.Close()
	if res.StatusCode != 200 || st["status"] != "ready" || st["model"] != "qwen3.8-uncensored" || st["friend"] != "brother" {
		t.Fatalf("unexpected ready status: %d %+v", res.StatusCode, st)
	}

	// Unknown kernel route -> 404
	req, _ = http.NewRequest("POST", srv.URL+"/api/exec", strings.NewReader(`{}`))
	req.Header.Set("Authorization", "Bearer gbguest_111111111111111111111111")
	res, _ = http.DefaultClient.Do(req)
	res.Body.Close()
	if res.StatusCode != 404 {
		t.Fatalf("expected 404 for unknown route, got %d", res.StatusCode)
	}
}

func TestCS2PauseReturnsExactMessage(t *testing.T) {
	dir := t.TempDir()
	keysPath := makeTestKeys(t, dir)
	cs2Path := writeTempFile(t, dir, "cs2-pause.json", `{"paused":true,"suspended":true}`)
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Fatalf("upstream should not be called while CS2 paused")
	}))
	defer up.Close()

	p := newGuestProxy(proxyConfig{
		UpstreamURL:  up.URL,
		KeysPath:     keysPath,
		CS2PausePath: cs2Path,
	})
	srv := httptest.NewServer(p)
	defer srv.Close()

	req, _ := http.NewRequest("POST", srv.URL+"/v1/chat/completions", strings.NewReader(`{"messages":[{"role":"user","content":"hi"}]}`))
	req.Header.Set("Authorization", "Bearer gbguest_111111111111111111111111")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("POST chat: %v", err)
	}
	var errResp struct {
		Error struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	_ = json.NewDecoder(res.Body).Decode(&errResp)
	res.Body.Close()
	if res.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 during CS2 pause, got %d", res.StatusCode)
	}
	if errResp.Error.Message != defaultCS2Message {
		t.Fatalf("unexpected CS2 message: %q", errResp.Error.Message)
	}

	// Corrupt cs2-pause.json also fails closed
	writeTempFile(t, dir, "cs2-pause.json", `{bad json`)
	req, _ = http.NewRequest("GET", srv.URL+"/v1/models", nil)
	req.Header.Set("Authorization", "Bearer gbguest_111111111111111111111111")
	res, _ = http.DefaultClient.Do(req)
	res.Body.Close()
	if res.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 on corrupt cs2-pause.json, got %d", res.StatusCode)
	}
}

func TestSanitizationToolsStrippedAndTokenClamp(t *testing.T) {
	dir := t.TempDir()
	keysPath := makeTestKeys(t, dir)

	var seenBody map[string]any
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/health" {
			_, _ = w.Write([]byte(`{"busy":false,"model":"qwen-uncensored"}`))
			return
		}
		if r.URL.Path == "/v1/chat/completions" {
			_ = json.NewDecoder(r.Body).Decode(&seenBody)
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"choices":[{"message":{"role":"assistant","content":"ok"}}]}`))
			return
		}
	}))
	defer up.Close()

	p := newGuestProxy(proxyConfig{
		UpstreamURL:  up.URL,
		KeysPath:     keysPath,
		CS2PausePath: filepath.Join(dir, "cs2-pause.json"),
		MaxTokens:    4096,
	})
	srv := httptest.NewServer(p)
	defer srv.Close()

	// Reject tool role
	req, _ := http.NewRequest("POST", srv.URL+"/v1/chat/completions", strings.NewReader(`{"messages":[{"role":"tool","content":"x"}]}`))
	req.Header.Set("Authorization", "Bearer gbguest_111111111111111111111111")
	res, _ := http.DefaultClient.Do(req)
	res.Body.Close()
	if res.StatusCode != 400 {
		t.Fatalf("expected 400 for tool role, got %d", res.StatusCode)
	}

	// Reject non-string content (blocks SSRF image_url payloads)
	req, _ = http.NewRequest("POST", srv.URL+"/v1/chat/completions", strings.NewReader(`{"messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"http://127.0.0.1:8083/"}}]}]}`))
	req.Header.Set("Authorization", "Bearer gbguest_111111111111111111111111")
	res, _ = http.DefaultClient.Do(req)
	res.Body.Close()
	if res.StatusCode != 400 {
		t.Fatalf("expected 400 for non-string content, got %d", res.StatusCode)
	}

	// Strips tools/functions, fills default model, clamps huge float64 (1e20) to friend cap (1024), drops fractional <1
	payload := `{"model":"default","max_tokens":1e20,"max_completion_tokens":0.5,"tools":[{"type":"function"}],"tool_choice":"auto","messages":[{"role":"user","content":"hello"}]}`
	req, _ = http.NewRequest("POST", srv.URL+"/v1/chat/completions", strings.NewReader(payload))
	req.Header.Set("Authorization", "Bearer gbguest_111111111111111111111111")
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("chat request: %v", err)
	}
	res.Body.Close()
	if res.StatusCode != 200 {
		t.Fatalf("expected 200, got %d", res.StatusCode)
	}
	if _, hasTools := seenBody["tools"]; hasTools {
		t.Fatalf("tools field was not stripped")
	}
	if _, hasTC := seenBody["tool_choice"]; hasTC {
		t.Fatalf("tool_choice field was not stripped")
	}
	if _, hasMCT := seenBody["max_completion_tokens"]; hasMCT {
		t.Fatalf("fractional max_completion_tokens < 1 should have been dropped, got %v", seenBody["max_completion_tokens"])
	}
	if seenBody["model"] != "qwen-uncensored" {
		t.Fatalf("expected upstream default model, got %v", seenBody["model"])
	}
	if int(seenBody["max_tokens"].(float64)) != 1024 {
		t.Fatalf("expected max_tokens clamped to friend cap 1024, got %v", seenBody["max_tokens"])
	}
}

func TestBusyAndStreaming(t *testing.T) {
	dir := t.TempDir()
	keysPath := makeTestKeys(t, dir)

	release := make(chan struct{})
	started := make(chan struct{})
	var once sync.Once
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/health" {
			_, _ = w.Write([]byte(`{"busy":false,"model":"qwen-uncensored"}`))
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		flusher, _ := w.(http.Flusher)
		fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{\"content\":\"hel\"}}]}\n\n")
		if flusher != nil {
			flusher.Flush()
		}
		once.Do(func() { close(started) })
		<-release
		fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}]}\n\ndata: [DONE]\n\n")
		if flusher != nil {
			flusher.Flush()
		}
	}))
	defer up.Close()

	p := newGuestProxy(proxyConfig{
		UpstreamURL:  up.URL,
		KeysPath:     keysPath,
		CS2PausePath: filepath.Join(dir, "cs2-pause.json"),
	})
	srv := httptest.NewServer(p)
	defer srv.Close()

	var firstBody bytes.Buffer
	done := make(chan int, 1)
	go func() {
		req, _ := http.NewRequest("POST", srv.URL+"/v1/chat/completions", strings.NewReader(`{"stream":true,"messages":[{"role":"user","content":"hi"}]}`))
		req.Header.Set("Authorization", "Bearer gbguest_111111111111111111111111")
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			done <- 0
			return
		}
		defer res.Body.Close()
		_, _ = io.Copy(&firstBody, res.Body)
		done <- res.StatusCode
	}()

	select {
	case <-started:
	case <-time.After(3 * time.Second):
		t.Fatalf("first stream did not start")
	}

	// Second concurrent request immediately gets 503 Busy
	req2, _ := http.NewRequest("POST", srv.URL+"/v1/chat/completions", strings.NewReader(`{"messages":[{"role":"user","content":"yo"}]}`))
	req2.Header.Set("Authorization", "Bearer gbguest_111111111111111111111111")
	res2, _ := http.DefaultClient.Do(req2)
	res2.Body.Close()
	if res2.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("expected immediate 503 busy for concurrent guest request, got %d", res2.StatusCode)
	}

	close(release)
	code := <-done
	if code != 200 || !strings.Contains(firstBody.String(), `"content":"hello"`) && (!strings.Contains(firstBody.String(), `"content":"hel"`) || !strings.Contains(firstBody.String(), `"content":"lo"`)) {
		t.Fatalf("unexpected SSE stream result: code=%d body=%s", code, firstBody.String())
	}
}
