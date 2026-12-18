// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"context"
	"encoding/json"
	"errors"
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

func TestPermissionPreflightUsesLeastPrivilegeRepositoryCreation(t *testing.T) {
	p := permissionPreflight("repository", AuthProviderGitHubApp)
	if !strings.Contains(p.RequiredPermission, "Repository creation: write") {
		t.Fatalf("repository creation must prefer Repository creation write: %+v", p)
	}
	if !strings.Contains(p.AlternativePermission, "Administration: write") {
		t.Fatalf("Administration write must remain an explicit alternative: %+v", p)
	}
	if !strings.Contains(p.MetadataPermission, "Metadata: read") {
		t.Fatalf("Metadata read must be identified separately: %+v", p)
	}
	if !strings.Contains(p.RequiredPermission, "GitHub App permission") || p.Granted == "" || !p.SafeRetry {
		t.Fatalf("GitHub App preflight is incomplete: %+v", p)
	}
	if strings.Contains(p.RequiredPermission, "Administration") {
		t.Fatalf("preflight must not demand Administration as the only permission: %+v", p)
	}
	legacy := permissionPreflight("repository", AuthProviderLegacy)
	if strings.Contains(legacy.RequiredPermission, "GitHub App permission") {
		t.Fatalf("legacy OAuth guidance must not claim GitHub App permissions: %+v", legacy)
	}
	ae := apiFailure("repository", http.StatusForbidden, []byte(`{"message":"Resource not accessible by integration"}`))
	if ae.Code != "missing_permission_repository_creation" ||
		!strings.Contains(ae.Message, "Repository creation: write") ||
		!strings.Contains(ae.Message, "Administration: write") {
		t.Fatalf("permission failure message is incomplete: %+v", ae)
	}
	if strings.Contains(ae.Message, "unit-test-alpha") {
		t.Fatal("permission failure leaked credential material")
	}
	rate := apiFailure("repository", http.StatusForbidden, []byte(`{"message":"API rate limit exceeded"}`))
	if rate.Code != "github_rate_limited" {
		t.Fatalf("rate limit must not be mislabeled as permission failure: %+v", rate)
	}
}

func runProvisionScenario(t *testing.T, mutate func(*fakeGitHub), branch, visibility string, prior *State) (*fakeGitHub, *State, error, string, string) {
	t.Helper()
	fake := newFakeGitHub(t)
	if mutate != nil {
		mutate(fake)
	}
	server := httptest.NewServer(http.HandlerFunc(fake.handler))
	t.Cleanup(server.Close)
	dir := t.TempDir()
	tokenFile := filepath.Join(dir, "tokens", "alpha")
	if err := os.MkdirAll(filepath.Dir(tokenFile), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(tokenFile, []byte(fake.token), 0o600); err != nil {
		t.Fatal(err)
	}
	workflow, rotator := writeTempSource(t, dir)
	stateDir := filepath.Join(dir, "run")
	if prior != nil {
		if err := os.MkdirAll(stateDir, 0o700); err != nil {
			t.Fatal(err)
		}
		raw, _ := json.Marshal(prior)
		if err := os.WriteFile(filepath.Join(stateDir, "provision-alpha.json"), raw, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	opts := provisionOptions{
		Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: branch, Visibility: visibility,
		Workflow: workflow, Rotator: rotator, StateDir: stateDir, APIBase: server.URL, VerifyRun: false,
	}
	st, err := runProvision(opts)
	return fake, st, err, stateDir, server.URL
}

func TestProvisionNewRepositoryCreatesConfiguredCustomBranchFromDefault(t *testing.T) {
	fake, st, err, _, _ := runProvisionScenario(t, func(f *fakeGitHub) {
		f.repoBranch = "main"
		f.branchHeadSHA = "default-commit-sha"
	}, "release/gt", "", nil)
	if err != nil {
		t.Fatalf("custom branch provisioning failed: %v (%+v)", err, st)
	}
	if fake.branches["release/gt"] != "default-commit-sha" {
		t.Fatalf("custom branch was not created from verified default commit: %+v", fake.branches)
	}
	if st.Branch != "release/gt" || !st.BranchInitialized || !st.RepoCreated || st.Visibility != "private" || !st.VisibilityMatched {
		t.Fatalf("unexpected state: %+v", st)
	}
}

func TestProvisionExistingRepositoryMissingBranchFails(t *testing.T) {
	fake, st, err, _, _ := runProvisionScenario(t, func(f *fakeGitHub) {
		f.repoExists = true
		f.repoBranch = "main"
		f.repoPrivate = true
	}, "feature/missing", "", nil)
	if err == nil || st.ErrorCode != "branch_not_found" {
		t.Fatalf("existing repository missing branch must fail: err=%v state=%+v", err, st)
	}
	if _, ok := fake.branches["feature/missing"]; ok {
		t.Fatal("existing repository must not receive an unsolicited branch")
	}
}

func TestProvisionReconcilesPriorCreatedRepositoryBranchInitialization(t *testing.T) {
	fake, st, err, _, _ := runProvisionScenario(t, func(f *fakeGitHub) {
		f.repoExists = true
		f.repoBranch = "main"
		f.repoPrivate = true
		f.branchHeadSHA = "default-commit-sha"
	}, "release/gt", "", &State{
		Version: 1, Label: "alpha", UserID: 424242, Login: "acct-alpha",
		Repo: "acct-alpha/gh-tunnel", RepoCreated: true, Status: "failed", State: StateRecoveryRequired,
	})
	if err != nil {
		t.Fatalf("recovery of interrupted branch initialization failed: %v (%+v)", err, st)
	}
	if fake.branches["release/gt"] != "default-commit-sha" || !st.BranchInitialized {
		t.Fatalf("custom branch was not reconciled: %+v state=%+v", fake.branches, st)
	}
}

func TestProvisionBranchInitializationDeniedReportsPermissionFailure(t *testing.T) {
	_, st, err, _, _ := runProvisionScenario(t, func(f *fakeGitHub) {
		f.repoBranch = "main"
		f.branchCreateDeny = true
	}, "release/gt", "", nil)
	if err == nil || st.ErrorCode != "branch_permission_denied" {
		t.Fatalf("branch creation denial must fail safely: err=%v state=%+v", err, st)
	}
}

func TestProvisionVisibilityPolicyPrivateDefaultAndPublicOptIn(t *testing.T) {
	// Default remains private and records actual visibility.
	_, st, err, _, _ := runProvisionScenario(t, nil, "main", "", nil)
	if err != nil || st.Visibility != "private" || !st.VisibilityMatched || st.Private == nil || !*st.Private {
		t.Fatalf("default visibility must be private: err=%v state=%+v", err, st)
	}
	// Public is only used when explicitly selected.
	fakePub, stPub, err := func() (*fakeGitHub, *State, error) {
		f, s, e, _, _ := runProvisionScenario(t, nil, "main", "public", nil)
		return f, s, e
	}()
	if err != nil || !fakePub.repoVisibilitySet || fakePub.repoPrivate || stPub.Visibility != "public" || !stPub.VisibilityMatched {
		t.Fatalf("explicit public provisioning failed: err=%v state=%+v fakePrivate=%v", err, stPub, fakePub.repoPrivate)
	}
	// Existing visibility mismatch fails without changing the repository.
	_, mismatch, err, _, _ := runProvisionScenario(t, func(f *fakeGitHub) {
		f.repoExists = true
		f.repoBranch = "main"
		f.repoPrivate = false
	}, "main", "private", nil)
	if err == nil || mismatch.ErrorCode != "visibility_mismatch" {
		t.Fatalf("existing public repo must not satisfy private policy: err=%v state=%+v", err, mismatch)
	}
	_, invalid, err, _, _ := runProvisionScenario(t, nil, "main", "internal", nil)
	if err == nil || invalid.ErrorCode != "invalid_visibility" {
		t.Fatalf("invalid visibility must fail: err=%v state=%+v", err, invalid)
	}
}

func TestProvisionStatePersistenceFailureNeverReportsSuccess(t *testing.T) {
	fake := newFakeGitHub(t)
	server := httptest.NewServer(http.HandlerFunc(fake.handler))
	defer server.Close()
	dir := t.TempDir()
	tokenFile := filepath.Join(dir, "tokens", "alpha")
	_ = os.MkdirAll(filepath.Dir(tokenFile), 0o700)
	_ = os.WriteFile(tokenFile, []byte(fake.token), 0o600)
	workflow, rotator := writeTempSource(t, dir)
	stateDir := filepath.Join(dir, "run")
	opts := provisionOptions{
		Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: "main",
		Workflow: workflow, Rotator: rotator, StateDir: stateDir, APIBase: server.URL, VerifyRun: false,
	}
	stateWriteHook = func(path string) error {
		raw, _ := os.ReadFile(path)
		if strings.Contains(string(raw), `"state":"WORKFLOW_ACTIVE"`) {
			return errors.New("injected disk full")
		}
		return nil
	}
	t.Cleanup(func() { stateWriteHook = nil })
	st, err := runProvision(opts)
	stateWriteHook = nil
	if err == nil || st.Status != "failed" || st.State != StatePersistenceFailed || st.ErrorCode != "state_persistence_failed" {
		t.Fatalf("state persistence failure must fail closed: err=%v state=%+v", err, st)
	}
	raw, _ := os.ReadFile(filepath.Join(stateDir, "provision-alpha.json"))
	if strings.Contains(string(raw), `"status":"ok"`) || strings.Contains(string(raw), `"state":"PROVISIONED_UNVERIFIED"`) {
		t.Fatalf("durable state must not claim success after failed write: %s", raw)
	}
	// A retry reconciles the existing repository and succeeds idempotently.
	st2, err := runProvision(opts)
	if err != nil || st2.Status != "unverified" || fake.repoCreates != 1 {
		t.Fatalf("retry after persistence failure must reconcile safely: err=%v state=%+v creates=%d", err, st2, fake.repoCreates)
	}
}

func TestProvisionRejectsSymlinkedStateTarget(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "target.json")
	link := filepath.Join(dir, "provision-alpha.json")
	_ = os.WriteFile(target, []byte("keep\n"), 0o600)
	if err := os.Symlink(target, link); err != nil {
		t.Skip("symlink not supported")
	}
	st := &State{Label: "alpha", Status: "ok"}
	if err := saveState(link, st); err == nil {
		t.Fatal("state write through a symlink must be rejected")
	}
	if raw, _ := os.ReadFile(target); string(raw) != "keep\n" {
		t.Fatalf("symlink target was modified: %q", raw)
	}
}

func TestProvisionRepositorySecretContainsOnlyOwnAccount(t *testing.T) {
	fake, st, err, stateDir, _ := runProvisionScenario(t, func(f *fakeGitHub) {
		f.repoBranch = "main"
	}, "main", "private", nil)
	if err != nil {
		t.Fatalf("provision failed: %v (%+v)", err, st)
	}
	// Another account token exists in the same token directory, but the
	// repository secret must contain only this repository's own account.
	otherToken := "unit-test-bravo-credential-9876543210"
	if err := os.WriteFile(filepath.Join(filepath.Dir(stateDir), "tokens", "bravo"), []byte(otherToken), 0o600); err != nil {
		t.Fatal(err)
	}
	secret := fake.secrets["GT_TOKENS_JSON"]
	var got map[string]string
	if err := json.Unmarshal([]byte(secret), &got); err != nil {
		t.Fatalf("secret is not a JSON map: %v", err)
	}
	if len(got) != 1 || got["alpha"] != fake.token {
		t.Fatalf("repository secret must contain only its own account: %v", got)
	}
	if strings.Contains(secret, "bravo") || strings.Contains(secret, otherToken) {
		t.Fatal("another account leaked into this repository secret")
	}
	if strings.Contains(secret, "refresh") {
		t.Fatal("refresh token material must never be stored in the repository secret")
	}
}
