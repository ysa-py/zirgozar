// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
)

var (
	labelRe  = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$`)
	repoRe   = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}$`)
	branchRe = regexp.MustCompile(`^[A-Za-z0-9_./-]{1,120}$`)
)

type provisionOptions struct {
	Label          string
	TokenFile      string
	Repo           string
	Branch         string
	Workflow       string
	Rotator        string
	StateDir       string
	StateFile      string
	APIBase        string
	EnableRotation bool
	VerifyRun      bool
	VerifyTimeout  time.Duration
}

func validLabel(label string) bool { return labelRe.MatchString(label) }

func validRepo(repo string) bool {
	return repoRe.MatchString(repo)
}

func validBranch(branch string) bool {
	if branch == "" {
		return true
	}
	if !branchRe.MatchString(branch) {
		return false
	}
	if strings.Contains(branch, "..") || strings.HasPrefix(branch, "-") || strings.Contains(branch, "//") {
		return false
	}
	return true
}

func statePath(opts provisionOptions) string {
	if opts.StateFile != "" {
		return opts.StateFile
	}
	return filepath.Join(opts.StateDir, "provision-"+opts.Label+".json")
}

func failState(st *State, path, step, code, message string) *State {
	st.Status = "failed"
	st.Step = step
	st.ErrorCode = code
	st.Error = message
	_ = saveState(path, st)
	return st
}

func escapePath(p string) string {
	parts := strings.Split(p, "/")
	for i, part := range parts {
		parts[i] = url.PathEscape(part)
	}
	return strings.Join(parts, "/")
}

func runProvision(opts provisionOptions) (*State, error) {
	path := statePath(opts)
	st := &State{Label: opts.Label, Status: "running", Step: "start",
		Repo: opts.Repo, Branch: opts.Branch}
	if !validLabel(opts.Label) {
		return failState(st, path, "start", "invalid_label", "the account label is not valid"), fmt.Errorf("invalid label")
	}
	if opts.Repo == "" {
		opts.Repo = "gh-tunnel"
	}
	if !validRepo(opts.Repo) {
		return failState(st, path, "start", "invalid_repo", "the target repository name is not valid"), fmt.Errorf("invalid repository name")
	}
	if !validBranch(opts.Branch) {
		return failState(st, path, "start", "invalid_branch", "the target branch name is not valid"), fmt.Errorf("invalid branch")
	}
	_ = saveState(path, st)

	token, err := readTokenFile(opts.TokenFile)
	if err != nil {
		msg := oneLine(redact(err.Error(), ""))
		return failState(st, path, "token", "token_file_invalid", msg), err
	}

	api := newAPIClient(opts.APIBase, token, opts.Label)
	api.onRetry = func(attempt int, reason string) {
		st.Step = "retry"
		st.Warning = fmt.Sprintf("retrying GitHub request (%s), attempt %d", reason, attempt+1)
		_ = saveState(path, st)
	}

	// 1. Identity: confirm which account owns the token.
	st.Step = "identity"
	_ = saveState(path, st)
	status, body, _, err := api.do("GET", "/user", nil, true)
	if err != nil {
		code, msg := apiErrorCode(err)
		return failState(st, path, "identity", code, msg), err
	}
	if status != 200 {
		ae := apiFailure("identity", status, body)
		return failState(st, path, "identity", ae.Code, ae.Message), ae
	}
	var user struct {
		Login string `json:"login"`
		ID    int64  `json:"id"`
	}
	if err := json.Unmarshal(body, &user); err != nil || user.Login == "" || user.ID == 0 {
		return failState(st, path, "identity", "invalid_identity", "GitHub returned an unexpected user identity"), fmt.Errorf("invalid identity response")
	}
	st.Login = user.Login
	st.UserID = user.ID
	st.DuplicateAccountLabel = findDuplicateAccount(opts.StateDir, opts.Label, user.ID)
	_ = saveState(path, st)

	owner := user.Login
	ownerEsc := url.PathEscape(owner)
	repoEsc := url.PathEscape(opts.Repo)

	// 2. Repository: reuse an existing repository or create a new private one.
	st.Step = "repository"
	_ = saveState(path, st)
	status, body, _, err = api.do("GET", "/repos/"+ownerEsc+"/"+repoEsc, nil, true)
	if err != nil {
		code, msg := apiErrorCode(err)
		return failState(st, path, "repository", code, msg), err
	}
	var repoInfo struct {
		DefaultBranch string `json:"default_branch"`
		HTMLURL       string `json:"html_url"`
		Private       bool   `json:"private"`
		FullName      string `json:"full_name"`
	}
	created := false
	switch status {
	case 200:
		if err := json.Unmarshal(body, &repoInfo); err != nil {
			return failState(st, path, "repository", "github_api_error", "GitHub returned an unexpected repository record"), fmt.Errorf("invalid repository response")
		}
		st.RepoReused = true
	case 404:
		createBody := map[string]any{
			"name":        opts.Repo,
			"description": "GitHub Tunnel multi-account rotation control plane (managed by Zirgozar)",
			"private":     true,
			"auto_init":   true,
		}
		status, body, _, err = api.do("POST", "/user/repos", createBody, false)
		if err != nil {
			code, msg := apiErrorCode(err)
			return failState(st, path, "repository", code, msg), err
		}
		if status == 201 {
			if err := json.Unmarshal(body, &repoInfo); err != nil {
				return failState(st, path, "repository", "github_api_error", "GitHub returned an unexpected repository record"), fmt.Errorf("invalid repository response")
			}
			created = true
			st.RepoCreated = true
		} else if status == 422 && strings.Contains(strings.ToLower(decodeMessage(body)), "already exists") {
			// Created a moment ago by an earlier attempt: treat as reuse.
			status, body, _, err = api.do("GET", "/repos/"+ownerEsc+"/"+repoEsc, nil, true)
			if err != nil || status != 200 {
				ae := apiFailure("repository", status, body)
				return failState(st, path, "repository", ae.Code, ae.Message), ae
			}
			_ = json.Unmarshal(body, &repoInfo)
			st.RepoReused = true
		} else {
			ae := apiFailure("repository", status, body)
			return failState(st, path, "repository", ae.Code, ae.Message), ae
		}
	default:
		ae := apiFailure("repository", status, body)
		return failState(st, path, "repository", ae.Code, ae.Message), ae
	}
	_ = created
	st.Repo = owner + "/" + opts.Repo
	if repoInfo.FullName != "" {
		st.Repo = repoInfo.FullName
	}
	st.RepoURL = repoInfo.HTMLURL
	if st.RepoURL == "" {
		st.RepoURL = "https://github.com/" + st.Repo
	}
	branch := opts.Branch
	if branch == "" {
		branch = repoInfo.DefaultBranch
	}
	if branch == "" {
		branch = "main"
	}
	st.Branch = branch
	private := true
	if status == 200 || repoInfo.Private {
		private = repoInfo.Private
	}
	st.Private = &private
	_ = saveState(path, st)

	// An existing repository must actually have the target branch before files
	// are written to it, otherwise the Contents API hides the real reason.
	if !st.RepoCreated {
		status, body, _, err = api.do("GET", "/repos/"+ownerEsc+"/"+repoEsc+"/branches/"+escapePath(branch), nil, true)
		if err != nil {
			code, msg := apiErrorCode(err)
			return failState(st, path, "repository", code, msg), err
		}
		if status == 404 {
			return failState(st, path, "repository", "branch_not_found", fmt.Sprintf("the repository %s has no branch %s; create it or choose an existing branch", st.Repo, branch)), fmt.Errorf("branch not found")
		}
		if status != 200 {
			ae := apiFailure("repository", status, body)
			return failState(st, path, "repository", ae.Code, ae.Message), ae
		}
	}

	// 3. Deploy only the minimal control-plane files through the Contents API.
	st.Step = "contents"
	_ = saveState(path, st)
	files := []struct {
		source string
		dest   string
		label  string
	}{
		{opts.Workflow, ".github/workflows/gt-rotate-dispatch.yml", "workflow"},
		{opts.Rotator, "contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs", "rotator"},
	}
	for _, f := range files {
		if err := deployFile(api, st, path, ownerEsc, repoEsc, branch, f.label, f.source, f.dest); err != nil {
			code, msg := apiErrorCode(err)
			return failState(st, path, "contents", code, msg), err
		}
	}
	st.WorkflowDeployed = true
	_ = saveState(path, st)

	// 4. Repository secret: one account per repository, sealed for GitHub.
	st.Step = "secret"
	_ = saveState(path, st)
	status, body, _, err = api.do("GET", "/repos/"+ownerEsc+"/"+repoEsc+"/actions/secrets/public-key", nil, true)
	if err != nil {
		code, msg := apiErrorCode(err)
		return failState(st, path, "secret", code, msg), err
	}
	if status != 200 {
		ae := apiFailure("secret", status, body)
		return failState(st, path, "secret", ae.Code, ae.Message), ae
	}
	var publicKey struct {
		KeyID string `json:"key_id"`
		Key   string `json:"key"`
	}
	if err := json.Unmarshal(body, &publicKey); err != nil || publicKey.KeyID == "" || publicKey.Key == "" {
		return failState(st, path, "secret", "github_api_error", "GitHub returned an unexpected Actions public key"), fmt.Errorf("invalid public key response")
	}
	recipient, err := encodePublicKey(publicKey.Key)
	if err != nil {
		return failState(st, path, "secret", "github_api_error", err.Error()), err
	}
	secretValue, err := json.Marshal(map[string]string{opts.Label: token})
	if err != nil {
		return failState(st, path, "secret", "request_encode_failed", "cannot encode the account secret"), err
	}
	sealed, err := sealSecret(recipient, secretValue)
	if err != nil {
		return failState(st, path, "secret", "seal_failed", "cannot encrypt the account secret"), err
	}
	secretBody := map[string]string{
		"encrypted_value": base64.StdEncoding.EncodeToString(sealed),
		"key_id":          publicKey.KeyID,
	}
	status, body, _, err = api.do("PUT", "/repos/"+ownerEsc+"/"+repoEsc+"/actions/secrets/GT_TOKENS_JSON", secretBody, false)
	if err != nil {
		code, msg := apiErrorCode(err)
		return failState(st, path, "secret", code, msg), err
	}
	if status != 201 && status != 204 {
		ae := apiFailure("secret", status, body)
		return failState(st, path, "secret", ae.Code, ae.Message), ae
	}
	// Verify the secret exists without reading (GitHub never returns its value).
	status, body, _, err = api.do("GET", "/repos/"+ownerEsc+"/"+repoEsc+"/actions/secrets/GT_TOKENS_JSON", nil, true)
	if err != nil {
		code, msg := apiErrorCode(err)
		return failState(st, path, "secret", code, msg), err
	}
	if status != 200 {
		ae := apiFailure("secret", status, body)
		return failState(st, path, "secret", ae.Code, ae.Message), ae
	}
	st.SecretConfigured = true
	_ = saveState(path, st)

	// 5. Scheduled-execution opt-in variable, only when explicitly requested.
	if opts.EnableRotation {
		st.Step = "variable"
		_ = saveState(path, st)
		if err := ensureVariable(api, ownerEsc, repoEsc, "GT_ROTATE_ENABLED", "true"); err != nil {
			code, msg := apiErrorCode(err)
			return failState(st, path, "variable", code, msg), err
		}
		st.VariableConfigured = true
		_ = saveState(path, st)
	}

	// 6. Confirm that GitHub lists the workflow for this repository.
	st.Step = "workflow"
	_ = saveState(path, st)
	workflowID, visible := findWorkflow(api, ownerEsc, repoEsc, ".github/workflows/gt-rotate-dispatch.yml")
	if visible {
		st.WorkflowVisible = true
	} else {
		st.Warning = "GitHub has not listed the workflow yet; retry later to verify its status"
	}
	_ = saveState(path, st)

	// 7. Safe verification run: dry_run only, never a real rotation.
	if opts.VerifyRun && workflowID > 0 {
		st.Step = "verification"
		_ = saveState(path, st)
		runID, conclusion, warning, err := verifyWorkflow(api, ownerEsc, repoEsc, workflowID, branch, opts.VerifyTimeout)
		if err != nil {
			code, msg := apiErrorCode(err)
			return failState(st, path, "verification", code, msg), err
		}
		st.VerificationRunID = runID
		st.VerificationConclusion = conclusion
		if warning != "" {
			st.Warning = warning
		}
		_ = saveState(path, st)
	}

	st.Status = "ok"
	st.Step = "done"
	st.ErrorCode = ""
	st.Error = ""
	_ = saveState(path, st)
	return st, nil
}

func findDuplicateAccount(stateDir, label string, userID int64) string {
	if stateDir == "" || userID == 0 {
		return ""
	}
	matches, err := filepath.Glob(filepath.Join(stateDir, "provision-*.json"))
	if err != nil {
		return ""
	}
	sort.Strings(matches)
	for _, match := range matches {
		base := filepath.Base(match)
		other := strings.TrimSuffix(strings.TrimPrefix(base, "provision-"), ".json")
		if other == label || !validLabel(other) {
			continue
		}
		raw, err := os.ReadFile(match)
		if err != nil || len(raw) > 64*1024 {
			continue
		}
		var st State
		if json.Unmarshal(raw, &st) != nil {
			continue
		}
		if st.UserID == userID && st.Status == "ok" {
			return other
		}
	}
	return ""
}

func deployFile(api *apiClient, st *State, stateFile, ownerEsc, repoEsc, branch, label, source, dest string) error {
	raw, err := os.ReadFile(source)
	if err != nil {
		code := "deploy_source_missing"
		return &apiError{Code: code, Message: fmt.Sprintf("the %s source file is missing on the router: %s", label, filepath.Base(source))}
	}
	if len(raw) == 0 || len(raw) > 1024*1024 {
		return &apiError{Code: "deploy_source_invalid", Message: fmt.Sprintf("the %s source file has an invalid size", label)}
	}
	localB64 := base64.StdEncoding.EncodeToString(raw)
	contentsPath := "/repos/" + ownerEsc + "/" + repoEsc + "/contents/" + escapePath(dest)

	status, body, _, err := api.do("GET", contentsPath+"?ref="+url.QueryEscape(branch), nil, true)
	if err != nil {
		return err
	}
	var sha string
	unchanged := false
	switch status {
	case 200:
		var existing struct {
			SHA      string `json:"sha"`
			Content  string `json:"content"`
			Encoding string `json:"encoding"`
		}
		if json.Unmarshal(body, &existing) == nil {
			sha = existing.SHA
			if existing.Encoding == "base64" {
				remote := strings.ReplaceAll(existing.Content, "\n", "")
				if remote == localB64 {
					unchanged = true
				}
			}
		}
	case 404:
		// Not deployed yet.
	case 403:
		return apiFailure("contents", status, body)
	default:
		return apiFailure("contents", status, body)
	}
	if unchanged {
		return nil
	}
	putBody := map[string]any{
		"message": "chore(gt-rotate): deploy managed GitHub Tunnel control-plane file (" + label + ")",
		"content": localB64,
		"branch":  branch,
	}
	if sha != "" {
		putBody["sha"] = sha
	}
	putStep := "contents"
	status, body, _, err = api.do("PUT", contentsPath, putBody, false)
	if err != nil {
		return err
	}
	if status == 403 {
		ae := apiFailure(putStep, status, body)
		lower := strings.ToLower(decodeMessage(body))
		if strings.Contains(lower, "workflow") {
			ae.Code = "missing_permission_workflows"
			ae.Message = "GitHub refused the workflow file update (needs the Workflows write permission): " + oneLine(redact(decodeMessage(body), ""))
		}
		return ae
	}
	if status != 200 && status != 201 {
		return apiFailure(putStep, status, body)
	}
	return nil
}

func ensureVariable(api *apiClient, ownerEsc, repoEsc, name, value string) error {
	base := "/repos/" + ownerEsc + "/" + repoEsc + "/actions/variables"
	body := map[string]string{"name": name, "value": value}
	status, resp, _, err := api.do("POST", base, body, false)
	if err != nil {
		return err
	}
	if status == 409 {
		status, resp, _, err = api.do("PATCH", base+"/"+url.PathEscape(name), map[string]string{"value": value}, false)
		if err != nil {
			return err
		}
	}
	if status != 201 && status != 204 && status != 200 {
		return apiFailure("variable", status, resp)
	}
	status, resp, _, err = api.do("GET", base+"/"+url.PathEscape(name), nil, true)
	if err != nil {
		return err
	}
	if status != 200 {
		return apiFailure("variable", status, resp)
	}
	var got struct {
		Name  string `json:"name"`
		Value string `json:"value"`
	}
	if json.Unmarshal(resp, &got) != nil || got.Name != name || got.Value != value {
		return &apiError{Code: "variable_not_verified", Message: "GitHub did not report the repository variable with the expected value"}
	}
	return nil
}

func findWorkflow(api *apiClient, ownerEsc, repoEsc, path string) (int64, bool) {
	for attempt := 0; attempt < 5; attempt++ {
		status, body, _, err := api.do("GET", "/repos/"+ownerEsc+"/"+repoEsc+"/actions/workflows", nil, true)
		if err != nil || status != 200 {
			return 0, false
		}
		var listed struct {
			Workflows []struct {
				ID    int64  `json:"id"`
				Path  string `json:"path"`
				State string `json:"state"`
			} `json:"workflows"`
		}
		if json.Unmarshal(body, &listed) == nil {
			for _, wf := range listed.Workflows {
				if wf.Path == path {
					return wf.ID, wf.State == "active" || wf.State == ""
				}
			}
		}
		time.Sleep(time.Second)
	}
	return 0, false
}

func verifyWorkflow(api *apiClient, ownerEsc, repoEsc string, workflowID int64, branch string, timeout time.Duration) (int64, string, string, error) {
	if timeout <= 0 {
		timeout = 90 * time.Second
	}
	started := time.Now().Add(-5 * time.Second)
	dispatchPath := fmt.Sprintf("/repos/%s/%s/actions/workflows/%d/dispatches", ownerEsc, repoEsc, workflowID)
	status, body, _, err := api.do("POST", dispatchPath, map[string]any{
		"ref":    branch,
		"inputs": map[string]string{"dry_run": "true"},
	}, false)
	if err != nil {
		return 0, "", "", err
	}
	if status != 204 {
		return 0, "", "", apiFailure("verification", status, body)
	}
	deadline := time.Now().Add(timeout)
	interval := 3 * time.Second
	if timeout < 6*time.Second {
		interval = timeout / 3
		if interval < 100*time.Millisecond {
			interval = 100 * time.Millisecond
		}
	}
	runsPath := fmt.Sprintf("/repos/%s/%s/actions/workflows/%d/runs?event=workflow_dispatch&per_page=10", ownerEsc, repoEsc, workflowID)
	for {
		status, body, _, err = api.do("GET", runsPath, nil, true)
		if err != nil {
			return 0, "", "", err
		}
		if status != 200 {
			return 0, "", "", apiFailure("verification", status, body)
		}
		var runs struct {
			WorkflowRuns []struct {
				ID         int64  `json:"id"`
				Status     string `json:"status"`
				Conclusion string `json:"conclusion"`
				CreatedAt  string `json:"created_at"`
				HeadBranch string `json:"head_branch"`
			} `json:"workflow_runs"`
		}
		if json.Unmarshal(body, &runs) == nil {
			for _, run := range runs.WorkflowRuns {
				created, parseErr := time.Parse(time.RFC3339, run.CreatedAt)
				if parseErr == nil && created.Before(started) {
					continue
				}
				if run.HeadBranch != "" && run.HeadBranch != branch {
					continue
				}
				if run.Conclusion != "" {
					return run.ID, run.Conclusion, "", nil
				}
				if time.Now().After(deadline) {
					return run.ID, "", "the verification run has not finished yet; check the repository Actions page", nil
				}
				break
			}
		}
		if time.Now().After(deadline) {
			return 0, "", "the verification run was dispatched but no run was listed in time; check the repository Actions page", nil
		}
		time.Sleep(interval)
	}
}
