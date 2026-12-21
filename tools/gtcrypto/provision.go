// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"bytes"
	"context"
	"crypto/sha1"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const workflowPath = ".github/workflows/gt-rotate-dispatch.yml"

// helperPath is the location the managed workflow executes:
// `node rotate/gh-account-rotator.mjs`. Earlier revisions pushed the helper to
// legacyHelperPath only, which left the rotate job failing with MODULE_NOT_FOUND.
const helperPath = "rotate/gh-account-rotator.mjs"

// legacyHelperPath is still refreshed for repositories provisioned before the
// path alignment. Managed files are never deleted from a target repository.
const legacyHelperPath = "contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs"
const managedMarker = "Zirgozar managed file"
const managedWorkflowMarker = "managed-by: zirgozar-github-tunnel"

var managedPaths = []string{legacyHelperPath, helperPath, workflowPath}

type GitHubUser struct {
	ID    int64  `json:"id"`
	Login string `json:"login"`
	Type  string `json:"type"`
}

type GitHubRepo struct {
	Name          string `json:"name"`
	FullName      string `json:"full_name"`
	HTMLURL       string `json:"html_url"`
	DefaultBranch string `json:"default_branch"`
	Private       bool   `json:"private"`
	Fork          bool   `json:"fork"`
	Archived      bool   `json:"archived"`
	Owner         struct {
		ID    int64  `json:"id"`
		Login string `json:"login"`
	} `json:"owner"`
}

type GitHubContent struct {
	SHA      string `json:"sha"`
	Content  string `json:"content"`
	Encoding string `json:"encoding"`
	Type     string `json:"type"`
}

type GitHubWorkflow struct {
	ID    int64  `json:"id"`
	State string `json:"state"`
	Path  string `json:"path"`
}

type GitHubRun struct {
	ID           int64  `json:"id"`
	Name         string `json:"name"`
	DisplayTitle string `json:"display_title"`
	Status       string `json:"status"`
	Conclusion   string `json:"conclusion"`
	HTMLURL      string `json:"html_url"`
	HeadBranch   string `json:"head_branch"`
	Event        string `json:"event"`
	CreatedAt    string `json:"created_at"`
}

type GitHubJob struct {
	ID         int64        `json:"id"`
	Name       string       `json:"name"`
	Status     string       `json:"status"`
	Conclusion string       `json:"conclusion"`
	Steps      []GitHubStep `json:"steps"`
}

type GitHubStep struct {
	Name       string `json:"name"`
	Status     string `json:"status"`
	Conclusion string `json:"conclusion"`
}

type Provisioner struct {
	Store  *ProvisionStore
	Client *GitHubClient
	Config ProvisionConfig
}

func (p *Provisioner) user(ctx context.Context, token string) (*GitHubUser, *GitHubError) {
	var user GitHubUser
	_, failure := p.Client.api(ctx, http.MethodGet, "/user", token, "identity", nil, &user)
	if failure != nil {
		return nil, failure
	}
	if user.ID <= 0 || user.Login == "" || !regexpLogin(user.Login) || (user.Type != "" && user.Type != "User") {
		return nil, &GitHubError{Code: "invalid_github_identity", Operation: "identity"}
	}
	return &user, nil
}

func regexpLogin(value string) bool {
	if len(value) < 1 || len(value) > 39 {
		return false
	}
	for _, c := range value {
		if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
			return false
		}
	}
	return true
}

type legacyOAuthTokenPair struct {
	Version          int    `json:"version"`
	AuthProvider     string `json:"auth_provider,omitempty"`
	Label            string `json:"label"`
	AccessToken      string `json:"access_token"`
	RefreshToken     string `json:"refresh_token,omitempty"`
	ExpiresAt        int64  `json:"expires_at,omitempty"`
	RefreshExpiresAt int64  `json:"refresh_token_expires_at,omitempty"`
	ClientID         string `json:"client_id,omitempty"`
}

// migrateLegacyTokenPair imports only PR #21 GitHub App Device Flow generations.
// The source .pair file is deliberately retained until an operator has verified
// the new account state; an old OAuth App pair is never relabelled as a GitHub App.
func (p *Provisioner) migrateLegacyTokenPair(label string) (*Account, *GitHubError) {
	if err := ensurePrivateDirectory(p.Config.TokenDir); err != nil {
		return nil, &GitHubError{Code: "unsafe_token_directory", Operation: "credentials"}
	}
	path := filepath.Join(p.Config.TokenDir, label+".pair")
	raw, err := readPrivateFile(path, 16*1024)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, &GitHubError{Code: "legacy_token_pair_unreadable", Operation: "credentials"}
	}
	defer wipe(raw)
	if err := validateJSONNoDuplicateKeys(raw); err != nil {
		return nil, &GitHubError{Code: "legacy_token_pair_invalid", Operation: "credentials"}
	}
	var pair legacyOAuthTokenPair
	if err := json.Unmarshal(raw, &pair); err != nil || pair.Version != 1 || pair.Label != label ||
		len(pair.AccessToken) < 8 || len(pair.AccessToken) > 4096 || strings.ContainsAny(pair.AccessToken, "\r\n\t ") ||
		(pair.RefreshToken != "" && (len(pair.RefreshToken) < 8 || len(pair.RefreshToken) > 4096 || strings.ContainsAny(pair.RefreshToken, "\r\n\t "))) {
		return nil, &GitHubError{Code: "legacy_token_pair_invalid", Operation: "credentials"}
	}
	if pair.AuthProvider != "github_app_device_flow" {
		return nil, &GitHubError{Code: "reauthorization_required", Operation: "oauth"}
	}
	clientID := pair.ClientID
	if clientID == "" {
		clientID = p.Config.ClientID
	}
	if !clientIDPattern.MatchString(clientID) {
		return nil, &GitHubError{Code: "reauthorization_required", Operation: "oauth"}
	}
	account := &Account{Label: label, Kind: "app", ClientID: clientID, AccessToken: pair.AccessToken,
		RefreshToken: pair.RefreshToken, ExpiresAt: pair.ExpiresAt, RefreshExpiresAt: pair.RefreshExpiresAt}
	if account.RefreshToken == "" || account.RefreshExpiresAt > 0 && account.RefreshExpiresAt <= time.Now().Unix() {
		account.Reauthorize = true
	}
	if err := p.Store.saveAccount(account); err != nil {
		return nil, &GitHubError{Code: "account_state_write_failed", Operation: "credentials"}
	}
	return account, nil
}

func (p *Provisioner) token(ctx context.Context, job *ProvisionJob) (*Account, string, *GitHubError) {
	account, err := p.Store.account(job.Label)
	if err != nil {
		return nil, "", &GitHubError{Code: "account_state_unreadable", Operation: "credentials"}
	}
	if account == nil {
		migrated, failure := p.migrateLegacyTokenPair(job.Label)
		if failure != nil {
			return nil, "", failure
		}
		account = migrated
		if account == nil {
			account = &Account{Label: job.Label, Kind: "pat"}
		}
	}
	if account.Kind == "app" {
		if account.Reauthorize || account.RefreshExpiresAt > 0 && account.RefreshExpiresAt <= time.Now().Unix() {
			account.Reauthorize = true
			_ = p.Store.saveAccount(account)
			return account, "", &GitHubError{Code: "reauthorization_required", Operation: "oauth"}
		}
		if account.AccessToken != "" && account.ExpiresAt > time.Now().Unix()+60 {
			if err := p.mirrorToken(job.Label, account.AccessToken); err != nil {
				return account, "", &GitHubError{Code: "credential_mirror_failed", Operation: "credentials"}
			}
			return account, account.AccessToken, nil
		}
		if account.RefreshToken == "" {
			return account, "", &GitHubError{Code: "reauthorization_required", Operation: "oauth"}
		}
		if p.Store.refreshInterrupted(job.Label) {
			account.AccessToken, account.RefreshToken = "", ""
			account.Reauthorize = true
			_ = p.Store.saveAccount(account)
			_ = p.Store.clearRefresh(job.Label)
			return account, "", &GitHubError{Code: "reauthorization_required", Operation: "oauth"}
		}
		if err := p.Store.beginRefresh(job.Label); err != nil {
			return account, "", &GitHubError{Code: "refresh_journal_failed", Operation: "credentials"}
		}
		clientID := account.ClientID
		if clientID == "" {
			clientID = p.Config.ClientID
		}
		if !clientIDPattern.MatchString(clientID) {
			return account, "", &GitHubError{Code: "reauthorization_required", Operation: "oauth"}
		}
		pair, failure := p.Client.Refresh(ctx, clientID, account.RefreshToken)
		if failure != nil {
			if failure.Code == "bad_refresh_token" || failure.Code == "invalid_grant" || failure.Code == "access_denied" || failure.Code == "incorrect_client_credentials" || failure.Code == "github_app_expiring_tokens_required" {
				account.Reauthorize = true
				_ = p.Store.saveAccount(account)
				_ = p.Store.clearRefresh(job.Label)
				return account, "", &GitHubError{Code: "reauthorization_required", Operation: "oauth"}
			}
			return account, "", failure
		}
		account.AccessToken, account.RefreshToken = pair.AccessToken, pair.RefreshToken
		account.ExpiresAt, account.RefreshExpiresAt = pair.ExpiresAt, pair.RefreshExpiresAt
		account.Reauthorize = false
		if err := p.Store.saveAccount(account); err != nil {
			return account, "", &GitHubError{Code: "credential_state_write_failed", Operation: "credentials"}
		}
		if err := p.Store.clearRefresh(job.Label); err != nil {
			return account, "", &GitHubError{Code: "refresh_journal_failed", Operation: "credentials"}
		}
		if err := p.mirrorToken(job.Label, account.AccessToken); err != nil {
			return account, "", &GitHubError{Code: "credential_mirror_failed", Operation: "credentials"}
		}
		return account, account.AccessToken, nil
	}
	if err := ensurePrivateDirectory(p.Config.TokenDir); err != nil {
		return account, "", &GitHubError{Code: "unsafe_token_directory", Operation: "credentials"}
	}
	data, err := readPrivateFile(filepath.Join(p.Config.TokenDir, job.Label), 4096)
	if err != nil {
		return account, "", &GitHubError{Code: "token_not_found", Operation: "credentials"}
	}
	token := strings.TrimSpace(string(data))
	if len(token) < 20 || len(token) > 4096 || strings.ContainsAny(token, "\r\n\t ") {
		return account, "", &GitHubError{Code: "invalid_token_format", Operation: "credentials"}
	}
	return account, token, nil
}

func (p *Provisioner) mirrorToken(label, token string) error {
	if err := ensurePrivateDirectory(p.Config.TokenDir); err != nil {
		return err
	}
	path := filepath.Join(p.Config.TokenDir, label)
	if data, err := readPrivateFile(path, 4096); err == nil && string(data) == token {
		return nil
	}
	return atomicPrivateWrite(path, []byte(token))
}

func (p *Provisioner) identify(ctx context.Context, job *ProvisionJob, account *Account, token string) *GitHubError {
	user, failure := p.user(ctx, token)
	if failure != nil {
		if account.Kind == "app" && failure.Code == "invalid_or_revoked_token" {
			account.Reauthorize = true
			if err := p.Store.saveAccount(account); err != nil {
				return &GitHubError{Code: "account_state_write_failed", Operation: "identity"}
			}
		}
		return failure
	}
	accounts, err := p.Store.accounts()
	if err != nil {
		return &GitHubError{Code: "account_state_unreadable", Operation: "identity"}
	}
	if account.ID != 0 && account.ID != user.ID {
		return &GitHubError{Code: "account_identity_changed", Operation: "identity"}
	}
	for _, other := range accounts {
		if other.ID == user.ID && other.Label != job.Label {
			return &GitHubError{Code: "duplicate_account_identity:" + other.Label, Operation: "identity"}
		}
	}
	account.ID, account.Login = user.ID, user.Login
	if err := p.Store.saveAccount(account); err != nil {
		return &GitHubError{Code: "account_state_write_failed", Operation: "identity"}
	}
	job.AccountID, job.Login, job.IdentityVerified = user.ID, user.Login, true
	return nil
}

func (p *Provisioner) repo(ctx context.Context, token, owner, visibility string) (*GitHubRepo, bool, *GitHubError) {
	path := "/repos/" + url.PathEscape(owner) + "/" + url.PathEscape(p.Config.Repo)
	var repo GitHubRepo
	_, failure := p.Client.api(ctx, http.MethodGet, path, token, "metadata", nil, &repo)
	if failure == nil {
		if repo.Owner.ID == 0 || !strings.EqualFold(repo.Owner.Login, owner) || repo.Name == "" || repo.Fork || repo.Archived {
			return nil, false, &GitHubError{Code: "repository_owner_mismatch", Operation: "repository"}
		}
		return &repo, false, nil
	}
	if failure.Status != 404 {
		return nil, false, failure
	}
	_, failure = p.Client.api(ctx, http.MethodPost, "/user/repos", token, "repository creation", map[string]any{"name": p.Config.Repo, "private": visibility != "public", "auto_init": false, "description": "Zirgozar GitHub Tunnel control plane"}, &repo)
	if failure != nil {
		return nil, false, failure
	}
	if repo.Name == "" || repo.Owner.ID == 0 || !strings.EqualFold(repo.Owner.Login, owner) {
		return nil, false, &GitHubError{Code: "repository_owner_mismatch", Operation: "repository creation"}
	}
	return &repo, true, nil
}

func (p *Provisioner) branch(ctx context.Context, token, owner, branch, defaultBranch string, created bool) *GitHubError {
	if branch == defaultBranch && created {
		return nil
	}
	base := "/repos/" + url.PathEscape(owner) + "/" + url.PathEscape(p.Config.Repo)
	var ref struct {
		Object struct {
			SHA string `json:"sha"`
		} `json:"object"`
	}
	_, failure := p.Client.api(ctx, http.MethodGet, base+"/git/ref/heads/"+url.PathEscape(branch), token, "contents", nil, &ref)
	if failure == nil && ref.Object.SHA != "" {
		return nil
	}
	if failure != nil && failure.Status != 404 && failure.Code != "repository_empty" {
		return failure
	}
	if branch == defaultBranch && (failure == nil || failure.Status == 404 || failure.Code == "repository_empty") {
		return nil
	}
	if defaultBranch == "" {
		return &GitHubError{Code: "repository_default_branch_unknown", Operation: "contents"}
	}
	_, failure = p.Client.api(ctx, http.MethodGet, base+"/git/ref/heads/"+url.PathEscape(defaultBranch), token, "contents", nil, &ref)
	if failure != nil {
		return failure
	}
	if ref.Object.SHA == "" {
		return &GitHubError{Code: "repository_default_branch_unknown", Operation: "contents"}
	}
	_, failure = p.Client.api(ctx, http.MethodPost, base+"/git/refs", token, "contents", map[string]any{"ref": "refs/heads/" + branch, "sha": ref.Object.SHA}, nil)
	if failure != nil && failure.Status != 422 {
		return failure
	}
	_, failure = p.Client.api(ctx, http.MethodGet, base+"/git/ref/heads/"+url.PathEscape(branch), token, "contents", nil, &ref)
	if failure != nil || ref.Object.SHA == "" {
		return &GitHubError{Code: "branch_creation_unverified", Operation: "contents"}
	}
	return nil
}

func gitBlobSHA(data []byte) string {
	h := sha1.New()
	fmt.Fprintf(h, "blob %d\x00", len(data))
	_, _ = h.Write(data)
	return fmt.Sprintf("%x", h.Sum(nil))
}

func (p *Provisioner) file(ctx context.Context, token, owner, branch, path string) *GitHubError {
	data, err := os.ReadFile(filepath.Join(p.Config.SourceDir, filepath.Base(path)))
	if err != nil || len(data) == 0 || len(data) > 256*1024 || !bytes.Contains(data, []byte(managedMarker)) || (path == workflowPath && !bytes.Contains(data, []byte(managedWorkflowMarker))) {
		return &GitHubError{Code: "managed_source_missing_or_unmarked", Operation: "contents"}
	}
	base := "/repos/" + url.PathEscape(owner) + "/" + url.PathEscape(p.Config.Repo) + "/contents/" + path
	var existing GitHubContent
	_, failure := p.Client.api(ctx, http.MethodGet, base+"?ref="+url.QueryEscape(branch), token, "contents", nil, &existing)
	if failure != nil && failure.Status != 404 && failure.Code != "repository_empty" {
		return failure
	}
	if failure == nil {
		if existing.Type != "" && existing.Type != "file" {
			return &GitHubError{Code: "managed_path_is_not_a_file", Operation: "contents"}
		}
		decoded, err := base64.StdEncoding.DecodeString(strings.ReplaceAll(existing.Content, "\n", ""))
		if err == nil && bytes.Equal(decoded, data) {
			return nil
		}
		if err != nil || !bytes.Contains(decoded, []byte(managedMarker)) || (path == workflowPath && !bytes.Contains(decoded, []byte(managedWorkflowMarker))) {
			if path == workflowPath {
				return &GitHubError{Code: "workflow_owned_by_user", Operation: "workflows"}
			}
			return &GitHubError{Code: "managed_file_conflict", Operation: "contents"}
		}
	}
	body := map[string]any{"message": "chore: update Zirgozar GitHub Tunnel control plane", "content": base64.StdEncoding.EncodeToString(data), "branch": branch}
	if existing.SHA != "" {
		body["sha"] = existing.SHA
	}
	operation := "contents"
	if strings.HasPrefix(path, ".github/workflows/") {
		operation = "workflows"
	}
	_, failure = p.Client.api(ctx, http.MethodPut, base, token, operation, body, nil)
	if failure != nil {
		return failure
	}
	_, failure = p.Client.api(ctx, http.MethodGet, base+"?ref="+url.QueryEscape(branch), token, "contents", nil, &existing)
	if failure != nil {
		return failure
	}
	decoded, err := base64.StdEncoding.DecodeString(strings.ReplaceAll(existing.Content, "\n", ""))
	if err != nil || !bytes.Equal(decoded, data) || existing.SHA != gitBlobSHA(data) {
		return &GitHubError{Code: "managed_file_verification_failed", Operation: "contents"}
	}
	return nil
}

// verifyDefaultWorkflow proves that the managed workflow exists on the
// repository default branch with the exact local content. GitHub only accepts
// workflow_dispatch when the workflow is present on the default branch.
func (p *Provisioner) verifyDefaultWorkflow(ctx context.Context, token, owner, defaultBranch string) *GitHubError {
	data, err := os.ReadFile(filepath.Join(p.Config.SourceDir, filepath.Base(workflowPath)))
	if err != nil || len(data) == 0 || !bytes.Contains(data, []byte(managedWorkflowMarker)) {
		return &GitHubError{Code: "managed_source_missing_or_unmarked", Operation: "workflows"}
	}
	base := "/repos/" + url.PathEscape(owner) + "/" + url.PathEscape(p.Config.Repo) + "/contents/" + workflowPath
	var existing GitHubContent
	_, failure := p.Client.api(ctx, http.MethodGet, base+"?ref="+url.QueryEscape(defaultBranch), token, "contents", nil, &existing)
	if failure != nil {
		if failure.Status == 404 || failure.Code == "repository_empty" {
			return &GitHubError{Code: "workflow_default_branch_missing", Operation: "workflows"}
		}
		return failure
	}
	decoded, err := base64.StdEncoding.DecodeString(strings.ReplaceAll(existing.Content, "\n", ""))
	if err != nil || !bytes.Equal(decoded, data) || existing.SHA != gitBlobSHA(data) {
		return &GitHubError{Code: "workflow_default_branch_missing", Operation: "workflows"}
	}
	return nil
}

func (p *Provisioner) files(ctx context.Context, token, owner, branch string, repo *GitHubRepo, created bool) *GitHubError {
	defaultBranch := repo.DefaultBranch
	if defaultBranch == "" {
		return &GitHubError{Code: "repository_default_branch_unknown", Operation: "contents"}
	}
	// The control plane lives on the default branch so workflow_dispatch works.
	// Preserve every unrelated file; each managed path is verified after write.
	for _, path := range managedPaths {
		if failure := p.file(ctx, token, owner, defaultBranch, path); failure != nil {
			return failure
		}
	}
	if failure := p.verifyDefaultWorkflow(ctx, token, owner, defaultBranch); failure != nil {
		return failure
	}
	if branch == defaultBranch {
		return nil
	}
	if failure := p.branch(ctx, token, owner, branch, defaultBranch, created); failure != nil {
		return failure
	}
	for _, path := range managedPaths {
		if failure := p.file(ctx, token, owner, branch, path); failure != nil {
			return failure
		}
	}
	return nil
}

func (p *Provisioner) secret(ctx context.Context, token, owner, label string, account *Account, job *ProvisionJob) *GitHubError {
	if account.Kind == "app" {
		return nil
	}
	base := "/repos/" + url.PathEscape(owner) + "/" + url.PathEscape(p.Config.Repo) + "/actions/secrets"
	var existing struct {
		Name string `json:"name"`
	}
	_, failure := p.Client.api(ctx, http.MethodGet, base+"/GT_TOKENS_JSON", token, "secrets", nil, &existing)
	if failure == nil {
		if existing.Name != "GT_TOKENS_JSON" {
			return &GitHubError{Code: "secret_verification_failed", Operation: "secrets"}
		}
		if job.SecretState == "verified" {
			return nil
		}
		job.SecretState = "existing_unmodified"
		if !job.SecretAcknowledged {
			return &GitHubError{Code: "existing_secret_unmodified", Operation: "secrets"}
		}
		return nil
	}
	if failure.Status != 404 {
		return failure
	}
	var key struct {
		KeyID string `json:"key_id"`
		Key   string `json:"key"`
	}
	_, failure = p.Client.api(ctx, http.MethodGet, base+"/public-key", token, "secrets", nil, &key)
	if failure != nil {
		return failure
	}
	if key.KeyID == "" || key.Key == "" {
		return &GitHubError{Code: "invalid_repository_public_key", Operation: "secrets"}
	}
	pool, _ := json.Marshal(map[string]string{label: token})
	sealed, err := sealSecret(pool, key.Key)
	if err != nil {
		return &GitHubError{Code: "invalid_repository_public_key", Operation: "secrets"}
	}
	_, failure = p.Client.api(ctx, http.MethodPut, base+"/GT_TOKENS_JSON", token, "secrets", map[string]any{"encrypted_value": sealed, "key_id": key.KeyID}, nil)
	if failure != nil {
		return failure
	}
	var secret struct {
		Name string `json:"name"`
	}
	_, failure = p.Client.api(ctx, http.MethodGet, base+"/GT_TOKENS_JSON", token, "secrets", nil, &secret)
	if failure != nil || secret.Name != "GT_TOKENS_JSON" {
		return &GitHubError{Code: "secret_verification_failed", Operation: "secrets"}
	}
	return nil
}

func (p *Provisioner) variable(ctx context.Context, token, owner, name, value string) *GitHubError {
	base := "/repos/" + url.PathEscape(owner) + "/" + url.PathEscape(p.Config.Repo) + "/actions/variables"
	var current struct {
		Name  string `json:"name"`
		Value string `json:"value"`
	}
	_, failure := p.Client.api(ctx, http.MethodGet, base+"/"+name, token, "variables", nil, &current)
	if failure == nil && current.Value == value {
		return nil
	}
	if failure != nil && failure.Status != 404 {
		return failure
	}
	if failure == nil {
		_, failure = p.Client.api(ctx, http.MethodPatch, base+"/"+name, token, "variables", map[string]any{"name": name, "value": value}, nil)
	} else {
		_, failure = p.Client.api(ctx, http.MethodPost, base, token, "variables", map[string]any{"name": name, "value": value}, nil)
	}
	if failure != nil {
		return failure
	}
	_, failure = p.Client.api(ctx, http.MethodGet, base+"/"+name, token, "variables", nil, &current)
	if failure != nil || current.Value != value {
		return &GitHubError{Code: "variable_verification_failed", Operation: "variables"}
	}
	return nil
}

func (p *Provisioner) workflow(ctx context.Context, token, owner string) (*GitHubWorkflow, *GitHubError) {
	base := "/repos/" + url.PathEscape(owner) + "/" + url.PathEscape(p.Config.Repo) + "/actions/workflows/gt-rotate-dispatch.yml"
	var workflow GitHubWorkflow
	_, failure := p.Client.api(ctx, http.MethodGet, base, token, "actions", nil, &workflow)
	if failure != nil {
		if failure.Status == 404 {
			return nil, &GitHubError{Code: "workflow_not_recognized", Operation: "actions", Status: 404}
		}
		return nil, failure
	}
	if workflow.ID == 0 || workflow.Path != workflowPath {
		return nil, &GitHubError{Code: "workflow_not_recognized", Operation: "actions"}
	}
	if workflow.State != "active" {
		_, failure = p.Client.api(ctx, http.MethodPut, base+"/enable", token, "actions", nil, nil)
		if failure != nil {
			return nil, failure
		}
		_, failure = p.Client.api(ctx, http.MethodGet, base, token, "actions", nil, &workflow)
		if failure != nil || workflow.State != "active" {
			return nil, &GitHubError{Code: "workflow_enable_unverified", Operation: "actions"}
		}
	}
	return &workflow, nil
}

func workflowRequestTitle(requestID string) string {
	return "GitHub Tunnel rotation [" + requestID + "]"
}

func (p *Provisioner) findRun(ctx context.Context, token, owner string, job *ProvisionJob) *GitHubError {
	base := "/repos/" + url.PathEscape(owner) + "/" + url.PathEscape(p.Config.Repo) + "/actions/workflows/gt-rotate-dispatch.yml"
	branch := job.Branch
	if branch == "" {
		branch = p.Config.Branch
	}
	var selected *GitHubRun
	for page := 1; page <= 3; page++ {
		var list struct {
			Runs []GitHubRun `json:"workflow_runs"`
		}
		query := "?event=workflow_dispatch&branch=" + url.QueryEscape(branch) + "&per_page=100&page=" + strconv.Itoa(page)
		_, failure := p.Client.api(ctx, http.MethodGet, base+"/runs"+query, token, "actions", nil, &list)
		if failure != nil {
			return failure
		}
		for _, run := range list.Runs {
			title := run.DisplayTitle
			if title == "" {
				title = run.Name
			}
			if run.ID <= 0 || run.HeadBranch != branch || run.Event != "workflow_dispatch" || title != workflowRequestTitle(job.DispatchRequestID) {
				continue
			}
			if selected == nil || run.ID < selected.ID {
				copy := run
				selected = &copy
			}
		}
		if len(list.Runs) < 100 {
			break
		}
	}
	if selected == nil {
		return &GitHubError{Code: "workflow_run_pending", Operation: "actions"}
	}
	job.RunID, job.RunURL = selected.ID, selected.HTMLURL
	return p.Store.saveJobError(job)
}

func (p *Provisioner) dispatch(ctx context.Context, token, owner string, job *ProvisionJob) *GitHubError {
	base := "/repos/" + url.PathEscape(owner) + "/" + url.PathEscape(p.Config.Repo) + "/actions/workflows/gt-rotate-dispatch.yml"
	if job.RunID > 0 {
		return nil
	}
	branch := job.Branch
	if branch == "" {
		branch = p.Config.Branch
	}
	if job.DispatchRequestID == "" {
		// Old jobs only recorded a timestamp before POST. That cannot distinguish
		// our dry run from a manual dispatch or prove that POST succeeded. Start
		// a correlated attempt instead; a possible old dry run is harmless.
		job.DispatchAt, job.DispatchAccepted, job.RunDeadline = 0, false, 0
		job.DispatchRequestID = jobID()
		if failure := p.Store.saveJobError(job); failure != nil {
			return failure
		}
	}
	if job.DispatchAt > 0 && !job.DispatchAccepted {
		failure := p.findRun(ctx, token, owner, job)
		if failure == nil || failure.Code != "workflow_run_pending" {
			return failure
		}
		if time.Now().Unix()-job.DispatchAt < 30 {
			return failure
		}
	}
	if job.DispatchAt == 0 || !job.DispatchAccepted {
		if job.DispatchAt == 0 {
			job.RunDeadline = 0
		}
		job.DispatchAt = time.Now().Unix()
		if failure := p.Store.saveJobError(job); failure != nil {
			return failure
		}
		var result struct {
			WorkflowRunID int64 `json:"workflow_run_id"`
		}
		mode := "pat"
		appAccount := false
		if account, err := p.Store.account(job.Label); err == nil && account != nil && account.Kind == "app" {
			mode = "github-app"
			appAccount = true
		}
		// The router verification dispatch is a real one-account run: confirm=rotate
		// lets the managed workflow execute the preview, pick, credential check,
		// outcome report and cursor save without any manual input or repository
		// variable. The forced account label still follows all anti-ban rules.
		//
		// When provisioning preserved an existing GT_TOKENS_JSON secret, this job
		// does not know which labels that pool holds. Forcing this job's label can
		// name a label the pool does not contain, which makes the rotator exit 5
		// (missing_token) and fails the run before any step can verify anything.
		// Leaving the account empty lets the repository's own pool choose the
		// account, and every anti-ban rule still applies to that selection.
		accountInput := job.Label
		if !appAccount && job.SecretState == "existing_unmodified" {
			accountInput = ""
		}
		_, failure := p.Client.api(ctx, http.MethodPost, base+"/dispatches", token, "actions", map[string]any{"ref": branch, "inputs": map[string]string{"dry_run": "false", "confirm": "rotate", "account": accountInput, "request_id": job.DispatchRequestID, "control_mode": mode}}, &result)
		if failure != nil {
			// A 4xx is a rejection, not a queued run. Clear the attempt so a
			// retry resends. Network/5xx errors are ambiguous: first look for the
			// same correlation ID, then resend after 30s if GitHub has no run.
			if failure.Status >= 400 && failure.Status < 500 {
				job.DispatchAt, job.RunDeadline = 0, 0
				if err := p.Store.saveJobError(job); err != nil {
					return err
				}
			}
			return failure
		}
		job.DispatchAccepted = true
		if result.WorkflowRunID > 0 {
			job.RunID = result.WorkflowRunID
		}
		if failure := p.Store.saveJobError(job); failure != nil {
			return failure
		}
		if job.RunID > 0 {
			return nil
		}
	}
	return p.findRun(ctx, token, owner, job)
}

func (p *Provisioner) run(ctx context.Context, token, owner string, job *ProvisionJob) *GitHubError {
	base := "/repos/" + url.PathEscape(owner) + "/" + url.PathEscape(p.Config.Repo) + "/actions/runs/" + strconv.FormatInt(job.RunID, 10)
	var run GitHubRun
	_, failure := p.Client.api(ctx, http.MethodGet, base, token, "actions", nil, &run)
	if failure != nil {
		if failure.Status == 404 {
			return &GitHubError{Code: "workflow_run_pending", Operation: "actions", Status: 404}
		}
		return failure
	}
	job.RunURL = run.HTMLURL
	if job.Branch != "" && run.HeadBranch != "" && run.HeadBranch != job.Branch || run.Event != "" && run.Event != "workflow_dispatch" {
		return &GitHubError{Code: "workflow_run_mismatch", Operation: "actions"}
	}
	if job.DispatchRequestID != "" && (run.DisplayTitle != "" && run.DisplayTitle != workflowRequestTitle(job.DispatchRequestID) || run.Name != "" && run.Name != "GitHub Tunnel rotation" && run.Name != workflowRequestTitle(job.DispatchRequestID)) {
		return &GitHubError{Code: "workflow_run_mismatch", Operation: "actions"}
	}
	if run.Status != "completed" {
		return &GitHubError{Code: "workflow_run_pending", Operation: "actions"}
	}
	job.RunConclusion = run.Conclusion
	var jobs struct {
		Jobs []GitHubJob `json:"jobs"`
	}
	_, failure = p.Client.api(ctx, http.MethodGet, base+"/jobs?per_page=100", token, "actions", nil, &jobs)
	if failure != nil {
		return failure
	}
	if len(jobs.Jobs) == 0 {
		return &GitHubError{Code: "workflow_jobs_not_found", Operation: "actions"}
	}
	for _, item := range jobs.Jobs {
		if item.Status != "completed" {
			return &GitHubError{Code: "workflow_run_pending", Operation: "actions"}
		}
		if item.Conclusion == "failure" || item.Conclusion == "cancelled" || item.Conclusion == "timed_out" {
			return &GitHubError{Code: "workflow_job_failed:" + redact(item.Name), Operation: "actions"}
		}
		if item.Conclusion != "success" && item.Conclusion != "skipped" {
			return &GitHubError{Code: "workflow_job_unconfirmed", Operation: "actions"}
		}
	}
	if run.Conclusion != "success" {
		return &GitHubError{Code: "workflow_run_" + strings.ToLower(run.Conclusion), Operation: "actions"}
	}
	for _, item := range jobs.Jobs {
		if item.Name != "rotate" {
			continue
		}
		if item.Status != "completed" || item.Conclusion != "success" {
			return &GitHubError{Code: "workflow_jobs_skipped", Operation: "actions"}
		}
		appAccount := false
		if account, err := p.Store.account(job.Label); err == nil && account != nil && account.Kind == "app" {
			appAccount = true
		}
		stepName := "Pick the next account (round-robin, persisted cursor)"
		if appAccount {
			stepName = "Verify GitHub App control plane (no user token)"
		}
		// A PAT verification run is only verified when the pick, the credential
		// check and the outcome report all ran. A pick that ends with exit 4
		// (nothing eligible right now) marks the later steps skipped; accepting
		// the green pick step alone would report a credential as verified when
		// it was never checked.
		required := []string{stepName}
		if !appAccount {
			required = append(required, "Verify the selected account credential", "Report the real credential outcome")
		}
		for _, name := range required {
			var found *GitHubStep
			for index := range item.Steps {
				if item.Steps[index].Name == name {
					found = &item.Steps[index]
					break
				}
			}
			if found == nil {
				if name != stepName {
					return &GitHubError{Code: "workflow_verification_step_skipped", Operation: "actions"}
				}
				if !appAccount {
					// Compatibility with router dispatches queued before this revision:
					// those were dry runs whose verification step was the preview.
					for _, step := range item.Steps {
						if step.Name == "Preview the next account (dry run, no state change)" && step.Status == "completed" && step.Conclusion == "success" {
							return nil
						}
					}
				}
				return &GitHubError{Code: "workflow_verification_step_unconfirmed", Operation: "actions"}
			}
			if found.Status != "completed" || found.Conclusion != "success" {
				return &GitHubError{Code: "workflow_verification_step_skipped", Operation: "actions"}
			}
		}
		return nil
	}
	return &GitHubError{Code: "workflow_managed_job_not_found", Operation: "actions"}
}

func (p *Provisioner) provision(ctx context.Context, job *ProvisionJob) *GitHubError {
	account, token, failure := p.token(ctx, job)
	if failure != nil {
		return failure
	}
	if failure := p.identify(ctx, job, account, token); failure != nil {
		return failure
	}
	if job.Visibility == "" {
		job.Visibility = p.Config.Visibility
		if job.Visibility == "" {
			if p.Config.Private {
				job.Visibility = "private"
			} else {
				job.Visibility = "public"
			}
		}
		if failure := p.Store.saveJobError(job); failure != nil {
			return failure
		}
	}
	if job.Visibility != "private" && job.Visibility != "public" {
		return &GitHubError{Code: "invalid_visibility", Operation: "configuration"}
	}
	if job.Kind == "diagnose" {
		job.Stage = "identity_verified"
		job.State = "complete"
		return nil
	}
	if !repoPattern.MatchString(p.Config.Repo) || strings.EqualFold(p.Config.Repo, "zirgozar") {
		return &GitHubError{Code: "invalid_or_reserved_repository_name", Operation: "configuration"}
	}
	if p.Config.Branch != "" && (!branchPattern.MatchString(p.Config.Branch) || strings.Contains(p.Config.Branch, "..") || strings.HasSuffix(p.Config.Branch, "/")) {
		return &GitHubError{Code: "invalid_target_branch", Operation: "configuration"}
	}
	job.Stage = "repository"
	_ = p.Store.saveJob(job)
	repo, created, failure := p.repo(ctx, token, account.Login, job.Visibility)
	if failure != nil {
		return failure
	}
	if repo.Owner.ID != account.ID {
		return &GitHubError{Code: "repository_owner_mismatch", Operation: "repository"}
	}
	// Existing repositories are never converted. A private request must use a
	// private repository; a public request may safely reuse a private one.
	if job.Visibility == "private" && !repo.Private {
		return &GitHubError{Code: "target_repository_is_not_private", Operation: "repository"}
	}
	job.RepoURL = repo.HTMLURL
	job.RepoCreated = job.RepoCreated || created
	// An explicit per-job branch wins. Otherwise an existing repository's
	// default branch is authoritative; the process-wide value is only a
	// fallback for an empty repository. Persisting this selection also lets a
	// retry survive a transient repository response with no default_branch.
	targetBranch := strings.TrimSpace(job.Branch)
	if targetBranch == "" {
		targetBranch = strings.TrimSpace(repo.DefaultBranch)
	}
	if targetBranch == "" {
		targetBranch = strings.TrimSpace(p.Config.Branch)
	}
	if repo.DefaultBranch == "" {
		if targetBranch == "" {
			targetBranch = "main"
		}
		repo.DefaultBranch = targetBranch
	}
	if !branchPattern.MatchString(targetBranch) || strings.Contains(targetBranch, "..") || strings.HasSuffix(targetBranch, "/") {
		return &GitHubError{Code: "invalid_target_branch", Operation: "configuration"}
	}
	job.Branch = targetBranch
	job.Stage = "files"
	_ = p.Store.saveJob(job)
	if failure := p.files(ctx, token, account.Login, job.Branch, repo, job.RepoCreated); failure != nil {
		return failure
	}
	job.FilesState = "verified"
	job.Stage = "secrets"
	_ = p.Store.saveJob(job)
	if failure := p.secret(ctx, token, account.Login, job.Label, account, job); failure != nil {
		return failure
	}
	if account.Kind == "app" {
		job.SecretState = "not_required_github_token"
	} else if job.SecretState != "existing_unmodified" {
		job.SecretState = "verified"
	}
	job.Stage = "variables"
	_ = p.Store.saveJob(job)
	if account.Kind == "app" || p.Config.Rotate {
		mode := "pat"
		if account.Kind == "app" {
			mode = "github-app"
		}
		if failure := p.variable(ctx, token, account.Login, "GT_CONTROL_MODE", mode); failure != nil {
			return failure
		}
	}
	if p.Config.Rotate {
		if failure := p.variable(ctx, token, account.Login, "GT_ROTATE_ENABLED", "true"); failure != nil {
			return failure
		}
		job.VariableState = "verified_rotation_enabled"
	} else {
		job.VariableState = "verified_rotation_not_requested"
	}
	job.Stage = "workflow"
	_ = p.Store.saveJob(job)
	workflow, failure := p.workflow(ctx, token, account.Login)
	if failure != nil {
		return failure
	}
	job.WorkflowState = workflow.State
	job.Stage = "verification"
	_ = p.Store.saveJob(job)
	if failure := p.dispatch(ctx, token, account.Login, job); failure != nil {
		return failure
	}
	if failure := p.run(ctx, token, account.Login, job); failure != nil {
		return failure
	}
	job.State = "complete"
	job.Stage = "verified"
	job.Error = ""
	return nil
}

func (p *Provisioner) connect(ctx context.Context, job *ProvisionJob) *GitHubError {
	clientID := strings.TrimSpace(job.DeviceClientID)
	if clientID == "" {
		clientID = p.Config.ClientID
	}
	if !clientIDPattern.MatchString(clientID) {
		return &GitHubError{Code: "github_app_client_id_required", Operation: "oauth"}
	}
	var pair *TokenPair
	if job.PendingAccessToken != "" {
		pair = &TokenPair{AccessToken: job.PendingAccessToken, RefreshToken: job.PendingRefreshToken, ExpiresAt: job.PendingExpiresAt, RefreshExpiresAt: job.PendingRefreshExpiresAt}
	} else {
		if job.DeviceSecret == "" {
			device, failure := p.Client.DeviceCode(ctx, clientID)
			if failure != nil {
				return failure
			}
			job.DeviceSecret, job.UserCode, job.VerificationURL = device.DeviceCode, device.UserCode, device.VerificationURL
			job.DeviceClientID = clientID
			job.DeviceExpiresAt, job.Interval = device.ExpiresAt, device.Interval
			job.State, job.Stage = "authorization_pending", "authorize_on_github"
			job.NextAt = time.Now().Unix() + int64(job.Interval)
			return nil
		}
		if job.DeviceExpiresAt > 0 && job.DeviceExpiresAt <= time.Now().Unix() {
			return &GitHubError{Code: "expired_token", Operation: "oauth"}
		}
		var failure *GitHubError
		pair, failure = p.Client.PollDevice(ctx, clientID, job.DeviceSecret)
		if failure != nil {
			if failure.Code == "slow_down" {
				job.Interval += 5
				if failure.RetryAfter > job.Interval {
					job.Interval = failure.RetryAfter
				}
				if job.Interval > 60 {
					job.Interval = 60
				}
				job.NextAt = time.Now().Unix() + int64(job.Interval)
				job.State = "authorization_pending"
				return nil
			}
			if failure.Code == "authorization_pending" {
				job.NextAt = time.Now().Unix() + int64(job.Interval)
				job.State = "authorization_pending"
				return nil
			}
			return failure
		}
		if pair.RefreshToken == "" || pair.ExpiresAt == 0 || pair.RefreshExpiresAt == 0 {
			return &GitHubError{Code: "github_app_expiring_tokens_required", Operation: "oauth"}
		}
		job.PendingAccessToken, job.PendingRefreshToken = pair.AccessToken, pair.RefreshToken
		job.PendingExpiresAt, job.PendingRefreshExpiresAt = pair.ExpiresAt, pair.RefreshExpiresAt
		if failure := p.Store.saveJobError(job); failure != nil {
			return failure
		}
	}
	account := &Account{Label: job.Label, Kind: "app", ClientID: clientID, AccessToken: pair.AccessToken, RefreshToken: pair.RefreshToken, ExpiresAt: pair.ExpiresAt, RefreshExpiresAt: pair.RefreshExpiresAt}
	old, err := p.Store.account(job.Label)
	if err != nil {
		return &GitHubError{Code: "account_state_unreadable", Operation: "identity"}
	}
	if old != nil && old.ID != 0 {
		account.ID = old.ID
	}
	if failure := p.identify(ctx, job, account, pair.AccessToken); failure != nil {
		return failure
	}
	job.DeviceSecret, job.UserCode, job.VerificationURL, job.DeviceClientID = "", "", "", ""
	job.PendingAccessToken, job.PendingRefreshToken, job.PendingExpiresAt, job.PendingRefreshExpiresAt = "", "", 0, 0
	job.Stage = "identity_verified"
	if failure := p.Store.saveJobError(job); failure != nil {
		return failure
	}
	if err := p.mirrorToken(job.Label, pair.AccessToken); err != nil {
		return &GitHubError{Code: "credential_mirror_failed", Operation: "credentials"}
	}
	if job.Kind == "connect" && !p.Config.AutoProvision {
		job.State = "complete"
		return nil
	}
	return p.provision(ctx, job)
}

func (p *Provisioner) resumeConnect(ctx context.Context, job *ProvisionJob) *GitHubError {
	account, err := p.Store.account(job.Label)
	if err != nil {
		return &GitHubError{Code: "account_state_unreadable", Operation: "credentials"}
	}
	if account == nil || account.Kind != "app" || account.Reauthorize {
		return &GitHubError{Code: "reauthorization_required", Operation: "oauth"}
	}
	job.IdentityVerified = true
	job.DeviceSecret, job.UserCode, job.VerificationURL, job.DeviceClientID = "", "", "", ""
	job.PendingAccessToken, job.PendingRefreshToken, job.PendingExpiresAt, job.PendingRefreshExpiresAt = "", "", 0, 0
	if job.Stage == "queued" || job.Stage == "authorize_on_github" {
		job.Stage = "identity_verified"
	}
	if job.Stage != "identity_verified" || p.Config.AutoProvision {
		return p.provision(ctx, job)
	}
	if _, _, failure := p.token(ctx, job); failure != nil {
		return failure
	}
	job.State = "complete"
	return nil
}

func retryDelay(attempt int, id string) int64 {
	if attempt < 1 {
		attempt = 1
	}
	if attempt > 6 {
		attempt = 6
	}
	base := int64(30 << (attempt - 1))
	if base > 900 {
		base = 900
	}
	var jitter int64
	for _, c := range id {
		jitter = (jitter + int64(c)) % 15
	}
	return base + jitter
}

func retryable(code string) bool {
	return code == "network_timeout" || code == "dns_resolution_failure" || code == "tls_or_certificate_failure" || code == "tcp_reset_possible_filtering" || code == "github_connectivity_failure" || code == "github_temporary_failure" || code == "rate_limited" || code == "workflow_not_recognized" || code == "workflow_run_pending" || code == "workflow_verification_step_skipped"
}

func (p *Provisioner) process(job *ProvisionJob) {
	if job.State == "complete" || job.State == "failed" || job.State == "reauthorization_required" || job.State == "cancelled" {
		return
	}
	if job.NextAt > time.Now().Unix() {
		return
	}
	lock, err := p.Store.lock(job.Label)
	if err != nil {
		return
	}
	defer unlock(lock)
	latest, err := p.Store.job(job.Label)
	if err != nil || latest == nil {
		return
	}
	*job = *latest
	if job.State == "complete" || job.State == "failed" || job.State == "reauthorization_required" || job.State == "cancelled" || job.NextAt > time.Now().Unix() {
		return
	}
	if job.Visibility == "" {
		job.Visibility = p.Config.Visibility
		if job.Visibility == "" {
			if p.Config.Private {
				job.Visibility = "private"
			} else {
				job.Visibility = "public"
			}
		}
	}
	job.State = "running"
	job.LastAttempt = time.Now().Unix()
	_ = p.Store.saveJob(job)
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Minute)
	defer cancel()
	task := *p
	if job.RepoName != "" {
		task.Config.Repo = job.RepoName
	}
	if job.TokenDir != "" {
		task.Config.TokenDir = job.TokenDir
	}
	if job.Visibility != "" {
		task.Config.Visibility = job.Visibility
		task.Config.Private = job.Visibility == "private"
	}
	if job.AutoProvisionConfigured {
		task.Config.AutoProvision = job.AutoProvision
	}
	if job.RotateConfigured {
		task.Config.Rotate = job.Rotate
	}
	if job.BranchConfigured || job.Branch != "" {
		task.Config.Branch = job.Branch
	}
	var failure *GitHubError
	if job.Stage == "reconnect" || job.Stage == "authorize_on_github" && job.AccountID == 0 || job.Kind == "connect" && !job.IdentityVerified && job.AccountID == 0 {
		failure = task.connect(ctx, job)
	} else if job.Kind == "connect" && (job.IdentityVerified || job.AccountID > 0) {
		failure = task.resumeConnect(ctx, job)
	} else {
		failure = task.provision(ctx, job)
	}
	if failure == nil {
		if job.State == "running" {
			job.State = "complete"
		}
		job.Error = ""
		_ = p.Store.saveJob(job)
		return
	}
	job.Error = failure.Code
	appRevoked := false
	if failure.Code == "invalid_or_revoked_token" {
		account, err := p.Store.account(job.Label)
		appRevoked = job.Kind == "connect" || (err == nil && account != nil && account.Kind == "app")
	}
	if failure.Code == "reauthorization_required" || appRevoked || failure.Code == "expired_token" || failure.Code == "access_denied" || failure.Code == "bad_refresh_token" || failure.Code == "incorrect_device_code" || failure.Code == "github_app_expiring_tokens_required" {
		job.State = "reauthorization_required"
		job.NextAt = 0
		job.DeviceSecret, job.UserCode, job.VerificationURL, job.DeviceClientID = "", "", "", ""
		job.PendingAccessToken, job.PendingRefreshToken, job.PendingExpiresAt, job.PendingRefreshExpiresAt = "", "", 0, 0
	} else if retryable(failure.Code) {
		if failure.Code == "workflow_run_pending" || failure.Code == "workflow_not_recognized" {
			if job.RunDeadline == 0 {
				job.RunDeadline = time.Now().Unix() + 600
			}
			if time.Now().Unix() > job.RunDeadline {
				job.State = "failed"
				job.Error = "workflow_verification_timeout"
			} else {
				job.State = "retry"
				job.NextAt = time.Now().Unix() + 10
			}
		} else if failure.Code == "workflow_verification_step_skipped" {
			job.Attempt++
			if job.Attempt >= 8 {
				job.State = "failed"
			} else {
				// The run finished without checking the credential (the account was
				// in its anti-ban gap, for example). Drop the accepted-run bookkeeping
				// so the next attempt dispatches a fresh run with a new request ID
				// instead of reading the same skipped run again.
				job.DispatchAt, job.DispatchAccepted, job.RunID, job.RunURL, job.RunConclusion, job.RunDeadline = 0, false, 0, "", "", 0
				job.DispatchRequestID = jobID()
				job.State = "retry"
				job.NextAt = time.Now().Unix() + retryDelay(job.Attempt, job.ID)
			}
		} else {
			job.Attempt++
			if job.Attempt >= 8 {
				job.State = "failed"
			} else {
				job.State = "retry"
				job.NextAt = time.Now().Unix() + retryDelay(job.Attempt, job.ID)
				if failure.RetryAfter > 0 {
					job.NextAt = time.Now().Unix() + int64(failure.RetryAfter)
				}
			}
		}
	} else {
		job.State = "failed"
		job.DeviceSecret, job.UserCode, job.VerificationURL, job.DeviceClientID = "", "", "", ""
		job.PendingAccessToken, job.PendingRefreshToken, job.PendingExpiresAt, job.PendingRefreshExpiresAt = "", "", 0, 0
	}
	_ = p.Store.saveJob(job)
}

func (p *Provisioner) once() error {
	p.refreshAccounts()
	jobs, err := p.Store.jobs()
	if err != nil {
		return err
	}
	for i := range jobs {
		p.process(&jobs[i])
	}
	return nil
}

func (p *Provisioner) loop(ctx context.Context) error {
	global, err := p.Store.lock("worker")
	if err != nil {
		return nil
	}
	defer unlock(global)
	for {
		if err := p.once(); err != nil {
			return err
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(5 * time.Second):
		}
	}
}

// saveJobError converts a state persistence failure into a safe provider error.
func (s *ProvisionStore) saveJobError(job *ProvisionJob) *GitHubError {
	if err := s.saveJob(job); err != nil {
		return &GitHubError{Code: "job_state_write_failed", Operation: "state"}
	}
	return nil
}

func (p *Provisioner) validateConfig() error {
	if !repoPattern.MatchString(p.Config.Repo) || strings.EqualFold(p.Config.Repo, "zirgozar") {
		return errors.New("invalid or reserved repository name")
	}
	if p.Config.Branch != "" && (!branchPattern.MatchString(p.Config.Branch) || strings.Contains(p.Config.Branch, "..") || strings.HasSuffix(p.Config.Branch, "/")) {
		return errors.New("invalid target branch")
	}
	if p.Config.Visibility != "" && p.Config.Visibility != "private" && p.Config.Visibility != "public" {
		return errors.New("invalid repository visibility")
	}
	return nil
}

// refreshOne preserves the PR #21 refresh command's account-scoped behavior.
// It refreshes only GitHub App Device Flow credentials through the normal
// single-use refresh journal; PATs and remote Actions-secret synchronization
// are deliberately outside this operation.
func (p *Provisioner) refreshOne(label string) error {
	if !labelPattern.MatchString(label) {
		return errors.New("invalid account label")
	}
	lock, err := p.Store.lock(label)
	if err != nil {
		return errors.New("another operation is running for this account")
	}
	defer unlock(lock)

	account, err := p.Store.account(label)
	if err != nil {
		return errors.New("cannot read account state")
	}
	if account != nil && account.Kind != "app" {
		return errors.New("only GitHub App Device Flow accounts support local token refresh")
	}
	if account == nil {
		pairPath := filepath.Join(p.Config.TokenDir, label+".pair")
		if _, err := os.Lstat(pairPath); err != nil {
			return errors.New("no GitHub App account or migratable token pair exists")
		}
	}

	before := int64(0)
	if account != nil {
		before = account.ExpiresAt
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(p.Config.Timeout)*time.Second)
	defer cancel()
	_, _, failure := p.token(ctx, &ProvisionJob{Label: label})
	if failure != nil {
		return errors.New(failure.Code)
	}
	updated, err := p.Store.account(label)
	if err != nil || updated == nil || updated.Kind != "app" {
		return errors.New("GitHub App account state was not persisted")
	}
	return printJSON(map[string]any{
		"ok":         true,
		"label":      label,
		"refreshed":  account != nil && updated.ExpiresAt > before,
		"expires_at": updated.ExpiresAt,
	})
}
