// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"math/rand"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// tokenRefreshStatus is public status written for LuCI. It never contains an
// access token, refresh token or client secret.
type tokenRefreshStatus struct {
	Version               int    `json:"version"`
	Label                 string `json:"label"`
	Status                string `json:"status"`
	ErrorCode             string `json:"error_code,omitempty"`
	Error                 string `json:"error,omitempty"`
	Generation            int64  `json:"generation,omitempty"`
	TokenExpiresAt        int64  `json:"token_expires_at,omitempty"`
	RefreshTokenExpiresAt int64  `json:"refresh_token_expires_at,omitempty"`
	SecretUpdated         bool   `json:"secret_updated,omitempty"`
	UpdatedAt             int64  `json:"updated_at"`
}

// tokenRefreshJournal records the intent to rotate a refresh token before the
// network exchange starts. A crash after GitHub consumes the old token leaves
// a journal generation newer than the stored pair. Recovery then refuses to
// present the old pair and requires the account owner to authorize again.
type tokenRefreshJournal struct {
	Version    int    `json:"version"`
	Label      string `json:"label"`
	Generation int64  `json:"generation"`
	State      string `json:"state"`
	UpdatedAt  int64  `json:"updated_at"`
}

var errReauthRequired = errors.New("reauthorization required")

type tokenRefreshOptions struct {
	Label        string
	TokenDir     string
	StateDir     string
	APIBase      string
	ClientID     string
	TokenURL     string
	Force        bool
	SkewSecs     int64
	UpdateSecret bool
	Now          func() time.Time
	HTTPClient   *http.Client
}

func journalPath(tokenDir, label string) string {
	return filepath.Join(tokenDir, "."+label+".refresh.journal")
}

func refreshStatusPath(opts tokenRefreshOptions) string {
	if opts.StateDir != "" {
		return filepath.Join(opts.StateDir, "token-"+opts.Label+".json")
	}
	return filepath.Join(opts.TokenDir, "."+opts.Label+".refresh-status.json")
}

func saveRefreshStatus(opts tokenRefreshOptions, st *tokenRefreshStatus) {
	st.Version = 1
	st.UpdatedAt = time.Now().Unix()
	st.Error = oneLine(redact(st.Error, ""))
	_ = writeJSONAtomic(refreshStatusPath(opts), st, 0o644)
}

func readRefreshJournal(tokenDir, label string) (*tokenRefreshJournal, error) {
	raw, err := readLegacyPrivate(journalPath(tokenDir, label), 4096)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, os.ErrNotExist
		}
		return nil, err
	}
	var j tokenRefreshJournal
	if err := json.Unmarshal([]byte(raw), &j); err != nil || j.Version != 1 || j.Generation <= 0 || j.Label != label {
		return nil, fmt.Errorf("refresh journal is malformed")
	}
	return &j, nil
}

func writeRefreshJournal(tokenDir, label, state string, generation int64) error {
	j := &tokenRefreshJournal{Version: 1, Label: label, Generation: generation, State: state, UpdatedAt: time.Now().Unix()}
	return writeJSONAtomic(journalPath(tokenDir, label), j, 0o600)
}

func removeCredentialFiles(tokenDir, label string) {
	base := filepath.Join(tokenDir, label)
	for _, p := range []string{base + ".pair", base, base + ".refresh", base + ".expires", base + ".refresh.expires"} {
		if fi, err := os.Lstat(p); err == nil && fi.Mode().IsRegular() {
			_ = os.Remove(p)
		}
	}
}

func parseEpochFile(path string, required bool) (int64, bool, error) {
	raw, err := readLegacyPrivate(path, 64)
	if err != nil {
		if os.IsNotExist(err) && !required {
			return 0, false, nil
		}
		return 0, false, err
	}
	v, err := strconv.ParseInt(strings.TrimSpace(raw), 10, 64)
	if err != nil || v <= 0 {
		return 0, false, fmt.Errorf("expiry metadata is malformed")
	}
	return v, true, nil
}

// loadRefreshablePair reads the canonical generation or the legacy mirrors.
func loadRefreshablePair(tokenDir, label string) (*tokenPair, bool, error) {
	pair, err := readTokenPair(tokenDir, label)
	if err == nil {
		if pair.Generation <= 0 {
			pair.Generation = 1
		}
		return pair, true, nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return nil, false, err
	}
	base := filepath.Join(tokenDir, label)
	access, err := readLegacyPrivate(base, 4096)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, false, err
		}
		return nil, false, err
	}
	if !plausibleToken(access) {
		return nil, false, fmt.Errorf("stored access token is not plausible")
	}
	refresh := ""
	if v, err := readLegacyPrivate(base+".refresh", 4096); err == nil {
		if !plausibleToken(v) {
			return nil, false, fmt.Errorf("stored refresh token is not plausible")
		}
		refresh = v
	} else if !os.IsNotExist(err) {
		return nil, false, err
	}
	expiresAt, _, err := parseEpochFile(base+".expires", false)
	if err != nil {
		return nil, false, err
	}
	refreshExpiresAt, _, err := parseEpochFile(base+".refresh.expires", false)
	if err != nil {
		return nil, false, err
	}
	return &tokenPair{Version: 1, Label: label, Generation: 1, AccessToken: access,
		RefreshToken: refresh, ExpiresAt: expiresAt, RefreshExpiresAt: refreshExpiresAt}, true, nil
}

func parseRefreshEpoch(now time.Time, seconds int64) (int64, error) {
	if seconds <= 0 || seconds > 10*365*24*3600 {
		return 0, fmt.Errorf("token lifetime is out of range")
	}
	return now.Unix() + seconds, nil
}

func refreshErrorStatus(opts tokenRefreshOptions, status, code, msg string) (*tokenRefreshStatus, error) {
	st := &tokenRefreshStatus{Label: opts.Label, Status: status, ErrorCode: code, Error: msg}
	saveRefreshStatus(opts, st)
	if status == "reauth_required" {
		return st, errReauthRequired
	}
	return st, errors.New(msg)
}

// runTokenRefresh performs one bounded refresh transaction under the
// per-account file lock. It supports the GitHub OAuth App device-flow refresh:
// client_id + refresh_token, without a client secret, as documented by GitHub.
func runTokenRefresh(opts tokenRefreshOptions) (*tokenRefreshStatus, error) {
	if !validLabel(opts.Label) {
		return nil, fmt.Errorf("invalid account label")
	}
	if opts.TokenDir == "" {
		opts.TokenDir = "/etc/zirgozar/gt-tokens"
	}
	if opts.SkewSecs <= 0 {
		opts.SkewSecs = 300
	}
	nowFn := opts.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	var paths *pathManager
	if opts.HTTPClient == nil {
		p, perr := pathManagerFromEnv()
		if perr != nil {
			return refreshErrorStatus(opts, "failed", "connectivity_config_invalid", "GT_PATHS_JSON is invalid; no refresh request was sent")
		}
		paths = p
	}
	release, err := acquireTokenLock(opts.TokenDir, opts.Label)
	if err != nil {
		return refreshErrorStatus(opts, "failed", "token_lock_failed", "cannot lock the token store")
	}
	defer release()

	pair, exists, err := loadRefreshablePair(opts.TokenDir, opts.Label)
	if err != nil || !exists {
		if os.IsNotExist(err) || !exists {
			return refreshErrorStatus(opts, "reauth_required", "token_missing", "no stored GitHub token; authorize the account again")
		}
		return refreshErrorStatus(opts, "reauth_required", "token_malformed", "the stored token generation is unreadable; authorize the account again")
	}
	now := nowFn()

	journal, jerr := readRefreshJournal(opts.TokenDir, opts.Label)
	if jerr != nil && !os.IsNotExist(jerr) {
		return refreshErrorStatus(opts, "reauth_required", "refresh_journal_invalid", "the refresh journal is corrupt; authorize the account again")
	}
	if journal != nil {
		if journal.State == "reauth_required" {
			return refreshErrorStatus(opts, "reauth_required", "reauthorization_required", "the refresh grant is no longer valid; authorize the account again")
		}
		// A generation newer than the stored pair means the process died
		// after starting (and possibly completing) the server-side exchange.
		// Never keep presenting the old pair as valid.
		if (journal.State == "rotating" || journal.State == "retry_failed") && pair.Generation < journal.Generation {
			removeCredentialFiles(opts.TokenDir, opts.Label)
			_ = writeRefreshJournal(opts.TokenDir, opts.Label, "reauth_required", journal.Generation)
			return refreshErrorStatus(opts, "reauth_required", "reauthorization_required", "an interrupted refresh may have consumed the old refresh token; authorize the account again")
		}
	}
	if pair.RefreshToken == "" {
		return refreshErrorStatus(opts, "reauth_required", "refresh_token_missing", "the grant has no refresh token; enable expiring tokens and authorize the account again")
	}
	if pair.RefreshExpiresAt > 0 && now.Unix() >= pair.RefreshExpiresAt {
		removeCredentialFiles(opts.TokenDir, opts.Label)
		_ = writeRefreshJournal(opts.TokenDir, opts.Label, "reauth_required", pair.Generation)
		return refreshErrorStatus(opts, "reauth_required", "refresh_token_expired", "the refresh token expired; authorize the account again")
	}
	due := opts.Force || (pair.ExpiresAt > 0 && now.Unix()+opts.SkewSecs >= pair.ExpiresAt)
	if !due {
		st := &tokenRefreshStatus{Label: opts.Label, Status: "ok", Generation: pair.Generation,
			TokenExpiresAt: pair.ExpiresAt, RefreshTokenExpiresAt: pair.RefreshExpiresAt}
		if opts.UpdateSecret {
			updated, uerr := updateProvisionedSecret(opts, pair.AccessToken, pair.Generation)
			st.SecretUpdated = updated
			if uerr != nil {
				st.Status = "failed"
				st.ErrorCode = "secret_update_failed"
				st.Error = oneLine(redact(uerr.Error(), pair.AccessToken))
				saveRefreshStatus(opts, st)
				return st, uerr
			}
		}
		saveRefreshStatus(opts, st)
		return st, nil
	}

	tokenURL := strings.TrimSpace(opts.TokenURL)
	if tokenURL == "" {
		tokenURL = strings.TrimSpace(pair.TokenURL)
	}
	if tokenURL == "" {
		base := strings.TrimRight(opts.APIBase, "/")
		if base == "" || base == "https://api.github.com" {
			base = "https://github.com"
		} else if strings.HasSuffix(base, "/api/v3") {
			base = strings.TrimSuffix(base, "/api/v3")
		}
		tokenURL = base + "/login/oauth/access_token"
	}
	clientID := strings.TrimSpace(opts.ClientID)
	if clientID == "" {
		clientID = strings.TrimSpace(pair.ClientID)
	}
	if clientID == "" || !validClientID(clientID) {
		return refreshErrorStatus(opts, "reauth_required", "refresh_not_configured", "the public client ID is missing; configure it and authorize the account again")
	}

	newGeneration := pair.Generation + 1
	if err := writeRefreshJournal(opts.TokenDir, opts.Label, "rotating", newGeneration); err != nil {
		return refreshErrorStatus(opts, "failed", "refresh_journal_failed", "cannot record the refresh transaction")
	}

	form := url.Values{
		"client_id":     {clientID},
		"grant_type":    {"refresh_token"},
		"refresh_token": {pair.RefreshToken},
	}
	var body []byte
	var code int
	var reqErr error
	for attempt := 1; attempt <= 3; attempt++ {
		// Token exchange is replay-sensitive. A transport error is ambiguous:
		// do not replay the same refresh token in this process. Bound retries
		// apply only to explicit HTTP 429/5xx responses.
		code, body, reqErr = doFormRequest(paths, opts.HTTPClient, tokenURL, form, 1)
		if reqErr != nil {
			break
		}
		if code != http.StatusTooManyRequests && code < 500 {
			break
		}
		if attempt < 3 {
			delay := time.Duration(attempt*250)*time.Millisecond + time.Duration(rand.Intn(100))*time.Millisecond
			time.Sleep(delay)
		}
	}
	if reqErr != nil {
		// A caught transport failure is retryable: keep the old pair and mark
		// the journal `retry`. If the server actually consumed the refresh
		// token, the next attempt receives bad_refresh_token and then requires
		// reauthorization. A crash during the request leaves `rotating`, which
		// still fails closed.
		_ = writeRefreshJournal(opts.TokenDir, opts.Label, "retry", newGeneration)
		c, msg := classifyTransport(reqErr)
		st, e := refreshErrorStatus(opts, "failed", c, "refresh request failed: "+msg)
		return st, e
	}
	if code == http.StatusTooManyRequests || code >= 500 {
		_ = writeRefreshJournal(opts.TokenDir, opts.Label, "retry", newGeneration)
		codeName := "github_unavailable"
		if code == http.StatusTooManyRequests {
			codeName = "github_rate_limited"
		}
		return refreshErrorStatus(opts, "failed", codeName, fmt.Sprintf("GitHub answered %d while refreshing the token; retry later", code))
	}
	var resp struct {
		AccessToken           string `json:"access_token"`
		RefreshToken          string `json:"refresh_token"`
		ExpiresIn             int64  `json:"expires_in"`
		RefreshTokenExpiresIn int64  `json:"refresh_token_expires_in"`
		TokenType             string `json:"token_type"`
		Scope                 string `json:"scope"`
		Error                 string `json:"error"`
		ErrorDescription      string `json:"error_description"`
	}
	if err := json.Unmarshal(body, &resp); err != nil {
		_ = writeRefreshJournal(opts.TokenDir, opts.Label, "reauth_required", newGeneration)
		return refreshErrorStatus(opts, "failed", "github_api_error", fmt.Sprintf("GitHub returned an unexpected refresh response (HTTP %d)", code))
	}
	if resp.Error != "" {
		switch resp.Error {
		case "server_error", "temporarily_unavailable":
			_ = writeRefreshJournal(opts.TokenDir, opts.Label, "retry", newGeneration)
			st, _ := refreshErrorStatus(opts, "failed", "github_unavailable", "GitHub temporarily could not refresh the token; retry later")
			return st, errors.New("GitHub temporarily could not refresh the token")
		default:
			// bad_refresh_token, invalid_grant, expired_token and credential
			// or permission changes all require the account owner to consent
			// again. Remove the unusable pair so stale credentials are never
			// presented as valid.
			removeCredentialFiles(opts.TokenDir, opts.Label)
			_ = writeRefreshJournal(opts.TokenDir, opts.Label, "reauth_required", newGeneration)
			msg := resp.ErrorDescription
			if msg == "" {
				msg = resp.Error
			}
			return refreshErrorStatus(opts, "reauth_required", resp.Error, oneLine(redact(msg, "")))
		}
	}
	if code != http.StatusOK || !plausibleToken(resp.AccessToken) || !plausibleToken(resp.RefreshToken) {
		_ = writeRefreshJournal(opts.TokenDir, opts.Label, "reauth_required", newGeneration)
		return refreshErrorStatus(opts, "reauth_required", "invalid_refresh_response", "GitHub returned an incomplete token pair; authorize the account again")
	}
	accessExpires, err1 := parseRefreshEpoch(nowFn(), resp.ExpiresIn)
	refreshExpires, err2 := parseRefreshEpoch(nowFn(), resp.RefreshTokenExpiresIn)
	if err1 != nil || err2 != nil {
		_ = writeRefreshJournal(opts.TokenDir, opts.Label, "reauth_required", newGeneration)
		return refreshErrorStatus(opts, "reauth_required", "invalid_refresh_lifetime", "GitHub returned an invalid token lifetime; authorize the account again")
	}
	meta := tokenPairMeta{AuthProvider: pair.AuthProvider, ClientID: clientID, TokenURL: tokenURL, APIBase: opts.APIBase}
	if meta.APIBase == "" {
		meta.APIBase = pair.APIBase
	}
	if err := storeOAuthTokenPairLocked(opts.TokenDir, opts.Label, resp.AccessToken, resp.RefreshToken, accessExpires, refreshExpires, meta); err != nil {
		_ = writeRefreshJournal(opts.TokenDir, opts.Label, "reauth_required", newGeneration)
		return refreshErrorStatus(opts, "failed", "token_store_failed", "the refreshed token pair could not be stored")
	}
	// The generation file is durable before the journal is marked committed.
	// A crash in between is recoverable because pair.Generation >= journal.Generation.
	_ = writeRefreshJournal(opts.TokenDir, opts.Label, "committed", newGeneration)
	_ = os.Remove(journalPath(opts.TokenDir, opts.Label))
	st := &tokenRefreshStatus{Label: opts.Label, Status: "ok", Generation: newGeneration,
		TokenExpiresAt: accessExpires, RefreshTokenExpiresAt: refreshExpires}
	if opts.UpdateSecret {
		updated, uerr := updateProvisionedSecret(opts, resp.AccessToken, newGeneration)
		st.SecretUpdated = updated
		if uerr != nil {
			st.Status = "failed"
			st.ErrorCode = "secret_update_failed"
			st.Error = oneLine(redact(uerr.Error(), resp.AccessToken))
			saveRefreshStatus(opts, st)
			return st, uerr
		}
	}
	saveRefreshStatus(opts, st)
	return st, nil
}

// secretSyncMarker is a non-secret record of the token generation already
// synchronized with GT_TOKENS_JSON. It prevents periodic refreshes from
// writing the repository secret when nothing changed.
type secretSyncMarker struct {
	Version    int    `json:"version"`
	Label      string `json:"label"`
	Generation int64  `json:"generation"`
	Pending    bool   `json:"pending,omitempty"`
	Error      string `json:"error,omitempty"`
	UpdatedAt  int64  `json:"updated_at"`
}

func secretSyncMarkerPath(stateDir, label string) string {
	return filepath.Join(stateDir, "secret-sync-"+label+".json")
}

func writeSecretSyncMarker(stateDir, label string, generation int64, pending bool, errMsg string) {
	if stateDir == "" {
		return
	}
	m := &secretSyncMarker{Version: 1, Label: label, Generation: generation, Pending: pending,
		Error: oneLine(redact(errMsg, "")), UpdatedAt: time.Now().Unix()}
	_ = writeJSONAtomic(secretSyncMarkerPath(stateDir, label), m, 0o600)
}

func readSecretSyncMarker(stateDir, label string) (*secretSyncMarker, error) {
	raw, err := readLegacyPrivate(secretSyncMarkerPath(stateDir, label), 4096)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	var m secretSyncMarker
	if err := json.Unmarshal([]byte(raw), &m); err != nil || m.Label != label || m.Generation <= 0 {
		return nil, fmt.Errorf("secret synchronization marker is malformed")
	}
	return &m, nil
}

func recordSecretSynced(stateDir, label string, generation int64) {
	writeSecretSyncMarker(stateDir, label, generation, false, "")
}

// updateProvisionedSecret refreshes GT_TOKENS_JSON with the new access token
// after the router has been offline. The repository is taken from the
// persistent provisioning state; refresh tokens are never placed in a secret.
// It skips the write when the marker matches the generation, the prior sync is
// not pending, and GitHub still reports the secret.
func updateProvisionedSecret(opts tokenRefreshOptions, accessToken string, generation int64) (bool, error) {
	if opts.StateDir == "" {
		return false, fmt.Errorf("state directory is required to update the repository secret")
	}
	stateFile := filepath.Join(opts.StateDir, "provision-"+opts.Label+".json")
	info, statErr := os.Lstat(stateFile)
	if statErr != nil || !info.Mode().IsRegular() || info.Size() > 64*1024 {
		return false, fmt.Errorf("provisioning state is not readable")
	}
	raw, err := os.ReadFile(stateFile)
	if err != nil {
		return false, fmt.Errorf("provisioning state is not readable")
	}
	var st State
	if err := json.Unmarshal([]byte(raw), &st); err != nil || st.Repo == "" {
		return false, fmt.Errorf("provisioning state has no repository")
	}
	parts := strings.SplitN(st.Repo, "/", 2)
	if len(parts) != 2 || parts[0] == "" || parts[1] == "" {
		return false, fmt.Errorf("provisioning state has an invalid repository")
	}
	apiBase := opts.APIBase
	if apiBase == "" {
		apiBase = "https://api.github.com"
	}
	api := newAPIClient(apiBase, accessToken, opts.Label)
	ownerEsc := url.PathEscape(parts[0])
	repoEsc := url.PathEscape(parts[1])
	if generation <= 0 {
		generation = 1
	}
	if marker, merr := readSecretSyncMarker(opts.StateDir, opts.Label); merr == nil && marker != nil &&
		marker.Generation == generation && !marker.Pending {
		// Confirm the secret is still present without rewriting it. Missing or
		// stale metadata proceeds to a real update; a transport error does not.
		status, _, _, gerr := api.do("GET", "/repos/"+ownerEsc+"/"+repoEsc+"/actions/secrets/GT_TOKENS_JSON", nil, true)
		if gerr == nil && status == http.StatusOK {
			return false, nil
		}
		if gerr != nil {
			writeSecretSyncMarker(opts.StateDir, opts.Label, generation, true, gerr.Error())
			code, msg := apiErrorCode(gerr)
			return false, fmt.Errorf("%s: %s", code, msg)
		}
	}
	if err := updateRepoSecret(api, ownerEsc, repoEsc, opts.Label, accessToken); err != nil {
		writeSecretSyncMarker(opts.StateDir, opts.Label, generation, true, err.Error())
		code, msg := apiErrorCode(err)
		return false, fmt.Errorf("%s: %s", code, msg)
	}
	writeSecretSyncMarker(opts.StateDir, opts.Label, generation, false, "")
	return true, nil
}
