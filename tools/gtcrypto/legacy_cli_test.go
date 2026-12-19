// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func clearLegacyGitHubEnvironment(t *testing.T) {
	t.Helper()
	for _, name := range []string{
		"GT_PROVISION_ROOT", "GT_TOKEN_DIR", "GT_PROVISION_SOURCE",
		"GT_GITHUB_CLIENT_ID", "GT_PROVISION_AUTO", "GT_PROVISION_REPO",
		"GT_PROVISION_BRANCH", "GT_PROVISION_VISIBILITY", "GT_PROVISION_PRIVATE",
		"GT_PROVISION_ROTATE", "GT_GITHUB_PROXY", "GT_GITHUB_INTERFACE",
		"GT_GITHUB_TIMEOUT", "GT_PATHS_JSON",
	} {
		t.Setenv(name, "")
	}
}

func TestLegacyDeviceStartQueuesCurrentDeviceFlowWithoutTokenOutput(t *testing.T) {
	clearLegacyGitHubEnvironment(t)
	t.Setenv("GT_PROVISION_AUTO", "1")
	root := filepath.Join(t.TempDir(), "state")
	tokenDir := filepath.Join(t.TempDir(), "tokens")
	err := legacyProvisionCommand([]string{
		"device-start", "--label", "alpha", "--client-id", "Iv1.fixture",
		"--provider", "github_app_device_flow", "--state-dir", root,
		"--token-dir", tokenDir,
	})
	if err != nil {
		t.Fatal(err)
	}
	store, err := newProvisionStore(root)
	if err != nil {
		t.Fatal(err)
	}
	job, err := store.job("alpha")
	if err != nil || job == nil {
		t.Fatalf("queued job missing: %#v %v", job, err)
	}
	if job.Kind != "connect" || job.State != "queued" {
		t.Fatalf("legacy command did not enqueue a Device Flow job: %#v", job)
	}
	if job.DeviceClientID != "Iv1.fixture" || job.RepoName != "gh-tunnel" || job.TokenDir != tokenDir ||
		!job.BranchConfigured || job.Branch != "" || job.Visibility != "private" ||
		!job.AutoProvisionConfigured || !job.AutoProvision || !job.RotateConfigured || job.Rotate {
		t.Fatalf("legacy options were not persisted for the worker: %#v", job)
	}
}

func TestLegacyDeviceStartRefusesLegacyOAuthAppConversion(t *testing.T) {
	clearLegacyGitHubEnvironment(t)
	err := legacyProvisionCommand([]string{
		"device-start", "--label", "alpha", "--client-id", "Iv1.fixture",
		"--provider", "legacy_oauth_app",
	})
	if err == nil || !strings.Contains(err.Error(), "fresh GitHub App Device Flow") {
		t.Fatalf("expected explicit legacy OAuth refusal, got %v", err)
	}
}

func TestLegacyProvisionImportsPrivatePATAndPreservesSource(t *testing.T) {
	clearLegacyGitHubEnvironment(t)
	root := filepath.Join(t.TempDir(), "state")
	tokenDir := filepath.Join(t.TempDir(), "tokens")
	if err := os.Mkdir(tokenDir, 0700); err != nil {
		t.Fatal(err)
	}
	source := filepath.Join(t.TempDir(), "old-token")
	token := []byte("ghp_fixture_token_value_0123456789abcdef")
	if err := os.WriteFile(source, token, 0600); err != nil {
		t.Fatal(err)
	}

	err := legacyProvisionCommand([]string{
		"provision", "--label", "alpha", "--token-file", source,
		"--state-dir", root, "--token-dir", tokenDir,
		"--repo", "gh-tunnel", "--visibility", "private",
	})
	if err != nil {
		t.Fatal(err)
	}

	sourceData, err := os.ReadFile(source)
	if err != nil || string(sourceData) != string(token) {
		t.Fatalf("source token file was not preserved: %v", err)
	}
	destination := filepath.Join(tokenDir, "alpha")
	destData, err := readPrivateFile(destination, 4096)
	if err != nil || string(destData) != string(token) {
		t.Fatalf("private destination missing or changed: %v", err)
	}
	wipe(destData)
	info, err := os.Stat(destination)
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatalf("token destination mode is not 0600: %v %v", info, err)
	}
	store, err := newProvisionStore(root)
	if err != nil {
		t.Fatal(err)
	}
	job, err := store.job("alpha")
	if err != nil || job == nil || job.Kind != "provision" {
		t.Fatalf("provision job was not queued: %#v %v", job, err)
	}
	if job.RepoName != "gh-tunnel" || job.TokenDir != tokenDir || !job.BranchConfigured || job.Branch != "" ||
		job.Visibility != "private" || !job.AutoProvisionConfigured || job.AutoProvision ||
		!job.RotateConfigured || job.Rotate {
		t.Fatalf("provision options were not persisted for the worker: %#v", job)
	}
}

func TestLegacyProvisionNeverOverwritesDifferentAccountToken(t *testing.T) {
	clearLegacyGitHubEnvironment(t)
	root := filepath.Join(t.TempDir(), "state")
	tokenDir := filepath.Join(t.TempDir(), "tokens")
	if err := os.Mkdir(tokenDir, 0700); err != nil {
		t.Fatal(err)
	}
	source := filepath.Join(t.TempDir(), "source-token")
	if err := os.WriteFile(source, []byte("ghp_source_token_0123456789abcdef"), 0600); err != nil {
		t.Fatal(err)
	}
	destination := filepath.Join(tokenDir, "alpha")
	existing := []byte("ghp_existing_token_0123456789abcdef")
	if err := os.WriteFile(destination, existing, 0600); err != nil {
		t.Fatal(err)
	}

	err := legacyImportPAT(root, tokenDir, "alpha", source)
	if err == nil || !strings.Contains(err.Error(), "refusing to overwrite") {
		t.Fatalf("expected collision refusal, got %v", err)
	}
	actual, err := os.ReadFile(destination)
	if err != nil || string(actual) != string(existing) {
		t.Fatalf("existing token changed after refused import: %v", err)
	}
}

func TestLegacyRefreshRefusesActionsSecretSynchronization(t *testing.T) {
	err := legacyProvisionCommand([]string{
		"refresh", "--label", "alpha", "--update-secret",
	})
	if err == nil || !strings.Contains(err.Error(), "never copied into Actions secrets") {
		t.Fatalf("expected explicit secret-sync refusal, got %v", err)
	}
}

func TestLegacyRefreshUsesScopedLocalAppState(t *testing.T) {
	clearLegacyGitHubEnvironment(t)
	root := filepath.Join(t.TempDir(), "state")
	tokenDir := filepath.Join(t.TempDir(), "tokens")
	store, err := newProvisionStore(root)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now().Unix()
	account := &Account{
		Label: "alpha", Kind: "app", ID: 42, Login: "fixture",
		AccessToken:  "gho_fixture_access_token_0123456789",
		RefreshToken: "ghr_fixture_refresh_token_0123456789",
		ExpiresAt:    now + 3600, RefreshExpiresAt: now + 7200,
	}
	if err := store.saveAccount(account); err != nil {
		t.Fatal(err)
	}

	err = legacyProvisionCommand([]string{
		"refresh", "--label", "alpha", "--state-dir", root,
		"--token-dir", tokenDir,
	})
	if err != nil {
		t.Fatal(err)
	}
	mirror, err := readPrivateFile(filepath.Join(tokenDir, "alpha"), 4096)
	if err != nil || string(mirror) != account.AccessToken {
		t.Fatalf("expected local token mirror after safe refresh check: %v", err)
	}
	wipe(mirror)
}

func TestLegacyPATImportRequiresAbsoluteSourcePath(t *testing.T) {
	root := filepath.Join(t.TempDir(), "state")
	tokenDir := filepath.Join(t.TempDir(), "tokens")
	err := legacyImportPAT(root, tokenDir, "alpha", "relative-token")
	if err == nil || !strings.Contains(err.Error(), "must be absolute") {
		t.Fatalf("expected relative token path rejection, got %v", err)
	}
}

func writeLegacyPendingDeviceFixture(t *testing.T, root, label, provider, workflow string) string {
	t.Helper()
	tokenDir := filepath.Join(t.TempDir(), "tokens")
	secret := legacyPendingOAuthSecret{
		Version: 1, AuthProvider: provider, Label: label,
		ClientID: "Iv1.fixture", DeviceCode: "device_code_fixture_0123456789abcdef",
		DeviceURL: "https://github.com/login/device/code",
		TokenURL:  "https://github.com/login/oauth/access_token",
		APIBase:   legacyGitHubAPI, TokenDir: tokenDir,
		Repo: "gh-tunnel", Branch: "stable", Visibility: "private",
		Workflow: workflow, StateDir: root, VerifyRun: true,
		Interval: 5, ExpiresAt: time.Now().Add(10 * time.Minute).Unix(),
	}
	raw, err := json.Marshal(secret)
	if err != nil {
		t.Fatal(err)
	}
	secretPath := filepath.Join(root, "oauth-"+label+".secret.json")
	if err := os.WriteFile(secretPath, raw, 0600); err != nil {
		t.Fatal(err)
	}
	status := legacyPendingOAuthStatus{
		Version: 1, AuthProvider: provider, Label: label, Status: "pending",
		UserCode: "ABCD-EFGH", VerificationURI: "https://github.com/login/device",
	}
	statusRaw, err := json.Marshal(status)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "oauth-"+label+".json"), statusRaw, 0644); err != nil {
		t.Fatal(err)
	}
	return secretPath
}

func TestLegacyDevicePollMigratesPendingGitHubAppStateAfterVerification(t *testing.T) {
	root := t.TempDir()
	secretPath := writeLegacyPendingDeviceFixture(t, root, "alpha", "github_app_device_flow", "")
	if err := legacyImportPendingDeviceFlow(root, "alpha"); err != nil {
		t.Fatal(err)
	}
	store, err := newProvisionStore(root)
	if err != nil {
		t.Fatal(err)
	}
	job, err := store.job("alpha")
	if err != nil || job == nil {
		t.Fatalf("migrated job is missing: %#v %v", job, err)
	}
	if job.Kind != "connect" || job.State != "authorization_pending" ||
		job.Stage != "authorize_on_github" ||
		job.DeviceSecret != "device_code_fixture_0123456789abcdef" ||
		job.DeviceClientID != "Iv1.fixture" ||
		job.UserCode != "ABCD-EFGH" ||
		job.VerificationURL != "https://github.com/login/device" ||
		job.RepoName != "gh-tunnel" || job.Branch != "stable" ||
		job.TokenDir == "" || job.Visibility != "private" ||
		!job.AutoProvisionConfigured || job.AutoProvision {
		t.Fatalf("legacy pending state was not faithfully migrated: %#v", job)
	}
	if _, err := os.Lstat(secretPath); !os.IsNotExist(err) {
		t.Fatalf("private legacy device-code file should be removed only after verified migration: %v", err)
	}
	if _, err := os.Stat(filepath.Join(root, "oauth-alpha.json")); err != nil {
		t.Fatalf("public status file should remain available: %v", err)
	}
}

func TestLegacyDevicePollRefusesOAuthAppPendingStateAndPreservesSource(t *testing.T) {
	root := t.TempDir()
	secretPath := writeLegacyPendingDeviceFixture(t, root, "alpha", "legacy_oauth_app", "")
	err := legacyImportPendingDeviceFlow(root, "alpha")
	if err == nil || !strings.Contains(err.Error(), "only an explicitly marked GitHub App") {
		t.Fatalf("expected legacy OAuth App refusal, got %v", err)
	}
	if _, statErr := os.Stat(secretPath); statErr != nil {
		t.Fatalf("legacy OAuth source state was changed or removed: %v", statErr)
	}
	store, storeErr := newProvisionStore(root)
	if storeErr != nil {
		t.Fatal(storeErr)
	}
	job, jobErr := store.job("alpha")
	if jobErr != nil || job != nil {
		t.Fatalf("refused OAuth App state must not create a current job: %#v %v", job, jobErr)
	}
}

func TestLegacyDevicePollRefusesCustomWorkflowAndPreservesSource(t *testing.T) {
	root := t.TempDir()
	secretPath := writeLegacyPendingDeviceFixture(t, root, "alpha", "github_app_device_flow", "/tmp/custom.yml")
	err := legacyImportPendingDeviceFlow(root, "alpha")
	if err == nil || !strings.Contains(err.Error(), "custom workflow/rotator") {
		t.Fatalf("expected custom workflow refusal, got %v", err)
	}
	if _, statErr := os.Stat(secretPath); statErr != nil {
		t.Fatalf("source device state was removed after refused migration: %v", statErr)
	}
}

func TestLegacyDevicePollRefusesMalformedDeviceCodeWithoutDeletingSource(t *testing.T) {
	root := t.TempDir()
	secretPath := writeLegacyPendingDeviceFixture(t, root, "alpha", "github_app_device_flow", "")
	raw, err := os.ReadFile(secretPath)
	if err != nil {
		t.Fatal(err)
	}
	var secret legacyPendingOAuthSecret
	if err := json.Unmarshal(raw, &secret); err != nil {
		t.Fatal(err)
	}
	secret.DeviceCode = "device_code_with\ncontrol"
	raw, err = json.Marshal(secret)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(secretPath, raw, 0600); err != nil {
		t.Fatal(err)
	}
	err = legacyImportPendingDeviceFlow(root, "alpha")
	if err == nil || !strings.Contains(err.Error(), "device credentials are malformed") {
		t.Fatalf("expected malformed device-code refusal, got %v", err)
	}
	if _, statErr := os.Stat(secretPath); statErr != nil {
		t.Fatalf("malformed source state should remain available for recovery: %v", statErr)
	}
}

func TestLegacyDevicePollRefusesExpiredPendingCodeWithoutDeletingSource(t *testing.T) {
	root := t.TempDir()
	secretPath := writeLegacyPendingDeviceFixture(t, root, "alpha", "github_app_device_flow", "")
	raw, err := os.ReadFile(secretPath)
	if err != nil {
		t.Fatal(err)
	}
	var secret legacyPendingOAuthSecret
	if err := json.Unmarshal(raw, &secret); err != nil {
		t.Fatal(err)
	}
	secret.ExpiresAt = time.Now().Add(-time.Minute).Unix()
	raw, err = json.Marshal(secret)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(secretPath, raw, 0600); err != nil {
		t.Fatal(err)
	}
	err = legacyImportPendingDeviceFlow(root, "alpha")
	if err == nil || !strings.Contains(err.Error(), "has expired") {
		t.Fatalf("expected expired code refusal, got %v", err)
	}
	if _, statErr := os.Stat(secretPath); statErr != nil {
		t.Fatalf("expired source state should remain available for inspection: %v", statErr)
	}
}
