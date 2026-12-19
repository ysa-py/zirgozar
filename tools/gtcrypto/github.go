// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/curve25519"
	"golang.org/x/crypto/nacl/box"
)

const githubAPI = "https://api.github.com"
const githubOAuth = "https://github.com"
const githubVerificationURL = "https://github.com/login/device"
const githubAPIVersion = "2022-11-28"

var userCodePattern = regexp.MustCompile(`^[A-Z0-9]{4}-[A-Z0-9]{4}$`)
var labelPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$`)
var repoPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}$`)
var branchPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_./-]{0,127}$`)
var interfacePattern = regexp.MustCompile(`^[A-Za-z0-9_.:-]{1,15}$`)
var clientIDPattern = regexp.MustCompile(`^[A-Za-z0-9_.-]+$`)
var secretPattern = regexp.MustCompile(`(?i)(github_pat_[A-Za-z0-9_]{10,}|gh[pousr]_[A-Za-z0-9_]{10,}|ghr_[A-Za-z0-9_]{10,}|Bearer\s+[A-Za-z0-9_.-]{12,})`)

// GitHubError deliberately never includes a provider response body or a token.
// The operation and permission are safe, stable diagnostics for LuCI.
type GitHubError struct {
	Code       string `json:"code"`
	Operation  string `json:"operation,omitempty"`
	Status     int    `json:"status,omitempty"`
	RetryAfter int    `json:"retry_after,omitempty"`
}

func (e *GitHubError) Error() string {
	if e == nil {
		return ""
	}
	if e.Operation != "" {
		return e.Operation + ": " + e.Code
	}
	return e.Code
}

func redact(value string, secrets ...string) string {
	for _, secret := range secrets {
		if len(secret) >= 8 {
			value = strings.ReplaceAll(value, secret, "[redacted]")
		}
	}
	value = secretPattern.ReplaceAllString(value, "[redacted]")
	value = strings.Map(func(r rune) rune {
		if r < 32 || r == 127 {
			return ' '
		}
		return r
	}, value)
	if len(value) > 400 {
		value = value[:400]
	}
	return strings.TrimSpace(value)
}

func classifyGitHub(status int, operation string, headers http.Header, body string) *GitHubError {
	if status >= 200 && status < 300 {
		return nil
	}
	e := &GitHubError{Code: "github_api_error", Operation: operation, Status: status}
	if value := headers.Get("Retry-After"); value != "" {
		if seconds, err := strconv.Atoi(value); err == nil && seconds > 0 && seconds <= 86400 {
			e.RetryAfter = seconds
		}
	}
	if status == 429 || (status == 403 && (headers.Get("X-RateLimit-Remaining") == "0" || strings.Contains(strings.ToLower(body), "rate limit") || strings.Contains(strings.ToLower(body), "secondary rate"))) {
		e.Code = "rate_limited"
		return e
	}
	if status == 403 && (headers.Get("X-GitHub-SSO") != "" || strings.Contains(strings.ToLower(body), "saml")) {
		e.Code = "saml_sso_required"
		return e
	}
	if status == 401 {
		e.Code = "invalid_or_revoked_token"
		return e
	}
	if status == 403 || status == 404 {
		switch operation {
		case "repository creation":
			e.Code = "missing_repository_creation_permission"
		case "contents":
			e.Code = "missing_contents_permission"
		case "workflows":
			e.Code = "missing_workflows_permission"
		case "secrets":
			e.Code = "missing_secrets_permission"
		case "variables":
			e.Code = "missing_variables_permission"
		case "actions":
			e.Code = "missing_actions_permission"
		case "identity":
			e.Code = "identity_not_authorized"
		default:
			e.Code = "repository_not_accessible"
		}
		return e
	}
	if status == 409 && (strings.Contains(strings.ToLower(body), "git repository is empty") || strings.Contains(strings.ToLower(body), "this repository is empty")) {
		e.Code = "repository_empty"
		return e
	}
	if status == 422 {
		e.Code = "github_validation_failed"
		if strings.Contains(strings.ToLower(body), "already exists") || strings.Contains(strings.ToLower(body), "name already") {
			e.Code = "repository_name_conflict_or_inaccessible"
		}
		return e
	}
	if status >= 500 {
		e.Code = "github_temporary_failure"
	}
	if status >= 300 && status < 400 {
		e.Code = "unexpected_github_redirect"
	}
	return e
}

func parseTrustedProxy(raw string) (*url.URL, error) {
	if raw == "" {
		return nil, nil
	}
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" || u.Path != "" {
		return nil, errors.New("proxy must be HTTPS without credentials, query or path")
	}
	if u.Scheme == "https" {
		return u, nil
	}
	if u.Scheme == "http" && (u.Hostname() == "localhost" || u.Hostname() == "127.0.0.1" || u.Hostname() == "::1") {
		return u, nil
	}
	return nil, errors.New("proxy must be HTTPS, or HTTP only for an explicitly configured loopback proxy")
}

type GitHubClient struct {
	HTTP      *http.Client
	APIBase   string
	OAuthBase string
	Timeout   time.Duration
	paths     *pathManager
}

func newGitHubClient(proxy, iface string, timeout time.Duration) (*GitHubClient, error) {
	if iface != "" && !interfacePattern.MatchString(iface) {
		return nil, errors.New("invalid network interface name")
	}
	proxyURL, err := parseTrustedProxy(proxy)
	if err != nil {
		return nil, err
	}
	if timeout <= 0 || timeout > 60*time.Second {
		timeout = 15 * time.Second
	}
	paths, err := pathManagerFromEnv()
	if err != nil {
		return nil, err
	}
	if paths != nil {
		paths.probeTimeout = timeout
		paths.requestTimeout = timeout
		// If a current single-path option is also configured, retain it as the
		// highest-priority candidate alongside all explicitly configured paths.
		if proxy != "" || iface != "" {
			kind := "interface"
			if proxy != "" {
				kind = "proxy"
			}
			name := "current-config"
			for suffix := 1; paths.byName[name] != nil; suffix++ {
				name = fmt.Sprintf("current-config-%d", suffix)
			}
			if len(paths.paths) >= 8 {
				return nil, errors.New("GT_PATHS_JSON already uses the maximum of eight paths; remove a redundant path before adding github_proxy or github_interface")
			}
			current := pathConfig{Name: name, Kind: kind, Priority: 1000, ProxyURL: proxy, Interface: iface}
			if err := validatePathConfig(current); err != nil {
				return nil, err
			}
			mp := &managedPath{cfg: current, state: PathUnknown}
			paths.paths = append([]*managedPath{mp}, paths.paths...)
			paths.byName[name] = mp
		}
		return &GitHubClient{APIBase: githubAPI, OAuthBase: githubOAuth, Timeout: timeout, paths: paths}, nil
	}
	dialer := &net.Dialer{Timeout: timeout, KeepAlive: 30 * time.Second}
	if iface != "" {
		// SO_BINDTODEVICE is enforced on Linux. Unsupported platforms fail closed.
		dialer.Control = bindToDevice(iface)
	}
	transport := &http.Transport{DialContext: dialer.DialContext, TLSHandshakeTimeout: timeout, IdleConnTimeout: 30 * time.Second, MaxIdleConns: 4, MaxIdleConnsPerHost: 2, DisableCompression: true}
	if proxyURL != nil {
		transport.Proxy = http.ProxyURL(proxyURL)
	}
	return &GitHubClient{HTTP: &http.Client{Transport: transport, Timeout: timeout, CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}, APIBase: githubAPI, OAuthBase: githubOAuth, Timeout: timeout}, nil
}

func (c *GitHubClient) client() *http.Client {
	if c.HTTP != nil {
		return c.HTTP
	}
	return &http.Client{Timeout: 15 * time.Second, CheckRedirect: func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }}
}

func (c *GitHubClient) requestClient() (*http.Client, string, *GitHubError) {
	if c.paths == nil {
		return c.client(), "", nil
	}
	// A path can fail locally before an HTTP request is sent (for example,
	// SO_BINDTODEVICE rejects a missing interface). Exhaust a bounded number
	// of such local path-construction failures so another configured path can
	// be selected. This never replays a request that may have reached GitHub.
	tries := len(c.paths.paths) * 2
	if tries < 1 {
		tries = 1
	}
	var last *GitHubError
	for i := 0; i < tries; i++ {
		client, name, _, err := c.paths.SelectClient(time.Now())
		if err == nil {
			return client, name, nil
		}
		if failure, ok := err.(*GitHubError); ok {
			last = failure
		} else {
			last = &GitHubError{Code: "network_path_unavailable", Operation: "transport"}
		}
		if c.paths.Status().WANOutage {
			break
		}
	}
	if last == nil {
		last = &GitHubError{Code: "network_all_paths_failed", Operation: "transport"}
	}
	return nil, "", last
}

func (c *GitHubClient) api(ctx context.Context, method, path, token, operation string, body any, result any) (http.Header, *GitHubError) {
	base := c.APIBase
	if base == "" {
		base = githubAPI
	}
	var encoded []byte
	if body != nil {
		var err error
		encoded, err = json.Marshal(body)
		if err != nil {
			return nil, &GitHubError{Code: "invalid_request", Operation: operation}
		}
	}
	attempts := 1
	// Only safe reads are automatically retried across paths. A failed write
	// may have reached GitHub despite a dropped response and must be reconciled
	// by the caller using its request identity before a retry.
	if c.paths != nil && (method == http.MethodGet || method == http.MethodHead) {
		attempts = 3
	}
	var lastNetworkFailure *GitHubError
	for attempt := 1; attempt <= attempts; attempt++ {
		var reader io.Reader
		if encoded != nil {
			reader = bytes.NewReader(encoded)
		}
		req, err := http.NewRequestWithContext(ctx, method, base+path, reader)
		if err != nil {
			return nil, &GitHubError{Code: "invalid_request", Operation: operation}
		}
		req.Header.Set("Accept", "application/vnd.github+json")
		req.Header.Set("X-GitHub-Api-Version", githubAPIVersion)
		req.Header.Set("User-Agent", "Zirgozar-GitHub-Tunnel/1")
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		if encoded != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		client, pathName, selectErr := c.requestClient()
		if selectErr != nil {
			return nil, selectErr
		}
		started := time.Now()
		response, err := client.Do(req)
		elapsed := time.Since(started)
		if err != nil {
			if c.paths != nil && pathName != "" {
				c.paths.Record(pathName, err, elapsed, 0)
			}
			lastNetworkFailure = networkError(err, operation)
			if attempt < attempts {
				continue
			}
			return nil, lastNetworkFailure
		}
		limited, readErr := io.ReadAll(io.LimitReader(response.Body, 2*1024*1024+1))
		_ = response.Body.Close()
		if c.paths != nil && pathName != "" {
			if readErr != nil {
				c.paths.Record(pathName, readErr, elapsed, 0)
			} else {
				c.paths.Record(pathName, nil, elapsed, response.StatusCode)
			}
		}
		if readErr != nil || len(limited) > 2*1024*1024 {
			return response.Header, &GitHubError{Code: "invalid_github_response", Operation: operation}
		}
		if failure := classifyGitHub(response.StatusCode, operation, response.Header, string(limited)); failure != nil {
			return response.Header, failure
		}
		if result != nil && len(limited) > 0 {
			if err := json.Unmarshal(limited, result); err != nil {
				return response.Header, &GitHubError{Code: "invalid_github_response", Operation: operation}
			}
		}
		return response.Header, nil
	}
	if lastNetworkFailure == nil {
		lastNetworkFailure = &GitHubError{Code: "github_connectivity_failure", Operation: operation}
	}
	return nil, lastNetworkFailure
}

// RevokeAppGrant revokes all GitHub App user tokens for this App and user.
// It deliberately makes one non-replayed DELETE: a dropped response leaves an
// ambiguous remote outcome, so the caller must retain local state and reconcile.
func (c *GitHubClient) RevokeAppGrant(ctx context.Context, clientID, clientSecret, accessToken string) *GitHubError {
	if !clientIDPattern.MatchString(clientID) || len(clientSecret) < 8 || len(clientSecret) > 4096 ||
		strings.ContainsAny(clientSecret, " \t\r\n") || len(accessToken) < 8 || len(accessToken) > 4096 ||
		strings.ContainsAny(accessToken, " \t\r\n") {
		return &GitHubError{Code: "invalid_revocation_input", Operation: "revoke"}
	}
	body, err := json.Marshal(map[string]string{"access_token": accessToken})
	if err != nil {
		return &GitHubError{Code: "invalid_revocation_input", Operation: "revoke"}
	}
	defer wipe(body)

	base := c.APIBase
	if base == "" {
		base = githubAPI
	}
	endpoint := strings.TrimRight(base, "/") + "/applications/" + url.PathEscape(clientID) + "/grant"
	req, err := http.NewRequestWithContext(ctx, http.MethodDelete, endpoint, bytes.NewReader(body))
	if err != nil {
		return &GitHubError{Code: "invalid_request", Operation: "revoke"}
	}
	req.SetBasicAuth(clientID, clientSecret)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("X-GitHub-Api-Version", githubAPIVersion)
	req.Header.Set("User-Agent", "Zirgozar-GitHub-Tunnel/1")
	req.Header.Set("Content-Type", "application/json")

	client, pathName, selectErr := c.requestClient()
	if selectErr != nil {
		return &GitHubError{Code: selectErr.Code, Operation: "revoke", Status: selectErr.Status, RetryAfter: selectErr.RetryAfter}
	}
	safeClient := *client
	safeClient.CheckRedirect = func(_ *http.Request, _ []*http.Request) error { return http.ErrUseLastResponse }

	started := time.Now()
	response, err := safeClient.Do(req)
	elapsed := time.Since(started)
	if err != nil {
		if c.paths != nil && pathName != "" {
			c.paths.Record(pathName, err, elapsed, 0)
		}
		return &GitHubError{Code: "revocation_outcome_unknown", Operation: "revoke"}
	}
	defer response.Body.Close()
	limited, readErr := io.ReadAll(io.LimitReader(response.Body, 64*1024+1))
	tooLarge := len(limited) > 64*1024
	wipe(limited)
	if c.paths != nil && pathName != "" {
		if readErr != nil {
			c.paths.Record(pathName, readErr, elapsed, 0)
		} else {
			c.paths.Record(pathName, nil, elapsed, response.StatusCode)
		}
	}
	if readErr != nil || tooLarge {
		return &GitHubError{Code: "invalid_github_response", Operation: "revoke"}
	}
	if response.StatusCode == http.StatusNoContent {
		return nil
	}
	switch response.StatusCode {
	case http.StatusUnauthorized:
		return &GitHubError{Code: "github_app_credentials_rejected", Operation: "revoke", Status: response.StatusCode}
	case http.StatusForbidden:
		return &GitHubError{Code: "github_app_revocation_not_authorized", Operation: "revoke", Status: response.StatusCode}
	case http.StatusNotFound:
		return &GitHubError{Code: "github_app_grant_not_found", Operation: "revoke", Status: response.StatusCode}
	case http.StatusTooManyRequests:
		return classifyGitHub(response.StatusCode, "revoke", response.Header, "")
	default:
		return &GitHubError{Code: "grant_revocation_failed", Operation: "revoke", Status: response.StatusCode}
	}
}

func networkError(err error, operation string) *GitHubError {
	code := "github_connectivity_failure"
	var dns *net.DNSError
	var netErr net.Error
	if errors.As(err, &dns) {
		code = "dns_resolution_failure"
	} else if errors.As(err, &netErr) && netErr.Timeout() {
		code = "network_timeout"
	} else if strings.Contains(strings.ToLower(err.Error()), "certificate") || strings.Contains(strings.ToLower(err.Error()), "tls") {
		code = "tls_or_certificate_failure"
	} else if strings.Contains(strings.ToLower(err.Error()), "connection reset") {
		code = "tcp_reset_possible_filtering"
	}
	return &GitHubError{Code: code, Operation: operation}
}

func (c *GitHubClient) oauth(ctx context.Context, path string, form url.Values) (map[string]any, *GitHubError) {
	base := c.OAuthBase
	if base == "" {
		base = githubOAuth
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, base+path, strings.NewReader(form.Encode()))
	if err != nil {
		return nil, &GitHubError{Code: "invalid_request", Operation: "oauth"}
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("User-Agent", "Zirgozar-GitHub-Tunnel/1")
	client, pathName, selectErr := c.requestClient()
	if selectErr != nil {
		return nil, &GitHubError{Code: selectErr.Code, Operation: "oauth", Status: selectErr.Status, RetryAfter: selectErr.RetryAfter}
	}
	started := time.Now()
	response, err := client.Do(req)
	elapsed := time.Since(started)
	if err != nil {
		if c.paths != nil && pathName != "" {
			c.paths.Record(pathName, err, elapsed, 0)
		}
		return nil, networkError(err, "oauth")
	}
	limited, readErr := io.ReadAll(io.LimitReader(response.Body, 64*1024+1))
	_ = response.Body.Close()
	if c.paths != nil && pathName != "" {
		if readErr != nil {
			c.paths.Record(pathName, readErr, elapsed, 0)
		} else {
			c.paths.Record(pathName, nil, elapsed, response.StatusCode)
		}
	}
	if readErr != nil || len(limited) > 64*1024 {
		return nil, &GitHubError{Code: "invalid_oauth_response", Operation: "oauth"}
	}
	if failure := classifyGitHub(response.StatusCode, "oauth", response.Header, string(limited)); failure != nil {
		return nil, failure
	}
	var result map[string]any
	if err := json.Unmarshal(limited, &result); err != nil || result == nil {
		return nil, &GitHubError{Code: "invalid_oauth_response", Operation: "oauth"}
	}
	return result, nil
}

type DeviceCode struct {
	DeviceCode      string `json:"-"`
	UserCode        string `json:"user_code"`
	VerificationURL string `json:"verification_uri"`
	ExpiresAt       int64  `json:"expires_at"`
	Interval        int    `json:"interval"`
}

type TokenPair struct {
	AccessToken      string `json:"access_token,omitempty"`
	RefreshToken     string `json:"refresh_token,omitempty"`
	ExpiresAt        int64  `json:"expires_at,omitempty"`
	RefreshExpiresAt int64  `json:"refresh_expires_at,omitempty"`
}

func number(value any) int64 {
	switch v := value.(type) {
	case float64:
		if v >= 0 && v <= 2e9 {
			return int64(v)
		}
	case int:
		if v >= 0 && v <= 2e9 {
			return int64(v)
		}
	case string:
		n, _ := strconv.ParseInt(v, 10, 64)
		if n >= 0 && n <= 2e9 {
			return n
		}
	}
	return 0
}

func text(value any) string {
	if s, ok := value.(string); ok {
		return s
	}
	return ""
}

func (c *GitHubClient) DeviceCode(ctx context.Context, clientID string) (*DeviceCode, *GitHubError) {
	if clientID == "" || len(clientID) > 100 || !clientIDPattern.MatchString(clientID) {
		return nil, &GitHubError{Code: "github_app_client_id_required", Operation: "oauth"}
	}
	result, failure := c.oauth(ctx, "/login/device/code", url.Values{"client_id": {clientID}, "scope": {"offline_access"}})
	if failure != nil {
		return nil, failure
	}
	if code := text(result["error"]); code != "" {
		if code != "device_flow_disabled" && code != "incorrect_client_credentials" && code != "slow_down" {
			code = "oauth_rejected"
		}
		return nil, &GitHubError{Code: code, Operation: "oauth"}
	}
	interval := int(number(result["interval"]))
	if _, exists := result["interval"]; !exists {
		interval = 5
	}
	expires := number(result["expires_in"])
	if _, exists := result["expires_in"]; !exists {
		expires = 900
	}
	device := &DeviceCode{DeviceCode: text(result["device_code"]), UserCode: text(result["user_code"]), VerificationURL: text(result["verification_uri"]), Interval: interval, ExpiresAt: time.Now().Unix() + expires}
	if len(device.DeviceCode) < 20 || len(device.DeviceCode) > 200 || !userCodePattern.MatchString(device.UserCode) || device.VerificationURL != githubVerificationURL || device.Interval < 1 || device.Interval > 60 || expires < 1 || expires > 3600 {
		return nil, &GitHubError{Code: "invalid_device_code_response", Operation: "oauth"}
	}
	return device, nil
}

func (c *GitHubClient) tokenResponse(ctx context.Context, form url.Values) (*TokenPair, *GitHubError) {
	result, failure := c.oauth(ctx, "/login/oauth/access_token", form)
	if failure != nil {
		return nil, failure
	}
	if code := text(result["error"]); code != "" {
		allowed := map[string]bool{"authorization_pending": true, "slow_down": true, "expired_token": true, "access_denied": true, "incorrect_client_credentials": true, "incorrect_device_code": true, "device_flow_disabled": true, "bad_refresh_token": true, "invalid_grant": true, "unsupported_grant_type": true}
		if !allowed[code] {
			code = "oauth_rejected"
		}
		return nil, &GitHubError{Code: code, Operation: "oauth", RetryAfter: int(number(result["interval"]))}
	}
	pair := &TokenPair{AccessToken: text(result["access_token"]), RefreshToken: text(result["refresh_token"])}
	if expires := number(result["expires_in"]); expires > 0 {
		pair.ExpiresAt = time.Now().Unix() + expires
	}
	if expires := number(result["refresh_token_expires_in"]); expires > 0 {
		pair.RefreshExpiresAt = time.Now().Unix() + expires
	}
	if len(pair.AccessToken) < 8 || len(pair.AccessToken) > 4096 || strings.ContainsAny(pair.AccessToken, "\r\n\t ") || (pair.RefreshToken != "" && (len(pair.RefreshToken) > 4096 || strings.ContainsAny(pair.RefreshToken, "\r\n\t "))) {
		return nil, &GitHubError{Code: "invalid_oauth_token_response", Operation: "oauth"}
	}
	return pair, nil
}

func (c *GitHubClient) PollDevice(ctx context.Context, clientID, deviceCode string) (*TokenPair, *GitHubError) {
	return c.tokenResponse(ctx, url.Values{"client_id": {clientID}, "device_code": {deviceCode}, "grant_type": {"urn:ietf:params:oauth:grant-type:device_code"}})
}

func (c *GitHubClient) Refresh(ctx context.Context, clientID, refresh string) (*TokenPair, *GitHubError) {
	pair, failure := c.tokenResponse(ctx, url.Values{"client_id": {clientID}, "refresh_token": {refresh}, "grant_type": {"refresh_token"}})
	if failure != nil {
		return nil, failure
	}
	if pair.RefreshToken == "" || pair.ExpiresAt == 0 || pair.RefreshExpiresAt == 0 {
		return nil, &GitHubError{Code: "github_app_expiring_tokens_required", Operation: "oauth"}
	}
	return pair, nil
}

func sealSecret(plaintext []byte, publicKey string) (string, error) {
	key, err := base64.StdEncoding.DecodeString(publicKey)
	if err != nil || len(key) != 32 {
		return "", errors.New("invalid GitHub repository public key")
	}
	var recipient [32]byte
	copy(recipient[:], key)
	probe := make([]byte, 32)
	probe[0] = 1
	if _, err := curve25519.X25519(probe, key); err != nil {
		return "", errors.New("invalid GitHub repository public key")
	}
	sealed, err := box.SealAnonymous(nil, plaintext, &recipient, rand.Reader)
	if err != nil {
		return "", fmt.Errorf("cannot encrypt repository secret: %w", err)
	}
	return base64.StdEncoding.EncodeToString(sealed), nil
}
