// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"syscall"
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
	Visibility     string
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

// readPriorState reads a bounded previous state record so an interrupted run
// can reconcile a repository it already created. Invalid, symlinked or
// oversized state is ignored and never replaces the new state.
func readPriorState(path string) *State {
	fi, err := os.Lstat(path)
	if err != nil || !fi.Mode().IsRegular() || fi.Mode()&os.ModeSymlink != 0 || fi.Size() > 64*1024 {
		return nil
	}
	raw, err := os.ReadFile(path)
	if err != nil || len(raw) > 64*1024 {
		return nil
	}
	var prior State
	if json.Unmarshal(raw, &prior) != nil || prior.Version < 0 || prior.Version > 1 {
		return nil
	}
	return &prior
}

// State machine values. A workflow is never reported as verified unless GitHub
// confirmed an active workflow and a completed verification run with the
// conclusion "success" on the expected branch.
const (
	StateQueued              = "QUEUED"
	StateAuthenticating      = "AUTHENTICATING"
	StateIdentityVerified    = "IDENTITY_VERIFIED"
	StateRepositoryReady     = "REPOSITORY_READY"
	StateFilesDeployed       = "FILES_DEPLOYED"
	StateSecretVerified      = "SECRET_VERIFIED"
	StateVariablesVerified   = "VARIABLES_VERIFIED"
	StateWorkflowActive      = "WORKFLOW_ACTIVE"
	StateVerificationRunning = "VERIFICATION_RUNNING"
	StateVerificationPassed  = "VERIFICATION_PASSED"
	StateUnverified          = "PROVISIONED_UNVERIFIED"

	StateAuthFailed         = "AUTH_FAILED"
	StateReauthorization    = "REAUTHORIZATION_REQUIRED"
	StatePermissionFailed   = "PERMISSION_FAILED"
	StateNetworkFailed      = "NETWORK_FAILED"
	StateRateLimited        = "RATE_LIMITED"
	StateRepositoryFailed   = "REPOSITORY_FAILED"
	StateFileDeployFailed   = "FILE_DEPLOYMENT_FAILED"
	StateSecretFailed       = "SECRET_FAILED"
	StateVariableFailed     = "VARIABLE_FAILED"
	StateWorkflowNotFound   = "WORKFLOW_NOT_FOUND"
	StateWorkflowDisabled   = "WORKFLOW_DISABLED"
	StateVerificationFailed = "VERIFICATION_FAILED"
	StateVerificationTimed  = "VERIFICATION_TIMED_OUT"
	StateRecoveryRequired   = "RECOVERY_REQUIRED"
	StatePersistenceFailed  = "STATE_PERSISTENCE_FAILED"
)

func failureStateFor(code string) string {
	switch {
	case code == "invalid_token" || code == "invalid_identity" || code == "scope_missing":
		return StateAuthFailed
	case code == "token_expired" || code == "reauthorization_required":
		return StateReauthorization
	case strings.HasPrefix(code, "missing_permission"):
		return StatePermissionFailed
	case strings.HasPrefix(code, "network_"):
		return StateNetworkFailed
	case code == "github_rate_limited":
		return StateRateLimited
	case code == "workflow_not_found" || code == "workflow_default_branch_missing":
		return StateWorkflowNotFound
	case code == "workflow_owned_by_user":
		return StateFileDeployFailed
	case code == "workflow_disabled":
		return StateWorkflowDisabled
	case code == "verification_failed":
		return StateVerificationFailed
	case code == "verification_timed_out":
		return StateVerificationTimed
	case code == "variable_not_verified" || strings.HasPrefix(code, "variable"):
		return StateVariableFailed
	case strings.HasPrefix(code, "deploy_") || code == "contents":
		return StateFileDeployFailed
	case code == "secret" || code == "seal_failed" || strings.HasPrefix(code, "secret_"):
		return StateSecretFailed
	case code == "state_persistence_failed":
		return StatePersistenceFailed
	case code == "repository" || code == "branch_not_found" || code == "duplicate_account" ||
		code == "visibility_mismatch" || code == "invalid_visibility" || code == "branch_create_failed" ||
		code == "branch_conflict" || code == "branch_permission_denied":
		return StateRepositoryFailed
	default:
		return StateRecoveryRequired
	}
}

func failState(st *State, path, step, code, message string) *State {
	st.Status = "failed"
	st.State = failureStateFor(code)
	st.Step = step
	st.ErrorCode = code
	st.Error = message
	if strings.HasPrefix(code, "missing_permission") {
		p := permissionPreflight(step, st.AuthProvider)
		st.RequiredPermission = p.RequiredPermission
		st.AlternativePermission = p.AlternativePermission
		st.CorrectiveAction = p.CorrectiveAction
	} else {
		st.RequiredPermission = ""
		st.AlternativePermission = ""
		st.CorrectiveAction = ""
	}
	if saveErr := saveState(path, st); saveErr != nil {
		st.Status = "failed"
		st.State = StatePersistenceFailed
		st.ErrorCode = "state_persistence_failed"
		st.Error = "cannot persist provisioning failure state; retry is safe and reconciles existing GitHub state"
	}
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
	st := &State{Label: opts.Label, Status: "running", State: StateQueued, Step: "start",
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
	if opts.Visibility == "" {
		opts.Visibility = "private"
	}
	if opts.Visibility != "private" && opts.Visibility != "public" {
		return failState(st, path, "start", "invalid_visibility", "repository visibility must be private or public"), fmt.Errorf("invalid visibility")
	}
	prior := readPriorState(path)
	if err := persistState(path, st, "start"); err != nil {
		return st, err
	}

	token, err := readTokenFile(opts.TokenFile)
	if errors.Is(err, errTokenExpired) {
		// The stored expiring token may still have a valid refresh grant. Use
		// the official device-flow refresh transaction, then re-read the
		// canonical generation. A failed refresh keeps REAUTHORIZATION_REQUIRED.
		rs, refreshErr := runTokenRefresh(tokenRefreshOptions{
			Label: opts.Label, TokenDir: filepath.Dir(opts.TokenFile),
			StateDir: opts.StateDir, APIBase: opts.APIBase,
		})
		if refreshErr == nil {
			token, err = readTokenFile(opts.TokenFile)
		} else {
			msg := oneLine(redact(refreshErr.Error(), ""))
			if errors.Is(refreshErr, errReauthRequired) {
				return failState(st, path, "token", "token_expired", msg), errTokenExpired
			}
			// A bounded network/rate-limit failure is not an authentication
			// failure. Keep its classified code so the caller can retry later.
			code := "token_refresh_failed"
			if rs != nil && rs.ErrorCode != "" {
				code = rs.ErrorCode
			}
			return failState(st, path, "token", code, msg), refreshErr
		}
	}
	if err != nil {
		msg := oneLine(redact(err.Error(), ""))
		if errors.Is(err, errTokenExpired) || errors.Is(err, errReauthRequired) {
			return failState(st, path, "token", "token_expired", msg), err
		}
		return failState(st, path, "token", "token_file_invalid", msg), err
	}

	provider := AuthProviderLegacy
	if pair, perr := readTokenPair(filepath.Dir(opts.TokenFile), opts.Label); perr == nil && pair.AuthProvider != "" {
		provider = pair.AuthProvider
	}
	st.AuthProvider = provider
	api := newAPIClient(opts.APIBase, token, opts.Label)
	api.onRetry = func(attempt int, reason string) {
		st.Step = "retry"
		st.Warning = fmt.Sprintf("retrying GitHub request (%s), attempt %d", reason, attempt+1)
		_ = persistState(path, st, "retry")
	}

	// 1. Identity: confirm which account owns the token.
	st.Step = "identity"
	st.State = StateAuthenticating
	if err := persistState(path, st, "identity"); err != nil {
		return st, err
	}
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
	priorSameAccount := prior != nil && prior.RepoCreated && prior.UserID == user.ID
	// Serialize provisioning for the same numeric GitHub account before
	// recording the identity on disk. The lock is held across duplicate
	// detection, repository creation and verification so two labels for one
	// account cannot race into creating two repositories, and a waiter does not
	// publish an identity record that makes the lock owner reject itself.
	lockDir := opts.StateDir
	if lockDir == "" {
		lockDir = filepath.Dir(path)
	}
	releaseAccount, lockErr := lockAccount(lockDir, user.ID)
	if lockErr != nil {
		return failState(st, path, "identity", "state_lock_failed", "cannot lock the provisioning state directory"), lockErr
	}
	defer releaseAccount()
	st.Login = user.Login
	st.UserID = user.ID
	st.State = StateIdentityVerified
	st.DuplicateAccountLabel = findDuplicateAccount(lockDir, opts.Label, user.ID)
	if err := persistState(path, st, "identity"); err != nil {
		return st, err
	}
	if st.DuplicateAccountLabel != "" {
		return failState(st, path, "identity", "duplicate_account",
				fmt.Sprintf("GitHub account %s (id %d) is already provisioned under label %q; reuse or remove that label instead of creating a duplicate", user.Login, user.ID, st.DuplicateAccountLabel)),
			fmt.Errorf("duplicate GitHub account identity")
	}

	owner := user.Login
	ownerEsc := url.PathEscape(owner)
	repoEsc := url.PathEscape(opts.Repo)

	// 2. Repository: reuse an existing repository or create a new one with the
	// configured visibility. Existing repository visibility is never changed.
	st.Step = "repository"
	if err := persistState(path, st, "repository"); err != nil {
		return st, err
	}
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
			"private":     opts.Visibility == "private",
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
			if json.Unmarshal(body, &repoInfo) != nil {
				return failState(st, path, "repository", "github_api_error", "GitHub returned an unexpected repository record"), fmt.Errorf("invalid repository response")
			}
			st.RepoReused = true
		} else {
			ae := apiFailure("repository", status, body)
			return failState(st, path, "repository", ae.Code, ae.Message), ae
		}
	default:
		ae := apiFailure("repository", status, body)
		return failState(st, path, "repository", ae.Code, ae.Message), ae
	}
	st.RepoOwner = owner
	st.RepoName = opts.Repo
	st.Repo = owner + "/" + opts.Repo
	if repoInfo.FullName != "" {
		st.Repo = repoInfo.FullName
		parts := strings.SplitN(repoInfo.FullName, "/", 2)
		if len(parts) == 2 {
			st.RepoOwner = parts[0]
			st.RepoName = parts[1]
		}
	}
	st.RepoURL = repoInfo.HTMLURL
	if st.RepoURL == "" {
		st.RepoURL = "https://github.com/" + st.Repo
	}
	// Visibility is a policy check, never an implicit mutation. An existing
	// public repository is not silently accepted as a private deployment.
	actualVisibility := "public"
	if repoInfo.Private {
		actualVisibility = "private"
	}
	st.Visibility = actualVisibility
	st.VisibilityMatched = actualVisibility == opts.Visibility
	st.Private = &repoInfo.Private
	if !st.VisibilityMatched {
		msg := fmt.Sprintf("the repository %s is %s but the configured policy requires %s; Zirgozar never changes existing repository visibility automatically", st.Repo, actualVisibility, opts.Visibility)
		return failState(st, path, "repository", "visibility_mismatch", msg), fmt.Errorf("repository visibility mismatch")
	}
	// Preserve the fact that this run (or an interrupted run for the same
	// account) created the repository before branch initialization, so a
	// retry can finish creating the requested branch but an ordinary existing
	// repository with a missing branch still fails.
	priorThisRepo := priorSameAccount && prior.RepoCreated && (prior.Repo == "" || prior.Repo == st.Repo)
	if created || priorThisRepo {
		st.RepoCreated = true
	}
	branchMayCreate := st.RepoCreated
	if err := persistState(path, st, "repository"); err != nil {
		return st, err
	}
	defaultBranch := repoInfo.DefaultBranch
	if defaultBranch == "" || !validBranch(defaultBranch) {
		return failState(st, path, "repository", "branch_not_found", "GitHub did not report a valid default branch for the repository"), fmt.Errorf("missing default branch")
	}
	branch := opts.Branch
	if branch == "" {
		branch = defaultBranch
	}
	if !validBranch(branch) {
		return failState(st, path, "repository", "invalid_branch", "the target branch name is not valid"), fmt.Errorf("invalid branch")
	}
	if err := ensureTargetBranch(api, ownerEsc, repoEsc, branch, defaultBranch, branchMayCreate); err != nil {
		code, msg := apiErrorCode(err)
		return failState(st, path, "repository", code, msg), err
	}
	st.Branch = branch
	st.DefaultBranch = defaultBranch
	st.BranchInitialized = true
	st.State = StateRepositoryReady
	if err := persistState(path, st, "repository"); err != nil {
		return st, err
	}

	// 3. Deploy only the minimal control-plane files through the Contents API.
	// GitHub requires a workflow_dispatch workflow to exist on the default
	// branch before it accepts a dispatch. The workflow therefore goes on the
	// default branch AND on the selected execution branch, and so does the
	// rotator helper that both branches need: the default branch for scheduled
	// runs and the execution branch for the dispatched verification/rotation.
	st.Step = "contents"
	if err := persistState(path, st, "contents"); err != nil {
		return st, err
	}
	files := []struct {
		source string
		dest   string
		label  string
	}{
		{opts.Workflow, ".github/workflows/gt-rotate-dispatch.yml", "workflow"},
		{opts.Rotator, "contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs", "rotator"},
	}
	deployBranches := []string{defaultBranch}
	if branch != defaultBranch {
		deployBranches = append(deployBranches, branch)
	}
	allowOwnedUpdate := priorSameAccount && prior.WorkflowDeployed && (prior.Repo == "" || prior.Repo == st.Repo)
	for _, db := range deployBranches {
		for _, f := range files {
			if err := deployFile(api, st, path, ownerEsc, repoEsc, db, f.label, f.source, f.dest, allowOwnedUpdate); err != nil {
				code, msg := apiErrorCode(err)
				return failState(st, path, "contents", code, msg), err
			}
		}
	}
	// Verify that the deployed default-branch workflow and every deployed
	// helper exist on the branch where GitHub will read or execute them.
	for _, db := range deployBranches {
		for _, f := range files {
			if err := verifyDeployedFile(api, ownerEsc, repoEsc, db, f.label, f.source, f.dest); err != nil {
				code, msg := apiErrorCode(err)
				return failState(st, path, "contents", code, msg), err
			}
		}
	}
	st.WorkflowDeployed = true
	st.HelperDeployed = true
	st.WorkflowDefaultBranchVerified = containsString(deployBranches, defaultBranch)
	st.State = StateFilesDeployed
	if err := persistState(path, st, "contents"); err != nil {
		return st, err
	}

	// 4. Repository secret: one account per repository, sealed for GitHub.
	st.Step = "secret"
	if err := persistState(path, st, "secret"); err != nil {
		return st, err
	}
	if err := updateRepoSecret(api, ownerEsc, repoEsc, opts.Label, token); err != nil {
		code, msg := apiErrorCode(err)
		return failState(st, path, "secret", code, msg), err
	}
	gen := int64(1)
	if pair, perr := readTokenPair(filepath.Dir(opts.TokenFile), opts.Label); perr == nil {
		gen = pair.Generation
	}
	lockStateDir := opts.StateDir
	if lockStateDir == "" {
		lockStateDir = filepath.Dir(path)
	}
	recordSecretSynced(lockStateDir, opts.Label, gen)
	st.SecretConfigured = true
	st.State = StateSecretVerified
	if err := persistState(path, st, "secret"); err != nil {
		return st, err
	}

	// 5. Scheduled-execution opt-in variable, only when explicitly requested.
	if opts.EnableRotation {
		st.Step = "variable"
		if err := persistState(path, st, "variable"); err != nil {
			return st, err
		}
		if err := ensureVariable(api, ownerEsc, repoEsc, "GT_ROTATE_ENABLED", "true"); err != nil {
			code, msg := apiErrorCode(err)
			return failState(st, path, "variable", code, msg), err
		}
		st.VariableConfigured = true
		st.State = StateVariablesVerified
		if err := persistState(path, st, "variable"); err != nil {
			return st, err
		}
	}

	// 6. Confirm that GitHub lists the workflow AND reports it as active.
	// A missing or disabled workflow is a hard failure, never a warning.
	st.Step = "workflow"
	if err := persistState(path, st, "workflow"); err != nil {
		return st, err
	}
	workflowID, workflowState, err := findWorkflow(api, ownerEsc, repoEsc, ".github/workflows/gt-rotate-dispatch.yml")
	if err != nil {
		code, msg := apiErrorCode(err)
		return failState(st, path, "workflow", code, msg), err
	}
	if workflowID == 0 {
		return failState(st, path, "workflow", "workflow_not_found",
				"GitHub did not list the deployed workflow .github/workflows/gt-rotate-dispatch.yml for this repository"),
			fmt.Errorf("workflow not found")
	}
	if workflowState != "active" {
		st.WorkflowVisible = true
		shownState := workflowState
		if shownState == "" {
			shownState = "unknown"
		}
		return failState(st, path, "workflow", "workflow_disabled",
				fmt.Sprintf("the workflow .github/workflows/gt-rotate-dispatch.yml is %s, not active", shownState)),
			fmt.Errorf("workflow not active")
	}
	st.WorkflowVisible = true
	st.State = StateWorkflowActive
	if err := persistState(path, st, "workflow"); err != nil {
		return st, err
	}

	// 7. Safe verification run: dry_run only, never a real rotation.
	if !opts.VerifyRun {
		st.Status = "unverified"
		st.State = StateUnverified
		st.Step = "done"
		st.Warning = "verification run was not requested; the workflow is deployed but its execution was not verified"
		st.ErrorCode = ""
		st.Error = ""
		if err := persistState(path, st, "done"); err != nil {
			return st, err
		}
		return st, nil
	}
	st.Step = "verification"
	st.State = StateVerificationRunning
	if err := persistState(path, st, "verification"); err != nil {
		return st, err
	}
	runID, conclusion, timedOut, err := verifyWorkflow(api, ownerEsc, repoEsc, workflowID, branch, opts.VerifyTimeout)
	if err != nil {
		code, msg := apiErrorCode(err)
		return failState(st, path, "verification", code, msg), err
	}
	st.VerificationRunID = runID
	st.VerificationConclusion = conclusion
	if timedOut {
		if runID > 0 {
			st.Error = fmt.Sprintf("verification run %d did not finish before the timeout; inspect or resume that run instead of dispatching a new one", runID)
		} else {
			st.Error = "the verification run was dispatched but no matching run was listed before the timeout; inspect the repository Actions page"
		}
		st.Status = "failed"
		st.State = StateVerificationTimed
		st.Step = "verification"
		st.ErrorCode = "verification_timed_out"
		if saveErr := saveState(path, st); saveErr != nil {
			st.Status = "failed"
			st.State = StatePersistenceFailed
			st.ErrorCode = "state_persistence_failed"
			st.Error = "cannot persist verification timeout state; inspect the GitHub Actions page before retrying"
			return st, saveErr
		}
		return st, fmt.Errorf("verification timed out")
	}
	if conclusion != "success" {
		if conclusion == "" {
			conclusion = "missing"
		}
		st.Status = "failed"
		st.State = StateVerificationFailed
		st.Step = "verification"
		st.ErrorCode = "verification_failed"
		st.Error = fmt.Sprintf("verification run %d finished with conclusion %q, not success", runID, conclusion)
		if saveErr := saveState(path, st); saveErr != nil {
			st.Status = "failed"
			st.State = StatePersistenceFailed
			st.ErrorCode = "state_persistence_failed"
			st.Error = "cannot persist verification failure state; inspect the GitHub Actions page before retrying"
			return st, saveErr
		}
		return st, fmt.Errorf("verification failed with conclusion %q", conclusion)
	}
	st.Status = "ok"
	st.State = StateVerificationPassed
	st.Step = "done"
	st.ErrorCode = ""
	st.Error = ""
	st.Warning = ""
	if err := persistState(path, st, "done"); err != nil {
		return st, err
	}
	return st, nil
}

// ensureTargetBranch verifies the target branch and, only for a repository
// this provisioning run created, creates a custom branch from the verified
// default-branch commit. It never force-updates a branch and treats an
// already-created branch as an idempotent retry.
func ensureTargetBranch(api *apiClient, ownerEsc, repoEsc, branch, defaultBranch string, mayCreate bool) error {
	branchPath := "/repos/" + ownerEsc + "/" + repoEsc + "/branches/" + escapePath(branch)
	status, body, _, err := api.do("GET", branchPath, nil, true)
	if err != nil {
		return err
	}
	if status == 200 {
		var info struct {
			Commit struct {
				SHA string `json:"sha"`
			} `json:"commit"`
		}
		if json.Unmarshal(body, &info) != nil || info.Commit.SHA == "" {
			return &apiError{Code: "branch_conflict", Message: "GitHub did not report the target branch commit"}
		}
		return nil
	}
	if status != 404 {
		return apiFailure("repository", status, body)
	}
	if !mayCreate {
		return &apiError{Code: "branch_not_found", Message: fmt.Sprintf("the existing repository has no branch %s; create it or choose an existing branch", branch)}
	}
	if defaultBranch == "" || defaultBranch == branch {
		return &apiError{Code: "branch_create_failed", Message: "cannot initialize the custom branch without a verified default branch"}
	}
	status, body, _, err = api.do("GET", "/repos/"+ownerEsc+"/"+repoEsc+"/branches/"+escapePath(defaultBranch), nil, true)
	if err != nil {
		return err
	}
	if status != 200 {
		return apiFailure("repository", status, body)
	}
	var source struct {
		Commit struct {
			SHA string `json:"sha"`
		} `json:"commit"`
	}
	if json.Unmarshal(body, &source) != nil || source.Commit.SHA == "" {
		return &apiError{Code: "branch_create_failed", Message: "GitHub did not report the default branch commit"}
	}
	status, body, _, err = api.do("POST", "/repos/"+ownerEsc+"/"+repoEsc+"/git/refs", map[string]string{
		"ref": "refs/heads/" + branch,
		"sha": source.Commit.SHA,
	}, false)
	if err != nil {
		// Ambiguous create: reconcile before returning so a retry remains safe.
		var verifyErr error
		status, body, _, verifyErr = api.do("GET", branchPath, nil, true)
		if verifyErr == nil && status == 200 {
			return nil
		}
		return err
	}
	if status == 201 {
		status, body, _, err = api.do("GET", branchPath, nil, true)
		if err != nil {
			return err
		}
		if status != 200 {
			return apiFailure("repository", status, body)
		}
		var verified struct {
			Commit struct {
				SHA string `json:"sha"`
			} `json:"commit"`
		}
		if json.Unmarshal(body, &verified) != nil || verified.Commit.SHA != source.Commit.SHA {
			return &apiError{Code: "branch_conflict", Message: "the created branch does not point at the verified default-branch commit"}
		}
		return nil
	}
	if status == 422 && strings.Contains(strings.ToLower(decodeMessage(body)), "already exists") {
		status, body, _, err = api.do("GET", branchPath, nil, true)
		if err == nil && status == 200 {
			return nil
		}
		return &apiError{Code: "branch_conflict", Message: "branch creation conflicted with an existing branch that could not be verified"}
	}
	if status == 403 {
		return &apiError{Code: "branch_permission_denied", Message: "GitHub refused branch initialization; grant Contents write (or Administration write) and retry"}
	}
	return apiFailure("repository", status, body)
}

// lockAccount takes an exclusive per-account flock under stateDir. It returns a
// release function. The lock file is never a credential store and holds no data.
func lockAccount(stateDir string, userID int64) (func(), error) {
	if stateDir == "" || userID <= 0 {
		return func() {}, fmt.Errorf("invalid account lock parameters")
	}
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		return nil, err
	}
	if fi, err := os.Lstat(stateDir); err != nil || !fi.IsDir() || fi.Mode()&os.ModeSymlink != 0 {
		return nil, fmt.Errorf("state directory is not a real directory")
	}
	lockPath := filepath.Join(stateDir, fmt.Sprintf(".account-%d.lock", userID))
	f, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return nil, err
	}
	if fi, err := f.Stat(); err != nil || !fi.Mode().IsRegular() {
		_ = f.Close()
		return nil, fmt.Errorf("account lock is not a regular file")
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX); err != nil {
		_ = f.Close()
		return nil, err
	}
	return func() {
		_ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
		_ = f.Close()
	}, nil
}

// findDuplicateAccount rejects any other label that already recorded the same
// authoritative numeric GitHub account id. It deliberately includes
// unverified, running and failed attempts: an interrupted run may already have
// created the account repository, so removing that label is required.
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
		fi, statErr := os.Lstat(match)
		if statErr != nil || !fi.Mode().IsRegular() || fi.Size() > 64*1024 {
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
		if st.UserID == userID {
			return other
		}
	}
	return ""
}

// managedWorkflowMarker identifies a workflow file owned by Zirgozar. A
// repository workflow without this marker that differs from the local source
// is user-owned and is never overwritten.
const managedWorkflowMarker = "managed-by: zirgozar-github-tunnel"

func deployFile(api *apiClient, st *State, stateFile, ownerEsc, repoEsc, branch, label, source, dest string, allowOwnedUpdate bool) error {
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
				} else if label == "workflow" && !allowOwnedUpdate {
					remoteRaw, derr := base64.StdEncoding.DecodeString(remote)
					if derr != nil || !strings.Contains(string(raw), managedWorkflowMarker) || !strings.Contains(string(remoteRaw), managedWorkflowMarker) {
						return &apiError{Code: "workflow_owned_by_user",
							Message: fmt.Sprintf("the repository already has a user-owned %s on branch %s; Zirgozar does not overwrite it", dest, branch)}
					}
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

func containsString(items []string, want string) bool {
	for _, item := range items {
		if item == want {
			return true
		}
	}
	return false
}

// verifyDeployedFile reads the deployed file back from GitHub and checks its
// exact content hash against the local managed source. The workflow must exist
// on the default branch before any dispatch; a missing or different file is a
// hard failure, never a warning.
func verifyDeployedFile(api *apiClient, ownerEsc, repoEsc, branch, label, source, dest string) error {
	raw, err := os.ReadFile(source)
	if err != nil || len(raw) == 0 {
		return &apiError{Code: "deploy_source_missing", Message: fmt.Sprintf("the %s source file is missing on the router", label)}
	}
	want := base64.StdEncoding.EncodeToString(raw)
	contentsPath := "/repos/" + ownerEsc + "/" + repoEsc + "/contents/" + escapePath(dest)
	status, body, _, err := api.do("GET", contentsPath+"?ref="+url.QueryEscape(branch), nil, true)
	if err != nil {
		return err
	}
	if status == 404 {
		if label == "workflow" {
			return &apiError{Code: "workflow_default_branch_missing",
				Message: fmt.Sprintf("the workflow %s is missing on branch %s; GitHub accepts workflow_dispatch only when the workflow exists on the default branch", dest, branch)}
		}
		return &apiError{Code: "helper_missing", Message: fmt.Sprintf("the rotator helper %s is missing on branch %s", dest, branch)}
	}
	if status != 200 {
		return apiFailure("contents", status, body)
	}
	var existing struct {
		Content  string `json:"content"`
		Encoding string `json:"encoding"`
	}
	if json.Unmarshal(body, &existing) != nil || existing.Encoding != "base64" ||
		strings.ReplaceAll(existing.Content, "\n", "") != want {
		if label == "workflow" {
			return &apiError{Code: "workflow_default_branch_missing",
				Message: fmt.Sprintf("the workflow %s on branch %s does not match the verified managed content", dest, branch)}
		}
		return &apiError{Code: "helper_missing", Message: fmt.Sprintf("the rotator helper %s on branch %s does not match the verified managed content", dest, branch)}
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

// findWorkflow returns the workflow ID, its GitHub state and an error. It only
// returns (0, "", nil) after every attempt listed the workflows without finding
// the expected path. API or transport failures are returned as errors.
func findWorkflow(api *apiClient, ownerEsc, repoEsc, path string) (int64, string, error) {
	var lastErr error
	for attempt := 0; attempt < 5; attempt++ {
		status, body, _, err := api.do("GET", "/repos/"+ownerEsc+"/"+repoEsc+"/actions/workflows", nil, true)
		if err != nil {
			lastErr = err
		} else if status != 200 {
			lastErr = apiFailure("workflow", status, body)
		} else {
			lastErr = nil
			var listed struct {
				Workflows []struct {
					ID    int64  `json:"id"`
					Path  string `json:"path"`
					State string `json:"state"`
				} `json:"workflows"`
			}
			if json.Unmarshal(body, &listed) != nil {
				lastErr = &apiError{Code: "github_api_error", Message: "GitHub returned an unexpected workflow list"}
			} else {
				for _, wf := range listed.Workflows {
					if wf.Path == path {
						return wf.ID, wf.State, nil
					}
				}
			}
		}
		if attempt < 4 {
			time.Sleep(time.Second)
		}
	}
	if lastErr != nil {
		return 0, "", lastErr
	}
	return 0, "", nil
}

type workflowRun struct {
	ID           int64  `json:"id"`
	Status       string `json:"status"`
	Conclusion   string `json:"conclusion"`
	CreatedAt    string `json:"created_at"`
	HeadBranch   string `json:"head_branch"`
	HeadSHA      string `json:"head_sha"`
	Event        string `json:"event"`
	DisplayTitle string `json:"display_title"`
}

func listWorkflowRuns(api *apiClient, runsPath string) ([]workflowRun, error) {
	status, body, _, err := api.do("GET", runsPath, nil, true)
	if err != nil {
		return nil, err
	}
	if status != 200 {
		return nil, apiFailure("verification", status, body)
	}
	var runs struct {
		WorkflowRuns []workflowRun `json:"workflow_runs"`
	}
	if err := json.Unmarshal(body, &runs); err != nil {
		return nil, &apiError{Code: "github_api_error", Message: "GitHub returned an unexpected workflow run list"}
	}
	return runs.WorkflowRuns, nil
}

func newOperationID() (string, error) {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", err
	}
	return hex.EncodeToString(raw[:]), nil
}

// verifyWorkflow dispatches a dry-run workflow and waits for the exact run of
// this verification operation to complete. A run is accepted only when it is
// new (not in the pre-dispatch snapshot), has the unique operation ID in its
// run title, uses the exact workflow_dispatch event, target branch and target
// commit SHA, has a readable timestamp inside this operation's window, is
// completed and concluded "success".
func verifyWorkflow(api *apiClient, ownerEsc, repoEsc string, workflowID int64, branch string, timeout time.Duration) (int64, string, bool, error) {
	if timeout <= 0 {
		timeout = 90 * time.Second
	}
	status, body, _, err := api.do("GET", "/repos/"+ownerEsc+"/"+repoEsc+"/branches/"+escapePath(branch), nil, true)
	if err != nil {
		return 0, "", false, err
	}
	if status != 200 {
		return 0, "", false, apiFailure("verification", status, body)
	}
	var branchInfo struct {
		Commit struct {
			SHA string `json:"sha"`
		} `json:"commit"`
	}
	if json.Unmarshal(body, &branchInfo) != nil || branchInfo.Commit.SHA == "" {
		return 0, "", false, &apiError{Code: "github_api_error", Message: "GitHub did not report the target branch commit"}
	}
	expectedSHA := branchInfo.Commit.SHA
	operationID, err := newOperationID()
	if err != nil {
		return 0, "", false, &apiError{Code: "verification_failed", Message: "cannot create a verification operation ID"}
	}
	expectedTitle := "GitHub Tunnel rotation [" + operationID + "]"
	runsPath := fmt.Sprintf("/repos/%s/%s/actions/workflows/%d/runs?event=workflow_dispatch&per_page=30", ownerEsc, repoEsc, workflowID)
	preRuns, err := listWorkflowRuns(api, runsPath)
	if err != nil {
		return 0, "", false, err
	}
	preExisting := make(map[int64]bool, len(preRuns))
	for _, run := range preRuns {
		preExisting[run.ID] = true
	}
	started := time.Now().Add(-5 * time.Second)
	dispatchPath := fmt.Sprintf("/repos/%s/%s/actions/workflows/%d/dispatches", ownerEsc, repoEsc, workflowID)
	status, body, _, err = api.do("POST", dispatchPath, map[string]any{
		"ref": branch,
		"inputs": map[string]string{
			"dry_run":      "true",
			"operation_id": operationID,
		},
	}, false)
	if err != nil {
		return 0, "", false, err
	}
	if status != 204 {
		return 0, "", false, apiFailure("verification", status, body)
	}
	deadline := time.Now().Add(timeout)
	interval := 3 * time.Second
	if timeout < 6*time.Second {
		interval = timeout / 3
		if interval < 100*time.Millisecond {
			interval = 100 * time.Millisecond
		}
	}
	var lastRunID int64
	for {
		runs, err := listWorkflowRuns(api, runsPath)
		if err != nil {
			return lastRunID, "", false, err
		}
		for _, run := range runs {
			if preExisting[run.ID] || run.ID <= 0 {
				continue
			}
			created, parseErr := time.Parse(time.RFC3339, run.CreatedAt)
			if parseErr != nil || created.Before(started) {
				continue
			}
			if run.Event != "workflow_dispatch" {
				continue
			}
			if run.HeadBranch != branch || run.HeadSHA != expectedSHA || run.DisplayTitle != expectedTitle {
				continue
			}
			lastRunID = run.ID
			if run.Status == "completed" {
				if run.Conclusion == "" {
					return run.ID, "missing", false, nil
				}
				if run.Conclusion == "success" {
					ok, jerr := verifyRunJobs(api, ownerEsc, repoEsc, run.ID)
					if jerr != nil {
						return run.ID, "", false, jerr
					}
					if !ok {
						return run.ID, "jobs_failed", false, nil
					}
				}
				return run.ID, run.Conclusion, false, nil
			}
			break
		}
		if time.Now().After(deadline) {
			return lastRunID, "", true, nil
		}
		time.Sleep(interval)
	}
}

// verifyRunJobs reads every job of the exact verification run and requires
// that all jobs completed without a failing conclusion. A run-level success
// alone is not enough evidence for the workflow verification.
func verifyRunJobs(api *apiClient, ownerEsc, repoEsc string, runID int64) (bool, error) {
	status, body, _, err := api.do("GET", fmt.Sprintf("/repos/%s/%s/actions/runs/%d/jobs?per_page=100", ownerEsc, repoEsc, runID), nil, true)
	if err != nil {
		return false, err
	}
	if status != 200 {
		return false, apiFailure("verification", status, body)
	}
	var listed struct {
		Jobs []struct {
			Name       string `json:"name"`
			Status     string `json:"status"`
			Conclusion string `json:"conclusion"`
		} `json:"jobs"`
	}
	if json.Unmarshal(body, &listed) != nil {
		return false, &apiError{Code: "github_api_error", Message: "GitHub returned an unexpected workflow job list"}
	}
	if len(listed.Jobs) == 0 {
		return false, nil
	}
	for _, job := range listed.Jobs {
		if job.Status != "completed" {
			return false, nil
		}
		if job.Conclusion != "success" && job.Conclusion != "skipped" {
			return false, nil
		}
	}
	return true, nil
}

// updateRepoSecret seals the access-token map for GT_TOKENS_JSON and verifies
// that GitHub reports the secret. Refresh tokens are never written to a
// repository secret.
func updateRepoSecret(api *apiClient, ownerEsc, repoEsc, label, token string) error {
	step := "secret"
	status, body, _, err := api.do("GET", "/repos/"+ownerEsc+"/"+repoEsc+"/actions/secrets/public-key", nil, true)
	if err != nil {
		return err
	}
	if status != 200 {
		return apiFailure(step, status, body)
	}
	var publicKey struct {
		KeyID string `json:"key_id"`
		Key   string `json:"key"`
	}
	if err := json.Unmarshal(body, &publicKey); err != nil || publicKey.KeyID == "" || publicKey.Key == "" {
		return &apiError{Code: "github_api_error", Message: "GitHub returned an unexpected Actions public key"}
	}
	recipient, err := encodePublicKey(publicKey.Key)
	if err != nil {
		return &apiError{Code: "github_api_error", Message: err.Error()}
	}
	secretValue, err := json.Marshal(map[string]string{label: token})
	if err != nil {
		return &apiError{Code: "request_encode_failed", Message: "cannot encode the account secret"}
	}
	sealed, err := sealSecret(recipient, secretValue)
	if err != nil {
		return &apiError{Code: "seal_failed", Message: "cannot encrypt the account secret"}
	}
	secretBody := map[string]string{
		"encrypted_value": base64.StdEncoding.EncodeToString(sealed),
		"key_id":          publicKey.KeyID,
	}
	status, body, _, err = api.do("PUT", "/repos/"+ownerEsc+"/"+repoEsc+"/actions/secrets/GT_TOKENS_JSON", secretBody, false)
	if err != nil {
		return err
	}
	if status != 201 && status != 204 {
		return apiFailure(step, status, body)
	}
	status, body, _, err = api.do("GET", "/repos/"+ownerEsc+"/"+repoEsc+"/actions/secrets/GT_TOKENS_JSON", nil, true)
	if err != nil {
		return err
	}
	if status != 200 {
		return apiFailure(step, status, body)
	}
	return nil
}
