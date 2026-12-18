// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode"
)

const legacyGitHubAPI = "https://api.github.com"
const legacyGitHubWeb = "https://github.com"

// legacyProvisionCommand is a deliberately narrow compatibility layer for the
// PR #21 executable name. It translates supported commands into the current
// durable zgz-gt-crypto queue; it never revives the removed runner/data plane.
func legacyProvisionCommand(args []string) error {
	if len(args) == 0 {
		return errors.New("usage: zgz-gt-provision <provision|device-start|device-poll|refresh|connectivity|version>")
	}
	switch args[0] {
	case "version":
		if len(args) != 1 {
			return errors.New("version takes no options")
		}
		fmt.Println("zgz-gt-provision compatibility shim (zgz-gt-crypto)")
		return nil
	case "connectivity":
		if len(args) != 1 {
			return errors.New("connectivity takes no options")
		}
		return githubCommand([]string{"connectivity"})
	case "device-start":
		return legacyDeviceStart(args[1:])
	case "device-poll":
		return legacyDevicePoll(args[1:])
	case "refresh":
		return legacyRefresh(args[1:])
	case "provision":
		return legacyProvision(args[1:])
	default:
		return errors.New("unknown legacy command")
	}
}

func legacyFlagSet(name string) *flag.FlagSet {
	fs := flag.NewFlagSet(name, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	return fs
}

func legacyNoPositionals(fs *flag.FlagSet) error {
	if fs.NArg() != 0 {
		return errors.New("unexpected positional arguments")
	}
	return nil
}

func legacySetEnv(name, value string) error {
	if strings.ContainsRune(value, 0) {
		return errors.New("invalid configuration value")
	}
	return os.Setenv(name, value)
}

func legacySetCommon(stateDir, tokenDir, repo, branch, visibility string, rotation bool) error {
	if !filepath.IsAbs(stateDir) || strings.Contains(stateDir, "..") ||
		!filepath.IsAbs(tokenDir) || strings.Contains(tokenDir, "..") {
		return errors.New("state and token directories must be absolute paths without dot-dot components")
	}
	for name, value := range map[string]string{
		"GT_PROVISION_ROOT":       stateDir,
		"GT_TOKEN_DIR":            tokenDir,
		"GT_PROVISION_REPO":       repo,
		"GT_PROVISION_BRANCH":     branch,
		"GT_PROVISION_VISIBILITY": visibility,
	} {
		if err := legacySetEnv(name, value); err != nil {
			return err
		}
	}
	rotationValue := "0"
	if rotation {
		rotationValue = "1"
	}
	return legacySetEnv("GT_PROVISION_ROTATE", rotationValue)
}

func legacyQueueJob(kind, label, branch string) error {
	if kind != "connect" && kind != "provision" {
		return errors.New("unsupported legacy queue operation")
	}
	cfg := configFromEnv()
	validator := &Provisioner{Config: cfg}
	if err := validator.validateConfig(); err != nil {
		return err
	}
	if kind == "connect" && !clientIDPattern.MatchString(cfg.ClientID) {
		return errors.New("GitHub App client ID is required")
	}
	store, err := newProvisionStore(cfg.Root)
	if err != nil {
		return errors.New("cannot prepare private provisioning state")
	}
	var existing *ProvisionJob
	if label != "" {
		existing, err = store.job(label)
		if err != nil {
			return errors.New("cannot inspect existing provisioning job")
		}
	}
	job, err := store.enqueue(label, kind, false)
	if err != nil {
		return err
	}
	if existing != nil && (existing.State == "queued" || existing.State == "running" || existing.State == "retry" || existing.State == "authorization_pending") {
		return printJSON(safeJob(*job))
	}
	job.RepoName = cfg.Repo
	job.TokenDir = cfg.TokenDir
	job.Branch = branch
	job.BranchConfigured = true
	job.Visibility = cfg.Visibility
	job.AutoProvisionConfigured = true
	job.AutoProvision = cfg.AutoProvision
	job.RotateConfigured = true
	job.Rotate = cfg.Rotate
	if kind == "connect" {
		// Store the public App client ID with the durable device-flow state so
		// a reboot or a later UCI edit cannot make polling use another client.
		job.DeviceClientID = cfg.ClientID
	}
	if err := store.saveJob(job); err != nil {
		return errors.New("cannot persist legacy provisioning options")
	}
	return printJSON(safeJob(*job))
}

func legacyValidateEndpoints(apiBase, githubBase string) error {
	if apiBase != legacyGitHubAPI || (githubBase != "" && githubBase != legacyGitHubWeb) {
		return errors.New("custom GitHub endpoints are not supported by the compatibility shim")
	}
	return nil
}

func legacyDeviceStart(args []string) error {
	fs := legacyFlagSet("device-start")
	label := fs.String("label", "", "account label")
	clientID := fs.String("client-id", "", "public GitHub App client ID")
	provider := fs.String("provider", "github_app_device_flow", "authentication provider")
	stateDir := fs.String("state-dir", "/etc/zirgozar/gt-provision", "persistent state directory")
	githubBase := fs.String("github-base", legacyGitHubWeb, "GitHub web base URL")
	apiBase := fs.String("api-base", legacyGitHubAPI, "GitHub API base URL")
	tokenDir := fs.String("token-dir", "/etc/zirgozar/gt-tokens", "private token directory")
	repo := fs.String("repo", "gh-tunnel", "managed repository name")
	branch := fs.String("branch", "", "target branch; empty follows the repository default")
	visibility := fs.String("visibility", "private", "repository visibility")
	workflow := fs.String("workflow", "", "legacy custom workflow path (unsupported)")
	rotator := fs.String("rotator", "", "legacy custom rotator path (unsupported)")
	enableRotation := fs.Bool("enable-rotation", false, "request optional rotation variable")
	verifyRun := fs.Bool("verify-run", true, "require managed workflow verification")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if err := legacyNoPositionals(fs); err != nil {
		return err
	}
	if *provider != "github_app_device_flow" {
		return errors.New("legacy OAuth App credentials are not converted; start a fresh GitHub App Device Flow authorization")
	}
	if strings.TrimSpace(*clientID) == "" {
		return errors.New("GitHub App client ID is required")
	}
	if err := legacyValidateEndpoints(*apiBase, *githubBase); err != nil {
		return err
	}
	if *workflow != "" || *rotator != "" {
		return errors.New("custom workflow and rotator files are not accepted; the packaged allowlisted files are managed by Zirgozar")
	}
	if !*verifyRun {
		return errors.New("workflow verification cannot be disabled by the compatibility shim")
	}
	if *visibility != "private" && *visibility != "public" {
		return errors.New("visibility must be private or public")
	}
	if !labelOrEmpty(*label) {
		return errors.New("invalid account label")
	}
	if err := legacySetCommon(*stateDir, *tokenDir, *repo, *branch, *visibility, *enableRotation); err != nil {
		return err
	}
	if err := legacySetEnv("GT_GITHUB_CLIENT_ID", *clientID); err != nil {
		return err
	}
	return legacyQueueJob("connect", *label, *branch)
}

// legacyPendingOAuthSecret and legacyPendingOAuthStatus model only the
// version-1 public/private files written by PR #21's device flow. These are
// imported only when the provider is explicitly GitHub App Device Flow.
type legacyPendingOAuthSecret struct {
	Version      int    `json:"version"`
	AuthProvider string `json:"auth_provider,omitempty"`
	Label        string `json:"label"`
	ClientID     string `json:"client_id"`
	DeviceCode   string `json:"device_code"`
	DeviceURL    string `json:"device_url"`
	TokenURL     string `json:"token_url"`
	APIBase      string `json:"api_base"`
	TokenDir     string `json:"token_dir"`
	Repo         string `json:"repo"`
	Branch       string `json:"branch"`
	Visibility   string `json:"visibility,omitempty"`
	Workflow     string `json:"workflow"`
	Rotator      string `json:"rotator"`
	StateDir     string `json:"state_dir"`
	EnableRotate bool   `json:"enable_rotation"`
	VerifyRun    bool   `json:"verify_run"`
	Interval     int64  `json:"interval"`
	ExpiresAt    int64  `json:"expires_at"`
}

type legacyPendingOAuthStatus struct {
	Version         int    `json:"version"`
	AuthProvider    string `json:"auth_provider,omitempty"`
	Label           string `json:"label"`
	Status          string `json:"status"`
	UserCode        string `json:"user_code,omitempty"`
	VerificationURI string `json:"verification_uri,omitempty"`
}

// legacyImportPendingDeviceFlow safely moves an uncompleted PR #21 Device
// Flow into the durable current worker queue. It preserves all legacy source
// state until the new job is atomically saved and read back. OAuth App grants,
// custom endpoints and custom workflow paths are never migrated.
func legacyImportPendingDeviceFlow(stateDir, label string) error {
	if !labelPattern.MatchString(label) || !filepath.IsAbs(stateDir) || strings.Contains(stateDir, "..") {
		return errors.New("invalid legacy pending authorization location")
	}
	store, err := newProvisionStore(stateDir)
	if err != nil {
		return errors.New("cannot prepare private provisioning state")
	}
	lock, err := store.lock(label)
	if err != nil {
		return errors.New("another operation is running for this account")
	}
	defer unlock(lock)

	if existing, err := store.job(label); err != nil {
		return errors.New("cannot inspect current provisioning job")
	} else if existing != nil {
		return nil
	}

	secretPath := filepath.Join(stateDir, "oauth-"+label+".secret.json")
	secretRaw, err := readPrivateFile(secretPath, 16*1024)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return errors.New("legacy pending authorization is not a private regular file")
	}
	defer wipe(secretRaw)
	if err := validateJSONNoDuplicateKeys(secretRaw); err != nil {
		return errors.New("legacy pending authorization contains invalid JSON")
	}
	var secret legacyPendingOAuthSecret
	if err := json.Unmarshal(secretRaw, &secret); err != nil {
		return errors.New("legacy pending authorization is malformed")
	}
	if secret.Version != 1 || secret.Label != label || secret.AuthProvider != "github_app_device_flow" {
		return errors.New("only an explicitly marked GitHub App Device Flow can be migrated; legacy OAuth App state is preserved")
	}
	if !clientIDPattern.MatchString(secret.ClientID) || len(secret.DeviceCode) < 16 ||
		len(secret.DeviceCode) > 4096 || strings.IndexFunc(secret.DeviceCode, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) }) >= 0 {
		return errors.New("legacy GitHub App device credentials are malformed")
	}
	if secret.DeviceURL != "https://github.com/login/device/code" ||
		secret.TokenURL != "https://github.com/login/oauth/access_token" ||
		secret.APIBase != legacyGitHubAPI {
		return errors.New("legacy pending authorization uses a custom endpoint and is not migrated")
	}
	if !filepath.IsAbs(secret.TokenDir) || strings.Contains(secret.TokenDir, "..") ||
		!filepath.IsAbs(secret.StateDir) || filepath.Clean(secret.StateDir) != filepath.Clean(stateDir) {
		return errors.New("legacy pending authorization contains unsafe state or token paths")
	}
	if secret.ExpiresAt <= time.Now().Unix() {
		return errors.New("legacy pending GitHub App device code has expired; source state was preserved")
	}
	interval := secret.Interval
	if interval < 1 {
		interval = 5
	}
	if interval > 60 {
		interval = 60
	}
	repo := secret.Repo
	if repo == "" {
		repo = "gh-tunnel"
	}
	if !repoPattern.MatchString(repo) || strings.EqualFold(repo, "zirgozar") ||
		(secret.Branch != "" && (!branchPattern.MatchString(secret.Branch) || strings.Contains(secret.Branch, "..") || strings.HasSuffix(secret.Branch, "/"))) {
		return errors.New("legacy pending authorization contains invalid repository settings")
	}
	visibility := secret.Visibility
	if visibility == "" {
		visibility = "private"
	}
	if visibility != "private" && visibility != "public" {
		return errors.New("legacy pending authorization contains invalid visibility")
	}
	if secret.Workflow != "" || secret.Rotator != "" || !secret.VerifyRun {
		return errors.New("legacy custom workflow/rotator or disabled verification cannot be migrated")
	}

	statusPath := filepath.Join(stateDir, "oauth-"+label+".json")
	statusInfo, err := os.Lstat(statusPath)
	if err != nil || !statusInfo.Mode().IsRegular() || statusInfo.Mode()&os.ModeSymlink != 0 || statusInfo.Size() > 8*1024 {
		return errors.New("legacy public authorization status is missing or unsafe")
	}
	statusRaw, err := os.ReadFile(statusPath)
	if err != nil || validateJSONNoDuplicateKeys(statusRaw) != nil {
		return errors.New("legacy public authorization status is unreadable or malformed")
	}
	var status legacyPendingOAuthStatus
	if err := json.Unmarshal(statusRaw, &status); err != nil ||
		status.Label != label || status.Status != "pending" ||
		status.AuthProvider != "github_app_device_flow" ||
		!userCodePattern.MatchString(status.UserCode) ||
		status.VerificationURI != "https://github.com/login/device" {
		return errors.New("legacy public authorization status does not match a pending GitHub App Device Flow")
	}

	job := &ProvisionJob{
		ID: jobID(), Label: label, Kind: "connect",
		State: "authorization_pending", Stage: "authorize_on_github",
		DeviceSecret: secret.DeviceCode, DeviceClientID: secret.ClientID,
		DeviceExpiresAt: secret.ExpiresAt, UserCode: status.UserCode,
		VerificationURL: status.VerificationURI, Interval: int(interval),
		NextAt:   time.Now().Unix() + interval,
		RepoName: repo, TokenDir: secret.TokenDir, Branch: secret.Branch,
		BranchConfigured: true, Visibility: visibility,
		AutoProvisionConfigured: true, AutoProvision: false,
		RotateConfigured: true, Rotate: secret.EnableRotate,
		LastAttempt: time.Now().Unix(),
	}
	if err := store.saveJob(job); err != nil {
		return errors.New("cannot persist migrated pending authorization")
	}
	migrated, err := store.job(label)
	if err != nil || migrated == nil || migrated.ID != job.ID ||
		migrated.DeviceSecret != secret.DeviceCode ||
		migrated.DeviceClientID != secret.ClientID ||
		migrated.State != "authorization_pending" {
		return errors.New("migrated authorization could not be verified; legacy source state was retained")
	}
	// The new durable job is verified. Now remove only the old private
	// device-code file; keep the public status file for display/audit.
	if _, err := checkPrivateRemoval(secretPath); err == nil {
		_ = removePrivateFile(secretPath)
	}
	return nil
}

func legacyDevicePoll(args []string) error {
	fs := legacyFlagSet("device-poll")
	stateDir := fs.String("state-dir", "/etc/zirgozar/gt-provision", "persistent state directory")
	tokenDir := fs.String("token-dir", "/etc/zirgozar/gt-tokens", "private token directory")
	label := fs.String("label", "", "account label")
	maxWait := fs.Int("max-wait", 0, "legacy blocking wait (unsupported)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if err := legacyNoPositionals(fs); err != nil {
		return err
	}
	if !labelPattern.MatchString(*label) {
		return errors.New("device-poll requires a valid account label to preserve account isolation")
	}
	if !filepath.IsAbs(*stateDir) || strings.Contains(*stateDir, "..") ||
		!filepath.IsAbs(*tokenDir) || strings.Contains(*tokenDir, "..") {
		return errors.New("state and token directories must be absolute paths without dot-dot components")
	}
	if *maxWait != 0 {
		return errors.New("blocking --max-wait is no longer supported; the persistent procd worker polls the account queue")
	}
	if err := legacyImportPendingDeviceFlow(*stateDir, *label); err != nil {
		return err
	}
	if err := legacySetEnv("GT_PROVISION_ROOT", *stateDir); err != nil {
		return err
	}
	if err := legacySetEnv("GT_TOKEN_DIR", *tokenDir); err != nil {
		return err
	}
	return githubCommand([]string{"poll", *label})
}

func legacyRefresh(args []string) error {
	fs := legacyFlagSet("refresh")
	label := fs.String("label", "", "account label")
	stateDir := fs.String("state-dir", "/etc/zirgozar/gt-provision", "persistent state directory")
	tokenDir := fs.String("token-dir", "/etc/zirgozar/gt-tokens", "private token directory")
	apiBase := fs.String("api-base", legacyGitHubAPI, "GitHub API base URL")
	clientID := fs.String("client-id", "", "public GitHub App client ID")
	tokenURL := fs.String("token-url", "", "legacy token URL override (unsupported)")
	force := fs.Bool("force", false, "force an early refresh (unsupported)")
	updateSecret := fs.Bool("update-secret", false, "legacy Actions secret synchronization (retired)")
	skew := fs.Int64("skew-seconds", 300, "legacy refresh skew")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if err := legacyNoPositionals(fs); err != nil {
		return err
	}
	if !labelPattern.MatchString(*label) {
		return errors.New("refresh requires a valid account label")
	}
	if !filepath.IsAbs(*stateDir) || strings.Contains(*stateDir, "..") ||
		!filepath.IsAbs(*tokenDir) || strings.Contains(*tokenDir, "..") {
		return errors.New("state and token directories must be absolute paths without dot-dot components")
	}
	if *updateSecret {
		return errors.New("GT_TOKENS_JSON refresh is retired; GitHub App credentials remain local and are never copied into Actions secrets")
	}
	if *force {
		return errors.New("forced early refresh is unsupported; the current worker refreshes expiring App credentials safely")
	}
	if *skew != 300 {
		return errors.New("custom refresh skew is unsupported by the current worker")
	}
	if err := legacyValidateEndpoints(*apiBase, legacyGitHubWeb); err != nil {
		return err
	}
	if *tokenURL != "" && *tokenURL != "https://github.com/login/oauth/access_token" {
		return errors.New("custom token endpoints are not supported")
	}
	if err := legacySetEnv("GT_PROVISION_ROOT", *stateDir); err != nil {
		return err
	}
	if err := legacySetEnv("GT_TOKEN_DIR", *tokenDir); err != nil {
		return err
	}
	if *clientID != "" {
		if err := legacySetEnv("GT_GITHUB_CLIENT_ID", *clientID); err != nil {
			return err
		}
	}
	return githubCommand([]string{"refresh", *label})
}

func legacyProvision(args []string) error {
	fs := legacyFlagSet("provision")
	label := fs.String("label", "", "account label")
	tokenFile := fs.String("token-file", "", "private mode-0600 token file")
	repo := fs.String("repo", "gh-tunnel", "managed repository name")
	branch := fs.String("branch", "", "target branch; empty follows the repository default")
	visibility := fs.String("visibility", "private", "repository visibility")
	stateDir := fs.String("state-dir", "/etc/zirgozar/gt-provision", "persistent state directory")
	tokenDir := fs.String("token-dir", "/etc/zirgozar/gt-tokens", "private token directory")
	stateFile := fs.String("state-file", "", "legacy state-file override (unsupported)")
	apiBase := fs.String("api-base", legacyGitHubAPI, "GitHub API base URL")
	enableRotation := fs.Bool("enable-rotation", false, "request optional rotation variable")
	verifyRun := fs.Bool("verify-run", true, "require managed workflow verification")
	verifyTimeout := fs.Int("verify-timeout", 90, "legacy verification timeout")
	workflow := fs.String("workflow", "", "legacy custom workflow path (unsupported)")
	rotator := fs.String("rotator", "", "legacy custom rotator path (unsupported)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if err := legacyNoPositionals(fs); err != nil {
		return err
	}
	if !labelPattern.MatchString(*label) || *tokenFile == "" {
		return errors.New("provision requires a valid label and --token-file")
	}
	if *stateFile != "" || *workflow != "" || *rotator != "" {
		return errors.New("custom state files, workflow files and rotator files are not supported; use the managed persistent store and packaged allowlist")
	}
	if *apiBase != legacyGitHubAPI {
		return errors.New("custom GitHub API endpoints are not supported")
	}
	if !*verifyRun {
		return errors.New("workflow verification cannot be disabled")
	}
	if *verifyTimeout != 90 {
		return errors.New("custom verification timeout is unsupported by the persistent worker")
	}
	if *visibility != "private" && *visibility != "public" {
		return errors.New("visibility must be private or public")
	}
	if err := legacySetCommon(*stateDir, *tokenDir, *repo, *branch, *visibility, *enableRotation); err != nil {
		return err
	}
	if err := legacyImportPAT(*stateDir, *tokenDir, *label, *tokenFile); err != nil {
		return err
	}
	return legacyQueueJob("provision", *label, *branch)
}

// legacyImportPAT copies only a validated private token file into the current
// token directory. The source is retained, and an existing destination is
// accepted only when it already contains the identical token.
func legacyImportPAT(stateDir, tokenDir, label, source string) error {
	if !filepath.IsAbs(source) {
		return errors.New("token source path must be absolute")
	}
	if !labelPattern.MatchString(label) {
		return errors.New("invalid account label")
	}
	store, err := newProvisionStore(stateDir)
	if err != nil {
		return errors.New("cannot prepare private provisioning state")
	}
	account, err := store.account(label)
	if err != nil {
		return errors.New("cannot read existing account state")
	}
	if account != nil && account.Kind != "pat" {
		return errors.New("refusing to replace an existing non-PAT account")
	}
	raw, err := readPrivateFile(source, 4096)
	if err != nil {
		return errors.New("token source must be an owner-controlled mode-0600 regular file")
	}
	defer wipe(raw)
	if len(raw) < 20 || len(raw) > 4096 || strings.ContainsAny(string(raw), "\r\n\t ") {
		return errors.New("token source has an invalid format")
	}
	if err := ensurePrivateDirectory(tokenDir); err != nil {
		return errors.New("token destination directory is not private")
	}
	destination := filepath.Join(tokenDir, label)
	info, statErr := os.Lstat(destination)
	if statErr == nil {
		if !info.Mode().IsRegular() || info.Mode()&os.ModeSymlink != 0 {
			return errors.New("refusing to replace an unsafe token destination")
		}
		existing, readErr := readPrivateFile(destination, 4096)
		if readErr != nil {
			return errors.New("existing token destination is unsafe")
		}
		same := bytes.Equal(existing, raw)
		wipe(existing)
		if !same {
			return errors.New("an existing token for this account differs; refusing to overwrite it")
		}
		return nil
	}
	if !os.IsNotExist(statErr) {
		return errors.New("cannot inspect token destination safely")
	}
	if err := createPrivateFile(destination, raw); err != nil {
		return errors.New("cannot create private token destination without overwriting existing data")
	}
	return nil
}

func labelOrEmpty(label string) bool {
	return label == "" || labelPattern.MatchString(label)
}
