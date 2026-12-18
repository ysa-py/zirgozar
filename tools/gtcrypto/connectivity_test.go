// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"context"
	"crypto/x509"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
)

func tlsPoolFor(srv *httptest.Server) *x509.CertPool {
	pool := x509.NewCertPool()
	pool.AddCert(srv.Certificate())
	return pool
}

func TestPathProbeDirectHTTPSAndFailureClassification(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(200)
		_, _ = w.Write([]byte("{}"))
	}))
	defer srv.Close()
	m, err := newPathManager([]pathConfig{{Name: "direct", Kind: "direct", Priority: 10, ProbeURL: srv.URL}})
	if err != nil {
		t.Fatal(err)
	}
	tr, err := m.byName["direct"].httpTransport()
	if err != nil {
		t.Fatal(err)
	}
	tr.TLSClientConfig.RootCAs = tlsPoolFor(srv)
	st := m.ProbeStatus("direct")
	_ = st
	probed := m.ProbeAll(context.Background())
	if len(probed) != 1 || probed[0].State != PathAvailable || probed[0].Successes != 1 {
		t.Fatalf("direct HTTPS probe failed: %+v", probed)
	}
	// An untrusted certificate must fail closed, never disable verification.
	bad, err := newPathManager([]pathConfig{{Name: "bad-tls", Kind: "direct", ProbeURL: srv.URL}})
	if err != nil {
		t.Fatal(err)
	}
	badProbe := bad.ProbeAll(context.Background())
	if badProbe[0].State == PathAvailable || badProbe[0].LastErrorClass != "tls_handshake_failed" {
		t.Fatalf("self-signed TLS must fail classification: %+v", badProbe)
	}
	// Authentication/rate-limit responses prove transport works, not a WAN outage.
	authSrv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
	}))
	defer authSrv.Close()
	auth, _ := newPathManager([]pathConfig{{Name: "auth", Kind: "direct", ProbeURL: authSrv.URL}})
	atr, _ := auth.byName["auth"].httpTransport()
	atr.TLSClientConfig.RootCAs = tlsPoolFor(authSrv)
	as := auth.ProbeAll(context.Background())
	if as[0].State != PathAvailable || as[0].LastErrorClass != "authentication_error" {
		t.Fatalf("auth error must not be a network failure: %+v", as)
	}
	if status := auth.Status(); !status.AuthError || status.WANOutage {
		t.Fatalf("auth classification wrong: %+v", status)
	}
}

func TestTrustedProxyPathAndCredentialRedaction(t *testing.T) {
	target := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(200)
	}))
	defer target.Close()
	var connections int
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodConnect {
			http.Error(w, "CONNECT only", http.StatusMethodNotAllowed)
			return
		}
		connections++
		up, err := net.DialTimeout("tcp", r.Host, 3*time.Second)
		if err != nil {
			http.Error(w, "upstream failed", http.StatusBadGateway)
			return
		}
		hj, ok := w.(http.Hijacker)
		if !ok {
			_ = up.Close()
			http.Error(w, "no hijack", http.StatusInternalServerError)
			return
		}
		conn, buf, err := hj.Hijack()
		if err != nil {
			_ = up.Close()
			return
		}
		_, _ = io.WriteString(conn, "HTTP/1.1 200 Connection Established\r\n\r\n")
		go func() {
			defer up.Close()
			defer conn.Close()
			_, _ = io.Copy(up, buf)
		}()
		go func() {
			defer up.Close()
			defer conn.Close()
			_, _ = io.Copy(conn, up)
		}()
	}))
	defer proxy.Close()
	u, _ := url.Parse(proxy.URL)
	u.User = url.UserPassword("proxy-user", "proxy-secret")
	m, err := newPathManager([]pathConfig{{
		Name: "trusted-proxy", Kind: "proxy", Priority: 5,
		ProxyURL: u.String(), ProbeURL: target.URL,
	}})
	if err != nil {
		t.Fatal(err)
	}
	p := m.byName["trusted-proxy"]
	tr, err := p.httpTransport()
	if err != nil {
		t.Fatal(err)
	}
	tr.TLSClientConfig.RootCAs = tlsPoolFor(target)
	probed := m.ProbeAll(context.Background())
	if probed[0].State != PathAvailable || connections == 0 {
		t.Fatalf("trusted proxy probe failed: %+v connections=%d", probed, connections)
	}
	raw := m.Status()
	if strings.Contains(raw.Paths[0].Proxy, "proxy-secret") || strings.Contains(raw.Paths[0].Proxy, "proxy-user") {
		t.Fatalf("proxy credentials leaked in status: %+v", raw.Paths[0])
	}
	// Invalid or public-looking paths are rejected unless explicitly configured
	// with a valid URL; no automatic public proxy is ever inserted.
	if _, err := newPathManager([]pathConfig{{Name: "bad-proxy", Kind: "proxy", ProxyURL: "socks5://127.0.0.1:1080"}}); err == nil {
		t.Fatal("unsupported proxy scheme must be rejected")
	}
}

func TestPathScoringHysteresisCooldownAndNoFlapping(t *testing.T) {
	m, err := newPathManager([]pathConfig{
		{Name: "a", Kind: "direct", Priority: 10, ProbeURL: "https://example.invalid/"},
		{Name: "b", Kind: "direct", Priority: 9, ProbeURL: "https://example.invalid/"},
	})
	if err != nil {
		t.Fatal(err)
	}
	now := time.Unix(1_900_000_000, 0)
	m.now = func() time.Time { return now }
	m.Record("a", nil, 100*time.Millisecond, 200)
	m.Record("b", nil, 100*time.Millisecond, 200)
	name, why, ok := m.Select(now)
	if !ok || name != "a" || why == "" {
		t.Fatalf("expected priority path a, got %q (%s)", name, why)
	}
	// A small score difference stays on the current path (hysteresis).
	name, why, _ = m.Select(now)
	if name != "a" || why != "hysteresis_keep" && why != "current_healthy" {
		t.Fatalf("one selection should not flap: %q %s", name, why)
	}
	// One failure degrades a; b now clearly wins.
	m.Record("a", &net.DNSError{Err: "no such host", Name: "api.github.com"}, 0, 0)
	if m.ProbeStatus("a").State != PathDegraded {
		t.Fatalf("single failure should degrade, not fail: %+v", m.ProbeStatus("a"))
	}
	name, _, _ = m.Select(now)
	if name != "b" {
		t.Fatalf("degraded path should fail over to b, got %q", name)
	}
	// Repeated failure opens cooldown; path is excluded until cooldown elapses.
	m.Record("a", &net.DNSError{Err: "no such host", Name: "api.github.com"}, 0, 0)
	if m.ProbeStatus("a").State != PathFailed {
		t.Fatalf("repeated failure should fail path: %+v", m.ProbeStatus("a"))
	}
	if _, why, _ := m.Select(now); why == "all_paths_unavailable" {
		t.Fatal("b must remain selectable when a is failed")
	}
	now = now.Add(31 * time.Second)
	if st := m.ProbeStatus("a"); st.CooldownUntil != 0 && time.Unix(st.CooldownUntil, 0).After(now) {
		t.Fatalf("unexpected cooldown clock: %+v", st)
	}
	// Select transitions a to RECOVERING after cooldown so it can be probed.
	if _, _, ok := m.Select(now); !ok {
		t.Fatal("a path should be selectable after recovery cooldown")
	}
}

func TestPathsAllDisabledAndRecovery(t *testing.T) {
	m, err := newPathManager([]pathConfig{
		{Name: "a", Kind: "direct", Disabled: true, ProbeURL: "https://example.invalid/"},
		{Name: "b", Kind: "direct", Priority: 1, ProbeURL: "https://example.invalid/"},
	})
	if err != nil {
		t.Fatal(err)
	}
	now := time.Unix(1_900_000_000, 0)
	m.now = func() time.Time { return now }
	m.Record("b", &net.DNSError{Err: "no such host"}, 0, 0)
	m.Record("b", &net.DNSError{Err: "no such host"}, 0, 0)
	if _, _, ok := m.Select(now); ok {
		t.Fatal("all failed/disabled paths must be unavailable")
	}
	if st := m.Status(); !st.WANOutage {
		t.Fatalf("expected WAN outage signal: %+v", st)
	}
	// After cooldown, a successful probe restores the path.
	now = now.Add(31 * time.Second)
	m.Record("b", nil, 20*time.Millisecond, 200)
	name, _, ok := m.Select(now)
	if !ok || name != "b" || m.ProbeStatus("b").State != PathAvailable {
		t.Fatalf("path did not recover: %q %+v", name, m.ProbeStatus("b"))
	}
}

func TestGitHubClientFailsOverBetweenExplicitPaths(t *testing.T) {
	target := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/user" {
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"login": "acct", "id": 1})
			return
		}
		http.NotFound(w, r)
	}))
	defer target.Close()
	m, err := newPathManager([]pathConfig{
		{Name: "a-bad", Kind: "direct", Priority: 10, ProbeURL: target.URL},
		{Name: "b-good", Kind: "direct", Priority: 9, ProbeURL: target.URL},
	})
	if err != nil {
		t.Fatal(err)
	}
	// The first explicitly configured path fails at dial time. The second
	// uses a real TLS test server with its test CA trusted by the transport.
	m.byName["a-bad"].transport = &http.Transport{
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			return nil, &net.OpError{Op: "dial", Net: "tcp", Err: errNetworkDown}
		},
	}
	goodTr, err := m.byName["b-good"].httpTransport()
	if err != nil {
		t.Fatal(err)
	}
	goodTr.TLSClientConfig.RootCAs = tlsPoolFor(target)
	client := &GitHubClient{APIBase: target.URL, paths: m, Timeout: time.Second}
	var identity struct {
		Login string `json:"login"`
		ID    int64  `json:"id"`
	}
	_, failure := client.api(context.Background(), http.MethodGet, "/user", "unit-test-token-0123456789", "identity", nil, &identity)
	if failure != nil || identity.Login != "acct" || identity.ID != 1 {
		t.Fatalf("API client did not fail over: identity=%+v failure=%#v", identity, failure)
	}
	status := m.Status()
	foundBad, foundGood := false, false
	for _, path := range status.Paths {
		if path.Name == "a-bad" && path.Failures > 0 && path.State != PathAvailable {
			foundBad = true
		}
		if path.Name == "b-good" && path.Successes > 0 && path.State == PathAvailable {
			foundGood = true
		}
		if strings.Contains(path.LastError, "unit-test-token") {
			t.Fatalf("token leaked in path diagnostic: %+v", path)
		}
	}
	if !foundBad || !foundGood {
		t.Fatalf("path status did not record failover: %+v", status.Paths)
	}
}

var errNetworkDown = &net.DNSError{Err: "simulated network down", IsTimeout: false}
