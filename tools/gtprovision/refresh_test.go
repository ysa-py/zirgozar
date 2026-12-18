// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type rotatingTokenServer struct {
	mu             sync.Mutex
	currentRefresh string
	accessPrefix   string
	calls          int
	failWith       string
	failStatus     int
}

func (s *rotatingTokenServer) handler(w http.ResponseWriter, r *http.Request) {
	_ = r.ParseForm()
	s.mu.Lock()
	defer s.mu.Unlock()
	s.calls++
	if s.failStatus != 0 {
		writeGH(w, s.failStatus, map[string]string{"message": "temporary server failure"})
		return
	}
	if s.failWith != "" {
		writeGH(w, 200, map[string]string{"error": s.failWith, "error_description": "refresh grant rejected"})
		return
	}
	if r.Form.Get("client_id") != "Iv1.testclientid" || r.Form.Get("grant_type") != "refresh_token" || r.Form.Get("refresh_token") != s.currentRefresh {
		writeGH(w, 200, map[string]string{"error": "bad_refresh_token", "error_description": "refresh token is invalid or was already used"})
		return
	}
	nextRefresh := "unit-test-refresh-rotated-" + itoa(int64(s.calls)) + "-0123456789"
	nextAccess := s.accessPrefix + itoa(int64(s.calls)) + "-0123456789"
	s.currentRefresh = nextRefresh
	writeGH(w, 200, map[string]any{
		"access_token": nextAccess, "refresh_token": nextRefresh,
		"expires_in": 28800, "refresh_token_expires_in": 15897600,
		"token_type": "bearer", "scope": "repo workflow offline_access",
	})
}

func TestRefreshRotatesTokenAndPersistsBothExpiries(t *testing.T) {
	srv := &rotatingTokenServer{currentRefresh: "unit-test-refresh-initial-0123456789", accessPrefix: "unit-test-access-rotated-"}
	tokenSrv := httptest.NewServer(http.HandlerFunc(srv.handler))
	defer tokenSrv.Close()
	dir := t.TempDir()
	tokenDir := filepath.Join(dir, "tokens")
	stateDir := filepath.Join(dir, "state")
	now := time.Unix(1_800_000_000, 0)
	if err := storeOAuthTokenPairMeta(tokenDir, "alpha", "unit-test-access-initial-0123456789",
		"unit-test-refresh-initial-0123456789", now.Unix()-10, now.Unix()+100000,
		tokenPairMeta{ClientID: "Iv1.testclientid", TokenURL: tokenSrv.URL, APIBase: tokenSrv.URL}); err != nil {
		t.Fatal(err)
	}
	opts := tokenRefreshOptions{Label: "alpha", TokenDir: tokenDir, StateDir: stateDir,
		APIBase: tokenSrv.URL, Now: func() time.Time { return now }}
	st, err := runTokenRefresh(opts)
	if err != nil || st.Status != "ok" || st.Generation != 2 {
		t.Fatalf("refresh failed: %+v (%v)", st, err)
	}
	pair, err := readTokenPair(tokenDir, "alpha")
	if err != nil {
		t.Fatal(err)
	}
	if pair.AccessToken != "unit-test-access-rotated-1-0123456789" || pair.RefreshToken != "unit-test-refresh-rotated-1-0123456789" {
		t.Fatalf("pair was not rotated: %+v", pair)
	}
	if pair.ExpiresAt != now.Unix()+28800 || pair.RefreshExpiresAt != now.Unix()+15897600 {
		t.Fatalf("both expiries must be recorded: %+v", pair)
	}
	for name, want := range map[string]string{
		"alpha":                 pair.AccessToken,
		"alpha.refresh":         pair.RefreshToken,
		"alpha.expires":         itoa(pair.ExpiresAt) + "\n",
		"alpha.refresh.expires": itoa(pair.RefreshExpiresAt) + "\n",
	} {
		raw, err := os.ReadFile(filepath.Join(tokenDir, name))
		if err != nil || string(raw) != want {
			t.Fatalf("%s mirror mismatch: %q, %v", name, raw, err)
		}
	}
	// The old refresh token is spent. A second forced refresh must rotate the
	// replacement and generation again.
	now = now.Add(20 * time.Second)
	opts.Force = true
	st2, err := runTokenRefresh(tokenRefreshOptions{Label: "alpha", TokenDir: tokenDir, StateDir: stateDir,
		APIBase: tokenSrv.URL, Force: true, Now: func() time.Time { return now }})
	if err != nil || st2.Generation != 3 {
		t.Fatalf("second refresh failed: %+v (%v)", st2, err)
	}
	if srv.calls != 2 {
		t.Fatalf("expected two exchange calls, got %d", srv.calls)
	}
	// Replaying the first (spent) refresh token must be rejected by the server.
	_, replayBody, replayErr := formRequest(tokenSrv.Client(), tokenSrv.URL, map[string][]string{
		"client_id": {"Iv1.testclientid"}, "grant_type": {"refresh_token"},
		"refresh_token": {"unit-test-refresh-initial-0123456789"},
	})
	if replayErr != nil || !strings.Contains(string(replayBody), `"error":"bad_refresh_token"`) {
		t.Fatalf("spent refresh token replay must be rejected: %s (%v)", replayBody, replayErr)
	}
}

func TestRefreshTemporaryNetworkFailureIsRetryableNotReauth(t *testing.T) {
	srv := &rotatingTokenServer{currentRefresh: "unit-test-refresh-initial-0123456789", accessPrefix: "unit-test-access-rotated-", failStatus: 500}
	tokenSrv := httptest.NewServer(http.HandlerFunc(srv.handler))
	defer tokenSrv.Close()
	dir := t.TempDir()
	tokenDir := filepath.Join(dir, "tokens")
	stateDir := filepath.Join(dir, "state")
	if err := storeOAuthTokenPairMeta(tokenDir, "alpha", "unit-test-access-initial-0123456789",
		"unit-test-refresh-initial-0123456789", time.Now().Unix()-10, time.Now().Unix()+100000,
		tokenPairMeta{ClientID: "Iv1.testclientid", TokenURL: tokenSrv.URL}); err != nil {
		t.Fatal(err)
	}
	st, err := runTokenRefresh(tokenRefreshOptions{Label: "alpha", TokenDir: tokenDir, StateDir: stateDir, APIBase: tokenSrv.URL})
	if err == nil || errors.Is(err, errReauthRequired) || st.Status != "failed" || st.ErrorCode != "github_unavailable" {
		t.Fatalf("temporary failure must be retryable, not reauth: %+v (%v)", st, err)
	}
	if _, statErr := os.Stat(filepath.Join(tokenDir, "alpha.pair")); statErr != nil {
		t.Fatal("pair must remain stored for a retryable failure")
	}
	j, jerr := readRefreshJournal(tokenDir, "alpha")
	if jerr != nil || j.State != "retry" {
		t.Fatalf("expected retry journal, got %+v (%v)", j, jerr)
	}
	srv.failStatus = 0
	st2, err2 := runTokenRefresh(tokenRefreshOptions{Label: "alpha", TokenDir: tokenDir, StateDir: stateDir, APIBase: tokenSrv.URL})
	if err2 != nil || st2.Status != "ok" || st2.Generation != 2 {
		t.Fatalf("retry after temporary outage should succeed: %+v (%v)", st2, err2)
	}
}

func TestRefreshInvalidGrantClearsPairAndRequiresReauth(t *testing.T) {
	srv := &rotatingTokenServer{failWith: "bad_refresh_token", accessPrefix: "unused-"}
	tokenSrv := httptest.NewServer(http.HandlerFunc(srv.handler))
	defer tokenSrv.Close()
	dir := t.TempDir()
	tokenDir := filepath.Join(dir, "tokens")
	stateDir := filepath.Join(dir, "state")
	if err := storeOAuthTokenPairMeta(tokenDir, "alpha", "unit-test-access-initial-0123456789",
		"unit-test-refresh-initial-0123456789", time.Now().Unix()-10, time.Now().Unix()+100000,
		tokenPairMeta{ClientID: "Iv1.testclientid", TokenURL: tokenSrv.URL}); err != nil {
		t.Fatal(err)
	}
	st, err := runTokenRefresh(tokenRefreshOptions{Label: "alpha", TokenDir: tokenDir, StateDir: stateDir, APIBase: tokenSrv.URL})
	if !errors.Is(err, errReauthRequired) || st.Status != "reauth_required" || st.ErrorCode != "bad_refresh_token" {
		t.Fatalf("invalid grant must require reauthorization: %+v (%v)", st, err)
	}
	if _, statErr := os.Stat(filepath.Join(tokenDir, "alpha.pair")); !os.IsNotExist(statErr) {
		t.Fatal("unusable pair must be removed after invalid_grant")
	}
	raw, _ := os.ReadFile(refreshStatusPath(tokenRefreshOptions{Label: "alpha", TokenDir: tokenDir, StateDir: stateDir}))
	if strings.Contains(string(raw), "unit-test-access") || strings.Contains(string(raw), "unit-test-refresh") {
		t.Fatalf("public refresh status leaked token material: %s", raw)
	}
	// A second attempt fails closed without another network call.
	before := srv.calls
	st2, err2 := runTokenRefresh(tokenRefreshOptions{Label: "alpha", TokenDir: tokenDir, StateDir: stateDir, APIBase: tokenSrv.URL})
	if !errors.Is(err2, errReauthRequired) || st2.Status != "reauth_required" || srv.calls != before {
		t.Fatalf("reauth_required must remain terminal: %+v (%v)", st2, err2)
	}
}

func TestRefreshCrashJournalAndExpiredRefreshTokenRequireReauth(t *testing.T) {
	dir := t.TempDir()
	tokenDir := filepath.Join(dir, "tokens")
	stateDir := filepath.Join(dir, "state")
	if err := storeOAuthTokenPairMeta(tokenDir, "alpha", "unit-test-access-initial-0123456789",
		"unit-test-refresh-initial-0123456789", time.Now().Unix()-10, time.Now().Unix()+100000, tokenPairMeta{}); err != nil {
		t.Fatal(err)
	}
	// Simulate a crash after the journal recorded generation 2 but before the
	// new pair was stored.
	if err := writeRefreshJournal(tokenDir, "alpha", "rotating", 2); err != nil {
		t.Fatal(err)
	}
	st, err := runTokenRefresh(tokenRefreshOptions{Label: "alpha", TokenDir: tokenDir, StateDir: stateDir})
	if !errors.Is(err, errReauthRequired) || st.Status != "reauth_required" {
		t.Fatalf("interrupted rotation must require reauth: %+v (%v)", st, err)
	}
	if _, statErr := os.Stat(filepath.Join(tokenDir, "alpha.pair")); !os.IsNotExist(statErr) {
		t.Fatal("old pair must not remain usable after an interrupted rotation")
	}

	dir2 := t.TempDir()
	tokenDir2 := filepath.Join(dir2, "tokens")
	stateDir2 := filepath.Join(dir2, "state")
	if err := storeOAuthTokenPairMeta(tokenDir2, "alpha", "unit-test-access-initial-0123456789",
		"unit-test-refresh-initial-0123456789", time.Now().Unix()-10, time.Now().Unix()-1, tokenPairMeta{}); err != nil {
		t.Fatal(err)
	}
	st2, err2 := runTokenRefresh(tokenRefreshOptions{Label: "alpha", TokenDir: tokenDir2, StateDir: stateDir2})
	if !errors.Is(err2, errReauthRequired) || st2.ErrorCode != "refresh_token_expired" {
		t.Fatalf("expired refresh token must require reauth: %+v (%v)", st2, err2)
	}
}

func TestRefreshRejectsSymlinkedPair(t *testing.T) {
	dir := t.TempDir()
	tokenDir := filepath.Join(dir, "tokens")
	_ = os.MkdirAll(tokenDir, 0o700)
	target := filepath.Join(dir, "other")
	_ = os.WriteFile(target, []byte("0123456789012345678901234567890123456789"), 0o600)
	if err := os.Symlink(target, filepath.Join(tokenDir, "alpha.pair")); err != nil {
		t.Fatal(err)
	}
	st, err := runTokenRefresh(tokenRefreshOptions{Label: "alpha", TokenDir: tokenDir})
	if err == nil || st == nil || st.Status != "reauth_required" {
		t.Fatalf("symlinked token pair must fail closed: %+v (%v)", st, err)
	}
}

func TestProvisionAutoRefreshesExpiredStoredPair(t *testing.T) {
	fake := newFakeGitHub(t)
	fake.token = "unit-test-access-rotated-auto-1-0123456789"
	apiSrv := httptest.NewServer(http.HandlerFunc(fake.handler))
	defer apiSrv.Close()
	srv := &rotatingTokenServer{currentRefresh: "unit-test-refresh-auto-0123456789", accessPrefix: "unit-test-access-rotated-auto-"}
	tokenSrv := httptest.NewServer(http.HandlerFunc(srv.handler))
	defer tokenSrv.Close()
	dir := t.TempDir()
	tokenDir := filepath.Join(dir, "tokens")
	stateDir := filepath.Join(dir, "state")
	tokenFile := filepath.Join(tokenDir, "alpha")
	if err := storeOAuthTokenPairMeta(tokenDir, "alpha", "unit-test-access-old-expired-0123456789",
		"unit-test-refresh-auto-0123456789", time.Now().Unix()-60, time.Now().Unix()+100000,
		tokenPairMeta{ClientID: "Iv1.testclientid", TokenURL: tokenSrv.URL, APIBase: apiSrv.URL}); err != nil {
		t.Fatal(err)
	}
	workflow, rotator := writeTempSource(t, dir)
	st, err := runProvision(provisionOptions{
		Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: "main",
		Workflow: workflow, Rotator: rotator, StateDir: stateDir, APIBase: apiSrv.URL,
		VerifyRun: false,
	})
	if err != nil || st.State != StateUnverified {
		t.Fatalf("provision should refresh an expired pair and continue: %+v (%v)", st, err)
	}
	pair, err := readTokenPair(tokenDir, "alpha")
	if err != nil || pair.Generation != 2 {
		t.Fatalf("expected refreshed generation 2: %+v (%v)", pair, err)
	}
	if pair.AccessToken != fake.token {
		t.Fatalf("provision did not use the refreshed access token")
	}
	if srv.calls != 1 {
		t.Fatalf("expected one refresh exchange, got %d", srv.calls)
	}
}

func TestProvisionVerificationRejectsEmptyEventAndPreExistingRun(t *testing.T) {
	// Empty event must never pass the event comparison.
	_, st, err, _ := setupProvision(t, func(f *fakeGitHub) {
		f.runEventEmpty = true
	}, true, 400*time.Millisecond)
	if err == nil || st.State != StateVerificationTimed || st.VerificationRunID != 0 {
		t.Fatalf("empty event run must not verify: %+v (%v)", st, err)
	}
	// Wrong event must be rejected.
	_, st2, err2, _ := setupProvision(t, func(f *fakeGitHub) {
		f.runEvent = "push"
	}, true, 400*time.Millisecond)
	if err2 == nil || st2.State != StateVerificationTimed {
		t.Fatalf("wrong event run must not verify: %+v (%v)", st2, err2)
	}
	// A run that already existed before dispatch, even with matching branch,
	// commit, event, title and success, must not count for this operation.
	oldRun := func() map[string]any {
		return map[string]any{
			"id": int64(8000), "status": "completed", "conclusion": "success",
			"created_at":  time.Now().UTC().Format(time.RFC3339),
			"head_branch": "main", "head_sha": "sha-main", "event": "workflow_dispatch",
			"display_title": "GitHub Tunnel rotation [old-operation]",
		}
	}
	_, st3, err3, _ := setupProvision(t, func(f *fakeGitHub) {
		f.existingRuns = []map[string]any{oldRun()}
		f.hideDispatchedRun = true
	}, true, 400*time.Millisecond)
	if err3 == nil || st3.State != StateVerificationTimed || st3.VerificationRunID != 0 {
		t.Fatalf("pre-existing run must not verify this operation: %+v (%v)", st3, err3)
	}
	// A fresh run is accepted and carries a unique operation ID in dispatch inputs.
	fake, st4, err4, _ := setupProvision(t, func(f *fakeGitHub) {
		f.existingRuns = []map[string]any{oldRun()}
	}, true, 3*time.Second)
	if err4 != nil || st4.State != StateVerificationPassed || st4.VerificationRunID != 9001 {
		t.Fatalf("fresh run should verify despite older run: %+v (%v)", st4, err4)
	}
	op := fake.dispatchInputs["operation_id"]
	if len(op) != 32 {
		t.Fatalf("expected 32-hex operation ID, got %q", op)
	}
	raw, _ := json.Marshal(fake.dispatchInputs)
	if strings.Contains(string(raw), fake.token) {
		t.Fatal("dispatch inputs leaked a token")
	}
}
