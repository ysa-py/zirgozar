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

const deviceScope = "repo workflow"

type deviceStartOptions struct {
	Label     string
	ClientID  string
	StateDir  string
	GitHubURL string
	APIBase   string
	TokenDir  string
	Repo      string
	Branch    string
	Workflow  string
	Rotator   string
	Enable    bool
	VerifyRun bool
}

func oauthPublicPath(stateDir, label string) string {
	return filepath.Join(stateDir, "oauth-"+label+".json")
}

func oauthSecretPath(stateDir, label string) string {
	return filepath.Join(stateDir, "oauth-"+label+".secret.json")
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
	if !validClientID(opts.ClientID) {
		return nil, fmt.Errorf("the OAuth client ID is missing or not valid")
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
	publicPath := oauthPublicPath(opts.StateDir, opts.Label)
	status := &OAuthStatus{Label: opts.Label, Status: "starting"}

	deviceURL := githubBase + "/login/device/code"
	tokenURL := githubBase + "/login/oauth/access_token"
	client := &http.Client{Timeout: 20 * time.Second}
	code, body, err := formRequest(client, deviceURL, url.Values{
		"client_id": {opts.ClientID},
		"scope":     {deviceScope},
	})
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
		Label:        opts.Label,
		ClientID:     opts.ClientID,
		DeviceCode:   device.DeviceCode,
		DeviceURL:    deviceURL,
		TokenURL:     tokenURL,
		APIBase:      apiBase,
		TokenDir:     tokenDir,
		Repo:         opts.Repo,
		Branch:       opts.Branch,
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
	status := &OAuthStatus{Label: opts.Label, Status: "pending"}
	if existing, err := os.ReadFile(publicPath); err == nil {
		var prev OAuthStatus
		if json.Unmarshal(existing, &prev) == nil {
			status.UserCode = prev.UserCode
			status.VerificationURI = prev.VerificationURI
			status.ExpiresIn = prev.ExpiresIn
			status.Interval = prev.Interval
		}
	}
	client := &http.Client{Timeout: 20 * time.Second}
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
		code, body, err := formRequest(client, secret.TokenURL, url.Values{
			"client_id":   {secret.ClientID},
			"device_code": {secret.DeviceCode},
			"grant_type":  {"urn:ietf:params:oauth:grant-type:device_code"},
		})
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
			AccessToken      string `json:"access_token"`
			TokenType        string `json:"token_type"`
			Scope            string `json:"scope"`
			RefreshToken     string `json:"refresh_token"`
			ExpiresIn        int64  `json:"expires_in"`
			Error            string `json:"error"`
			ErrorDescription string `json:"error_description"`
			Interval         int64  `json:"interval"`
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
			if err := storeOAuthTokenPair(secret.TokenDir, opts.Label, tokenResp.AccessToken, refresh, expiresAt); err != nil {
				status.Status = "failed"
				status.ErrorCode = "token_store_failed"
				status.Error = "the access token could not be stored securely"
				_ = saveOAuthStatus(publicPath, status)
				return status, err
			}
			status.Status = "authorized"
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
			status.Error = "device flow is not enabled for this OAuth app"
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

// storeOAuthTokenPair stores an access token and, when GitHub issued one, the
// refresh token and expiry metadata. All writes happen under a per-label file
// lock so concurrent polls/refreshes cannot leave a half-replaced pair. The
// previous access token stays in place until the replacement is durable.
func storeOAuthTokenPair(tokenDir, label, token, refresh string, expiresAt int64) error {
	if err := prepareTokenDir(tokenDir); err != nil {
		return err
	}
	lockPath := filepath.Join(tokenDir, "."+label+".lock")
	lock, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	defer func() { _ = syscall.Flock(int(lock.Fd()), syscall.LOCK_UN) }()
	dest := filepath.Join(tokenDir, label)
	refreshDest := dest + ".refresh"
	expiresDest := dest + ".expires"
	for _, p := range []string{dest, refreshDest, expiresDest} {
		if err := regularOrMissing(p); err != nil {
			return err
		}
	}
	if refresh != "" {
		if err := writeFileAtomic(refreshDest, []byte(refresh), 0o600); err != nil {
			return err
		}
	}
	if expiresAt > 0 {
		if err := writeFileAtomic(expiresDest, []byte(fmt.Sprintf("%d\n", expiresAt)), 0o600); err != nil {
			return err
		}
	} else {
		_ = os.Remove(expiresDest)
	}
	return writeFileAtomic(dest, []byte(token), 0o600)
}
