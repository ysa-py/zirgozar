// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const (
	workflowDest = ".github/workflows/gt-rotate-dispatch.yml"
	rotatorDest  = "contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs"
)

func branchFile(f *fakeGitHub, branch, dest string) string {
	f.mu.Lock()
	defer f.mu.Unlock()
	if bf, ok := f.branchFiles[branch]; ok {
		return bf[dest]
	}
	return ""
}

func countRequests(f *fakeGitHub, prefix string) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	n := 0
	for _, r := range f.requests {
		if strings.HasPrefix(r, prefix) {
			n++
		}
	}
	return n
}

func TestProvisionDeploysWorkflowAndHelperToDefaultAndTargetBranches(t *testing.T) {
	fake, st, err, _, _ := runProvisionScenario(t, func(f *fakeGitHub) {
		f.repoBranch = "main"
		f.branchHeadSHA = "default-commit-sha"
	}, "release/gt", "private", nil)
	if err != nil {
		t.Fatalf("custom branch provisioning failed: %v (%+v)", err, st)
	}
	if st.DefaultBranch != "main" || st.Branch != "release/gt" || !st.WorkflowDefaultBranchVerified {
		t.Fatalf("default/target branch not recorded: %+v", st)
	}
	for _, b := range []string{"main", "release/gt"} {
		if branchFile(fake, b, workflowDest) == "" {
			t.Fatalf("workflow missing on branch %s", b)
		}
		if branchFile(fake, b, rotatorDest) == "" {
			t.Fatalf("rotator helper missing on branch %s", b)
		}
	}
	if branchFile(fake, "main", workflowDest) != branchFile(fake, "release/gt", workflowDest) {
		t.Fatal("workflow content differs between default and execution branches")
	}
}

func TestProvisionNewRepositoryDefaultBranchOnly(t *testing.T) {
	fake, st, err, _, _ := runProvisionScenario(t, func(f *fakeGitHub) {
		f.repoBranch = "trunk"
		f.branchHeadSHA = "trunk-sha"
	}, "", "", nil)
	if err != nil {
		t.Fatalf("default-branch provisioning failed: %v (%+v)", err, st)
	}
	if st.DefaultBranch != "trunk" || st.Branch != "trunk" {
		t.Fatalf("expected target branch to follow the default branch: %+v", st)
	}
	if branchFile(fake, "trunk", workflowDest) == "" || branchFile(fake, "trunk", rotatorDest) == "" {
		t.Fatal("default branch is missing the workflow or helper")
	}
}

func TestProvisionExistingRepositoryDifferentDefaultBranchDeploysBoth(t *testing.T) {
	fake, st, err, _, _ := runProvisionScenario(t, func(f *fakeGitHub) {
		f.repoExists = true
		f.repoBranch = "trunk"
		f.repoPrivate = true
		f.branchHeadSHA = "trunk-sha"
		f.branches = map[string]string{"trunk": "trunk-sha", "release/gt": "trunk-sha"}
	}, "release/gt", "private", nil)
	if err != nil {
		t.Fatalf("existing repo custom branch deployment failed: %v (%+v)", err, st)
	}
	if fake.branches["release/gt"] != "trunk-sha" {
		t.Fatalf("custom branch commit is not trunk: %+v", fake.branches)
	}
	for _, b := range []string{"trunk", "release/gt"} {
		if branchFile(fake, b, workflowDest) == "" || branchFile(fake, b, rotatorDest) == "" {
			t.Fatalf("branch %s is missing a required managed file", b)
		}
	}
}

func TestProvisionPreservesUserOwnedWorkflow(t *testing.T) {
	const userWorkflow = "name: User workflow\non:\n  push:\n"
	fake, st, err, _, _ := runProvisionScenario(t, func(f *fakeGitHub) {
		f.repoExists = true
		f.repoBranch = "main"
		f.repoPrivate = true
		f.files[workflowDest] = userWorkflow
	}, "main", "private", nil)
	if err == nil || st.ErrorCode != "workflow_owned_by_user" {
		t.Fatalf("user-owned workflow must fail safely: err=%v state=%+v", err, st)
	}
	if fake.files[workflowDest] != userWorkflow {
		t.Fatalf("user workflow was overwritten: %q", fake.files[workflowDest])
	}
}

func TestProvisionUpdatesManagedWorkflowWithMarker(t *testing.T) {
	const oldManaged = "# SPDX-License-Identifier: AGPL-3.0-or-later\n# managed-by: zirgozar-github-tunnel\nname: old\n"
	fake, st, err, _, _ := runProvisionScenario(t, func(f *fakeGitHub) {
		f.repoExists = true
		f.repoBranch = "main"
		f.repoPrivate = true
		f.files[workflowDest] = oldManaged
		f.branchHeadSHA = "main-sha"
	}, "main", "private", nil)
	if err != nil {
		t.Fatalf("managed workflow update failed: %v (%+v)", err, st)
	}
	if got := branchFile(fake, "main", workflowDest); got == oldManaged || !strings.Contains(got, "name: GitHub Tunnel rotation") {
		t.Fatalf("managed workflow was not updated: %q", got)
	}
}

func TestProvisionRepeatedDeploymentCreatesNoContentCommits(t *testing.T) {
	fake := newFakeGitHub(t)
	fake.repoBranch = "main"
	fake.branchHeadSHA = "main-sha"
	srv := httptest.NewServer(http.HandlerFunc(fake.handler))
	defer srv.Close()
	dir := t.TempDir()
	tokenFile := filepath.Join(dir, "tokens", "alpha")
	_ = os.MkdirAll(filepath.Dir(tokenFile), 0o700)
	_ = os.WriteFile(tokenFile, []byte(fake.token), 0o600)
	workflow, rotator := writeTempSource(t, dir)
	opts := provisionOptions{
		Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: "release/gt",
		Visibility: "private", Workflow: workflow, Rotator: rotator,
		StateDir: filepath.Join(dir, "run"), APIBase: srv.URL, VerifyRun: false,
	}
	if st, err := runProvision(opts); err != nil {
		t.Fatalf("first run failed: %v (%+v)", err, st)
	}
	putsAfterFirst := countRequests(fake, "PUT /repos/"+fake.login+"/gh-tunnel/contents/")
	refCreates := countRequests(fake, "POST /repos/"+fake.login+"/gh-tunnel/git/refs")
	if putsAfterFirst != 4 || refCreates != 1 {
		t.Fatalf("unexpected initial writes: content PUTs=%d branch creates=%d", putsAfterFirst, refCreates)
	}
	second, err := runProvision(opts)
	if err != nil {
		t.Fatalf("second run failed: %v (%+v)", err, second)
	}
	if got := countRequests(fake, "PUT /repos/"+fake.login+"/gh-tunnel/contents/"); got != putsAfterFirst {
		t.Fatalf("repeated deployment created unnecessary file commits: before=%d after=%d", putsAfterFirst, got)
	}
	if got := countRequests(fake, "POST /repos/"+fake.login+"/gh-tunnel/git/refs"); got != refCreates {
		t.Fatalf("repeated deployment tried to recreate the branch")
	}
}

func TestProvisionInterruptedDeploymentResumesSafely(t *testing.T) {
	fake, st, err, stateDir, apiURL := runProvisionScenario(t, func(f *fakeGitHub) {
		f.repoBranch = "main"
		f.branchHeadSHA = "main-sha"
		f.failPutBranch = "release/gt"
		f.failPutOnce = true
	}, "release/gt", "private", nil)
	if err == nil || st.Status != "failed" {
		t.Fatalf("expected injected failure on target branch: err=%v state=%+v", err, st)
	}
	if branchFile(fake, "main", workflowDest) == "" || branchFile(fake, "release/gt", workflowDest) != "" {
		t.Fatal("expected default branch deployed and target branch interrupted")
	}
	puts := countRequests(fake, "PUT /repos/"+fake.login+"/gh-tunnel/contents/")
	refCreates := countRequests(fake, "POST /repos/"+fake.login+"/gh-tunnel/git/refs")
	dir := filepath.Dir(stateDir)
	tokenFile := filepath.Join(dir, "tokens", "alpha")
	workflow, rotator := writeTempSource(t, dir)
	retryOpts := provisionOptions{
		Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: "release/gt",
		Visibility: "private", Workflow: workflow, Rotator: rotator,
		StateDir: stateDir, APIBase: apiURL, VerifyRun: false,
	}
	st2, err2 := runProvision(retryOpts)
	if err2 != nil {
		t.Fatalf("resume failed: %v (%+v)", err2, st2)
	}
	if got := countRequests(fake, "POST /repos/"+fake.login+"/gh-tunnel/git/refs"); got != refCreates {
		t.Fatalf("resume recreated an existing branch: %d -> %d", refCreates, got)
	}
	if got := countRequests(fake, "PUT /repos/"+fake.login+"/gh-tunnel/contents/"); got != puts+2 {
		t.Fatalf("resume should only finish the interrupted branch: puts %d -> %d", puts, got)
	}
	if branchFile(fake, "release/gt", workflowDest) == "" || branchFile(fake, "release/gt", rotatorDest) == "" {
		t.Fatal("interrupted branch was not completed")
	}
}

func TestProvisionRejectsVerificationWhenDefaultBranchWorkflowMissing(t *testing.T) {
	fake, st, err, _, _ := runProvisionScenario(t, func(f *fakeGitHub) {
		f.repoBranch = "main"
		f.branchHeadSHA = "main-sha"
		f.skipDefaultWF = true
	}, "release/gt", "private", nil)
	if err == nil || st.ErrorCode != "workflow_default_branch_missing" {
		t.Fatalf("missing default-branch workflow must fail: err=%v state=%+v", err, st)
	}
	if fake.dispatched {
		t.Fatal("workflow dispatch must not run without the default-branch prerequisite")
	}
}

func TestProvisionVerifiesJobsAndCustomBranchRunCorrelation(t *testing.T) {
	runVerify := func(jobsFail bool) (*fakeGitHub, *State, error) {
		f := newFakeGitHub(t)
		f.repoBranch = "main"
		f.branchHeadSHA = "main-sha"
		f.runBranch = "release/gt"
		f.runHeadSHA = "main-sha"
		f.jobsFailure = jobsFail
		srv := httptest.NewServer(http.HandlerFunc(f.handler))
		t.Cleanup(srv.Close)
		dir := t.TempDir()
		tokenFile := filepath.Join(dir, "tokens", "alpha")
		_ = os.MkdirAll(filepath.Dir(tokenFile), 0o700)
		_ = os.WriteFile(tokenFile, []byte(f.token), 0o600)
		workflow, rotator := writeTempSource(t, dir)
		st, err := runProvision(provisionOptions{
			Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: "release/gt",
			Visibility: "private", Workflow: workflow, Rotator: rotator,
			StateDir: filepath.Join(dir, "run"), APIBase: srv.URL, VerifyRun: true,
		})
		return f, st, err
	}
	fv, stv, errv := runVerify(false)
	if errv != nil || stv.VerificationRunID != 9001 || stv.VerificationConclusion != "success" {
		t.Fatalf("verification failed: err=%v state=%+v", errv, stv)
	}
	if fv.dispatchRef != "release/gt" {
		t.Fatalf("dispatch ref must be the intended target branch, got %q", fv.dispatchRef)
	}
	getIdx, postIdx := -1, -1
	fv.mu.Lock()
	for i, r := range fv.requests {
		if getIdx < 0 && strings.HasPrefix(r, "GET /repos/"+fv.login+"/gh-tunnel/contents/"+workflowDest) {
			getIdx = i
		}
		if strings.HasPrefix(r, "POST ") && strings.HasSuffix(r, "/dispatches") {
			postIdx = i
		}
	}
	fv.mu.Unlock()
	if getIdx < 0 || postIdx < 0 || getIdx > postIdx {
		t.Fatalf("workflow on default branch was not confirmed before dispatch: get=%d post=%d", getIdx, postIdx)
	}
	if countRequests(fv, "GET /repos/"+fv.login+"/gh-tunnel/actions/runs/9001/jobs") == 0 {
		t.Fatal("verification did not read the exact run jobs")
	}
	fj, stj, errj := runVerify(true)
	if errj == nil || stj.ErrorCode != "verification_failed" || !fj.dispatched {
		t.Fatalf("failed job conclusion must fail verification: err=%v state=%+v dispatched=%v", errj, stj, fj.dispatched)
	}
}

func deviceFlowServer(t *testing.T, fake *fakeGitHub) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = r.ParseForm()
		switch r.URL.Path {
		case "/login/device/code":
			writeGH(w, 200, map[string]any{
				"device_code": "device-code-secret-0123456789", "user_code": "ABCD-1234",
				"verification_uri": "https://github.com/login/device", "expires_in": 900, "interval": 1,
			})
		case "/login/oauth/access_token":
			writeGH(w, 200, map[string]any{
				"access_token": fake.token, "token_type": "bearer", "scope": "offline_access",
				"refresh_token": "unit-test-refresh-0123456789", "expires_in": 28800,
			})
		default:
			http.NotFound(w, r)
		}
	}))
	t.Cleanup(srv.Close)
	return srv
}

func runDeviceFlowScenario(t *testing.T, visibility string, mutate func(*fakeGitHub)) (*fakeGitHub, *OAuthStatus, error) {
	t.Helper()
	fake := newFakeGitHub(t)
	if mutate != nil {
		mutate(fake)
	}
	apiSrv := httptest.NewServer(http.HandlerFunc(fake.handler))
	t.Cleanup(apiSrv.Close)
	devSrv := deviceFlowServer(t, fake)
	dir := t.TempDir()
	stateDir := filepath.Join(dir, "run")
	tokenDir := filepath.Join(dir, "tokens")
	workflow, rotator := writeTempSource(t, dir)
	if _, err := runDeviceStart(deviceStartOptions{
		Label: "alpha", ClientID: "Iv23appclientid", StateDir: stateDir,
		GitHubURL: devSrv.URL, APIBase: apiSrv.URL, TokenDir: tokenDir,
		Repo: "gh-tunnel", Branch: "main", Visibility: visibility,
		Workflow: workflow, Rotator: rotator, VerifyRun: true,
	}); err != nil {
		t.Fatalf("device start failed: %v", err)
	}
	st, err := runDevicePoll(devicePollOptions{StateDir: stateDir, Label: "alpha", MaxWait: 10 * time.Second})
	return fake, st, err
}

func TestDeviceFlowVisibilityPropagation(t *testing.T) {
	fake, st, err := runDeviceFlowScenario(t, "", nil)
	if err != nil || st.Status != "ok" || st.RepoURL == "" {
		t.Fatalf("private device flow failed: %v (%+v)", err, st)
	}
	if !fake.repoPrivate || !fake.repoVisibilitySet {
		t.Fatal("default Device Flow provisioning must create a private repository")
	}
	fakePub, stPub, err := runDeviceFlowScenario(t, "public", nil)
	if err != nil || stPub.Status != "ok" {
		t.Fatalf("public device flow failed: %v (%+v)", err, stPub)
	}
	if fakePub.repoPrivate || !fakePub.repoVisibilitySet {
		t.Fatal("explicit public Device Flow provisioning did not create a public repository")
	}
	if raw, _ := json.Marshal(stPub); strings.Contains(string(raw), fakePub.token) {
		t.Fatal("token leaked into public OAuth status")
	}
	fakePriv, _, err := runDeviceFlowScenario(t, "private", func(f *fakeGitHub) {
		f.repoExists = true
		f.repoBranch = "main"
		f.repoPrivate = true
		f.branchHeadSHA = "main-sha"
	})
	if err != nil || !fakePriv.repoPrivate || fakePriv.repoCreates != 0 {
		t.Fatalf("existing private repository was not reused: err=%v state=%+v", err, fakePriv)
	}
	fakePub2, _, err := runDeviceFlowScenario(t, "public", func(f *fakeGitHub) {
		f.repoExists = true
		f.repoBranch = "main"
		f.repoPrivate = false
		f.branchHeadSHA = "main-sha"
	})
	if err != nil || fakePub2.repoPrivate || fakePub2.repoCreates != 0 {
		t.Fatalf("existing public repository was not reused: err=%v state=%+v", err, fakePub2)
	}
}

func TestDeviceFlowVisibilityMismatchNeverConverts(t *testing.T) {
	fakePrivate, stPrivate, err := runDeviceFlowScenario(t, "public", func(f *fakeGitHub) {
		f.repoExists = true
		f.repoBranch = "main"
		f.repoPrivate = true
	})
	if err == nil || stPrivate.ErrorCode != "visibility_mismatch" {
		t.Fatalf("existing private repo must fail public policy: err=%v state=%+v", err, stPrivate)
	}
	if !fakePrivate.repoPrivate {
		t.Fatal("existing private visibility was silently converted")
	}
	fakePublic, stPublic, err := runDeviceFlowScenario(t, "private", func(f *fakeGitHub) {
		f.repoExists = true
		f.repoBranch = "main"
		f.repoPrivate = false
	})
	if err == nil || stPublic.ErrorCode != "visibility_mismatch" {
		t.Fatalf("existing public repo must fail private policy: err=%v state=%+v", err, stPublic)
	}
	if fakePublic.repoPrivate {
		t.Fatal("existing public visibility was silently converted")
	}
}

func TestDeviceFlowPendingVisibilitySurvivesRestartAndLegacyDefaultsPrivate(t *testing.T) {
	fake := newFakeGitHub(t)
	apiSrv := httptest.NewServer(http.HandlerFunc(fake.handler))
	defer apiSrv.Close()
	devSrv := deviceFlowServer(t, fake)
	dir := t.TempDir()
	stateDir := filepath.Join(dir, "run")
	tokenDir := filepath.Join(dir, "tokens")
	workflow, rotator := writeTempSource(t, dir)
	if _, err := runDeviceStart(deviceStartOptions{
		Label: "alpha", ClientID: "Iv23appclientid", StateDir: stateDir,
		GitHubURL: devSrv.URL, APIBase: apiSrv.URL, TokenDir: tokenDir,
		Repo: "gh-tunnel", Branch: "main", Visibility: "public",
		Workflow: workflow, Rotator: rotator, VerifyRun: true,
	}); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(oauthSecretPath(stateDir, "alpha"))
	if err != nil {
		t.Fatal(err)
	}
	var secret oauthSecret
	if err := json.Unmarshal(raw, &secret); err != nil || secret.Visibility != "public" {
		t.Fatalf("pending secret did not persist visibility: %+v (%v)", secret, err)
	}
	if strings.Contains(string(raw), "ghp_") {
		t.Fatal("unexpected credential in pending secret")
	}
	st, err := runDevicePoll(devicePollOptions{StateDir: stateDir, Label: "alpha", MaxWait: 10 * time.Second})
	if err != nil || st.Status != "ok" {
		t.Fatalf("poll after simulated restart failed: %v (%+v)", err, st)
	}
	if fake.repoPrivate {
		t.Fatal("recovered pending visibility policy was not applied")
	}
	fake2 := newFakeGitHub(t)
	apiSrv2 := httptest.NewServer(http.HandlerFunc(fake2.handler))
	defer apiSrv2.Close()
	devSrv2 := deviceFlowServer(t, fake2)
	stateDir2 := filepath.Join(dir, "run2")
	if err := os.MkdirAll(stateDir2, 0o700); err != nil {
		t.Fatal(err)
	}
	legacy := oauthSecret{
		Version: 1, AuthProvider: AuthProviderGitHubApp, Label: "legacy", ClientID: "Iv23appclientid",
		DeviceCode: "device-code-secret-0123456789", DeviceURL: devSrv2.URL + "/login/device/code",
		TokenURL: devSrv2.URL + "/login/oauth/access_token", APIBase: apiSrv2.URL,
		TokenDir: filepath.Join(dir, "tokens2"), StateDir: stateDir2, Repo: "gh-tunnel", Branch: "main",
		Workflow: workflow, Rotator: rotator, VerifyRun: true, Interval: 1, ExpiresAt: time.Now().Unix() + 600,
	}
	if err := writeJSONAtomic(oauthSecretPath(stateDir2, "legacy"), &legacy, 0o600); err != nil {
		t.Fatal(err)
	}
	st2, err2 := runDevicePoll(devicePollOptions{StateDir: stateDir2, Label: "legacy", MaxWait: 10 * time.Second})
	if err2 != nil || st2.Status != "ok" {
		t.Fatalf("legacy pending visibility fallback failed: %v (%+v)", err2, st2)
	}
	if !fake2.repoPrivate {
		t.Fatal("legacy pending authorization must default to private")
	}
}

func TestDeviceFlowVisibilityIsolationAndNoCredentialLeak(t *testing.T) {
	fake, st, err := runDeviceFlowScenario(t, "private", nil)
	if err != nil || st.Status != "ok" {
		t.Fatalf("device flow failed: %v (%+v)", err, st)
	}
	secret := fake.secrets["GT_TOKENS_JSON"]
	var tokens map[string]string
	if err := json.Unmarshal([]byte(secret), &tokens); err != nil {
		t.Fatal(err)
	}
	if len(tokens) != 1 || tokens["alpha"] != fake.token {
		t.Fatalf("repository secret must contain only this account: %v", tokens)
	}
	if strings.Contains(secret, "unit-test-refresh") || strings.Contains(secret, "refresh") {
		t.Fatal("refresh token material leaked into the Actions secret")
	}
}
