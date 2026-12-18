// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// Two distinct GitHub authorization models share the device grant. A GitHub
// App uses only `offline_access` (permissions come from the App registration);
// a legacy OAuth App uses the traditional scopes. They are never relabeled as
// each other.
const (
	AuthProviderGitHubApp = "github_app_device_flow"
	AuthProviderLegacy    = "legacy_oauth_app"
)

const deviceScopeLegacy = "repo workflow offline_access"
const deviceScopeGitHubApp = "offline_access"

type deviceStartOptions struct {
	Provider   string
	Label      string
	ClientID   string
	StateDir   string
	GitHubURL  string
	APIBase    string
	TokenDir   string
	Repo       string
	Branch     string
	Visibility string
	Workflow   string
	Rotator    string
	Enable     bool
	VerifyRun  bool
}

func oauthPublicPath(stateDir, label string) string {
	return filepath.Join(stateDir, "oauth-"+label+".json")
}

func oauthSecretPath(stateDir, label string) string {
	return filepath.Join(stateDir, "oauth-"+label+".secret.json")
}

func normalizeAuthProvider(p string) (string, error) {
	switch strings.TrimSpace(p) {
	case "", AuthProviderGitHubApp:
		return AuthProviderGitHubApp, nil
	case AuthProviderLegacy:
		return AuthProviderLegacy, nil
	default:
		return "", fmt.Errorf("unsupported authentication provider")
	}
}

func validClientID(id string) bool {
	if id == "" || len(id) > 100 {
		return false
	}
	for _, r := range id {
		if !(r >= 'A' && r <= 'Z' || r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '_' || r == '-' || r == '.') {
			return false
		}
	}
	return true
}

func runDeviceStart(opts deviceStartOptions) (*OAuthStatus, error) {
	if !validLabel(opts.Label) {
		return nil, fmt.Errorf("invalid account label")
	}
	provider, providerErr := normalizeAuthProvider(opts.Provider)
	if providerErr != nil {
		return nil, providerErr
	}
	if !validClientID(opts.ClientID) {
		if provider == AuthProviderGitHubApp {
			return nil, fmt.Errorf("the GitHub App client ID is missing or not valid")
		}
		return nil, fmt.Errorf("the OAuth App client ID is missing or not valid")
	}
	if opts.StateDir == "" {
		return nil, fmt.Errorf("state directory is required")
	}
	githubBase := strings.TrimRight(opts.GitHubURL, "/")
	if githubBase == "" {
		githubBase = "https://github.com"
	}
	apiBase := strings.TrimRight(opts.APIBase, "/")
	if apiBase == "" {
		apiBase = "https://api.github.com"
	}
	tokenDir := opts.TokenDir
	if tokenDir == "" {
		tokenDir = "/etc/zirgozar/gt-tokens"
	}
	if opts.Repo == "" {
		opts.Repo = "gh-tunnel"
	}
	if !validRepo(opts.Repo) {
		return nil, fmt.Errorf("invalid target repository name")
	}
	if !validBranch(opts.Branch) {
		return nil, fmt.Errorf("invalid target branch")
	}
	if opts.Visibility == "" {
		opts.Visibility = "private"
	}
	if opts.Visibility != "private" && opts.Visibility != "public" {
		return nil, fmt.Errorf("repository visibility must be private or public")
	}
	publicPath := oauthPublicPath(opts.StateDir, opts.Label)
	status := &OAuthStatus{Label: opts.Label, Status: "starting", AuthProvider: provider}

	deviceURL := githubBase + "/login/device/code"
	tokenURL := githubBase + "/login/oauth/access_token"
	paths, pathErr := pathManagerFromEnv()
	if pathErr != nil {
		status.Status = "failed"
		status.ErrorCode = "connectivity_config_invalid"
		status.Error = "GT_PATHS_JSON is invalid; no request was sent"
		_ = saveOAuthStatus(publicPath, status)
		return status, pathErr
	}
	scope := deviceScopeGitHubApp
	if provider == AuthProviderLegacy {
		scope = deviceScopeLegacy
	}
	code, body, err := doFormRequest(paths, nil, deviceURL, url.Values{
		"client_id": {opts.ClientID},
		"scope":     {scope},
	}, 2)
	if err != nil {
		c, msg := classifyTransport(err)
		status.Status = "failed"
		status.ErrorCode = c
		status.Error = msg
		_ = saveOAuthStatus(publicPath, status)
		return status, err
	}
	var device struct {
		DeviceCode              string `json:"device_code"`
		UserCode                string `json:"user_code"`
		VerificationURI         string `json:"verification_uri"`
		VerificationURIComplete string `json:"verification_uri_complete"`
		ExpiresIn               int64  `json:"expires_in"`
		Interval                int64  `json:"interval"`
		Error                   string `json:"error"`
		ErrorDescription        string `json:"error_description"`
	}
	if json.Unmarshal(body, &device) != nil || device.DeviceCode == "" || device.UserCode == "" {
		msg := oneLine(redact(decodeMessage(body), ""))
		if code != 200 && device.ErrorDescription != "" {
			msg = oneLine(redact(device.ErrorDescription, ""))
		}
		status.Status = "failed"
		status.ErrorCode = "device_start_failed"
		status.Error = fmt.Sprintf("GitHub refused the device-code request: %s", msg)
		_ = saveOAuthStatus(publicPath, status)
		return status, fmt.Errorf("device code request failed")
	}
	verifyURI := device.VerificationURI
	if verifyURI == "" {
		verifyURI = githubBase + "/login/device"
	}
	interval := device.Interval
	if interval <= 0 {
		interval = 5
	}
	if device.ExpiresIn <= 0 {
		device.ExpiresIn = 900
	}
	secret := &oauthSecret{
		Version:      1,
		AuthProvider: provider,
		Label:        opts.Label,
		ClientID:     opts.ClientID,
		DeviceCode:   device.DeviceCode,
		DeviceURL:    deviceURL,
		TokenURL:     tokenURL,
		APIBase:      apiBase,
		TokenDir:     tokenDir,
		Repo:         opts.Repo,
		Branch:       opts.Branch,
		Visibility:   opts.Visibility,
		Workflow:     opts.Workflow,
		Rotator:      opts.Rotator,
		StateDir:     opts.StateDir,
		EnableRotate: opts.Enable,
		VerifyRun:    opts.VerifyRun,
		Interval:     interval,
		ExpiresAt:    time.Now().Unix() + device.ExpiresIn,
	}
	if err := writeJSONAtomic(oauthSecretPath(opts.StateDir, opts.Label), secret, 0o600); err != nil {
		status.Status = "failed"
		status.ErrorCode = "state_write_failed"
		status.Error = "cannot store the pending authorization state"
		_ = saveOAuthStatus(publicPath, status)
		return status, err
	}
	status.Status = "pending"
	status.AuthProvider = provider
	status.UserCode = device.UserCode
	status.VerificationURI = verifyURI
	status.ExpiresIn = device.ExpiresIn
	status.Interval = interval
	_ = saveOAuthStatus(publicPath, status)
	return status, nil
}

type devicePollOptions struct {
	StateDir string
	Label    string
	// Test hooks: slower/faster polling; zero keeps the server-provided interval.
	MaxWait time.Duration
}

func runDevicePoll(opts devicePollOptions) (*OAuthStatus, error) {
	if !validLabel(opts.Label) {
		return nil, fmt.Errorf("invalid account label")
	}
	publicPath := oauthPublicPath(opts.StateDir, opts.Label)
	secretPath := oauthSecretPath(opts.StateDir, opts.Label)
	raw, err := os.ReadFile(secretPath)
	if err != nil {
		return nil, fmt.Errorf("no pending authorization for this label")
	}
	var secret oauthSecret
	if err := json.Unmarshal(raw, &secret); err != nil || secret.DeviceCode == "" || secret.ClientID == "" {
		return nil, fmt.Errorf("the pending authorization state is corrupt")
	}
	// Pending OAuth App secrets written before the provider field existed are
	// legacy accounts; they are not silently reinterpreted as GitHub Apps.
	provider := secret.AuthProvider
	if provider == "" {
		provider = AuthProviderLegacy
	}
	provider, providerErr := normalizeAuthProvider(provider)
	if providerErr != nil {
		return nil, fmt.Errorf("the pending authorization provider is not supported")
	}
	secret.AuthProvider = provider
	// Visibility is persisted with the pending authorization so a reboot or
	// service restart between Connect and approval keeps the administrator's
	// choice. Older pending files default to the safe private policy.
	if secret.Visibility == "" {
		secret.Visibility = "private"
	}
	if secret.Visibility != "private" && secret.Visibility != "public" {
		status := &OAuthStatus{Label: opts.Label, Status: "failed", AuthProvider: provider,
			ErrorCode: "invalid_visibility", Error: "the pending authorization has an invalid repository visibility policy"}
		_ = saveOAuthStatus(publicPath, status)
		return status, fmt.Errorf("invalid pending visibility policy")
	}
	status := &OAuthStatus{Label: opts.Label, Status: "pending", AuthProvider: provider}
	if existing, err := os.ReadFile(publicPath); err == nil {
		var prev OAuthStatus
		if json.Unmarshal(existing, &prev) == nil {
			status.UserCode = prev.UserCode
			status.VerificationURI = prev.VerificationURI
			status.ExpiresIn = prev.ExpiresIn
			status.Interval = prev.Interval
		}
	}
	paths, pathErr := pathManagerFromEnv()
	if pathErr != nil {
		status.Status = "failed"
		status.ErrorCode = "connectivity_config_invalid"
		status.Error = "GT_PATHS_JSON is invalid; no request was sent"
		_ = saveOAuthStatus(publicPath, status)
		return status, pathErr
	}
	interval := secret.Interval
	if interval <= 0 {
		interval = 5
	}
	started := time.Now()
	for {
		if time.Now().Unix() >= secret.ExpiresAt {
			status.Status = "expired"
			status.ErrorCode = "expired_token"
			status.Error = "the device code expired before the account owner approved it; start again"
			_ = saveOAuthStatus(publicPath, status)
			_ = os.Remove(secretPath)
			return status, fmt.Errorf("expired")
		}
		if opts.MaxWait > 0 && time.Since(started) > opts.MaxWait {
			status.Status = "expired"
			status.ErrorCode = "poll_window_elapsed"
			status.Error = "the poll window elapsed before authorization"
			_ = saveOAuthStatus(publicPath, status)
			return status, fmt.Errorf("poll window elapsed")
		}
		code, body, err := doFormRequest(paths, nil, secret.TokenURL, url.Values{
			"client_id":   {secret.ClientID},
			"device_code": {secret.DeviceCode},
			"grant_type":  {"urn:ietf:params:oauth:grant-type:device_code"},
		}, 1)
		if err != nil {
			c, msg := classifyTransport(err)
			// A network failure is not an authorization failure: keep the
			// pending state and try again until the code expires.
			status.Status = "pending"
			status.ErrorCode = c
			status.Error = msg
			_ = saveOAuthStatus(publicPath, status)
			time.Sleep(time.Duration(interval) * time.Second)
			continue
		}
		var tokenResp struct {
			AccessToken           string `json:"access_token"`
			TokenType             string `json:"token_type"`
			Scope                 string `json:"scope"`
			RefreshToken          string `json:"refresh_token"`
			ExpiresIn             int64  `json:"expires_in"`
			RefreshTokenExpiresIn int64  `json:"refresh_token_expires_in"`
			Error                 string `json:"error"`
			ErrorDescription      string `json:"error_description"`
			Interval              int64  `json:"interval"`
		}
		parseErr := json.Unmarshal(body, &tokenResp)
		if parseErr != nil {
			status.Status = "pending"
			status.ErrorCode = "github_api_error"
			status.Error = fmt.Sprintf("GitHub returned an unexpected token response (HTTP %d)", code)
			_ = saveOAuthStatus(publicPath, status)
			time.Sleep(time.Duration(interval) * time.Second)
			continue
		}
		if tokenResp.AccessToken != "" && plausibleToken(tokenResp.AccessToken) {
			status.Error = ""
			status.ErrorCode = ""
			var expiresAt int64
			if tokenResp.ExpiresIn > 0 {
				expiresAt = time.Now().Unix() + tokenResp.ExpiresIn
				status.TokenExpiresAt = expiresAt
			}
			refresh := ""
			if tokenResp.RefreshToken != "" && plausibleToken(tokenResp.RefreshToken) {
				refresh = tokenResp.RefreshToken
			}
			var refreshExpiresAt int64
			if tokenResp.RefreshTokenExpiresIn > 0 {
				refreshExpiresAt = time.Now().Unix() + tokenResp.RefreshTokenExpiresIn
				status.RefreshTokenExpiresAt = refreshExpiresAt
			}
			if err := storeOAuthTokenPairMeta(secret.TokenDir, opts.Label, tokenResp.AccessToken, refresh, expiresAt, refreshExpiresAt, tokenPairMeta{
				AuthProvider: secret.AuthProvider, ClientID: secret.ClientID, TokenURL: secret.TokenURL, APIBase: secret.APIBase,
			}); err != nil {
				status.Status = "failed"
				status.ErrorCode = "token_store_failed"
				status.Error = "the access token could not be stored securely"
				_ = saveOAuthStatus(publicPath, status)
				return status, err
			}
			status.Status = "authorized"
			status.AuthProvider = secret.AuthProvider
			// A fresh authorization clears any old reauthorization marker.
			_ = os.Remove(journalPath(secret.TokenDir, opts.Label))
			_ = os.Remove(filepath.Join(secret.StateDir, "token-"+opts.Label+".json"))
			_ = saveOAuthStatus(publicPath, status)
			// Remove the device code now that it has been exchanged.
			secret.DeviceCode = ""
			_ = writeJSONAtomic(secretPath, &secret, 0o600)
			_ = os.Remove(secretPath)

			// Automatic provisioning in the same worker, if configured.
			if secret.Repo != "" && secret.Workflow != "" && secret.Rotator != "" {
				provisionOpts := provisionOptions{
					Label:          opts.Label,
					TokenFile:      filepath.Join(secret.TokenDir, opts.Label),
					Repo:           secret.Repo,
					Branch:         secret.Branch,
					Visibility:     secret.Visibility,
					Workflow:       secret.Workflow,
					Rotator:        secret.Rotator,
					StateDir:       secret.StateDir,
					APIBase:        secret.APIBase,
					EnableRotation: secret.EnableRotate,
					VerifyRun:      secret.VerifyRun,
				}
				st, provErr := runProvision(provisionOpts)
				if provErr != nil {
					status.Status = "failed"
					status.ErrorCode = st.ErrorCode
					status.Error = st.Error
					status.Login = st.Login
					_ = saveOAuthStatus(publicPath, status)
					return status, provErr
				}
				status.Status = st.Status
				status.Login = st.Login
				status.RepoURL = st.RepoURL
				status.ErrorCode = st.ErrorCode
				status.Error = st.Error
				_ = saveOAuthStatus(publicPath, status)
				return status, nil
			}
			return status, nil
		}
		switch tokenResp.Error {
		case "authorization_pending":
			status.Status = "pending"
			status.Error = ""
			status.ErrorCode = ""
			_ = saveOAuthStatus(publicPath, status)
		case "slow_down":
			interval += 5
			if tokenResp.Interval > 0 {
				interval = tokenResp.Interval + 5
			}
			status.Status = "pending"
			status.Interval = interval
			status.Error = ""
			status.ErrorCode = ""
			_ = saveOAuthStatus(publicPath, status)
		case "expired_token":
			status.Status = "expired"
			status.ErrorCode = "expired_token"
			status.Error = "the device code expired; start again"
			_ = saveOAuthStatus(publicPath, status)
			_ = os.Remove(secretPath)
			return status, fmt.Errorf("expired")
		case "access_denied":
			status.Status = "denied"
			status.ErrorCode = "access_denied"
			status.Error = "the account owner declined the authorization"
			_ = saveOAuthStatus(publicPath, status)
			_ = os.Remove(secretPath)
			return status, fmt.Errorf("access denied")
		case "invalid_grant":
			status.Status = "expired"
			status.ErrorCode = "invalid_grant"
			status.Error = "the device authorization is no longer valid; start again"
			_ = saveOAuthStatus(publicPath, status)
			_ = os.Remove(secretPath)
			return status, fmt.Errorf("invalid grant")
		case "device_flow_disabled":
			status.Status = "failed"
			status.ErrorCode = "device_flow_disabled"
			if secret.AuthProvider == AuthProviderGitHubApp {
				status.Error = "device flow is not enabled in this GitHub App registration; enable Device Flow in the App settings"
			} else {
				status.Error = "device flow is not enabled for this OAuth App"
			}
			_ = saveOAuthStatus(publicPath, status)
			_ = os.Remove(secretPath)
			return status, fmt.Errorf("device flow disabled")
		case "unsupported_grant_type", "incorrect_client_credentials", "incorrect_device_code":
			status.Status = "failed"
			status.ErrorCode = tokenResp.Error
			msg := tokenResp.ErrorDescription
			if msg == "" {
				msg = tokenResp.Error
			}
			status.Error = oneLine(redact(msg, ""))
			_ = saveOAuthStatus(publicPath, status)
			_ = os.Remove(secretPath)
			return status, fmt.Errorf("device grant failed")
		default:
			if code == http.StatusTooManyRequests {
				status.Status = "pending"
				status.ErrorCode = "github_rate_limited"
				status.Error = "GitHub rate-limited the token poll; waiting"
			} else {
				status.Status = "pending"
				status.ErrorCode = "github_api_error"
				msg := tokenResp.ErrorDescription
				if msg == "" {
					msg = tokenResp.Error
				}
				if msg == "" {
					msg = fmt.Sprintf("HTTP %d", code)
				}
				status.Error = oneLine(redact(msg, ""))
			}
			_ = saveOAuthStatus(publicPath, status)
		}
		time.Sleep(time.Duration(interval) * time.Second)
	}
}

func prepareTokenDir(tokenDir string) error {
	if err := os.MkdirAll(tokenDir, 0o700); err != nil {
		return err
	}
	if fi, err := os.Lstat(tokenDir); err != nil || !fi.IsDir() || fi.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("token directory is not a real directory")
	}
	return os.Chmod(tokenDir, 0o700)
}

func regularOrMissing(path string) error {
	if fi, err := os.Lstat(path); err == nil && !fi.Mode().IsRegular() {
		return fmt.Errorf("token destination is not a regular file")
	}
	return nil
}

func storeOAuthToken(tokenDir, label, token string) error {
	if err := prepareTokenDir(tokenDir); err != nil {
		return err
	}
	dest := filepath.Join(tokenDir, label)
	if err := regularOrMissing(dest); err != nil {
		return err
	}
	return writeFileAtomic(dest, []byte(token), 0o600)
}

// tokenPairMeta is non-secret metadata needed to refresh a device-flow token
// later. The token endpoint and public client ID are not credentials.
type tokenPairMeta struct {
	AuthProvider string `json:"auth_provider,omitempty"`
	ClientID     string `json:"client_id,omitempty"`
	TokenURL     string `json:"token_url,omitempty"`
	APIBase      string `json:"api_base,omitempty"`
}

// tokenPair is the canonical, atomically replaced credential generation. The
// legacy one-file-per-field paths are still written as mirrors for older
// callers, but readers prefer this generation file.
type tokenPair struct {
	Version          int    `json:"version"`
	AuthProvider     string `json:"auth_provider,omitempty"`
	Label            string `json:"label"`
	Generation       int64  `json:"generation"`
	AccessToken      string `json:"access_token"`
	RefreshToken     string `json:"refresh_token,omitempty"`
	ExpiresAt        int64  `json:"expires_at,omitempty"`
	RefreshExpiresAt int64  `json:"refresh_token_expires_at,omitempty"`
	ClientID         string `json:"client_id,omitempty"`
	TokenURL         string `json:"token_url,omitempty"`
	APIBase          string `json:"api_base,omitempty"`
}

func tokenPairPath(tokenDir, label string) string {
	return filepath.Join(tokenDir, label+".pair")
}

func acquireTokenLock(tokenDir, label string) (func(), error) {
	if err := prepareTokenDir(tokenDir); err != nil {
		return nil, err
	}
	lockPath := filepath.Join(tokenDir, "."+label+".lock")
	lock, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return nil, err
	}
	if fi, err := lock.Stat(); err != nil || !fi.Mode().IsRegular() {
		_ = lock.Close()
		return nil, fmt.Errorf("token lock is not a regular file")
	}
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		_ = lock.Close()
		return nil, err
	}
	return func() {
		_ = syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)
		_ = lock.Close()
	}, nil
}

func readTokenPair(tokenDir, label string) (*tokenPair, error) {
	p := tokenPairPath(tokenDir, label)
	info, err := os.Lstat(p)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, os.ErrNotExist
		}
		return nil, fmt.Errorf("token pair is not readable: %w", err)
	}
	if !info.Mode().IsRegular() || info.Mode().Perm()&0o077 != 0 {
		return nil, fmt.Errorf("token pair must be a private regular file")
	}
	if info.Size() > 16*1024 {
		return nil, fmt.Errorf("token pair is larger than 16 KiB")
	}
	raw, err := os.ReadFile(p)
	if err != nil {
		return nil, err
	}
	var pair tokenPair
	if err := json.Unmarshal(raw, &pair); err != nil {
		return nil, fmt.Errorf("token pair is malformed")
	}
	if pair.Version != 1 || !plausibleToken(pair.AccessToken) {
		return nil, fmt.Errorf("token pair is malformed")
	}
	if pair.RefreshToken != "" && !plausibleToken(pair.RefreshToken) {
		return nil, fmt.Errorf("refresh token in pair is malformed")
	}
	return &pair, nil
}

func readLegacyPrivate(path string, max int64) (string, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() || info.Mode().Perm()&0o077 != 0 {
		return "", fmt.Errorf("credential metadata is not a private regular file")
	}
	if info.Size() > max {
		return "", fmt.Errorf("credential metadata is too large")
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(raw)), nil
}

// storeOAuthTokenPair preserves the original helper signature for tests and
// non-expiring grants.
func storeOAuthTokenPair(tokenDir, label, token, refresh string, expiresAt int64) error {
	return storeOAuthTokenPairMeta(tokenDir, label, token, refresh, expiresAt, 0, tokenPairMeta{})
}

// storeOAuthTokenPairMeta stores an access token, refresh token and both
// expiry timestamps under a per-label file lock. The canonical generation file
// is written first; the legacy mirrors follow. A crash leaves a complete new
// generation, never a half-updated pair.
func storeOAuthTokenPairMeta(tokenDir, label, token, refresh string, expiresAt, refreshExpiresAt int64, meta tokenPairMeta) error {
	release, err := acquireTokenLock(tokenDir, label)
	if err != nil {
		return err
	}
	defer release()
	return storeOAuthTokenPairLocked(tokenDir, label, token, refresh, expiresAt, refreshExpiresAt, meta)
}

func storeOAuthTokenPairLocked(tokenDir, label, token, refresh string, expiresAt, refreshExpiresAt int64, meta tokenPairMeta) error {
	if !plausibleToken(token) {
		return fmt.Errorf("access token is not plausible")
	}
	if refresh != "" && !plausibleToken(refresh) {
		return fmt.Errorf("refresh token is not plausible")
	}
	dest := filepath.Join(tokenDir, label)
	refreshDest := dest + ".refresh"
	expiresDest := dest + ".expires"
	refreshExpiresDest := dest + ".refresh.expires"
	pairDest := tokenPairPath(tokenDir, label)
	for _, p := range []string{dest, refreshDest, expiresDest, refreshExpiresDest, pairDest} {
		if err := regularOrMissing(p); err != nil {
			return err
		}
	}
	var generation int64 = 1
	if old, err := readTokenPair(tokenDir, label); err == nil {
		generation = old.Generation + 1
		if meta.AuthProvider == "" {
			meta.AuthProvider = old.AuthProvider
		}
		if meta.ClientID == "" {
			meta.ClientID = old.ClientID
		}
		if meta.TokenURL == "" {
			meta.TokenURL = old.TokenURL
		}
		if meta.APIBase == "" {
			meta.APIBase = old.APIBase
		}
	}
	pair := &tokenPair{
		Version: 1, AuthProvider: meta.AuthProvider, Label: label, Generation: generation, AccessToken: token,
		RefreshToken: refresh, ExpiresAt: expiresAt, RefreshExpiresAt: refreshExpiresAt,
		ClientID: meta.ClientID, TokenURL: meta.TokenURL, APIBase: meta.APIBase,
	}
	if err := writeJSONAtomic(pairDest, pair, 0o600); err != nil {
		return err
	}
	if refresh != "" {
		if err := writeFileAtomic(refreshDest, []byte(refresh), 0o600); err != nil {
			return err
		}
	} else {
		_ = os.Remove(refreshDest)
	}
	if expiresAt > 0 {
		if err := writeFileAtomic(expiresDest, []byte(fmt.Sprintf("%d\n", expiresAt)), 0o600); err != nil {
			return err
		}
	} else {
		_ = os.Remove(expiresDest)
	}
	if refreshExpiresAt > 0 {
		if err := writeFileAtomic(refreshExpiresDest, []byte(fmt.Sprintf("%d\n", refreshExpiresAt)), 0o600); err != nil {
			return err
		}
	} else {
		_ = os.Remove(refreshExpiresDest)
	}
	return writeFileAtomic(dest, []byte(token), 0o600)
}
