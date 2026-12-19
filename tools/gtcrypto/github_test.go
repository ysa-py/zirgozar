// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/nacl/box"
)

func TestGitHubPermissionClassificationAndRedaction(t *testing.T) {
	for _, tc := range []struct {
		status int
		op     string
		code   string
	}{
		{401, "identity", "invalid_or_revoked_token"},
		{403, "repository creation", "missing_repository_creation_permission"},
		{403, "contents", "missing_contents_permission"},
		{403, "workflows", "missing_workflows_permission"},
		{403, "secrets", "missing_secrets_permission"},
		{403, "variables", "missing_variables_permission"},
		{429, "contents", "rate_limited"},
	} {
		err := classifyGitHub(tc.status, tc.op, http.Header{}, `{"message":"github_pat_FAKE12345678901234567890"}`)
		if err == nil || err.Code != tc.code || strings.Contains(err.Error(), "github_pat_") {
			t.Fatalf("%d %s: %#v", tc.status, tc.op, err)
		}
	}
	if got := classifyGitHub(403, "contents", http.Header{"X-Github-Sso": []string{"required"}}, ""); got.Code != "saml_sso_required" {
		t.Fatalf("SSO: %#v", got)
	}
}

func TestDeviceFlowPendingSlowdownAndRefresh(t *testing.T) {
	var calls int
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "" {
			t.Error("OAuth credentials must not be sent as Authorization headers")
		}
		if err := r.ParseForm(); err != nil {
			t.Fatal(err)
		}
		if r.URL.Path == "/login/device/code" {
			if r.Form.Get("client_id") != "Iv1.test" || r.Form.Get("scope") != "offline_access" {
				t.Fatalf("device form: %v", r.Form)
			}
			json.NewEncoder(w).Encode(map[string]any{"device_code": strings.Repeat("d", 40), "user_code": "ABCD-EFGH", "verification_uri": "https://github.com/login/device", "expires_in": 900, "interval": 5})
			return
		}
		if r.URL.Path == "/login/oauth/access_token" && r.Form.Get("grant_type") == "urn:ietf:params:oauth:grant-type:device_code" {
			calls++
			if calls == 1 {
				json.NewEncoder(w).Encode(map[string]any{"error": "slow_down", "interval": 10})
			} else {
				json.NewEncoder(w).Encode(map[string]any{"access_token": "ghu_fixture_access", "refresh_token": "ghr_fixture_refresh", "expires_in": 28800, "refresh_token_expires_in": 15552000})
			}
			return
		}
		if r.Form.Get("grant_type") == "refresh_token" {
			if r.Form.Get("client_secret") != "" || r.Form.Get("refresh_token") != "ghr_fixture_refresh" {
				t.Fatal("device-flow refresh must not send a client secret and must send the refresh token in the body")
			}
			json.NewEncoder(w).Encode(map[string]any{"access_token": "ghu_fixture_next", "refresh_token": "ghr_fixture_next", "expires_in": 28800, "refresh_token_expires_in": 15552000})
			return
		}
		http.NotFound(w, r)
	}))
	defer server.Close()
	client := &GitHubClient{HTTP: server.Client(), APIBase: server.URL, OAuthBase: server.URL, Timeout: time.Second}
	device, err := client.DeviceCode(context.Background(), "Iv1.test")
	if err != nil || device.UserCode != "ABCD-EFGH" {
		t.Fatalf("device: %#v %v", device, err)
	}
	if _, err := client.PollDevice(context.Background(), "Iv1.test", device.DeviceCode); err == nil || err.Code != "slow_down" {
		t.Fatalf("slowdown: %v", err)
	}
	pair, err := client.PollDevice(context.Background(), "Iv1.test", device.DeviceCode)
	if err != nil || pair.AccessToken != "ghu_fixture_access" || pair.ExpiresAt <= time.Now().Unix() {
		t.Fatalf("pair: %#v %v", pair, err)
	}
	pair, err = client.Refresh(context.Background(), "Iv1.test", "ghr_fixture_refresh")
	if err != nil || pair.AccessToken != "ghu_fixture_next" || pair.RefreshToken != "ghr_fixture_next" {
		t.Fatalf("refresh: %#v %v", pair, err)
	}
}

func TestSecretSealedBoxIsLibsodiumCompatible(t *testing.T) {
	public, private, err := box.GenerateKey(strings.NewReader(strings.Repeat("k", 32)))
	if err != nil {
		t.Fatal(err)
	}
	ciphertext, err := sealSecret([]byte("fixture-value"), base64.StdEncoding.EncodeToString(public[:]))
	if err != nil {
		t.Fatal(err)
	}
	decoded, err := base64.StdEncoding.DecodeString(ciphertext)
	if err != nil {
		t.Fatal(err)
	}
	plain, ok := box.OpenAnonymous(nil, decoded, public, private)
	if !ok || string(plain) != "fixture-value" {
		t.Fatalf("not interoperable: %q %v", plain, ok)
	}
	if _, err := sealSecret([]byte("fixture"), "bad"); err == nil {
		t.Fatal("invalid public key was accepted")
	}
}


func TestRevokeAppGrantUsesBasicAuthAndRequiresNoRedirect(t *testing.T) {
	const appID = "Iv1.fixture"
	const appSecret = "fixture-client-secret-value"
	const accessToken = "ghu_fixture_access_token"
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodDelete || r.URL.Path != "/applications/"+appID+"/grant" {
			t.Fatalf("unexpected revoke request: %s %s", r.Method, r.URL.Path)
		}
		user, pass, ok := r.BasicAuth()
		if !ok || user != appID || pass != appSecret {
			t.Fatalf("missing App Basic Auth: user=%q ok=%v", user, ok)
		}
		if r.Header.Get("Authorization") == "" || strings.HasPrefix(r.Header.Get("Authorization"), "Bearer ") {
			t.Fatal("revocation must use App Basic Auth, not a bearer header")
		}
		var payload map[string]string
		if err := json.NewDecoder(r.Body).Decode(&payload); err != nil || payload["access_token"] != accessToken {
			t.Fatalf("unexpected revocation payload: %#v %v", payload, err)
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	client := &GitHubClient{HTTP: server.Client(), APIBase: server.URL, Timeout: time.Second}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if failure := client.RevokeAppGrant(ctx, appID, appSecret, accessToken); failure != nil {
		t.Fatalf("revoke grant failed: %#v", failure)
	}
}

func TestRevokeAppGrantDoesNotFollowRedirectsOrReplay(t *testing.T) {
	requests := 0
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests++
		http.Redirect(w, r, "/redirected", http.StatusTemporaryRedirect)
	}))
	defer server.Close()
	client := &GitHubClient{HTTP: server.Client(), APIBase: server.URL, Timeout: time.Second}
	failure := client.RevokeAppGrant(context.Background(), "Iv1.fixture", "fixture-client-secret-value", "ghu_fixture_access_token")
	if failure == nil || failure.Code != "grant_revocation_failed" || requests != 1 {
		t.Fatalf("revoke followed/replayed a redirect: failure=%#v requests=%d", failure, requests)
	}
}

func TestGitHubURLAndProxySafety(t *testing.T) {
	for _, raw := range []string{"https://example.test:8443", "http://127.0.0.1:7890", ""} {
		if _, err := parseTrustedProxy(raw); err != nil {
			t.Fatalf("%s: %v", raw, err)
		}
	}
	for _, raw := range []string{"http://example.test", "https://user:pass@example.test", "file:///tmp/a"} {
		if _, err := parseTrustedProxy(raw); err == nil {
			t.Fatalf("unsafe proxy accepted: %s", raw)
		}
	}
	if _, err := url.Parse("https://github.com/login/device"); err != nil {
		t.Fatal(err)
	}
}

func TestGitHubAppTokenRequiresExplicitExpiries(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		json.NewEncoder(w).Encode(map[string]any{"access_token": "fixture-access", "refresh_token": "fixture-refresh"})
	}))
	defer server.Close()
	client := &GitHubClient{HTTP: server.Client(), OAuthBase: server.URL}
	pair, failure := client.PollDevice(context.Background(), "Iv1.test", strings.Repeat("d", 40))
	if failure != nil || pair.ExpiresAt != 0 || pair.RefreshExpiresAt != 0 {
		t.Fatalf("missing expiry was synthesized: %#v %#v", pair, failure)
	}
	if _, failure := client.Refresh(context.Background(), "Iv1.test", "fixture-refresh"); failure == nil || failure.Code != "github_app_expiring_tokens_required" {
		t.Fatalf("refresh accepted missing expiries: %#v", failure)
	}
}

func TestNewGitHubClientLoadsLegacyMultiPathConfig(t *testing.T) {
	t.Setenv("GT_PATHS_JSON", `[{"name":"direct","kind":"direct","priority":5,"probe_url":"https://api.github.com/"},{"name":"local-proxy","kind":"proxy","priority":10,"proxy_url":"http://127.0.0.1:7890","probe_url":"https://api.github.com/"}]`)
	client, err := newGitHubClient("", "", time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if client.paths == nil || len(client.paths.paths) != 2 {
		t.Fatalf("legacy multi-path configuration was not loaded: %#v", client.paths)
	}
	if client.paths.paths[0].cfg.Name != "local-proxy" {
		t.Fatalf("configured priority was not preserved: %+v", client.paths.paths)
	}
}

func TestNewGitHubClientAddsCurrentPathWithoutDiscardingLegacyPaths(t *testing.T) {
	t.Setenv("GT_PATHS_JSON", `[{"name":"fallback","kind":"direct","priority":1,"probe_url":"https://api.github.com/"}]`)
	client, err := newGitHubClient("http://127.0.0.1:7890", "", 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if client.paths == nil || len(client.paths.paths) != 2 || client.paths.paths[0].cfg.Name != "current-config" {
		t.Fatalf("current explicit proxy did not take priority while preserving legacy path: %#v", client.paths)
	}
}

func TestNewGitHubClientRejectsMalformedMultiPathConfig(t *testing.T) {
	t.Setenv("GT_PATHS_JSON", `[{"name":"direct","kind":"direct","name":"duplicate"}]`)
	if _, err := newGitHubClient("", "", time.Second); err == nil {
		t.Fatal("duplicate JSON keys must be rejected")
	}
}

func TestOAuthUsesConfiguredMultiPathTransport(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/login/device/code" {
			http.NotFound(w, r)
			return
		}
		json.NewEncoder(w).Encode(map[string]any{
			"device_code":      strings.Repeat("d", 40),
			"user_code":        "ABCD-EFGH",
			"verification_uri": githubVerificationURL,
			"expires_in":       900,
			"interval":         5,
		})
	}))
	defer server.Close()
	paths, err := newPathManager([]pathConfig{{Name: "oauth-test", Kind: "direct", ProbeURL: "https://api.github.com/"}})
	if err != nil {
		t.Fatal(err)
	}
	client := &GitHubClient{OAuthBase: server.URL, paths: paths, Timeout: time.Second}
	device, failure := client.DeviceCode(context.Background(), "Iv1.test")
	if failure != nil || device == nil || device.UserCode != "ABCD-EFGH" {
		t.Fatalf("Device Flow did not use configured path transport: %#v %#v", device, failure)
	}
	status := paths.Status()
	if len(status.Paths) != 1 || status.Paths[0].Successes != 1 || status.Paths[0].State != PathAvailable {
		t.Fatalf("OAuth transport result was not recorded: %+v", status)
	}
}

func TestPathManagerRejectsRemoteCleartextProxy(t *testing.T) {
	_, err := newPathManager([]pathConfig{{Name: "unsafe", Kind: "proxy", ProxyURL: "http://proxy.example:8080"}})
	if err == nil {
		t.Fatal("remote cleartext proxy must be rejected")
	}
}

func TestPathManagerAllowsLoopbackAuthenticatedProxyAndRedactsErrors(t *testing.T) {
	m, err := newPathManager([]pathConfig{{
		Name: "loopback", Kind: "proxy",
		ProxyURL: "http://proxy-user:proxy-secret@127.0.0.1:7890",
	}})
	if err != nil {
		t.Fatal(err)
	}
	m.Record("loopback", errors.New("proxy error at http://proxy-user:proxy-secret@127.0.0.1:7890"), time.Millisecond, 0)
	status := m.Status()
	if strings.Contains(status.Paths[0].LastError, "proxy-user") || strings.Contains(status.Paths[0].LastError, "proxy-secret") {
		t.Fatalf("proxy credentials leaked in last error: %+v", status.Paths[0])
	}
	if strings.Contains(status.Paths[0].Proxy, "proxy-user") || strings.Contains(status.Paths[0].Proxy, "proxy-secret") {
		t.Fatalf("proxy credentials leaked in proxy status: %+v", status.Paths[0])
	}
}
