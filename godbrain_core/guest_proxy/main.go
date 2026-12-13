package main

import (
	"bytes"
	"context"
	"crypto/subtle"
	_ "embed"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

//go:embed ui.html
var embeddedUI []byte

const defaultCS2Message = "autismo is busy playing CS - message him because it's impossible to say when you'll be able to use his GPU"

type guestKeyEntry struct {
	Name      string `json:"name"`
	Key       string `json:"key"`
	Enabled   bool   `json:"enabled"`
	MaxTokens int    `json:"max_tokens,omitempty"`
}

type guestKeyFile struct {
	Version int             `json:"version"`
	Keys    []guestKeyEntry `json:"keys"`
}

type keyStore struct {
	path    string
	mu      sync.Mutex
	modTime time.Time
	size    int64
	loaded  bool
	keys    []guestKeyEntry
}

func newKeyStore(path string) *keyStore {
	return &keyStore{path: path}
}

func (ks *keyStore) loadLocked() ([]guestKeyEntry, error) {
	info, err := os.Stat(ks.path)
	if err != nil {
		ks.loaded = false
		ks.keys = nil
		return nil, err
	}
	if ks.loaded && info.ModTime().Equal(ks.modTime) && info.Size() == ks.size {
		return ks.keys, nil
	}
	raw, err := os.ReadFile(ks.path)
	if err != nil {
		ks.loaded = false
		ks.keys = nil
		return nil, err
	}
	// Strip optional UTF-8 BOM
	raw = bytes.TrimPrefix(raw, []byte{0xEF, 0xBB, 0xBF})
	var parsed guestKeyFile
	if err := json.Unmarshal(raw, &parsed); err != nil {
		ks.loaded = false
		ks.keys = nil
		return nil, err
	}
	if parsed.Version != 1 {
		ks.loaded = false
		ks.keys = nil
		return nil, fmt.Errorf("unsupported guest keys version: %d", parsed.Version)
	}
	valid := make([]guestKeyEntry, 0, len(parsed.Keys))
	for _, k := range parsed.Keys {
		if strings.TrimSpace(k.Name) == "" || len(strings.TrimSpace(k.Key)) < 16 {
			continue
		}
		valid = append(valid, k)
	}
	ks.keys = valid
	ks.modTime = info.ModTime()
	ks.size = info.Size()
	ks.loaded = true
	return ks.keys, nil
}

func (ks *keyStore) authenticate(bearer string) (guestKeyEntry, bool) {
	token := strings.TrimSpace(bearer)
	if len(token) < 16 {
		return guestKeyEntry{}, false
	}
	ks.mu.Lock()
	keys, err := ks.loadLocked()
	ks.mu.Unlock()
	if err != nil || len(keys) == 0 {
		return guestKeyEntry{}, false
	}
	tokenBytes := []byte(token)
	var matched guestKeyEntry
	found := false
	// Always scan every enabled key to keep comparison timing uniform.
	for _, entry := range keys {
		if !entry.Enabled {
			continue
		}
		if subtle.ConstantTimeCompare(tokenBytes, []byte(entry.Key)) == 1 {
			matched = entry
			found = true
		}
	}
	return matched, found
}

type cs2PauseState struct {
	Paused *bool `json:"paused"`
}

type proxyConfig struct {
	UpstreamURL   string
	KeysPath      string
	CS2PausePath  string
	MaxTokens     int
	MaxBodyBytes  int64
	CS2Message    string
	BusyMessage   string
	OfflineMsg    string
	HTTPClient    *http.Client
	HealthClient  *http.Client
}

type guestProxy struct {
	cfg      proxyConfig
	keys     *keyStore
	inFlight atomic.Bool
}

func newGuestProxy(cfg proxyConfig) *guestProxy {
	if cfg.MaxTokens <= 0 {
		cfg.MaxTokens = 4096
	}
	if cfg.MaxBodyBytes <= 0 {
		cfg.MaxBodyBytes = 2 * 1024 * 1024
	}
	if cfg.CS2Message == "" {
		cfg.CS2Message = defaultCS2Message
	}
	if cfg.BusyMessage == "" {
		cfg.BusyMessage = "GPU is currently busy generating - try again in a few seconds"
	}
	if cfg.OfflineMsg == "" {
		cfg.OfflineMsg = "Model is currently offline - message autismo if you need the GPU spun up"
	}
	if cfg.HTTPClient == nil {
		cfg.HTTPClient = &http.Client{
			Timeout: 0, // streaming requests bounded by client context
		}
	}
	if cfg.HealthClient == nil {
		cfg.HealthClient = &http.Client{
			Timeout: 2 * time.Second,
		}
	}
	cfg.UpstreamURL = strings.TrimRight(cfg.UpstreamURL, "/")
	return &guestProxy{
		cfg:  cfg,
		keys: newKeyStore(cfg.KeysPath),
	}
}

func (p *guestProxy) isCS2Paused() (bool, error) {
	if strings.TrimSpace(p.cfg.CS2PausePath) == "" {
		return false, nil
	}
	raw, err := os.ReadFile(p.cfg.CS2PausePath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return false, nil
		}
		return true, err
	}
	raw = bytes.TrimPrefix(raw, []byte{0xEF, 0xBB, 0xBF})
	var st cs2PauseState
	if err := json.Unmarshal(raw, &st); err != nil || st.Paused == nil {
		return true, errors.New("corrupt cs2 pause file")
	}
	return *st.Paused, nil
}

type upstreamHealth struct {
	Busy  bool   `json:"busy"`
	Model string `json:"model"`
}

func (p *guestProxy) probeUpstream(ctx context.Context) (ready bool, busy bool, modelID string) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, p.cfg.UpstreamURL+"/health", nil)
	if err != nil {
		return false, false, ""
	}
	resp, err := p.cfg.HealthClient.Do(req)
	if err != nil {
		return false, false, ""
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return false, false, ""
	}
	var h upstreamHealth
	_ = json.NewDecoder(io.LimitReader(resp.Body, 64*1024)).Decode(&h)
	modelID = h.Model
	if modelID == "" {
		modelID = p.fetchFirstModelID(ctx)
	}
	return true, h.Busy, modelID
}

func (p *guestProxy) fetchFirstModelID(ctx context.Context) string {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, p.cfg.UpstreamURL+"/v1/models", nil)
	if err != nil {
		return ""
	}
	resp, err := p.cfg.HealthClient.Do(req)
	if err != nil {
		return ""
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return ""
	}
	var parsed struct {
		Data []struct {
			ID string `json:"id"`
		} `json:"data"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 64*1024)).Decode(&parsed); err != nil {
		return ""
	}
	if len(parsed.Data) > 0 {
		return parsed.Data[0].ID
	}
	return ""
}

func setSecurityHeaders(w http.ResponseWriter) {
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("Cache-Control", "no-store")
}

func writeOpenAIError(w http.ResponseWriter, status int, errType, msg string) {
	setSecurityHeaders(w)
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]any{
		"error": map[string]any{
			"message": msg,
			"type":    errType,
		},
	})
}

func extractBearer(r *http.Request) string {
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if len(auth) > 7 && strings.EqualFold(auth[:7], "Bearer ") {
		return strings.TrimSpace(auth[7:])
	}
	return ""
}

func (p *guestProxy) requireAuth(w http.ResponseWriter, r *http.Request) (guestKeyEntry, bool) {
	entry, ok := p.keys.authenticate(extractBearer(r))
	if !ok {
		writeOpenAIError(w, http.StatusUnauthorized, "authentication_error", "Invalid or missing access key.")
		return guestKeyEntry{}, false
	}
	return entry, true
}

func (p *guestProxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	start := time.Now()
	switch r.URL.Path {
	case "/":
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			writeOpenAIError(w, http.StatusMethodNotAllowed, "invalid_request_error", "Method not allowed.")
			return
		}
		setSecurityHeaders(w)
		w.Header().Set("Content-Security-Policy", "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src 'none'; frame-ancestors 'none'")
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.WriteHeader(http.StatusOK)
		if r.Method == http.MethodGet {
			_, _ = w.Write(embeddedUI)
		}
		return

	case "/api/guest/status":
		if r.Method != http.MethodGet {
			writeOpenAIError(w, http.StatusMethodNotAllowed, "invalid_request_error", "Method not allowed.")
			return
		}
		friend, ok := p.requireAuth(w, r)
		if !ok {
			return
		}
		p.handleStatus(w, r, friend)
		return

	case "/v1/models":
		if r.Method != http.MethodGet {
			writeOpenAIError(w, http.StatusMethodNotAllowed, "invalid_request_error", "Method not allowed.")
			return
		}
		friend, ok := p.requireAuth(w, r)
		if !ok {
			return
		}
		status := p.handleModels(w, r)
		log.Printf("friend=%s path=%s status=%d ms=%d", friend.Name, r.URL.Path, status, time.Since(start).Milliseconds())
		return

	case "/v1/chat/completions":
		if r.Method != http.MethodPost {
			writeOpenAIError(w, http.StatusMethodNotAllowed, "invalid_request_error", "Method not allowed.")
			return
		}
		friend, ok := p.requireAuth(w, r)
		if !ok {
			return
		}
		status := p.handleChatCompletions(w, r, friend)
		log.Printf("friend=%s path=%s status=%d ms=%d", friend.Name, r.URL.Path, status, time.Since(start).Milliseconds())
		return

	default:
		writeOpenAIError(w, http.StatusNotFound, "not_found", "Not found.")
	}
}

func (p *guestProxy) handleStatus(w http.ResponseWriter, r *http.Request, friend guestKeyEntry) {
	setSecurityHeaders(w)
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	paused, err := p.isCS2Paused()
	if err != nil || paused {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"status":  "cs2",
			"friend":  friend.Name,
			"message": p.cfg.CS2Message,
		})
		return
	}
	ready, busy, modelID := p.probeUpstream(r.Context())
	if !ready {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"status":  "offline",
			"friend":  friend.Name,
			"message": p.cfg.OfflineMsg,
		})
		return
	}
	if busy || p.inFlight.Load() {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"status":  "busy",
			"model":   modelID,
			"friend":  friend.Name,
			"message": p.cfg.BusyMessage,
		})
		return
	}
	_ = json.NewEncoder(w).Encode(map[string]any{
		"status": "ready",
		"model":  modelID,
		"friend": friend.Name,
	})
}

func (p *guestProxy) handleModels(w http.ResponseWriter, r *http.Request) int {
	paused, err := p.isCS2Paused()
	if err != nil || paused {
		writeOpenAIError(w, http.StatusServiceUnavailable, "service_unavailable", p.cfg.CS2Message)
		return http.StatusServiceUnavailable
	}
	req, err := http.NewRequestWithContext(r.Context(), http.MethodGet, p.cfg.UpstreamURL+"/v1/models", nil)
	if err != nil {
		writeOpenAIError(w, http.StatusBadGateway, "upstream_error", p.cfg.OfflineMsg)
		return http.StatusBadGateway
	}
	resp, err := p.cfg.HealthClient.Do(req)
	if err != nil {
		writeOpenAIError(w, http.StatusServiceUnavailable, "service_unavailable", p.cfg.OfflineMsg)
		return http.StatusServiceUnavailable
	}
	defer resp.Body.Close()
	setSecurityHeaders(w)
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(resp.StatusCode)
	_, _ = io.Copy(w, io.LimitReader(resp.Body, 512*1024))
	return resp.StatusCode
}

var allowedChatFields = map[string]bool{
	"model":                 true,
	"messages":              true,
	"temperature":           true,
	"top_p":                 true,
	"top_k":                 true,
	"min_p":                 true,
	"max_tokens":            true,
	"max_completion_tokens": true,
	"stream":                true,
	"stop":                  true,
	"presence_penalty":      true,
	"frequency_penalty":     true,
	"repetition_penalty":    true,
	"seed":                  true,
	"chat_template_kwargs":  true,
}

func sanitizeChatPayload(raw []byte, defaultModel string, tokenCap int) ([]byte, bool, error) {
	var in map[string]any
	if err := json.Unmarshal(raw, &in); err != nil {
		return nil, false, errors.New("Request body must be valid JSON.")
	}
	rawMsgs, ok := in["messages"]
	if !ok {
		return nil, false, errors.New("Missing required 'messages' array.")
	}
	msgSlice, ok := rawMsgs.([]any)
	if !ok || len(msgSlice) == 0 {
		return nil, false, errors.New("'messages' must be a non-empty array.")
	}
	cleanMsgs := make([]map[string]string, 0, len(msgSlice))
	for _, m := range msgSlice {
		obj, ok := m.(map[string]any)
		if !ok {
			return nil, false, errors.New("Each message must be an object.")
		}
		role, _ := obj["role"].(string)
		if role != "system" && role != "user" && role != "assistant" {
			return nil, false, fmt.Errorf("Unsupported message role '%s'; only system, user, assistant are allowed.", role)
		}
		content, ok := obj["content"].(string)
		if !ok {
			return nil, false, errors.New("Message 'content' must be a plain text string.")
		}
		cleanMsgs = append(cleanMsgs, map[string]string{
			"role":    role,
			"content": content,
		})
	}

	out := make(map[string]any, len(in))
	for k, v := range in {
		if !allowedChatFields[k] {
			continue
		}
		out[k] = v
	}
	out["messages"] = cleanMsgs

	modelVal, _ := out["model"].(string)
	if strings.TrimSpace(modelVal) == "" || strings.EqualFold(strings.TrimSpace(modelVal), "default") {
		if defaultModel != "" {
			out["model"] = defaultModel
		}
	}

	// Clamp max_tokens / max_completion_tokens safely before int conversion (prevents float64->int overflow)
	clamp := func(key string) int {
		v, exists := out[key]
		if !exists || v == nil {
			return 0
		}
		f, ok := v.(float64)
		if !ok || math.IsNaN(f) || math.IsInf(f, 0) || f < 1 {
			delete(out, key)
			return 0
		}
		var n int
		if f >= float64(tokenCap) {
			n = tokenCap
		} else {
			n = int(f)
		}
		out[key] = n
		return n
	}
	mt := clamp("max_tokens")
	mct := clamp("max_completion_tokens")
	if mt == 0 && mct == 0 {
		out["max_tokens"] = tokenCap
	}

	stream, _ := out["stream"].(bool)
	encoded, err := json.Marshal(out)
	if err != nil {
		return nil, false, errors.New("Failed to serialize sanitized request.")
	}
	return encoded, stream, nil
}

func (p *guestProxy) handleChatCompletions(w http.ResponseWriter, r *http.Request, friend guestKeyEntry) int {
	paused, err := p.isCS2Paused()
	if err != nil || paused {
		writeOpenAIError(w, http.StatusServiceUnavailable, "service_unavailable", p.cfg.CS2Message)
		return http.StatusServiceUnavailable
	}

	// Read and validate the request body under a bounded deadline BEFORE acquiring the single-slot lock
	// so a stalled/trickled client body cannot pin inFlight and DoS other guests.
	rc := http.NewResponseController(w)
	_ = rc.SetReadDeadline(time.Now().Add(15 * time.Second))
	limited := http.MaxBytesReader(w, r.Body, p.cfg.MaxBodyBytes)
	rawBody, err := io.ReadAll(limited)
	_ = rc.SetReadDeadline(time.Time{})
	if err != nil {
		writeOpenAIError(w, http.StatusRequestEntityTooLarge, "invalid_request_error", "Request body too large, timed out, or unreadable.")
		return http.StatusRequestEntityTooLarge
	}

	if !p.inFlight.CompareAndSwap(false, true) {
		writeOpenAIError(w, http.StatusServiceUnavailable, "gpu_busy", p.cfg.BusyMessage)
		return http.StatusServiceUnavailable
	}
	defer p.inFlight.Store(false)

	ready, busy, modelID := p.probeUpstream(r.Context())
	if !ready {
		writeOpenAIError(w, http.StatusServiceUnavailable, "service_unavailable", p.cfg.OfflineMsg)
		return http.StatusServiceUnavailable
	}
	if busy {
		writeOpenAIError(w, http.StatusServiceUnavailable, "gpu_busy", p.cfg.BusyMessage)
		return http.StatusServiceUnavailable
	}

	capTokens := p.cfg.MaxTokens
	if friend.MaxTokens > 0 && friend.MaxTokens < capTokens {
		capTokens = friend.MaxTokens
	}
	sanitized, isStream, err := sanitizeChatPayload(rawBody, modelID, capTokens)
	if err != nil {
		writeOpenAIError(w, http.StatusBadRequest, "invalid_request_error", err.Error())
		return http.StatusBadRequest
	}

	upReq, err := http.NewRequestWithContext(r.Context(), http.MethodPost, p.cfg.UpstreamURL+"/v1/chat/completions", bytes.NewReader(sanitized))
	if err != nil {
		writeOpenAIError(w, http.StatusBadGateway, "upstream_error", "Failed to prepare upstream request.")
		return http.StatusBadGateway
	}
	upReq.Header.Set("Content-Type", "application/json")
	if isStream {
		upReq.Header.Set("Accept", "text/event-stream")
	}

	upResp, err := p.cfg.HTTPClient.Do(upReq)
	if err != nil {
		writeOpenAIError(w, http.StatusServiceUnavailable, "service_unavailable", p.cfg.OfflineMsg)
		return http.StatusServiceUnavailable
	}
	defer upResp.Body.Close()

	setSecurityHeaders(w)
	ct := upResp.Header.Get("Content-Type")
	if ct == "" {
		if isStream {
			ct = "text/event-stream; charset=utf-8"
		} else {
			ct = "application/json; charset=utf-8"
		}
	}
	w.Header().Set("Content-Type", ct)
	if isStream {
		w.Header().Set("X-Accel-Buffering", "no")
	}
	w.WriteHeader(upResp.StatusCode)

	flusher, canFlush := w.(http.Flusher)
	if isStream && canFlush {
		buf := make([]byte, 4096)
		for {
			n, rerr := upResp.Body.Read(buf)
			if n > 0 {
				if _, werr := w.Write(buf[:n]); werr != nil {
					return upResp.StatusCode
				}
				flusher.Flush()
			}
			if rerr != nil {
				break
			}
		}
	} else {
		_, _ = io.Copy(w, upResp.Body)
	}
	return upResp.StatusCode
}

func main() {
	listen := flag.String("listen", "127.0.0.1:8890", "Listen address (use 127.0.0.1:8890 or WireGuard IP:8890)")
	upstream := flag.String("upstream", "http://127.0.0.1:8888", "Local EXL3 OpenAI upstream URL")
	keysPath := flag.String("keys", `logs\guest-keys.json`, "Path to per-friend guest keys JSON")
	cs2Path := flag.String("cs2-pause", `logs\cs2-pause.json`, "Path to cs2-pause.json")
	maxTokens := flag.Int("max-tokens", 4096, "Global maximum completion tokens per guest request")
	maxBody := flag.Int64("max-body-bytes", 2*1024*1024, "Maximum request body bytes")
	cs2Msg := flag.String("cs2-message", defaultCS2Message, "Message returned when CS2 pause hold is active")
	flag.Parse()

	proxy := newGuestProxy(proxyConfig{
		UpstreamURL:  *upstream,
		KeysPath:     *keysPath,
		CS2PausePath: *cs2Path,
		MaxTokens:    *maxTokens,
		MaxBodyBytes: *maxBody,
		CS2Message:   *cs2Msg,
	})

	srv := &http.Server{
		Addr:              *listen,
		Handler:           proxy,
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, os.Interrupt, syscall.SIGTERM)
	go func() {
		<-stop
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
	}()

	log.Printf("guest-proxy listening on %s -> %s (keys=%s cs2=%s)", *listen, *upstream, *keysPath, *cs2Path)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatalf("server error: %v", err)
	}
}
