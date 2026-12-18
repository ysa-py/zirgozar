// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestGitHubAppDeviceStartRequestsOnlyOfflineAccess(t *testing.T) {
	var gotScope, gotClient string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = r.ParseForm()
		gotScope = r.Form.Get("scope")
		gotClient = r.Form.Get("client_id")
		writeGH(w, 200, map[string]any{
			"device_code": "app-device-code-0123456789", "user_code": "APP-1234",
			"verification_uri": "https://github.com/login/device", "expires_in": 900, "interval": 5,
		})
	}))
	defer srv.Close()
	stateDir := t.TempDir()
	st, err := runDeviceStart(deviceStartOptions{
		Label: "appacct", ClientID: "Iv23appclientid", StateDir: stateDir,
		GitHubURL: srv.URL, APIBase: "https://api.github.com",
	})
	if err != nil {
		t.Fatal(err)
	}
	if gotScope != "offline_access" || gotClient != "Iv23appclientid" {
		t.Fatalf("GitHub App device flow sent scope=%q client_id=%q", gotScope, gotClient)
	}
	if st.AuthProvider != AuthProviderGitHubApp {
		t.Fatalf("expected GitHub App provider, got %q", st.AuthProvider)
	}
	var secret oauthSecret
	raw, err := os.ReadFile(oauthSecretPath(stateDir, "appacct"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, &secret); err != nil || secret.AuthProvider != AuthProviderGitHubApp {
		t.Fatalf("pending secret lost provider: %+v (%v)", secret, err)
	}
	if strings.Contains(string(raw), "repo workflow") {
		t.Fatal("GitHub App pending flow must not request traditional OAuth scopes")
	}
}

func TestLegacyOAuthPendingSecretRemainsLegacy(t *testing.T) {
	var gotScope string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = r.ParseForm()
		gotScope = r.Form.Get("scope")
		writeGH(w, 200, map[string]string{"error": "authorization_pending"})
	}))
	defer srv.Close()
	stateDir := t.TempDir()
	// Simulate an OAuth App pending file written before auth_provider existed.
	old := &oauthSecret{
		Version: 1, Label: "legacy", ClientID: "Iv1legacy", DeviceCode: "legacy-device-code-0123456789",
		DeviceURL: srv.URL + "/login/device/code", TokenURL: srv.URL + "/login/oauth/access_token",
		APIBase: srv.URL, TokenDir: filepath.Join(stateDir, "tokens"), StateDir: stateDir,
		Interval: 1, ExpiresAt: time.Now().Unix() + 60,
	}
	if err := writeJSONAtomic(oauthSecretPath(stateDir, "legacy"), old, 0o600); err != nil {
		t.Fatal(err)
	}
	st, err := runDevicePoll(devicePollOptions{StateDir: stateDir, Label: "legacy", MaxWait: 200 * time.Millisecond})
	if err == nil || st == nil || st.AuthProvider != AuthProviderLegacy {
		t.Fatalf("legacy pending flow must remain legacy: %+v (%v)", st, err)
	}
	if gotScope != "" {
		t.Fatalf("poll must not send a scope, got %q", gotScope)
	}
}

func TestInvalidPathsFailClosedForOAuthAndRefresh(t *testing.T) {
	t.Setenv("GT_PATHS_JSON", "{not-json")
	stateDir := t.TempDir()
	st, err := runDeviceStart(deviceStartOptions{Label: "alpha", ClientID: "Iv23app", StateDir: stateDir,
		GitHubURL: "http://127.0.0.1:1", APIBase: "http://127.0.0.1:1"})
	if err == nil || st == nil || st.ErrorCode != "connectivity_config_invalid" {
		t.Fatalf("device start must fail closed on invalid paths: %+v (%v)", st, err)
	}
	tokenDir := filepath.Join(stateDir, "tokens")
	if err := storeOAuthTokenPairMeta(tokenDir, "alpha", "unit-test-access-initial-0123456789",
		"unit-test-refresh-initial-0123456789", time.Now().Unix()-10, time.Now().Unix()+100000,
		tokenPairMeta{ClientID: "Iv23app", TokenURL: "http://127.0.0.1:1/token"}); err != nil {
		t.Fatal(err)
	}
	rs, rerr := runTokenRefresh(tokenRefreshOptions{Label: "alpha", TokenDir: tokenDir, StateDir: stateDir})
	if rerr == nil || rs == nil || rs.ErrorCode != "connectivity_config_invalid" {
		t.Fatalf("refresh must fail closed on invalid paths: %+v (%v)", rs, rerr)
	}
	if _, jerr := readRefreshJournal(tokenDir, "alpha"); !os.IsNotExist(jerr) {
		t.Fatalf("invalid paths must not start a refresh transaction: %v", jerr)
	}
}

func TestFormRequestUsesConfiguredPathAndFailsOver(t *testing.T) {
	target := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = r.ParseForm()
		if r.Form.Get("client_id") != "Iv23app" {
			writeGH(w, 400, map[string]string{"error": "bad"})
			return
		}
		writeGH(w, 200, map[string]any{"device_code": "d", "user_code": "u", "expires_in": 900})
	}))
	defer target.Close()
	m, err := newPathManager([]pathConfig{
		{Name: "a-bad", Kind: "direct", Priority: 10, ProbeURL: target.URL},
		{Name: "b-good", Kind: "direct", Priority: 9, ProbeURL: target.URL},
	})
	if err != nil {
		t.Fatal(err)
	}
	m.byName["a-bad"].transport = &http.Transport{
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			return nil, errNetworkDown
		},
	}
	goodTr, _ := m.byName["b-good"].httpTransport()
	goodTr.TLSClientConfig.RootCAs = tlsPoolFor(target)
	code, body, err := doFormRequest(m, nil, target.URL+"/login/device/code", url.Values{"client_id": {"Iv23app"}}, 2)
	if err != nil || code != 200 || !strings.Contains(string(body), "device_code") {
		t.Fatalf("form request did not fail over through configured path: code=%d body=%s err=%v", code, body, err)
	}
	status := m.Status()
	if len(status.Paths) != 2 || status.Paths[0].Failures == 0 || status.Paths[1].Successes == 0 {
		t.Fatalf("path status did not record form failover: %+v", status.Paths)
	}
}

func TestInterfacePathDeclaresRealBindAndFailsClosed(t *testing.T) {
	m, err := newPathManager([]pathConfig{{Name: "vpn", Kind: "vpn", Interface: "lo", Priority: 1}})
	if err != nil {
		t.Fatal(err)
	}
	p := m.byName["vpn"]
	d, derr := pathDialer(p)
	if derr != nil {
		t.Fatalf("loopback interface should be usable: %v", derr)
	}
	if d.Control == nil {
		t.Fatal("interface path must install SO_BINDTODEVICE control, not only LocalAddr")
	}
	m2, _ := newPathManager([]pathConfig{{Name: "missing", Kind: "vpn", Interface: "no-such-iface-xyz", Priority: 1}})
	if _, err := m2.ClientFor("missing"); err == nil || !strings.Contains(err.Error(), "unavailable") {
		t.Fatalf("missing interface must fail closed, got %v", err)
	}
}

func TestSecretSyncMarkerAndMissingSecretRepair(t *testing.T) {
	fake := newFakeGitHub(t)
	apiSrv := httptest.NewServer(http.HandlerFunc(fake.handler))
	defer apiSrv.Close()
	dir := t.TempDir()
	tokenDir := filepath.Join(dir, "tokens")
	stateDir := filepath.Join(dir, "state")
	if err := storeOAuthTokenPairMeta(tokenDir, "alpha", fake.token, "unit-test-refresh-0123456789",
		time.Now().Unix()+100000, time.Now().Unix()+100000, tokenPairMeta{AuthProvider: AuthProviderGitHubApp}); err != nil {
		t.Fatal(err)
	}
	workflow, rotator := writeTempSource(t, dir)
	if st, err := runProvision(provisionOptions{
		Label: "alpha", TokenFile: filepath.Join(tokenDir, "alpha"), Repo: "gh-tunnel", Branch: "main",
		Workflow: workflow, Rotator: rotator, StateDir: stateDir, APIBase: apiSrv.URL, VerifyRun: false,
	}); err != nil || st.State != StateUnverified {
		t.Fatalf("provision failed: %+v (%v)", st, err)
	}
	putCount := func() int {
		fake.mu.Lock()
		defer fake.mu.Unlock()
		n := 0
		for _, r := range fake.requests {
			if r == "PUT /repos/"+fake.login+"/gh-tunnel/actions/secrets/GT_TOKENS_JSON" {
				n++
			}
		}
		return n
	}
	base := putCount()
	if base != 1 {
		t.Fatalf("initial provision should write secret once, got %d", base)
	}
	opts := tokenRefreshOptions{Label: "alpha", StateDir: stateDir, TokenDir: tokenDir, APIBase: apiSrv.URL}
	updated, err := updateProvisionedSecret(opts, fake.token, 1)
	if err != nil || updated || putCount() != base {
		t.Fatalf("unchanged generation must not rewrite secret: updated=%v err=%v puts=%d", updated, err, putCount())
	}
	fake.mu.Lock()
	delete(fake.secrets, "GT_TOKENS_JSON")
	fake.mu.Unlock()
	updated, err = updateProvisionedSecret(opts, fake.token, 1)
	if err != nil || !updated || putCount() != base+1 {
		t.Fatalf("missing secret must be repaired once: updated=%v err=%v puts=%d", updated, err, putCount())
	}
	updated, err = updateProvisionedSecret(opts, fake.token, 2)
	if err != nil || !updated || putCount() != base+2 {
		t.Fatalf("new generation must update secret: updated=%v err=%v puts=%d", updated, err, putCount())
	}
	if marker, merr := readSecretSyncMarker(stateDir, "alpha"); merr != nil || marker == nil || marker.Generation != 2 || marker.Pending {
		t.Fatalf("expected synced generation 2 marker: %+v (%v)", marker, merr)
	}
}
