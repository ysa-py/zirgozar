// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"context"
	"crypto/x509"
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

func TestAPIClientFailsOverBetweenExplicitPaths(t *testing.T) {
	target := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/user" {
			writeGH(w, 200, map[string]any{"login": "acct", "id": 1})
			return
		}
		writeGH(w, 404, map[string]string{"message": "Not Found"})
	}))
	defer target.Close()
	m, err := newPathManager([]pathConfig{
		{Name: "a-bad", Kind: "direct", Priority: 10, ProbeURL: target.URL},
		{Name: "b-good", Kind: "direct", Priority: 9, ProbeURL: target.URL},
	})
	if err != nil {
		t.Fatal(err)
	}
	// Force a-bad to fail at dial time, while delegating b-good through the
	// TLS server with its test certificate trusted.
	m.byName["a-bad"].transport = &http.Transport{
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			return nil, &net.OpError{Op: "dial", Net: "tcp", Err: errNetworkDown}
		},
	}
	goodTr, _ := m.byName["b-good"].httpTransport()
	goodTr.TLSClientConfig.RootCAs = tlsPoolFor(target)
	api := newAPIClient(target.URL, "unit-test-token-0123456789", "alpha")
	api.paths = m
	api.retryBase = time.Millisecond
	status, body, _, err := api.do("GET", "/user", nil, true)
	if err != nil || status != 200 || !strings.Contains(string(body), "acct") {
		t.Fatalf("api client did not fail over: status=%d body=%s err=%v", status, body, err)
	}
	st := m.Status()
	foundBad, foundGood := false, false
	for _, p := range st.Paths {
		if p.Name == "a-bad" && p.Failures > 0 && p.State != PathAvailable {
			foundBad = true
		}
		if p.Name == "b-good" && p.Successes > 0 && p.State == PathAvailable {
			foundGood = true
		}
	}
	if !foundBad || !foundGood {
		t.Fatalf("path status did not record failover: %+v", st.Paths)
	}
	// Make sure no auth header or token is reflected in path diagnostics.
	if strings.Contains(st.Paths[0].LastError, "unit-test-token") {
		t.Fatalf("token leaked in path error: %+v", st.Paths[0])
	}
}

var errNetworkDown = &net.DNSError{Err: "simulated network down", IsTimeout: false}
