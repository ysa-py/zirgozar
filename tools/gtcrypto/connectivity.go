// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

// Path states are explicit so callers can distinguish a working path, a
// degraded path, an outage and an administrative disable.
const (
	PathAvailable  = "AVAILABLE"
	PathDegraded   = "DEGRADED"
	PathFailed     = "FAILED"
	PathProbing    = "PROBING"
	PathRecovering = "RECOVERING"
	PathDisabled   = "DISABLED"
	PathUnknown    = "UNKNOWN"
)

type pathConfig struct {
	Name      string `json:"name"`
	Kind      string `json:"kind"` // direct, proxy, vpn, interface
	Priority  int    `json:"priority"`
	ProxyURL  string `json:"proxy_url,omitempty"`
	Interface string `json:"interface,omitempty"`
	Family    string `json:"family,omitempty"` // "", "4", "6"
	ProbeURL  string `json:"probe_url,omitempty"`
	Disabled  bool   `json:"disabled,omitempty"`
}

type pathStatus struct {
	Name                string `json:"name"`
	Kind                string `json:"kind"`
	State               string `json:"state"`
	Priority            int    `json:"priority"`
	Family              string `json:"family,omitempty"`
	Interface           string `json:"interface,omitempty"`
	BoundInterface      string `json:"bound_interface,omitempty"`
	Proxy               string `json:"proxy,omitempty"`
	Successes           int    `json:"successes"`
	Failures            int    `json:"failures"`
	ConsecutiveFailures int    `json:"consecutive_failures"`
	LatencyMs           int64  `json:"latency_ms,omitempty"`
	LastError           string `json:"last_error,omitempty"`
	LastErrorClass      string `json:"last_error_class,omitempty"`
	CooldownUntil       int64  `json:"cooldown_until,omitempty"`
	LastSelectedReason  string `json:"last_selected_reason,omitempty"`
	SelectedCount       int    `json:"selected_count,omitempty"`
}

type connectivityStatus struct {
	ActivePath    string       `json:"active_path,omitempty"`
	SelectionWhy  string       `json:"selection_reason,omitempty"`
	Paths         []pathStatus `json:"paths"`
	AuthError     bool         `json:"authentication_error,omitempty"`
	RateLimited   bool         `json:"rate_limited,omitempty"`
	RemoteFailure bool         `json:"remote_endpoint_failure,omitempty"`
	WANOutage     bool         `json:"wan_outage,omitempty"`
}

type managedPath struct {
	transportMu sync.Mutex
	cfg         pathConfig
	state       string
	successes   int
	failures    int
	consec      int
	latencyMs   float64
	lastErr     string
	lastClass   string
	cooldown    time.Time
	selected    int
	lastWhy     string
	transport   *http.Transport
}

type pathManager struct {
	mu             sync.Mutex
	paths          []*managedPath
	byName         map[string]*managedPath
	active         string
	hysteresis     float64
	failureLimit   int
	cooldown       time.Duration
	probeTimeout   time.Duration
	requestTimeout time.Duration
	authError      bool
	rateLimited    bool
	remoteFailure  bool
	now            func() time.Time
}

func newPathManager(cfgs []pathConfig) (*pathManager, error) {
	if len(cfgs) == 0 {
		return nil, fmt.Errorf("no connectivity paths configured")
	}
	if len(cfgs) > 8 {
		return nil, fmt.Errorf("at most eight connectivity paths may be configured")
	}
	m := &pathManager{
		byName:         make(map[string]*managedPath),
		hysteresis:     15,
		failureLimit:   2,
		cooldown:       30 * time.Second,
		probeTimeout:   8 * time.Second,
		requestTimeout: 20 * time.Second,
		now:            time.Now,
	}
	seen := map[string]bool{}
	for _, cfg := range cfgs {
		cfg.Name = strings.TrimSpace(cfg.Name)
		if !labelPattern.MatchString(cfg.Name) {
			return nil, fmt.Errorf("invalid path name")
		}
		if seen[cfg.Name] {
			return nil, fmt.Errorf("duplicate path name %q", cfg.Name)
		}
		seen[cfg.Name] = true
		cfg.Kind = strings.ToLower(strings.TrimSpace(cfg.Kind))
		if cfg.Kind == "" {
			cfg.Kind = "direct"
		}
		if cfg.Interface != "" && !interfacePattern.MatchString(cfg.Interface) {
			return nil, fmt.Errorf("path %s has an invalid interface name", cfg.Name)
		}
		if cfg.Family != "" && cfg.Family != "4" && cfg.Family != "6" {
			return nil, fmt.Errorf("path %s has an invalid address family", cfg.Name)
		}
		if err := validatePathConfig(cfg); err != nil {
			return nil, err
		}
		if cfg.ProbeURL == "" {
			cfg.ProbeURL = "https://api.github.com/"
		}
		if _, err := url.ParseRequestURI(cfg.ProbeURL); err != nil || !strings.HasPrefix(cfg.ProbeURL, "https://") {
			return nil, fmt.Errorf("path %s probe URL must be an explicit https URL", cfg.Name)
		}
		state := PathUnknown
		if cfg.Disabled {
			state = PathDisabled
		}
		mp := &managedPath{cfg: cfg, state: state}
		m.paths = append(m.paths, mp)
		m.byName[cfg.Name] = mp
	}
	sort.SliceStable(m.paths, func(i, j int) bool {
		if m.paths[i].cfg.Priority != m.paths[j].cfg.Priority {
			return m.paths[i].cfg.Priority > m.paths[j].cfg.Priority
		}
		return m.paths[i].cfg.Name < m.paths[j].cfg.Name
	})
	return m, nil
}

func validatePathConfig(cfg pathConfig) error {
	switch cfg.Kind {
	case "direct", "vpn", "interface":
		if cfg.ProxyURL != "" {
			return fmt.Errorf("path %s is not a proxy path but has a proxy URL", cfg.Name)
		}
		if (cfg.Kind == "vpn" || cfg.Kind == "interface") && strings.TrimSpace(cfg.Interface) == "" {
			return fmt.Errorf("path %s needs an explicit interface", cfg.Name)
		}
		return nil
	case "proxy":
		if err := validatePathProxy(cfg.ProxyURL); err != nil {
			return fmt.Errorf("path %s needs an explicitly trusted HTTPS or loopback HTTP proxy", cfg.Name)
		}
		return nil
	default:
		return fmt.Errorf("path %s has unsupported kind %q", cfg.Name, cfg.Kind)
	}
}

// safeProxy hides proxy credentials from public status and diagnostics.
func validatePathProxy(raw string) error {
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" || u.RawQuery != "" || u.Fragment != "" || (u.Scheme != "https" && u.Scheme != "http") {
		return errors.New("invalid proxy URL")
	}
	host := strings.Trim(u.Hostname(), "[]")
	if host == "" {
		return errors.New("missing proxy host")
	}
	loopback := strings.EqualFold(host, "localhost")
	if ip := net.ParseIP(host); ip != nil && ip.IsLoopback() {
		loopback = true
	}
	// Plain HTTP is allowed only for a loopback proxy. Remote proxy
	// credentials must be protected by HTTPS; the status path always masks
	// user-info and stored errors remove it before persistence.
	if u.Scheme == "http" && !loopback {
		return errors.New("remote HTTP proxy is not trusted")
	}
	return nil
}

// safeProxy hides proxy credentials from public status and diagnostics.
func safeProxy(raw string) string {
	u, err := url.Parse(raw)
	if err != nil {
		return "***"
	}
	if u.User != nil {
		u.User = url.User("***")
	}
	return u.String()
}

func pathDialer(p *managedPath) (*net.Dialer, error) {
	d := &net.Dialer{Timeout: 8 * time.Second, KeepAlive: 30 * time.Second}
	if p.cfg.Interface != "" {
		iface, err := net.InterfaceByName(p.cfg.Interface)
		if err != nil {
			return nil, fmt.Errorf("path interface %q is unavailable", p.cfg.Interface)
		}
		addrs, err := iface.Addrs()
		if err != nil {
			return nil, fmt.Errorf("path interface addresses are unreadable")
		}
		var chosen net.IP
		for _, a := range addrs {
			ip, _, err := net.ParseCIDR(a.String())
			if err != nil {
				continue
			}
			if p.cfg.Family == "4" && ip.To4() == nil {
				continue
			}
			if p.cfg.Family == "6" && ip.To4() != nil {
				continue
			}
			chosen = ip
			break
		}
		if chosen == nil {
			return nil, fmt.Errorf("path interface %q has no usable address", p.cfg.Interface)
		}
		d.LocalAddr = &net.TCPAddr{IP: chosen}
		// SO_BINDTODEVICE makes the interface binding real. A failed bind
		// fails the dial closed; the default WAN is never used silently.
		d.Control = bindToDevice(p.cfg.Interface)
		// Resolve DNS through the same bound dialer where the resolver is used.
		baseDial := d
		d.Resolver = &net.Resolver{
			PreferGo: true,
			Dial: func(ctx context.Context, network, address string) (net.Conn, error) {
				return baseDial.DialContext(ctx, network, address)
			},
		}
	}
	return d, nil
}

func (p *managedPath) httpTransport() (*http.Transport, error) {
	p.transportMu.Lock()
	defer p.transportMu.Unlock()
	if p.transport != nil {
		return p.transport, nil
	}
	d, err := pathDialer(p)
	if err != nil {
		return nil, err
	}
	network := "tcp"
	if p.cfg.Family == "4" {
		network = "tcp4"
	} else if p.cfg.Family == "6" {
		network = "tcp6"
	}
	tr := http.DefaultTransport.(*http.Transport).Clone()
	// TLS verification is never disabled for any path.
	tr.TLSClientConfig = &tls.Config{MinVersion: tls.VersionTLS12}
	tr.DialContext = func(ctx context.Context, _, addr string) (net.Conn, error) {
		return d.DialContext(ctx, network, addr)
	}
	tr.Proxy = nil
	if p.cfg.Kind == "proxy" {
		u, err := url.Parse(p.cfg.ProxyURL)
		if err != nil {
			return nil, fmt.Errorf("proxy URL is invalid")
		}
		tr.Proxy = http.ProxyURL(u)
	}
	p.transport = tr
	return tr, nil
}

func classifyPathError(err error, status int) (state, class string) {
	if err != nil {
		var dnsErr *net.DNSError
		if errors.As(err, &dnsErr) {
			return PathFailed, "dns_resolution_failed"
		}
		var certErr x509.UnknownAuthorityError
		var hostErr x509.HostnameError
		var invalidErr x509.CertificateInvalidError
		if errors.As(err, &certErr) || errors.As(err, &hostErr) || errors.As(err, &invalidErr) ||
			strings.Contains(strings.ToLower(err.Error()), "tls") || strings.Contains(strings.ToLower(err.Error()), "x509") {
			return PathFailed, "tls_handshake_failed"
		}
		var netErr net.Error
		if errors.As(err, &netErr) && netErr.Timeout() {
			return PathFailed, "timeout"
		}
		if strings.Contains(strings.ToLower(err.Error()), "connection refused") {
			return PathFailed, "tcp_connection_refused"
		}
		return PathFailed, "tcp_unreachable"
	}
	switch {
	case status == http.StatusUnauthorized || status == http.StatusForbidden:
		return PathAvailable, "authentication_error"
	case status == http.StatusTooManyRequests:
		return PathAvailable, "rate_limited"
	case status >= 500:
		return PathDegraded, "remote_endpoint_failure"
	default:
		return PathAvailable, ""
	}
}

func (m *pathManager) probeOne(ctx context.Context, p *managedPath) pathStatus {
	m.mu.Lock()
	if p.cfg.Disabled {
		st := m.statusLocked(p)
		m.mu.Unlock()
		return st
	}
	p.state = PathProbing
	p.lastWhy = ""
	m.mu.Unlock()

	tr, err := p.httpTransport()
	var status int
	var latency time.Duration
	if err == nil {
		client := &http.Client{Transport: tr, Timeout: m.probeTimeout, CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}
		reqCtx, cancel := context.WithTimeout(ctx, m.probeTimeout)
		defer cancel()
		req, rerr := http.NewRequestWithContext(reqCtx, http.MethodGet, p.cfg.ProbeURL, nil)
		if rerr != nil {
			err = rerr
		} else {
			req.Header.Set("User-Agent", "Zirgozar-GitHub-Tunnel/1")
			req.Header.Set("Accept", "application/vnd.github+json")
			started := time.Now()
			resp, derr := client.Do(req)
			latency = time.Since(started)
			if derr != nil {
				err = derr
			} else {
				status = resp.StatusCode
				_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64*1024))
				_ = resp.Body.Close()
			}
		}
	}
	m.Record(p.cfg.Name, err, latency, status)
	return m.ProbeStatus(p.cfg.Name)
}

// ProbeAll measures every enabled path with an explicit authorized probe URL.
// It never scans networks or discovers public proxies.
func (m *pathManager) ProbeAll(ctx context.Context) []pathStatus {
	var wg sync.WaitGroup
	for _, p := range m.paths {
		wg.Add(1)
		go func(p *managedPath) {
			defer wg.Done()
			_ = m.probeOne(ctx, p)
		}(p)
	}
	wg.Wait()
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]pathStatus, 0, len(m.paths))
	for _, p := range m.paths {
		out = append(out, m.statusLocked(p))
	}
	return out
}

func (m *pathManager) ProbeStatus(name string) pathStatus {
	m.mu.Lock()
	defer m.mu.Unlock()
	if p, ok := m.byName[name]; ok {
		return m.statusLocked(p)
	}
	return pathStatus{Name: name, State: PathUnknown}
}

func (m *pathManager) statusLocked(p *managedPath) pathStatus {
	st := pathStatus{
		Name: p.cfg.Name, Kind: p.cfg.Kind, State: p.state, Priority: p.cfg.Priority,
		Family: p.cfg.Family, Interface: p.cfg.Interface,
		Successes: p.successes, Failures: p.failures, ConsecutiveFailures: p.consec,
		LatencyMs: int64(math.Round(p.latencyMs)), LastError: p.lastErr,
		LastErrorClass: p.lastClass, LastSelectedReason: p.lastWhy, SelectedCount: p.selected,
	}
	if p.cfg.Kind == "proxy" {
		st.Proxy = safeProxy(p.cfg.ProxyURL)
	}
	p.transportMu.Lock()
	transportReady := p.transport != nil
	p.transportMu.Unlock()
	if p.cfg.Interface != "" && transportReady {
		st.BoundInterface = p.cfg.Interface
	}
	if !p.cooldown.IsZero() {
		st.CooldownUntil = p.cooldown.Unix()
	}
	return st
}

// Record updates one path from a real request or probe result. A single
// failure only degrades an available path; repeated failures open a cooldown.
// Authentication and rate-limit errors prove transport works and are never
// classified as a network outage.
func (m *pathManager) Record(name string, err error, latency time.Duration, status int) {
	m.mu.Lock()
	defer m.mu.Unlock()
	p, ok := m.byName[name]
	if !ok || p.cfg.Disabled {
		return
	}
	now := m.now()
	m.authError = false
	m.rateLimited = false
	m.remoteFailure = false
	if err == nil {
		p.successes++
		p.consec = 0
		if p.latencyMs == 0 {
			p.latencyMs = float64(latency.Milliseconds())
		} else {
			p.latencyMs = 0.7*p.latencyMs + 0.3*float64(latency.Milliseconds())
		}
		nextState, class := classifyPathError(nil, status)
		p.lastErr = ""
		p.lastClass = class
		p.state = nextState
		p.cooldown = time.Time{}
		switch class {
		case "authentication_error":
			m.authError = true
		case "rate_limited":
			m.rateLimited = true
		case "remote_endpoint_failure":
			m.remoteFailure = true
		}
		return
	}
	p.failures++
	p.consec++
	p.lastErr = sanitizePathError(err, p.cfg.ProxyURL)
	_, class := classifyPathError(err, 0)
	p.lastClass = class
	if p.state == PathAvailable || p.state == PathUnknown || p.state == PathRecovering {
		if p.consec >= m.failureLimit || p.state == PathRecovering {
			p.state = PathFailed
			p.cooldown = now.Add(m.cooldown)
		} else {
			p.state = PathDegraded
		}
	} else {
		p.state = PathFailed
		p.cooldown = now.Add(m.cooldown)
	}
}

func (m *pathManager) scoreLocked(p *managedPath) float64 {
	switch p.state {
	case PathDisabled, PathFailed:
		return -1
	case PathProbing:
		return -1
	}
	total := p.successes + p.failures
	rate := 0.5
	if total > 0 {
		rate = float64(p.successes) / float64(total)
	}
	score := rate*100 - math.Min(p.latencyMs/20, 30) - float64(p.consec)*30 + float64(p.cfg.Priority)*5
	if p.state == PathDegraded {
		score -= 25
	}
	if p.state == PathUnknown || p.state == PathRecovering {
		score -= 10
	}
	if score < 0 {
		score = 0
	}
	if score > 1000 {
		score = 1000
	}
	return score
}

// Select is deterministic and bounded. It keeps the current path while its
// score is within the hysteresis margin, so one transient failure does not
// cause path flapping or a retry storm.
func (m *pathManager) Select(now time.Time) (string, string, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	bestName := ""
	bestScore := -1.0
	currentScore := -1.0
	for _, p := range m.paths {
		if p.cfg.Disabled || p.state == PathDisabled {
			continue
		}
		if p.state == PathFailed {
			if !p.cooldown.IsZero() && !now.Before(p.cooldown) {
				p.state = PathRecovering
				p.cooldown = time.Time{}
			} else {
				continue
			}
		}
		score := m.scoreLocked(p)
		if score < 0 {
			continue
		}
		if p.cfg.Name == m.active {
			currentScore = score
		}
		if score > bestScore || (score == bestScore && (bestName == "" || p.cfg.Name < bestName)) {
			bestScore = score
			bestName = p.cfg.Name
		}
	}
	if bestName == "" {
		m.active = ""
		return "", "all_paths_unavailable", false
	}
	reason := "highest_score"
	if currentScore >= 0 && bestName != m.active && currentScore+m.hysteresis >= bestScore {
		bestName = m.active
		reason = "hysteresis_keep"
	} else if bestName == m.active {
		reason = "current_healthy"
	}
	p := m.byName[bestName]
	m.active = bestName
	p.selected++
	p.lastWhy = reason
	return bestName, reason, true
}

func (m *pathManager) ClientFor(name string) (*http.Client, error) {
	m.mu.Lock()
	p, ok := m.byName[name]
	m.mu.Unlock()
	if !ok {
		return nil, fmt.Errorf("unknown path %q", name)
	}
	tr, err := p.httpTransport()
	if err != nil {
		return nil, err
	}
	return &http.Client{Transport: tr, Timeout: m.requestTimeout, CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}, nil
}

func (m *pathManager) SelectClient(now time.Time) (*http.Client, string, string, error) {
	name, reason, ok := m.Select(now)
	if !ok {
		return nil, "", reason, &GitHubError{Code: "network_all_paths_failed", Operation: "transport"}
	}
	client, err := m.ClientFor(name)
	if err != nil {
		m.Record(name, err, 0, 0)
		return nil, name, reason, &GitHubError{Code: "network_path_unavailable", Operation: "transport"}
	}
	return client, name, reason, nil
}

func (m *pathManager) Status() connectivityStatus {
	m.mu.Lock()
	defer m.mu.Unlock()
	st := connectivityStatus{ActivePath: m.active, AuthError: m.authError, RateLimited: m.rateLimited, RemoteFailure: m.remoteFailure}
	if p, ok := m.byName[m.active]; ok {
		st.SelectionWhy = p.lastWhy
	}
	allFailed := len(m.paths) > 0
	for _, p := range m.paths {
		st.Paths = append(st.Paths, m.statusLocked(p))
		if p.cfg.Disabled || p.state == PathDisabled {
			continue
		}
		if p.state == PathAvailable || p.state == PathDegraded || p.state == PathUnknown || p.state == PathRecovering {
			allFailed = false
		}
	}
	st.WANOutage = allFailed
	return st
}

// pathManagerFromEnv loads only explicitly configured paths. It never inserts
// public proxies or disables TLS verification.
func pathManagerFromEnv() (*pathManager, error) {
	raw := strings.TrimSpace(os.Getenv("GT_PATHS_JSON"))
	if raw == "" {
		return nil, nil
	}
	if len(raw) > 64*1024 {
		return nil, fmt.Errorf("GT_PATHS_JSON exceeds the 64 KiB configuration limit")
	}
	if err := validateJSONNoDuplicateKeys([]byte(raw)); err != nil {
		return nil, fmt.Errorf("GT_PATHS_JSON contains invalid or duplicate JSON keys")
	}
	var cfgs []pathConfig
	if err := json.Unmarshal([]byte(raw), &cfgs); err != nil {
		return nil, fmt.Errorf("GT_PATHS_JSON is not valid JSON")
	}
	return newPathManager(cfgs)
}

// sanitizePathError strips credentials embedded in an explicit proxy URL before
// any diagnostic is persisted or returned to the local status API.
func sanitizePathError(err error, proxyURL string) string {
	if err == nil {
		return ""
	}
	value := redact(err.Error())
	value = strings.NewReplacer("\r", " ", "\n", " ", "\t", " ").Replace(value)
	if u, parseErr := url.Parse(proxyURL); parseErr == nil && u.User != nil {
		value = strings.ReplaceAll(value, u.User.String(), "***")
		if password, ok := u.User.Password(); ok && password != "" {
			value = strings.ReplaceAll(value, password, "***")
		}
	}
	if proxyURL != "" {
		value = strings.ReplaceAll(value, proxyURL, safeProxy(proxyURL))
	}
	if len(value) > 512 {
		value = value[:512]
	}
	return value
}
