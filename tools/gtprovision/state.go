// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// State is the public provisioning status written for LuCI. It never holds a
// token, a device code, a refresh token or a repository secret value.
type State struct {
	Version      int    `json:"version"`
	AuthProvider string `json:"auth_provider,omitempty"`
	Label        string `json:"label"`
	Status       string `json:"status"`
	// State is the explicit provisioning state machine value (for example
	// QUEUED, VERIFICATION_PASSED, PROVISIONED_UNVERIFIED or a failure state).
	// Status stays backward-compatible: ok, unverified, failed or running.
	State                         string `json:"state,omitempty"`
	Step                          string `json:"step"`
	RequiredPermission            string `json:"required_permission,omitempty"`
	AlternativePermission         string `json:"alternative_permission,omitempty"`
	CorrectiveAction              string `json:"corrective_action,omitempty"`
	Login                         string `json:"login,omitempty"`
	UserID                        int64  `json:"user_id,omitempty"`
	Repo                          string `json:"repo,omitempty"`
	RepoURL                       string `json:"repo_url,omitempty"`
	RepoOwner                     string `json:"repo_owner,omitempty"`
	RepoName                      string `json:"repo_name,omitempty"`
	Branch                        string `json:"branch,omitempty"`
	DefaultBranch                 string `json:"default_branch,omitempty"`
	Private                       *bool  `json:"private,omitempty"`
	Visibility                    string `json:"visibility,omitempty"`
	VisibilityMatched             bool   `json:"visibility_matched"`
	BranchInitialized             bool   `json:"branch_initialized"`
	RepoCreated                   bool   `json:"repo_created"`
	RepoReused                    bool   `json:"repo_reused"`
	WorkflowDeployed              bool   `json:"workflow_deployed"`
	WorkflowDefaultBranchVerified bool   `json:"workflow_default_branch_verified,omitempty"`
	HelperDeployed                bool   `json:"helper_deployed,omitempty"`
	WorkflowVisible               bool   `json:"workflow_visible"`
	SecretConfigured              bool   `json:"secret_configured"`
	VariableConfigured            bool   `json:"variable_configured"`
	VerificationRunID             int64  `json:"verification_run_id,omitempty"`
	VerificationConclusion        string `json:"verification_conclusion,omitempty"`
	DuplicateAccountLabel         string `json:"duplicate_account_label,omitempty"`
	ErrorCode                     string `json:"error_code,omitempty"`
	Error                         string `json:"error,omitempty"`
	Warning                       string `json:"warning,omitempty"`
	Attempts                      int    `json:"attempts,omitempty"`
	UpdatedAt                     int64  `json:"updated_at"`
}

// OAuthStatus is the public device-flow status written for LuCI. It never
// contains the device_code, the access token or a refresh token.
type OAuthStatus struct {
	Version               int    `json:"version"`
	AuthProvider          string `json:"auth_provider,omitempty"`
	Label                 string `json:"label"`
	Status                string `json:"status"`
	UserCode              string `json:"user_code,omitempty"`
	VerificationURI       string `json:"verification_uri,omitempty"`
	ExpiresIn             int64  `json:"expires_in,omitempty"`
	Interval              int64  `json:"interval,omitempty"`
	TokenExpiresAt        int64  `json:"token_expires_at,omitempty"`
	RefreshTokenExpiresAt int64  `json:"refresh_token_expires_at,omitempty"`
	Login                 string `json:"login,omitempty"`
	RepoURL               string `json:"repo_url,omitempty"`
	ErrorCode             string `json:"error_code,omitempty"`
	Error                 string `json:"error,omitempty"`
	UpdatedAt             int64  `json:"updated_at"`
}

// oauthSecret is the private device-flow state (mode 0600). The device code is
// a short-lived credential, so it is kept out of the public status file.
type oauthSecret struct {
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

var tokenPattern = regexp.MustCompile(`(gh[pousr]_[A-Za-z0-9_]{16,}|github_pat_[A-Za-z0-9_]{16,})`)

// redact removes credential-shaped values from any string that can reach a
// log, the state file or the web interface.
func redact(value, secret string) string {
	out := value
	if secret != "" {
		out = strings.ReplaceAll(out, secret, "***")
	}
	return tokenPattern.ReplaceAllString(out, "***")
}

func oneLine(value string) string {
	replacer := strings.NewReplacer("\r", " ", "\n", " ", "\t", " ")
	out := replacer.Replace(value)
	if len(out) > 512 {
		out = out[:512]
	}
	return out
}

// writeFileAtomic writes data to a temporary file in the same directory,
// fsyncs it, renames it over path and fsyncs the directory. A directory sync
// failure is reported: without it the rename is not proven durable.
func writeFileAtomic(path string, data []byte, mode os.FileMode) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	if fi, err := os.Lstat(dir); err != nil || !fi.IsDir() || fi.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("state directory is not a real directory")
	}
	if fi, err := os.Lstat(path); err == nil {
		if !fi.Mode().IsRegular() || fi.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("state file is not a regular file")
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".gt-tmp-*")
	if err != nil {
		return err
	}
	name := tmp.Name()
	cleanup := func() {
		_ = tmp.Close()
		_ = os.Remove(name)
	}
	if err := tmp.Chmod(mode); err != nil {
		cleanup()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		cleanup()
		return err
	}
	if err := tmp.Sync(); err != nil {
		cleanup()
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(name)
		return err
	}
	if err := os.Rename(name, path); err != nil {
		_ = os.Remove(name)
		return err
	}
	d, err := os.Open(dir)
	if err != nil {
		return fmt.Errorf("cannot open state directory for sync: %w", err)
	}
	syncErr := d.Sync()
	closeErr := d.Close()
	if syncErr != nil {
		return fmt.Errorf("cannot sync state directory: %w", syncErr)
	}
	if closeErr != nil {
		return fmt.Errorf("cannot close state directory: %w", closeErr)
	}
	return nil
}

func writeJSONAtomic(path string, v any, mode os.FileMode) error {
	raw, err := json.Marshal(v)
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	return writeFileAtomic(path, raw, mode)
}

// stateWriteHook is a test-only fault-injection point for durable state writes.
var stateWriteHook func(path string) error

func saveState(path string, st *State) error {
	if stateWriteHook != nil {
		if err := stateWriteHook(path); err != nil {
			return err
		}
	}
	if st.Version == 0 {
		st.Version = 1
	}
	st.UpdatedAt = time.Now().Unix()
	st.Error = oneLine(redact(st.Error, ""))
	st.Warning = oneLine(redact(st.Warning, ""))
	return writeJSONAtomic(path, st, 0o644)
}

// persistState saves a critical phase transition and fails closed. If the state
// cannot be made durable, the in-memory state is marked failed so a caller can
// never return success for a phase that was not stored.
func persistState(path string, st *State, step string) error {
	if err := saveState(path, st); err != nil {
		st.Status = "failed"
		st.State = StatePersistenceFailed
		st.Step = step
		st.ErrorCode = "state_persistence_failed"
		st.Error = "cannot persist provisioning state; retry is safe and reconciles existing GitHub state"
		st.RequiredPermission = ""
		st.AlternativePermission = ""
		st.CorrectiveAction = ""
		return err
	}
	return nil
}

func saveOAuthStatus(path string, st *OAuthStatus) error {
	if st.Version == 0 {
		st.Version = 1
	}
	st.UpdatedAt = time.Now().Unix()
	st.Error = oneLine(redact(st.Error, ""))
	return writeJSONAtomic(path, st, 0o644)
}

// errTokenExpired marks a stored token whose recorded expiry has passed. The
// account owner must authorize the account again; the router cannot refresh
// an expiring GitHub App token without the app client secret, and it never
// stores that secret.
var errTokenExpired = errors.New("the stored GitHub token expired; reauthorization required")

func readTokenFile(path string) (string, error) {
	// The versioned pair file is authoritative when present. It is one atomic
	// generation, so a crash between legacy mirror writes cannot expose an old
	// access token.
	if pair, err := readTokenPair(filepath.Dir(path), filepath.Base(path)); err == nil {
		if pair.ExpiresAt > 0 && time.Now().Unix() >= pair.ExpiresAt {
			return "", errTokenExpired
		}
		return pair.AccessToken, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return "", fmt.Errorf("%w: token pair is malformed or unreadable", errTokenExpired)
	}
	info, err := os.Lstat(path)
	if err != nil {
		return "", fmt.Errorf("token file is not readable: %w", err)
	}
	if !info.Mode().IsRegular() {
		return "", fmt.Errorf("token file must be a regular file")
	}
	if info.Mode().Perm()&0o077 != 0 {
		return "", fmt.Errorf("token file permissions are too broad (expected 0600)")
	}
	if info.Size() > 4096 {
		return "", fmt.Errorf("token file is larger than 4096 bytes")
	}
	// Optional expiry metadata stored beside the token after an expiring
	// token grant. A missing file means a non-expiring OAuth App token. An
	// existing file must be a private regular file with one valid timestamp;
	// a malformed, unreadable or symlinked expiry record is never ignored.
	expPath := path + ".expires"
	if expInfo, expErr := os.Lstat(expPath); expErr == nil {
		if !expInfo.Mode().IsRegular() || expInfo.Mode().Perm()&0o077 != 0 || expInfo.Size() > 64 {
			return "", fmt.Errorf("%w: token expiry metadata is not a private regular file", errTokenExpired)
		}
		expRaw, readErr := os.ReadFile(expPath)
		if readErr != nil {
			return "", fmt.Errorf("%w: token expiry metadata is not readable", errTokenExpired)
		}
		var expiresAt int64
		n, scanErr := fmt.Sscanf(strings.TrimSpace(string(expRaw)), "%d", &expiresAt)
		if scanErr != nil || n != 1 || expiresAt <= 0 || strings.TrimSpace(fmt.Sprintf("%d", expiresAt)) != strings.TrimSpace(string(expRaw)) {
			return "", fmt.Errorf("%w: token expiry metadata is malformed", errTokenExpired)
		}
		if time.Now().Unix() >= expiresAt {
			return "", errTokenExpired
		}
	} else if !errors.Is(expErr, os.ErrNotExist) {
		return "", fmt.Errorf("token expiry metadata is not readable: %w", expErr)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", fmt.Errorf("token file is not readable: %w", err)
	}
	token := strings.TrimSpace(string(raw))
	if !plausibleToken(token) {
		return "", fmt.Errorf("token format is not plausible")
	}
	return token, nil
}

var tokenChars = regexp.MustCompile(`^[A-Za-z0-9_.-]{20,}$`)

func plausibleToken(token string) bool {
	return len(token) <= 4096 && tokenChars.MatchString(token)
}
