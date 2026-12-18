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
)

// TestMultiAccountProvisioningIsolationHarness is a deterministic integration
// harness with three simulated authorized GitHub identities. It proves the
// one-account-per-repository architecture on the mocked GitHub API: distinct
// numeric identities, distinct per-account state, repository and secret,
// restart-safe state, no refresh material in Actions secrets, and no way to
// bypass a restricted identity by relabeling it.
func TestMultiAccountProvisioningIsolationHarness(t *testing.T) {
	type identity struct {
		label     string
		login     string
		userID    int64
		token     string
		repo      string
		stateDir  string
		tokenFile string
		fake      *fakeGitHub
		server    *httptest.Server
	}
	identities := []*identity{
		{label: "alpha", login: "acct-alpha", userID: 100001, token: "unit-test-alpha-credential-0123456789", repo: "gh-tunnel"},
		{label: "bravo", login: "acct-bravo", userID: 200002, token: "unit-test-bravo-credential-0123456789", repo: "gh-tunnel"},
		{label: "charlie", login: "acct-charlie", userID: 300003, token: "unit-test-charlie-credential-0123456789", repo: "gh-tunnel"},
	}
	root := t.TempDir()
	stateDir := filepath.Join(root, "state")
	tokenDir := filepath.Join(root, "tokens")
	workflow, rotator := writeTempSource(t, root)
	for _, id := range identities {
		f := newFakeGitHub(t)
		f.login = id.login
		f.userID = id.userID
		f.token = id.token
		f.repoBranch = "main"
		f.branchHeadSHA = "sha-" + id.login
		id.fake = f
		id.server = httptest.NewServer(http.HandlerFunc(f.handler))
		t.Cleanup(id.server.Close)
		id.tokenFile = filepath.Join(tokenDir, id.label)
		if err := os.MkdirAll(tokenDir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(id.tokenFile, []byte(id.token), 0o600); err != nil {
			t.Fatal(err)
		}
		st, err := runProvision(provisionOptions{
			Label: id.label, TokenFile: id.tokenFile, Repo: id.repo, Branch: "main",
			Visibility: "private", Workflow: workflow, Rotator: rotator,
			StateDir: stateDir, APIBase: id.server.URL, VerifyRun: false,
		})
		if err != nil {
			t.Fatalf("%s provisioning failed: %v (%+v)", id.label, err, st)
		}
	}

	seenIDs := map[int64]string{}
	seenRepos := map[string]string{}
	for _, id := range identities {
		if seenIDs[id.userID] != "" {
			t.Fatalf("numeric account ID %d is not distinct", id.userID)
		}
		seenIDs[id.userID] = id.label
		raw, err := os.ReadFile(filepath.Join(stateDir, "provision-"+id.label+".json"))
		if err != nil {
			t.Fatalf("%s state was not persisted: %v", id.label, err)
		}
		var st State
		if err := json.Unmarshal(raw, &st); err != nil {
			t.Fatal(err)
		}
		if st.UserID != id.userID || st.Login != id.login || st.Repo != id.login+"/gh-tunnel" {
			t.Fatalf("%s state does not map to its own identity/repository: %+v", id.label, st)
		}
		if st.Visibility != "private" || !st.VisibilityMatched {
			t.Fatalf("%s visibility policy not enforced: %+v", id.label, st)
		}
		if seenRepos[st.Repo] != "" {
			t.Fatalf("repository %s is shared by two identities", st.Repo)
		}
		seenRepos[st.Repo] = id.label

		id.fake.mu.Lock()
		secret := id.fake.secrets["GT_TOKENS_JSON"]
		repoCreates := id.fake.repoCreates
		id.fake.mu.Unlock()
		var tokens map[string]string
		if err := json.Unmarshal([]byte(secret), &tokens); err != nil {
			t.Fatalf("%s secret is not a JSON map: %v", id.label, err)
		}
		if len(tokens) != 1 || tokens[id.label] != id.token {
			t.Fatalf("%s secret must contain only its own account token: %v", id.label, tokens)
		}
		for _, other := range identities {
			if other.label == id.label {
				continue
			}
			if strings.Contains(secret, other.label) || strings.Contains(secret, other.token) {
				t.Fatalf("%s repository secret leaked %s", id.label, other.label)
			}
		}
		if strings.Contains(strings.ToLower(secret), "refresh") {
			t.Fatalf("%s secret contains refresh material", id.label)
		}
		if repoCreates != 1 {
			t.Fatalf("%s expected exactly one repository creation, got %d", id.label, repoCreates)
		}
	}

	// State and per-account isolation survive a restart: rerunning each label
	// reuses the existing repository and writes no new repository creation.
	for _, id := range identities {
		st, err := runProvision(provisionOptions{
			Label: id.label, TokenFile: id.tokenFile, Repo: id.repo, Branch: "main",
			Visibility: "private", Workflow: workflow, Rotator: rotator,
			StateDir: stateDir, APIBase: id.server.URL, VerifyRun: false,
		})
		if err != nil || !st.RepoReused {
			t.Fatalf("%s restart reconcile failed: err=%v state=%+v", id.label, err, st)
		}
		id.fake.mu.Lock()
		creates := id.fake.repoCreates
		id.fake.mu.Unlock()
		if creates != 1 {
			t.Fatalf("%s restart created a second repository", id.label)
		}
	}

	// A restricted identity cannot be bypassed by adding another label for the
	// same numeric account: duplicate-account rejection applies before creation.
	restricted := newFakeGitHub(t)
	restricted.login = identities[0].login
	restricted.userID = identities[0].userID
	restricted.token = "unit-test-alpha-credential-0123456789"
	restricted.repoBranch = "main"
	restricted.branchHeadSHA = "sha-restricted"
	restrictedServer := httptest.NewServer(http.HandlerFunc(restricted.handler))
	t.Cleanup(restrictedServer.Close)
	dupToken := filepath.Join(tokenDir, "alpha-relabel")
	if err := os.WriteFile(dupToken, []byte(restricted.token), 0o600); err != nil {
		t.Fatal(err)
	}
	stDup, errDup := runProvision(provisionOptions{
		Label: "alpha-relabel", TokenFile: dupToken, Repo: "gh-tunnel", Branch: "main",
		Visibility: "private", Workflow: workflow, Rotator: rotator,
		StateDir: stateDir, APIBase: restrictedServer.URL, VerifyRun: false,
	})
	if errDup == nil || stDup.ErrorCode != "duplicate_account" {
		t.Fatalf("relabeling the same identity must fail duplicate_account: err=%v state=%+v", errDup, stDup)
	}
	restricted.mu.Lock()
	restrictedCreates := restricted.repoCreates
	restricted.mu.Unlock()
	if restrictedCreates != 0 {
		t.Fatal("duplicate identity created a second repository")
	}

	// A GitHub outage fails the job durably while preserving the local account
	// registry and token files of the other accounts.
	outageToken := filepath.Join(tokenDir, "outage")
	if err := os.WriteFile(outageToken, []byte("unit-test-outage-credential-0123456789"), 0o600); err != nil {
		t.Fatal(err)
	}
	stOut, errOut := runProvision(provisionOptions{
		Label: "outage", TokenFile: outageToken, Repo: "gh-tunnel", Branch: "main",
		Visibility: "private", Workflow: workflow, Rotator: rotator,
		StateDir: stateDir, APIBase: "http://127.0.0.1:1", VerifyRun: false,
	})
	if errOut == nil || !strings.HasPrefix(stOut.ErrorCode, "network_") {
		t.Fatalf("outage must fail with a classified network code: err=%v state=%+v", errOut, stOut)
	}
	for _, id := range identities {
		if _, err := os.Stat(filepath.Join(stateDir, "provision-"+id.label+".json")); err != nil {
			t.Fatalf("outage lost local registry state for %s: %v", id.label, err)
		}
		if _, err := os.Stat(id.tokenFile); err != nil {
			t.Fatalf("outage lost token file for %s: %v", id.label, err)
		}
	}
}
