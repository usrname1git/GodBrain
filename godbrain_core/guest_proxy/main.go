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
	"os/exec"
	"os/signal"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

//go:embed ui.html
var embeddedUI []byte

const defaultCS2Message = "autismo is busy playing CS - message him because it's impossible to say when you'll be able to use his GPU"

var (
	allowedSwitchContexts    = []int{8192, 16384, 32768, 65536, 131072}
	allowedSwitchCacheQuants = []string{"4", "8,4", "8"}
	modelIDPattern           = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,63}$`)
)

func isAllowedSwitchContext(v int) bool {
	for _, c := range allowedSwitchContexts {
		if v == c {
			return true
		}
	}
	return false
}

func isAllowedSwitchCacheQuant(v string) bool {
	for _, q := range allowedSwitchCacheQuants {
		if v == q {
			return true
		}
	}
	return false
}

type guestKeyEntry struct {
	Name        string `json:"name"`
	Key         string `json:"key"`
	Enabled     bool   `json:"enabled"`
	MaxTokens   int    `json:"max_tokens,omitempty"`
	AllowSwitch bool   `json:"allow_switch,omitempty"`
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

type guestModelDefaults struct {
	Context    int    `json:"context,omitempty"`
	CacheQuant string `json:"cache_quant,omitempty"`
	MTP        bool   `json:"mtp"`
}

type guestModelInfo struct {
	ID          string              `json:"id"`
	Label       string              `json:"label"`
	ModelID     string              `json:"model_id"`
	SupportsMTP bool                `json:"supports_mtp"`
	Active      bool                `json:"active"`
	Defaults    *guestModelDefaults `json:"defaults,omitempty"`
}

type switchRequest struct {
	Model      string `json:"model"`
	Context    int    `json:"context,omitempty"`
	CacheQuant string `json:"cache_quant,omitempty"`
	MTP        *bool  `json:"mtp,omitempty"`
}

type switchResult struct {
	Status        string `json:"status"`
	ID            string `json:"id"`
	Label         string `json:"label"`
	ModelID       string `json:"model_id"`
	ContextLength int    `json:"context_length,omitempty"`
	CacheQuant    string `json:"cache_quant,omitempty"`
	MTP           bool   `json:"mtp"`
}

type modelController interface {
	ListModels(ctx context.Context) (string, []guestModelInfo, error)
	SwitchModel(ctx context.Context, req switchRequest) (switchResult, error)
}

type psModelController struct {
	pwshPath     string
	switchScript string
}

func (c *psModelController) ListModels(ctx context.Context) (string, []guestModelInfo, error) {
	tctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	cmd := exec.CommandContext(tctx, c.pwshPath, "-NoProfile", "-File", c.switchScript, "-List", "-Json")
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return "", nil, fmt.Errorf("list models failed: %w (%s)", err, strings.TrimSpace(stderr.String()))
	}
	raw := bytes.TrimSpace(bytes.TrimPrefix(stdout.Bytes(), []byte{0xEF, 0xBB, 0xBF}))
	var parsed struct {
		ActiveModel string `json:"active_model"`
		Models      []struct {
			ID       string              `json:"Id"`
			Label    string              `json:"Label"`
			Kind     string              `json:"Kind"`
			ModelID  string              `json:"ModelId"`
			MTP      bool                `json:"Mtp"`
			Active   bool                `json:"Active"`
			Defaults *guestModelDefaults `json:"Defaults"`
		} `json:"models"`
	}
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return "", nil, fmt.Errorf("parse model list: %w", err)
	}
	out := make([]guestModelInfo, 0, len(parsed.Models))
	for _, m := range parsed.Models {
		if !strings.EqualFold(m.Kind, "exl3") || strings.TrimSpace(m.ID) == "" {
			continue
		}
		out = append(out, guestModelInfo{
			ID:          m.ID,
			Label:       m.Label,
			ModelID:     m.ModelID,
			SupportsMTP: m.MTP,
			Active:      m.Active,
			Defaults:    m.Defaults,
		})
	}
	return parsed.ActiveModel, out, nil
}

func (c *psModelController) SwitchModel(ctx context.Context, req switchRequest) (switchResult, error) {
	tctx, cancel := context.WithTimeout(ctx, 200*time.Second)
	defer cancel()
	args := []string{"-NoProfile", "-File", c.switchScript, req.Model, "-Json", "-TimeoutSeconds", "180"}
	if req.Context > 0 {
		args = append(args, "-Context", strconv.Itoa(req.Context))
	}
	if req.CacheQuant != "" {
		args = append(args, "-CacheQuant", req.CacheQuant)
	}
	if req.MTP != nil {
		if *req.MTP {
			args = append(args, "-Mtp", "on")
		} else {
			args = append(args, "-Mtp", "off")
		}
	}
	cmd := exec.CommandContext(tctx, c.pwshPath, args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		errTxt := strings.TrimSpace(stderr.String())
		if errTxt == "" {
			errTxt = strings.TrimSpace(stdout.String())
		}
		return switchResult{}, fmt.Errorf("switch model failed: %w (%s)", err, errTxt)
	}
	raw := bytes.TrimSpace(bytes.TrimPrefix(stdout.Bytes(), []byte{0xEF, 0xBB, 0xBF}))
	// Parse the last JSON line in case PowerShell emitted incidental text before it.
	if idx := bytes.LastIndexByte(raw, '\n'); idx >= 0 {
		tail := bytes.TrimSpace(raw[idx+1:])
		if len(tail) > 0 && tail[0] == '{' {
			raw = tail
		}
	}
	var res switchResult
	if err := json.Unmarshal(raw, &res); err != nil {
		return switchResult{}, fmt.Errorf("parse switch receipt: %w", err)
	}
	return res, nil
}

type proxyConfig struct {
	UpstreamURL    string
	KeysPath       string
	CS2PausePath   string
	SwitchScript   string
	PwshPath       string
	SwitchCooldown time.Duration
	MaxTokens      int
	MaxBodyBytes   int64
	CS2Message     string
	BusyMessage    string
	OfflineMsg     string
	HTTPClient     *http.Client
	HealthClient   *http.Client
	Controller     modelController
}

type guestProxy struct {
	cfg        proxyConfig
	keys       *keyStore
	controller modelController
	inFlight   atomic.Bool
	switching  atomic.Bool
	switchMu   sync.Mutex
	lastSwitch time.Time
}

func newGuestProxy(cfg proxyConfig) *guestProxy {
	if cfg.MaxTokens <= 0 {
		cfg.MaxTokens = 4096
	}
	if cfg.MaxBodyBytes <= 0 {
		cfg.MaxBodyBytes = 2 * 1024 * 1024
	}
	if cfg.SwitchCooldown == 0 {
		cfg.SwitchCooldown = 15 * time.Second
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
	ctrl := cfg.Controller
	if ctrl == nil && strings.TrimSpace(cfg.SwitchScript) != "" {
		pwsh := strings.TrimSpace(cfg.PwshPath)
		if pwsh == "" {
			pwsh = "pwsh"
		}
		ctrl = &psModelController{
			pwshPath:     pwsh,
			switchScript: strings.TrimSpace(cfg.SwitchScript),
		}
	}
	cfg.UpstreamURL = strings.TrimRight(cfg.UpstreamURL, "/")
	return &guestProxy{
		cfg:        cfg,
		keys:       newKeyStore(cfg.KeysPath),
		controller: ctrl,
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

type upstreamDrafting struct {
	Mode           string `json:"mode"`
	NumDraftTokens int    `json:"num_draft_tokens"`
}

type upstreamHealth struct {
	Busy          bool             `json:"busy"`
	Model         string           `json:"model"`
	ContextLength int              `json:"context_length"`
	CacheQuant    string           `json:"cache_quant"`
	Drafting      upstreamDrafting `json:"drafting"`
}

func (p *guestProxy) probeUpstream(ctx context.Context) (bool, upstreamHealth) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, p.cfg.UpstreamURL+"/health", nil)
	if err != nil {
		return false, upstreamHealth{}
	}
	resp, err := p.cfg.HealthClient.Do(req)
	if err != nil {
		return false, upstreamHealth{}
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return false, upstreamHealth{}
	}
	var h upstreamHealth
	_ = json.NewDecoder(io.LimitReader(resp.Body, 64*1024)).Decode(&h)
	if h.Model == "" {
		h.Model = p.fetchFirstModelID(ctx)
	}
	return true, h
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

	case "/api/guest/models":
		if r.Method != http.MethodGet {
			writeOpenAIError(w, http.StatusMethodNotAllowed, "invalid_request_error", "Method not allowed.")
			return
		}
		friend, ok := p.requireAuth(w, r)
		if !ok {
			return
		}
		status := p.handleGuestModels(w, r, friend)
		log.Printf("friend=%s path=%s status=%d ms=%d", friend.Name, r.URL.Path, status, time.Since(start).Milliseconds())
		return

	case "/api/guest/switch":
		if r.Method != http.MethodPost {
			writeOpenAIError(w, http.StatusMethodNotAllowed, "invalid_request_error", "Method not allowed.")
			return
		}
		friend, ok := p.requireAuth(w, r)
		if !ok {
			return
		}
		status := p.handleGuestSwitch(w, r, friend)
		log.Printf("friend=%s path=%s status=%d ms=%d", friend.Name, r.URL.Path, status, time.Since(start).Milliseconds())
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

func (p *guestProxy) effectiveTokenCap(friend guestKeyEntry) int {
	capTokens := p.cfg.MaxTokens
	if friend.MaxTokens > 0 && friend.MaxTokens < capTokens {
		capTokens = friend.MaxTokens
	}
	return capTokens
}

func (p *guestProxy) handleStatus(w http.ResponseWriter, r *http.Request, friend guestKeyEntry) {
	setSecurityHeaders(w)
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	canSwitch := friend.AllowSwitch && p.controller != nil
	capTokens := p.effectiveTokenCap(friend)
	paused, err := p.isCS2Paused()
	if err != nil || paused {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"status":       "cs2",
			"friend":       friend.Name,
			"allow_switch": canSwitch,
			"max_tokens":   capTokens,
			"message":      p.cfg.CS2Message,
		})
		return
	}
	if p.switching.Load() {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"status":       "switching",
			"friend":       friend.Name,
			"allow_switch": canSwitch,
			"max_tokens":   capTokens,
			"message":      "GPU is currently switching models - try again in a few seconds",
		})
		return
	}
	ready, h := p.probeUpstream(r.Context())
	if !ready {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"status":       "offline",
			"friend":       friend.Name,
			"allow_switch": canSwitch,
			"max_tokens":   capTokens,
			"message":      p.cfg.OfflineMsg,
		})
		return
	}
	mtpActive := strings.EqualFold(h.Drafting.Mode, "mtp")
	if h.Busy || p.inFlight.Load() {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"status":         "busy",
			"model":          h.Model,
			"context_length": h.ContextLength,
			"cache_quant":    h.CacheQuant,
			"mtp":            mtpActive,
			"friend":         friend.Name,
			"allow_switch":   canSwitch,
			"max_tokens":     capTokens,
			"message":        p.cfg.BusyMessage,
		})
		return
	}
	_ = json.NewEncoder(w).Encode(map[string]any{
		"status":         "ready",
		"model":          h.Model,
		"context_length": h.ContextLength,
		"cache_quant":    h.CacheQuant,
		"mtp":            mtpActive,
		"friend":         friend.Name,
		"allow_switch":   canSwitch,
		"max_tokens":     capTokens,
	})
}

func (p *guestProxy) handleGuestModels(w http.ResponseWriter, r *http.Request, friend guestKeyEntry) int {
	if !friend.AllowSwitch {
		writeOpenAIError(w, http.StatusForbidden, "permission_error", "Model switching is not enabled for this access key.")
		return http.StatusForbidden
	}
	if p.controller == nil {
		writeOpenAIError(w, http.StatusServiceUnavailable, "service_unavailable", "Model switching is not configured on this host.")
		return http.StatusServiceUnavailable
	}
	paused, err := p.isCS2Paused()
	if err != nil || paused {
		writeOpenAIError(w, http.StatusServiceUnavailable, "service_unavailable", p.cfg.CS2Message)
		return http.StatusServiceUnavailable
	}
	activeModel, models, err := p.controller.ListModels(r.Context())
	if err != nil {
		log.Printf("friend=%s list-models error: %v", friend.Name, err)
		writeOpenAIError(w, http.StatusBadGateway, "upstream_error", "Failed to read EXL3 model catalog.")
		return http.StatusBadGateway
	}
	ready, h := p.probeUpstream(r.Context())
	if ready && h.Model != "" {
		activeModel = h.Model
	}
	setSecurityHeaders(w)
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_ = json.NewEncoder(w).Encode(map[string]any{
		"active_model":         activeModel,
		"context_length":       h.ContextLength,
		"cache_quant":          h.CacheQuant,
		"mtp":                  strings.EqualFold(h.Drafting.Mode, "mtp"),
		"allowed_contexts":     allowedSwitchContexts,
		"allowed_cache_quants": allowedSwitchCacheQuants,
		"models":               models,
	})
	return http.StatusOK
}

func (p *guestProxy) handleGuestSwitch(w http.ResponseWriter, r *http.Request, friend guestKeyEntry) int {
	if !friend.AllowSwitch {
		writeOpenAIError(w, http.StatusForbidden, "permission_error", "Model switching is not enabled for this access key.")
		return http.StatusForbidden
	}
	if p.controller == nil {
		writeOpenAIError(w, http.StatusServiceUnavailable, "service_unavailable", "Model switching is not configured on this host.")
		return http.StatusServiceUnavailable
	}
	paused, err := p.isCS2Paused()
	if err != nil || paused {
		writeOpenAIError(w, http.StatusServiceUnavailable, "service_unavailable", p.cfg.CS2Message)
		return http.StatusServiceUnavailable
	}

	// Read and strictly validate body BEFORE acquiring the GPU lock.
	rc := http.NewResponseController(w)
	_ = rc.SetReadDeadline(time.Now().Add(15 * time.Second))
	limited := http.MaxBytesReader(w, r.Body, 64*1024)
	rawBody, err := io.ReadAll(limited)
	_ = rc.SetReadDeadline(time.Time{})
	if err != nil {
		writeOpenAIError(w, http.StatusBadRequest, "invalid_request_error", "Request body too large, timed out, or unreadable.")
		return http.StatusBadRequest
	}
	var req switchRequest
	dec := json.NewDecoder(bytes.NewReader(rawBody))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		writeOpenAIError(w, http.StatusBadRequest, "invalid_request_error", "Invalid switch payload. Allowed fields: model, context, cache_quant, mtp.")
		return http.StatusBadRequest
	}
	req.Model = strings.TrimSpace(req.Model)
	req.CacheQuant = strings.TrimSpace(req.CacheQuant)
	if !modelIDPattern.MatchString(req.Model) {
		writeOpenAIError(w, http.StatusBadRequest, "invalid_request_error", "Invalid or missing 'model' id. Call GET /api/guest/models for valid ids.")
		return http.StatusBadRequest
	}
	if req.Context != 0 && !isAllowedSwitchContext(req.Context) {
		writeOpenAIError(w, http.StatusBadRequest, "invalid_request_error", "Unsupported 'context'. Allowed values: 8192, 16384, 32768, 65536, 131072.")
		return http.StatusBadRequest
	}
	if req.CacheQuant != "" && !isAllowedSwitchCacheQuant(req.CacheQuant) {
		writeOpenAIError(w, http.StatusBadRequest, "invalid_request_error", "Unsupported 'cache_quant'. Allowed values: 4, 8,4, 8.")
		return http.StatusBadRequest
	}

	if p.cfg.SwitchCooldown > 0 {
		p.switchMu.Lock()
		hasLast := !p.lastSwitch.IsZero()
		wait := p.cfg.SwitchCooldown - time.Since(p.lastSwitch)
		p.switchMu.Unlock()
		if hasLast && wait > 0 {
			secs := int(math.Ceil(wait.Seconds()))
			writeOpenAIError(w, http.StatusTooManyRequests, "rate_limit_error", fmt.Sprintf("Model switch cooldown active - retry in %ds.", secs))
			return http.StatusTooManyRequests
		}
	}

	if !p.inFlight.CompareAndSwap(false, true) {
		writeOpenAIError(w, http.StatusServiceUnavailable, "gpu_busy", p.cfg.BusyMessage)
		return http.StatusServiceUnavailable
	}
	p.switching.Store(true)
	defer func() {
		p.switching.Store(false)
		p.inFlight.Store(false)
	}()

	// Re-check live upstream busy state so a guest switch never kills an active local generation.
	if ready, h := p.probeUpstream(r.Context()); ready && h.Busy {
		writeOpenAIError(w, http.StatusServiceUnavailable, "gpu_busy", p.cfg.BusyMessage)
		return http.StatusServiceUnavailable
	}

	// Verify target model exists in the EXL3 catalog and supports MTP if requested.
	_, models, err := p.controller.ListModels(r.Context())
	if err != nil {
		log.Printf("friend=%s switch list-models error: %v", friend.Name, err)
		writeOpenAIError(w, http.StatusBadGateway, "upstream_error", "Failed to read EXL3 model catalog.")
		return http.StatusBadGateway
	}
	var matched *guestModelInfo
	for i := range models {
		if strings.EqualFold(models[i].ID, req.Model) {
			matched = &models[i]
			break
		}
	}
	if matched == nil {
		writeOpenAIError(w, http.StatusBadRequest, "invalid_request_error", fmt.Sprintf("Unknown EXL3 model '%s'. Call GET /api/guest/models for available models.", req.Model))
		return http.StatusBadRequest
	}
	req.Model = matched.ID
	if req.MTP != nil && *req.MTP && !matched.SupportsMTP {
		writeOpenAIError(w, http.StatusBadRequest, "invalid_request_error", fmt.Sprintf("Model '%s' does not support MTP drafting.", matched.ID))
		return http.StatusBadRequest
	}

	res, err := p.controller.SwitchModel(r.Context(), req)
	if err != nil {
		log.Printf("friend=%s switch model=%s ctx=%d kv=%s error: %v", friend.Name, req.Model, req.Context, req.CacheQuant, err)
		p.switchMu.Lock()
		p.lastSwitch = time.Now()
		p.switchMu.Unlock()
		msg := "Model switch failed or timed out — requested context/KV may exceed 16GB VRAM."
		lower := strings.ToLower(err.Error())
		if strings.Contains(lower, "busy") {
			writeOpenAIError(w, http.StatusServiceUnavailable, "gpu_busy", p.cfg.BusyMessage)
			return http.StatusServiceUnavailable
		}
		if strings.Contains(lower, "cs2") {
			writeOpenAIError(w, http.StatusServiceUnavailable, "service_unavailable", p.cfg.CS2Message)
			return http.StatusServiceUnavailable
		}
		if strings.Contains(lower, "8871") || strings.Contains(lower, "8000") {
			msg = "Another GPU workload is active on the host — try again later."
			writeOpenAIError(w, http.StatusServiceUnavailable, "gpu_busy", msg)
			return http.StatusServiceUnavailable
		}
		writeOpenAIError(w, http.StatusBadGateway, "upstream_error", msg)
		return http.StatusBadGateway
	}

	if res.Status != "already_running" {
		p.switchMu.Lock()
		p.lastSwitch = time.Now()
		p.switchMu.Unlock()
	}

	setSecurityHeaders(w)
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_ = json.NewEncoder(w).Encode(res)
	return http.StatusOK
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

	ready, h := p.probeUpstream(r.Context())
	if !ready {
		writeOpenAIError(w, http.StatusServiceUnavailable, "service_unavailable", p.cfg.OfflineMsg)
		return http.StatusServiceUnavailable
	}
	if h.Busy {
		writeOpenAIError(w, http.StatusServiceUnavailable, "gpu_busy", p.cfg.BusyMessage)
		return http.StatusServiceUnavailable
	}

	capTokens := p.effectiveTokenCap(friend)
	sanitized, isStream, err := sanitizeChatPayload(rawBody, h.Model, capTokens)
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
	switchScript := flag.String("switch-script", "", "Optional path to Switch-GodBrainModel.ps1 for allow_switch keys")
	pwshPath := flag.String("pwsh", "pwsh", "Path to pwsh executable for model switching")
	switchCooldown := flag.Int("switch-cooldown", 15, "Minimum seconds between guest-initiated model switches")
	maxTokens := flag.Int("max-tokens", 4096, "Global maximum completion tokens per guest request")
	maxBody := flag.Int64("max-body-bytes", 2*1024*1024, "Maximum request body bytes")
	cs2Msg := flag.String("cs2-message", defaultCS2Message, "Message returned when CS2 pause hold is active")
	flag.Parse()

	cooldown := time.Duration(*switchCooldown) * time.Second
	if *switchCooldown <= 0 {
		cooldown = -1
	}

	proxy := newGuestProxy(proxyConfig{
		UpstreamURL:    *upstream,
		KeysPath:       *keysPath,
		CS2PausePath:   *cs2Path,
		SwitchScript:   *switchScript,
		PwshPath:       *pwshPath,
		SwitchCooldown: cooldown,
		MaxTokens:      *maxTokens,
		MaxBodyBytes:   *maxBody,
		CS2Message:     *cs2Msg,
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
