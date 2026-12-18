// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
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
		!job.BranchConfigured || job.Branch != "" || job.Visibility != "private" || !job.RotateConfigured || job.Rotate {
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
		job.Visibility != "private" || !job.RotateConfigured || job.Rotate {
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
		AccessToken: "gho_fixture_access_token_0123456789",
		RefreshToken: "ghr_fixture_refresh_token_0123456789",
		ExpiresAt: now + 3600, RefreshExpiresAt: now + 7200,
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
