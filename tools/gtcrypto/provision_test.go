// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func fixtureProvisioner(t *testing.T, handler http.HandlerFunc) (*Provisioner, *httptest.Server) {
	t.Helper()
	root := t.TempDir()
	store, err := newProvisionStore(filepath.Join(root, "state"))
	if err != nil {
		t.Fatal(err)
	}
	source := filepath.Join(root, "source")
	if err := os.Mkdir(source, 0700); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"gh-account-rotator.mjs", "gt-rotate-dispatch.yml"} {
		contents := "# Zirgozar managed file\nfixture " + name + "\n"
		if name == "gt-rotate-dispatch.yml" {
			contents = "# Zirgozar managed file\n# managed-by: zirgozar-github-tunnel\nfixture " + name + "\n"
		}
		if err := os.WriteFile(filepath.Join(source, name), []byte(contents), 0600); err != nil {
			t.Fatal(err)
		}
	}
	server := httptest.NewServer(handler)
	t.Cleanup(server.Close)
	client := &GitHubClient{HTTP: server.Client(), APIBase: server.URL, OAuthBase: server.URL, Timeout: time.Second}
	return &Provisioner{Store: store, Client: client, Config: ProvisionConfig{Root: store.Root, TokenDir: filepath.Join(root, "tokens"), SourceDir: source, ClientID: "Iv1.fixture", AutoProvision: true, Repo: "gh-tunnel", Branch: "main", Private: true, Timeout: 2}}, server
}

func fixtureAccount(t *testing.T, p *Provisioner, label string) {
	t.Helper()
	if err := p.Store.saveAccount(&Account{Label: label, Kind: "app", ID: 42, Login: "fixture", AccessToken: "fixture-access", RefreshToken: "fixture-refresh", ExpiresAt: time.Now().Unix() + 3600, RefreshExpiresAt: time.Now().Unix() + 7200}); err != nil {
		t.Fatal(err)
	}
}

func TestProvisionAppRepositoryWorkflowAndRetry(t *testing.T) {
	created := false
	files := map[string][]byte{}
	workflowReads, dispatches, variableWrites := 0, 0, 0
	workflowActive := false
	var secretRequests int
	var requestID string
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/user" {
			json.NewEncoder(w).Encode(map[string]any{"id": 42, "login": "fixture", "type": "User"})
			return
		}
		if r.URL.Path == "/repos/fixture/gh-tunnel" && r.Method == "GET" {
			if !created {
				w.WriteHeader(404)
				return
			}
			json.NewEncoder(w).Encode(map[string]any{"name": "gh-tunnel", "full_name": "fixture/gh-tunnel", "private": true, "default_branch": "main", "html_url": "https://github.com/fixture/gh-tunnel", "owner": map[string]any{"id": 42, "login": "fixture"}})
			return
		}
		if r.URL.Path == "/user/repos" && r.Method == "POST" {
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			if body["private"] != true || body["name"] != "gh-tunnel" || body["auto_init"] != false {
				t.Fatalf("unsafe repository creation: %#v", body)
			}
			created = true
			w.WriteHeader(201)
			json.NewEncoder(w).Encode(map[string]any{"name": "gh-tunnel", "private": true, "default_branch": "main", "html_url": "https://github.com/fixture/gh-tunnel", "owner": map[string]any{"id": 42, "login": "fixture"}})
			return
		}
		if strings.Contains(r.URL.Path, "/git/ref/heads/main") {
			json.NewEncoder(w).Encode(map[string]any{"object": map[string]string{"sha": "fixture-ref"}})
			return
		}
		if strings.Contains(r.URL.Path, "/contents/") {
			path := strings.SplitN(r.URL.Path, "/contents/", 2)[1]
			if path != helperPath && path != legacyHelperPath && path != workflowPath {
				t.Fatalf("unmanaged path: %s", path)
			}
			if r.Method == "GET" {
				if data, ok := files[path]; ok {
					json.NewEncoder(w).Encode(map[string]any{"sha": gitBlobSHA(data), "content": base64.StdEncoding.EncodeToString(data), "encoding": "base64", "type": "file"})
					return
				}
				w.WriteHeader(404)
				return
			}
			if r.Method == "PUT" {
				var body map[string]string
				_ = json.NewDecoder(r.Body).Decode(&body)
				data, err := base64.StdEncoding.DecodeString(body["content"])
				if err != nil || !strings.Contains(string(data), managedMarker) {
					t.Fatalf("unmarked data: %q %v", data, err)
				}
				files[path] = data
				w.WriteHeader(201)
				return
			}
		}
		if strings.Contains(r.URL.Path, "/actions/secrets") {
			secretRequests++
			w.WriteHeader(500)
			return
		}
		if strings.Contains(r.URL.Path, "/actions/variables") {
			if r.Method == "GET" && variableWrites == 0 {
				w.WriteHeader(404)
				return
			}
			if r.Method == "POST" {
				variableWrites++
				var body map[string]string
				_ = json.NewDecoder(r.Body).Decode(&body)
				if body["name"] != "GT_CONTROL_MODE" || body["value"] != "github-app" {
					t.Fatalf("wrong variable: %#v", body)
				}
				w.WriteHeader(201)
				return
			}
			json.NewEncoder(w).Encode(map[string]string{"name": "GT_CONTROL_MODE", "value": "github-app"})
			return
		}
		if strings.HasSuffix(r.URL.Path, "/actions/workflows/gt-rotate-dispatch.yml") {
			workflowReads++
			if workflowReads == 1 {
				w.WriteHeader(404)
				return
			}
			state := "disabled_inactivity"
			if workflowActive {
				state = "active"
			}
			json.NewEncoder(w).Encode(map[string]any{"id": 7, "state": state, "path": workflowPath})
			return
		}
		if strings.HasSuffix(r.URL.Path, "/enable") {
			workflowActive = true
			w.WriteHeader(204)
			return
		}
		if strings.HasSuffix(r.URL.Path, "/dispatches") {
			dispatches++
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			requestID, _ = body["inputs"].(map[string]any)["request_id"].(string)
			if body["ref"] != "main" || body["inputs"].(map[string]any)["dry_run"] != "false" || body["inputs"].(map[string]any)["confirm"] != "rotate" || body["inputs"].(map[string]any)["account"] != "alpha" || body["inputs"].(map[string]any)["control_mode"] != "github-app" || !strings.HasPrefix(requestID, "gt-") {
				t.Fatalf("unsafe dispatch: %#v", body)
			}
			w.WriteHeader(204)
			return
		}
		if strings.HasSuffix(r.URL.Path, "/runs") {
			json.NewEncoder(w).Encode(map[string]any{"workflow_runs": []any{map[string]any{"id": 98, "display_title": "GitHub Tunnel rotation", "head_branch": "main", "event": "workflow_dispatch"}, map[string]any{"id": 99, "status": "queued", "display_title": workflowRequestTitle(requestID), "html_url": "https://github.com/fixture/gh-tunnel/actions/runs/99", "head_branch": "main", "event": "workflow_dispatch", "created_at": time.Now().UTC().Format(time.RFC3339)}}})
			return
		}
		if strings.HasSuffix(r.URL.Path, "/actions/runs/99/jobs") {
			json.NewEncoder(w).Encode(map[string]any{"jobs": []any{map[string]any{"id": 1, "name": "rotate", "status": "completed", "conclusion": "success", "steps": []any{map[string]any{"name": "Verify GitHub App control plane (no user token)", "status": "completed", "conclusion": "success"}}}}})
			return
		}
		if strings.HasSuffix(r.URL.Path, "/actions/runs/99") {
			json.NewEncoder(w).Encode(map[string]any{"id": 99, "status": "completed", "conclusion": "success", "html_url": "https://github.com/fixture/gh-tunnel/actions/runs/99"})
			return
		}
		t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
		w.WriteHeader(500)
	})
	fixtureAccount(t, p, "alpha")
	job, err := p.Store.enqueue("alpha", "provision", false)
	if err != nil {
		t.Fatal(err)
	}
	p.process(job)
	if job.State != "retry" || job.Error != "workflow_not_recognized" {
		t.Fatalf("first pass: %#v", job)
	}
	job.NextAt = 0
	if err := p.Store.saveJob(job); err != nil {
		t.Fatal(err)
	}
	p.process(job)
	if job.State != "complete" || job.RunID != 99 || job.FilesState != "verified" || job.SecretState != "not_required_github_token" || job.WorkflowState != "active" {
		t.Fatalf("final: %#v", job)
	}
	if len(files) != 3 || dispatches != 1 || secretRequests != 0 || variableWrites != 1 || job.DispatchRequestID != requestID || !job.DispatchAccepted {
		t.Fatalf("managed scope: files=%d dispatch=%d secrets=%d vars=%d request=%s accepted=%v", len(files), dispatches, secretRequests, variableWrites, requestID, job.DispatchAccepted)
	}
}

func TestProvisionStateIsPrivateAndDeduplicatesIdentity(t *testing.T) {
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		json.NewEncoder(w).Encode(map[string]any{"id": 42, "login": "fixture", "type": "User"})
	})
	fixtureAccount(t, p, "alpha")
	job, _ := p.Store.enqueue("bravo", "diagnose", false)
	account := &Account{Label: "bravo", Kind: "app", AccessToken: "fixture-other"}
	failure := p.identify(context.Background(), job, account, "fixture-other")
	if failure == nil || !strings.HasPrefix(failure.Code, "duplicate_account_identity:") {
		t.Fatalf("dedupe: %#v", failure)
	}
	job.DeviceSecret = "private-device-secret"
	if err := p.Store.saveJob(job); err != nil {
		t.Fatal(err)
	}
	status, err := p.Store.status()
	if err != nil {
		t.Fatal(err)
	}
	data, _ := json.Marshal(status)
	if strings.Contains(string(data), "fixture-access") || strings.Contains(string(data), "fixture-refresh") || strings.Contains(string(data), "private-device-secret") {
		t.Fatalf("credential leaked: %s", data)
	}
	info, err := os.Stat(filepath.Join(p.Store.Root, "accounts", "alpha.json"))
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatalf("unsafe state: %v %v", info, err)
	}
}

func TestProvisionRefreshRotatesAndPersists(t *testing.T) {
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/login/oauth/access_token" {
			t.Fatalf("wrong path %s", r.URL.Path)
		}
		_ = r.ParseForm()
		if r.Form.Get("refresh_token") != "fixture-refresh" || r.Form.Get("client_secret") != "" {
			t.Fatal("refresh form unsafe")
		}
		json.NewEncoder(w).Encode(map[string]any{"access_token": "fixture-new", "refresh_token": "fixture-new-refresh", "expires_in": 28800, "refresh_token_expires_in": 15552000})
	})
	fixtureAccount(t, p, "alpha")
	account, _ := p.Store.account("alpha")
	account.ExpiresAt = time.Now().Unix() + 10
	_ = p.Store.saveAccount(account)
	_, token, failure := p.token(context.Background(), &ProvisionJob{Label: "alpha"})
	if failure != nil || token != "fixture-new" {
		t.Fatalf("refresh: %s %v", token, failure)
	}
	account, _ = p.Store.account("alpha")
	if account.RefreshToken != "fixture-new-refresh" {
		t.Fatalf("not persisted: %#v", account)
	}
	data, err := os.ReadFile(filepath.Join(p.Config.TokenDir, "alpha"))
	if err != nil || string(data) != "fixture-new" {
		t.Fatalf("mirror: %q %v", data, err)
	}
}

func TestManagedConflictAndExistingSecretAreNeverOverwritten(t *testing.T) {
	puts := 0
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		if strings.Contains(r.URL.Path, "/contents/") && r.Method == "GET" {
			data := []byte("user-owned content")
			json.NewEncoder(w).Encode(map[string]any{"sha": gitBlobSHA(data), "content": base64.StdEncoding.EncodeToString(data), "type": "file"})
			return
		}
		if strings.Contains(r.URL.Path, "/actions/secrets/") && r.Method == "GET" {
			json.NewEncoder(w).Encode(map[string]string{"name": "GT_TOKENS_JSON"})
			return
		}
		if r.Method == "PUT" {
			puts++
			w.WriteHeader(500)
			return
		}
		w.WriteHeader(404)
	})
	if failure := p.file(context.Background(), "fixture", "fixture", "main", helperPath); failure == nil || failure.Code != "managed_file_conflict" {
		t.Fatalf("conflict: %#v", failure)
	}
	job := &ProvisionJob{Label: "alpha"}
	if failure := p.secret(context.Background(), "fixture", "fixture", "alpha", &Account{Kind: "pat"}, job); failure == nil || failure.Code != "existing_secret_unmodified" {
		t.Fatalf("existing secret: %#v", failure)
	}
	if puts != 0 {
		t.Fatalf("overwrote user content: %d", puts)
	}
}

func TestEmptyRepositoryRefCanBootstrapDefaultBranch(t *testing.T) {
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		if strings.Contains(r.URL.Path, "/git/ref/heads/main") {
			w.WriteHeader(409)
			json.NewEncoder(w).Encode(map[string]string{"message": "Git Repository is empty."})
			return
		}
		if strings.Contains(r.URL.Path, "/contents/") && r.Method == "GET" {
			w.WriteHeader(404)
			json.NewEncoder(w).Encode(map[string]string{"message": "This repository is empty."})
			return
		}
		if strings.Contains(r.URL.Path, "/contents/") && r.Method == "PUT" {
			w.WriteHeader(201)
			return
		}
		w.WriteHeader(500)
	})
	if failure := p.branch(context.Background(), "fixture", "fixture", "main", "main", false); failure != nil {
		t.Fatalf("empty default ref refused: %#v", failure)
	}
}

func TestWorkflowRequiresManagedJobAndVerificationStep(t *testing.T) {
	steps := []GitHubStep{{Name: "Verify GitHub App control plane (no user token)", Status: "completed", Conclusion: "skipped"}}
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/jobs") {
			json.NewEncoder(w).Encode(map[string]any{"jobs": []GitHubJob{{Name: "rotate", Status: "completed", Conclusion: "success", Steps: steps}}})
			return
		}
		json.NewEncoder(w).Encode(map[string]any{"id": 99, "status": "completed", "conclusion": "success"})
	})
	fixtureAccount(t, p, "alpha")
	job := &ProvisionJob{Label: "alpha", RunID: 99}
	if failure := p.run(context.Background(), "fixture", "fixture", job); failure == nil || failure.Code != "workflow_verification_step_skipped" {
		t.Fatalf("skipped step accepted: %#v", failure)
	}
	steps[0].Conclusion = "success"
	if failure := p.run(context.Background(), "fixture", "fixture", job); failure != nil {
		t.Fatalf("managed step refused: %#v", failure)
	}
}

func TestWorkflowRequiresRealPickStepForPatVerification(t *testing.T) {
	steps := []GitHubStep{
		{Name: "Verify GitHub App control plane (no user token)", Status: "completed", Conclusion: "success"},
		{Name: "Preview the next account (dry run, no state change)", Status: "completed", Conclusion: "success"},
		{Name: "Pick the next account (round-robin, persisted cursor)", Status: "completed", Conclusion: "success"},
		{Name: "Verify the selected account credential", Status: "completed", Conclusion: "success"},
		{Name: "Report the real credential outcome", Status: "completed", Conclusion: "success"},
	}
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/jobs") {
			json.NewEncoder(w).Encode(map[string]any{"jobs": []GitHubJob{{Name: "rotate", Status: "completed", Conclusion: "success", Steps: steps}}})
			return
		}
		json.NewEncoder(w).Encode(map[string]any{"id": 99, "status": "completed", "conclusion": "success"})
	})
	if err := p.Store.saveAccount(&Account{Label: "pat-alpha", Kind: "pat", ID: 7, Login: "patfixture", AccessToken: "fixture-pat"}); err != nil {
		t.Fatal(err)
	}
	job := &ProvisionJob{Label: "pat-alpha", RunID: 99}
	if failure := p.run(context.Background(), "fixture", "fixture", job); failure != nil {
		t.Fatalf("real pick step refused: %#v", failure)
	}
	// A green pick whose eligible=false marks the credential check and outcome
	// report skipped: that is not a verified credential.
	steps[3].Conclusion = "skipped"
	if failure := p.run(context.Background(), "fixture", "fixture", job); failure == nil || failure.Code != "workflow_verification_step_skipped" {
		t.Fatalf("skipped credential step accepted after the pick: %#v", failure)
	}
	steps[3].Conclusion = "success"
	steps[4].Conclusion = "skipped"
	if failure := p.run(context.Background(), "fixture", "fixture", job); failure == nil || failure.Code != "workflow_verification_step_skipped" {
		t.Fatalf("skipped outcome report accepted after the credential check: %#v", failure)
	}
	steps[4].Conclusion = "success"
	steps[2].Conclusion = "skipped"
	if failure := p.run(context.Background(), "fixture", "fixture", job); failure == nil || failure.Code != "workflow_verification_step_skipped" {
		t.Fatalf("skipped pick step accepted even though the preview ran: %#v", failure)
	}
	// A router dispatch queued before this revision was a dry run: its preview
	// step is still accepted when no pick step exists in the run.
	steps = steps[:2]
	if failure := p.run(context.Background(), "fixture", "fixture", job); failure != nil {
		t.Fatalf("legacy dry-run preview refused: %#v", failure)
	}
}

func TestSkippedVerificationStepIsRetriedNotFailed(t *testing.T) {
	if !retryable("workflow_verification_step_skipped") {
		t.Fatal("a verification run whose credential steps were skipped must be retried automatically")
	}
	if retryable("workflow_jobs_skipped") || retryable("workflow_verification_step_unconfirmed") {
		t.Fatal("a missing managed job or unconfirmed App step must stay a final failure")
	}
}

func TestDispatchDoesNotForceMissingLabelForPreservedPoolSecret(t *testing.T) {
	var inputs map[string]string
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if strings.HasSuffix(r.URL.Path, "/dispatches") {
			var body struct {
				Inputs map[string]string `json:"inputs"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			inputs = body.Inputs
			json.NewEncoder(w).Encode(map[string]any{"workflow_run_id": 99})
			return
		}
		t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
		w.WriteHeader(500)
	})
	if err := p.Store.saveAccount(&Account{Label: "pat-alpha", Kind: "pat", ID: 7, Login: "patfixture", AccessToken: "fixture-pat"}); err != nil {
		t.Fatal(err)
	}
	job, _ := p.Store.enqueue("pat-alpha", "provision", false)
	job.Branch = "main"
	job.SecretState = "existing_unmodified"
	job.SecretAcknowledged = true
	if failure := p.dispatch(context.Background(), "fixture", "fixture", job); failure != nil {
		t.Fatalf("dispatch with preserved secret: %#v", failure)
	}
	if inputs["account"] != "" {
		t.Fatalf("preserved pool secret must not force the job label: %#v", inputs)
	}
	if inputs["dry_run"] != "false" || inputs["confirm"] != "rotate" || inputs["control_mode"] != "pat" {
		t.Fatalf("real verification inputs changed: %#v", inputs)
	}
	fresh, _ := p.Store.enqueue("pat-fresh", "provision", false)
	fresh.Branch = "main"
	fresh.SecretState = "verified"
	if err := p.Store.saveAccount(&Account{Label: "pat-fresh", Kind: "pat", ID: 8, Login: "patfresh", AccessToken: "fixture-pat-fresh"}); err != nil {
		t.Fatal(err)
	}
	if failure := p.dispatch(context.Background(), "fixture", "fixture", fresh); failure != nil {
		t.Fatalf("dispatch with owned secret: %#v", failure)
	}
	if inputs["account"] != "pat-fresh" {
		t.Fatalf("owned pool secret must force its own label: %#v", inputs)
	}
}

func TestPrivateDirectoryAncestorsAndTrailingSlash(t *testing.T) {
	root := t.TempDir()
	target := filepath.Join(root, "target")
	if err := os.Mkdir(target, 0700); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(root, "link")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	if err := ensurePrivateDirectory(filepath.Join(link, "state")); err == nil {
		t.Fatal("symlink ancestor accepted")
	}
	if _, err := os.Stat(filepath.Join(target, "state")); !os.IsNotExist(err) {
		t.Fatalf("symlink target changed: %v", err)
	}
	unsafe := filepath.Join(root, "unsafe")
	if err := os.Mkdir(unsafe, 0777); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(unsafe, 0777); err != nil {
		t.Fatal(err)
	}
	if err := ensurePrivateDirectory(filepath.Join(unsafe, "state")); err == nil {
		t.Fatal("writable nonsticky ancestor accepted")
	}
	if _, err := os.Stat(filepath.Join(unsafe, "state")); !os.IsNotExist(err) {
		t.Fatalf("unsafe ancestor changed: %v", err)
	}
	leaf := filepath.Join(root, "leaf")
	if err := os.Mkdir(leaf, 0755); err != nil {
		t.Fatal(err)
	}
	if err := ensurePrivateDirectory(leaf + string(filepath.Separator)); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(leaf)
	if err != nil || info.Mode().Perm() != 0700 {
		t.Fatalf("leaf mode: %v %v", info, err)
	}
}

func TestConnectResumesProvisioningAfterAuthorization(t *testing.T) {
	deviceCodes, polls, repoReads, fileReads := 0, 0, 0, 0
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/login/device/code":
			deviceCodes++
			json.NewEncoder(w).Encode(map[string]any{"device_code": strings.Repeat("d", 40), "user_code": "ABCD-EFGH", "verification_uri": githubVerificationURL, "expires_in": 900, "interval": 5})
		case "/login/oauth/access_token":
			polls++
			json.NewEncoder(w).Encode(map[string]any{"access_token": "fixture-access", "refresh_token": "fixture-refresh", "expires_in": 28800, "refresh_token_expires_in": 15552000})
		case "/user":
			json.NewEncoder(w).Encode(map[string]any{"id": 42, "login": "fixture", "type": "User"})
		case "/repos/fixture/gh-tunnel":
			repoReads++
			if repoReads == 1 {
				w.WriteHeader(503)
				return
			}
			json.NewEncoder(w).Encode(map[string]any{"name": "gh-tunnel", "private": true, "default_branch": "main", "owner": map[string]any{"id": 42, "login": "fixture"}})
		case "/repos/fixture/gh-tunnel/git/ref/heads/main":
			json.NewEncoder(w).Encode(map[string]any{"object": map[string]string{"sha": "fixture-ref"}})
		default:
			if strings.Contains(r.URL.Path, "/contents/") {
				fileReads++
				w.WriteHeader(403)
				return
			}
			t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
			w.WriteHeader(500)
		}
	})
	job, err := p.Store.enqueue("alpha", "connect", false)
	if err != nil {
		t.Fatal(err)
	}
	p.process(job)
	if job.State != "authorization_pending" || job.DeviceSecret == "" {
		t.Fatalf("device: %#v", job)
	}
	job.NextAt = 0
	if err := p.Store.saveJob(job); err != nil {
		t.Fatal(err)
	}
	p.process(job)
	if job.State != "retry" || job.Stage != "repository" || !job.IdentityVerified || job.DeviceSecret != "" || job.AccountID != 42 {
		t.Fatalf("first provisioning attempt: %#v", job)
	}
	if err := os.Remove(filepath.Join(p.Config.TokenDir, "alpha")); err != nil {
		t.Fatal(err)
	}
	job.NextAt = 0
	if err := p.Store.saveJob(job); err != nil {
		t.Fatal(err)
	}
	p.process(job)
	if job.State != "failed" || job.Stage != "files" || job.Error != "missing_contents_permission" {
		t.Fatalf("retry did not resume: %#v", job)
	}
	if _, err := os.Stat(filepath.Join(p.Config.TokenDir, "alpha")); err != nil {
		t.Fatalf("credential mirror not restored: %v", err)
	}
	job, err = p.Store.enqueue("alpha", "connect", true)
	if err != nil {
		t.Fatal(err)
	}
	if job.Stage != "files" || !job.IdentityVerified {
		t.Fatalf("forced retry lost authorization: %#v", job)
	}
	p.process(job)
	if deviceCodes != 1 || polls != 1 || repoReads != 3 || fileReads != 2 {
		t.Fatalf("OAuth restarted: devices=%d polls=%d repos=%d files=%d", deviceCodes, polls, repoReads, fileReads)
	}
}

func TestConnectPersistsOAuthPairWhileIdentityIsRetrying(t *testing.T) {
	polls, identities := 0, 0
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/login/device/code":
			json.NewEncoder(w).Encode(map[string]any{"device_code": strings.Repeat("d", 40), "user_code": "ABCD-EFGH", "verification_uri": githubVerificationURL, "expires_in": 900, "interval": 5})
		case "/login/oauth/access_token":
			polls++
			json.NewEncoder(w).Encode(map[string]any{"access_token": "private-pending-access", "refresh_token": "private-pending-refresh", "expires_in": 28800, "refresh_token_expires_in": 15552000})
		case "/user":
			identities++
			if identities == 1 {
				w.WriteHeader(503)
				return
			}
			json.NewEncoder(w).Encode(map[string]any{"id": 42, "login": "fixture", "type": "User"})
		default:
			t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
			w.WriteHeader(500)
		}
	})
	p.Config.AutoProvision = false
	job, _ := p.Store.enqueue("alpha", "connect", false)
	p.process(job)
	job.NextAt = 0
	_ = p.Store.saveJob(job)
	p.process(job)
	if job.State != "retry" || job.PendingAccessToken == "" || job.PendingRefreshToken == "" {
		t.Fatalf("pair not persisted: %#v", job)
	}
	status, err := p.Store.status()
	if err != nil {
		t.Fatal(err)
	}
	data, _ := json.Marshal(status)
	if strings.Contains(string(data), "private-pending") {
		t.Fatalf("pending tokens leaked: %s", data)
	}
	job.NextAt = 0
	_ = p.Store.saveJob(job)
	p.process(job)
	if job.State != "complete" || !job.IdentityVerified || job.PendingAccessToken != "" || job.PendingRefreshToken != "" || polls != 1 || identities != 2 {
		t.Fatalf("identity retry: %#v polls=%d identities=%d", job, polls, identities)
	}
}

func TestDispatchResendsRejectedPostAndNeverAttributesUnrelatedRuns(t *testing.T) {
	posts, lists := 0, 0
	var requestID string
	showMine := false
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if strings.HasSuffix(r.URL.Path, "/dispatches") {
			posts++
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			id, _ := body["inputs"].(map[string]any)["request_id"].(string)
			if requestID != "" && requestID != id {
				t.Fatalf("request ID changed: %s vs %s", requestID, id)
			}
			requestID = id
			if posts == 1 {
				w.WriteHeader(429)
				return
			}
			w.WriteHeader(204)
			return
		}
		if strings.HasSuffix(r.URL.Path, "/runs") {
			lists++
			runs := []GitHubRun{{ID: 80, DisplayTitle: "GitHub Tunnel rotation", HeadBranch: "main", Event: "workflow_dispatch"}}
			if showMine {
				runs = append(runs, GitHubRun{ID: 99, DisplayTitle: workflowRequestTitle(requestID), HeadBranch: "main", Event: "workflow_dispatch"})
			}
			json.NewEncoder(w).Encode(map[string]any{"workflow_runs": runs})
			return
		}
		t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
		w.WriteHeader(500)
	})
	job, _ := p.Store.enqueue("alpha", "provision", false)
	job.Branch = "main"
	if failure := p.dispatch(context.Background(), "fixture", "fixture", job); failure == nil || failure.Code != "rate_limited" {
		t.Fatalf("first dispatch: %#v", failure)
	}
	if job.DispatchAt != 0 || job.DispatchAccepted || job.RunID != 0 {
		t.Fatalf("rejected dispatch recorded as accepted: %#v", job)
	}
	if failure := p.dispatch(context.Background(), "fixture", "fixture", job); failure == nil || failure.Code != "workflow_run_pending" {
		t.Fatalf("unrelated run attributed: %#v", failure)
	}
	if job.RunID != 0 || !job.DispatchAccepted || posts != 2 {
		t.Fatalf("retry: %#v posts=%d", job, posts)
	}
	showMine = true
	if failure := p.dispatch(context.Background(), "fixture", "fixture", job); failure != nil || job.RunID != 99 || posts != 2 || lists != 2 {
		t.Fatalf("correlation: %#v job=%#v posts=%d lists=%d", failure, job, posts, lists)
	}
}

func TestDispatchAmbiguousFailureResendsAfterLookingForItsRequest(t *testing.T) {
	posts, lists := 0, 0
	var requestID string
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if strings.HasSuffix(r.URL.Path, "/dispatches") {
			posts++
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			id, _ := body["inputs"].(map[string]any)["request_id"].(string)
			if requestID != "" && requestID != id {
				t.Fatalf("request ID changed: %s vs %s", requestID, id)
			}
			requestID = id
			if posts == 1 {
				w.WriteHeader(503)
				return
			}
			w.WriteHeader(204)
			return
		}
		if strings.HasSuffix(r.URL.Path, "/runs") {
			lists++
			json.NewEncoder(w).Encode(map[string]any{"workflow_runs": []GitHubRun{{ID: 80, DisplayTitle: "GitHub Tunnel rotation", HeadBranch: "main", Event: "workflow_dispatch"}}})
			return
		}
		t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
		w.WriteHeader(500)
	})
	job, _ := p.Store.enqueue("alpha", "provision", false)
	job.Branch = "main"
	if failure := p.dispatch(context.Background(), "fixture", "fixture", job); failure == nil || failure.Code != "github_temporary_failure" {
		t.Fatalf("first dispatch: %#v", failure)
	}
	if job.DispatchAt == 0 || job.DispatchAccepted {
		t.Fatalf("ambiguous attempt not retained: %#v", job)
	}
	if failure := p.dispatch(context.Background(), "fixture", "fixture", job); failure == nil || failure.Code != "workflow_run_pending" || posts != 1 {
		t.Fatalf("early resend: %#v posts=%d", failure, posts)
	}
	job.DispatchAt = time.Now().Unix() - 31
	_ = p.Store.saveJob(job)
	if failure := p.dispatch(context.Background(), "fixture", "fixture", job); failure == nil || failure.Code != "workflow_run_pending" || posts != 2 || lists != 3 || job.RunID != 0 || !job.DispatchAccepted {
		t.Fatalf("ambiguous retry: %#v job=%#v posts=%d lists=%d", failure, job, posts, lists)
	}
	if failure := p.dispatch(context.Background(), "fixture", "fixture", job); failure == nil || failure.Code != "workflow_run_pending" || posts != 2 {
		t.Fatalf("accepted dispatch resent: %#v posts=%d", failure, posts)
	}
}

func TestExistingSecretRequiresExplicitAcknowledgment(t *testing.T) {
	puts := 0
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method == "PUT" {
			puts++
			w.WriteHeader(500)
			return
		}
		json.NewEncoder(w).Encode(map[string]string{"name": "GT_TOKENS_JSON"})
	})
	job, _ := p.Store.enqueue("alpha", "provision", false)
	if failure := p.secret(context.Background(), "fixture", "fixture", "alpha", &Account{Kind: "pat"}, job); failure == nil || failure.Code != "existing_secret_unmodified" {
		t.Fatalf("existing secret: %#v", failure)
	}
	job.State, job.Stage, job.Error = "failed", "secrets", "existing_secret_unmodified"
	_ = p.Store.saveJob(job)
	job, _ = p.Store.enqueue("alpha", "provision", true)
	if !job.SecretAcknowledged || job.SecretState != "existing_unmodified" {
		t.Fatalf("retry did not acknowledge: %#v", job)
	}
	if failure := p.secret(context.Background(), "fixture", "fixture", "alpha", &Account{Kind: "pat"}, job); failure != nil || puts != 0 {
		t.Fatalf("acknowledged secret changed: %#v puts=%d", failure, puts)
	}
}

func TestDisconnectRefusesUnsafeTokenWithoutRemovingAccount(t *testing.T) {
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(500) })
	fixtureAccount(t, p, "alpha")
	if err := ensurePrivateDirectory(p.Config.TokenDir); err != nil {
		t.Fatal(err)
	}
	outside := filepath.Join(filepath.Dir(p.Config.TokenDir), "outside")
	if err := os.WriteFile(outside, []byte("untouched"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(p.Config.TokenDir, "alpha")); err != nil {
		t.Fatal(err)
	}
	if err := p.disconnect("alpha"); err == nil {
		t.Fatal("unsafe token removal accepted")
	}
	if account, err := p.Store.account("alpha"); err != nil || account == nil {
		t.Fatalf("account removed before validation: %#v %v", account, err)
	}
	if data, err := os.ReadFile(outside); err != nil || string(data) != "untouched" {
		t.Fatalf("outside file changed: %q %v", data, err)
	}
	if err := os.Remove(filepath.Join(p.Config.TokenDir, "alpha")); err != nil {
		t.Fatal(err)
	}
	if err := p.disconnect("alpha"); err != nil {
		t.Fatalf("safe disconnect failed: %v", err)
	}
	if account, err := p.Store.account("alpha"); err != nil || account != nil {
		t.Fatalf("account remains: %#v %v", account, err)
	}
}

func writeAppSecretFixture(t *testing.T, p *Provisioner, mode os.FileMode) {
	t.Helper()
	path := filepath.Join(filepath.Dir(p.Config.TokenDir), "app-client-secret")
	if err := os.WriteFile(path, []byte("fixture-client-secret-value\n"), mode); err != nil {
		t.Fatal(err)
	}
	p.Config.ClientSecretFile = path
}

func TestRevokeAppGrantRemovesLocalCredentialsOnlyAfterRemoteSuccess(t *testing.T) {
	var requests int
	p, server := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		requests++
		if r.Method != http.MethodDelete || r.URL.Path != "/applications/Iv1.fixture/grant" {
			t.Fatalf("unexpected revoke request: %s %s", r.Method, r.URL.Path)
		}
		user, pass, ok := r.BasicAuth()
		if !ok || user != "Iv1.fixture" || pass != "fixture-client-secret-value" {
			t.Fatalf("App Basic Auth mismatch: %q %v", user, ok)
		}
		var body map[string]string
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body["access_token"] != "fixture-access" {
			t.Fatalf("revoke body mismatch: %#v %v", body, err)
		}
		w.WriteHeader(http.StatusNoContent)
	})
	_ = server
	fixtureAccount(t, p, "alpha")
	writeAppSecretFixture(t, p, 0600)
	if err := p.Store.beginRefresh("alpha"); err != nil {
		t.Fatal(err)
	}
	if err := p.revoke("alpha"); err != nil {
		t.Fatalf("revoke failed: %v", err)
	}
	if requests != 1 {
		t.Fatalf("expected one remote revocation, got %d", requests)
	}
	if account, err := p.Store.account("alpha"); err != nil || account != nil {
		t.Fatalf("local account remains after confirmed revoke: %#v %v", account, err)
	}
	if _, err := os.Stat(filepath.Join(p.Config.TokenDir, "alpha")); !os.IsNotExist(err) {
		t.Fatalf("local token mirror remains: %v", err)
	}
	if _, err := os.Stat(p.Store.refreshJournalPath("alpha")); !os.IsNotExist(err) {
		t.Fatalf("refresh-pending marker remains after confirmed revoke: %v", err)
	}
}

func TestRevokeAppGrantRetainsLocalCredentialsWhenSecretMissingOrUnsafe(t *testing.T) {
	for _, unsafeMode := range []os.FileMode{0, 0644} {
		p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
			t.Fatal("GitHub must not be contacted without a safe App client-secret file")
		})
		fixtureAccount(t, p, "alpha")
		path := filepath.Join(filepath.Dir(p.Config.TokenDir), "app-client-secret")
		p.Config.ClientSecretFile = path
		if unsafeMode != 0 {
			if err := os.WriteFile(path, []byte("fixture-client-secret-value\n"), unsafeMode); err != nil {
				t.Fatal(err)
			}
		}
		if err := p.revoke("alpha"); err == nil {
			t.Fatal("missing or group-readable App secret was accepted")
		}
		if account, err := p.Store.account("alpha"); err != nil || account == nil {
			t.Fatalf("local account was removed on secret failure: %#v %v", account, err)
		}
	}
}

func TestRevokeAppGrantRetainsLocalCredentialsWhenGitHubRejects(t *testing.T) {
	requests := 0
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		requests++
		w.WriteHeader(http.StatusUnauthorized)
	})
	fixtureAccount(t, p, "alpha")
	writeAppSecretFixture(t, p, 0600)
	if err := p.Store.beginRefresh("alpha"); err != nil {
		t.Fatal(err)
	}
	if err := p.revoke("alpha"); err == nil || !strings.Contains(err.Error(), "github_app_credentials_rejected") {
		t.Fatalf("expected sanitized GitHub rejection: %v", err)
	}
	if requests != 1 {
		t.Fatalf("expected one remote attempt, got %d", requests)
	}
	if account, err := p.Store.account("alpha"); err != nil || account == nil {
		t.Fatalf("local account was removed after failed revocation: %#v %v", account, err)
	}
	if _, err := os.Stat(filepath.Join(p.Config.TokenDir, "alpha")); err != nil {
		t.Fatalf("local token mirror was removed after failed revocation: %v", err)
	}
	if _, err := os.Stat(p.Store.refreshJournalPath("alpha")); err != nil {
		t.Fatalf("refresh-pending marker was changed after failed revocation: %v", err)
	}
}

func TestRevokeAppGrantRetainsLocalCredentialsWhenOutcomeIsUnknown(t *testing.T) {
	var requests atomic.Int32
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		hijacker, ok := w.(http.Hijacker)
		if !ok {
			t.Fatal("test server does not support connection hijacking")
		}
		conn, _, err := hijacker.Hijack()
		if err != nil {
			t.Fatal(err)
		}
		_ = conn.Close()
	})
	fixtureAccount(t, p, "alpha")
	writeAppSecretFixture(t, p, 0600)
	if err := p.revoke("alpha"); err == nil || !strings.Contains(err.Error(), "revocation_outcome_unknown") {
		t.Fatalf("expected ambiguous remote outcome, got: %v", err)
	}
	if requests.Load() != 1 {
		t.Fatalf("revocation must not be replayed automatically; got %d requests", requests.Load())
	}
	if account, err := p.Store.account("alpha"); err != nil || account == nil {
		t.Fatalf("local account was removed after ambiguous outcome: %#v %v", account, err)
	}
	if _, err := os.Stat(filepath.Join(p.Config.TokenDir, "alpha")); err != nil {
		t.Fatalf("local token mirror was removed after ambiguous outcome: %v", err)
	}
}

func TestRevokeAppGrantRefusesDuplicateLocalIdentity(t *testing.T) {
	requests := 0
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		requests++
		w.WriteHeader(http.StatusNoContent)
	})
	fixtureAccount(t, p, "alpha")
	if err := p.Store.saveAccount(&Account{Label: "bravo", Kind: "app", ID: 42, Login: "fixture", ClientID: "Iv1.fixture", AccessToken: "bravo-access"}); err != nil {
		t.Fatal(err)
	}
	writeAppSecretFixture(t, p, 0600)
	if err := p.revoke("alpha"); err == nil || !strings.Contains(err.Error(), "multiple local labels") {
		t.Fatalf("duplicate identity was not rejected: %v", err)
	}
	if requests != 0 {
		t.Fatalf("remote revocation was attempted with duplicate local labels: %d", requests)
	}
	for _, label := range []string{"alpha", "bravo"} {
		if account, err := p.Store.account(label); err != nil || account == nil {
			t.Fatalf("local account %s was removed: %#v %v", label, account, err)
		}
	}
}

func TestRevokeAppGrantRefusesPAT(t *testing.T) {
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		t.Fatal("PAT must not call the GitHub App grant endpoint")
	})
	if err := p.Store.saveAccount(&Account{Label: "alpha", Kind: "pat", AccessToken: "ghp_fixture_token"}); err != nil {
		t.Fatal(err)
	}
	writeAppSecretFixture(t, p, 0600)
	if err := p.revoke("alpha"); err == nil || !strings.Contains(err.Error(), "only for GitHub App accounts") {
		t.Fatalf("PAT was not safely rejected: %v", err)
	}
	if account, err := p.Store.account("alpha"); err != nil || account == nil {
		t.Fatalf("PAT local state was removed: %#v %v", account, err)
	}
}

func TestProvisionKeepsRepositoryDefaultBranchPerJob(t *testing.T) {
	refs := map[string]string{}
	alphaRepoReads := 0
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/user" {
			owner, id := "alpha", int64(41)
			if r.Header.Get("Authorization") == "Bearer bravo-access" {
				owner, id = "bravo", 42
			}
			json.NewEncoder(w).Encode(map[string]any{"id": id, "login": owner, "type": "User"})
			return
		}
		for _, owner := range []string{"alpha", "bravo"} {
			if r.URL.Path == "/repos/"+owner+"/gh-tunnel" {
				branch, id := "master", int64(41)
				if owner == "bravo" {
					branch, id = "main", 42
				} else {
					alphaRepoReads++
					if alphaRepoReads == 2 {
						branch = ""
					}
				}
				json.NewEncoder(w).Encode(map[string]any{"name": "gh-tunnel", "private": true, "default_branch": branch, "owner": map[string]any{"id": id, "login": owner}})
				return
			}
			if strings.HasPrefix(r.URL.Path, "/repos/"+owner+"/gh-tunnel/git/ref/heads/") {
				json.NewEncoder(w).Encode(map[string]any{"object": map[string]string{"sha": "fixture-ref"}})
				return
			}
			if strings.Contains(r.URL.Path, "/repos/"+owner+"/gh-tunnel/contents/") {
				refs[owner] = r.URL.Query().Get("ref")
				w.WriteHeader(403)
				return
			}
		}
		t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
		w.WriteHeader(500)
	})
	for _, label := range []string{"alpha", "bravo"} {
		if err := p.Store.saveAccount(&Account{Label: label, Kind: "app", AccessToken: label + "-access", RefreshToken: label + "-refresh", ExpiresAt: time.Now().Unix() + 3600, RefreshExpiresAt: time.Now().Unix() + 7200}); err != nil {
			t.Fatal(err)
		}
		job, _ := p.Store.enqueue(label, "provision", false)
		p.process(job)
		if job.State != "failed" || job.Stage != "files" {
			t.Fatalf("%s: %#v", label, job)
		}
	}
	if refs["alpha"] != "master" || refs["bravo"] != "main" || p.Config.Branch != "main" {
		t.Fatalf("branch leaked between jobs: refs=%#v config=%s", refs, p.Config.Branch)
	}
	job, _ := p.Store.enqueue("alpha", "provision", true)
	p.process(job)
	if job.Branch != "master" || refs["alpha"] != "master" {
		t.Fatalf("missing default branch clobbered prior selection: %#v refs=%#v", job, refs)
	}
}

func TestProvisionExplicitJobBranchOverridesRepositoryDefault(t *testing.T) {
	defaultBranchRef := ""
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.URL.Path == "/user":
			json.NewEncoder(w).Encode(map[string]any{"id": 41, "login": "alpha", "type": "User"})
		case r.URL.Path == "/repos/alpha/gh-tunnel":
			json.NewEncoder(w).Encode(map[string]any{"name": "gh-tunnel", "private": true, "default_branch": "master", "owner": map[string]any{"id": 41, "login": "alpha"}})
		case strings.Contains(r.URL.Path, "/repos/alpha/gh-tunnel/contents/"):
			defaultBranchRef = r.URL.Query().Get("ref")
			w.WriteHeader(403)
		default:
			t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
			w.WriteHeader(500)
		}
	})
	if err := p.Store.saveAccount(&Account{Label: "alpha", Kind: "app", AccessToken: "alpha-access", RefreshToken: "alpha-refresh", ExpiresAt: time.Now().Unix() + 3600, RefreshExpiresAt: time.Now().Unix() + 7200}); err != nil {
		t.Fatal(err)
	}
	cfg := p.Config
	cfg.Branch = "feature"
	job, err := p.Store.enqueueWithConfig("alpha", "provision", false, &cfg)
	if err != nil {
		t.Fatal(err)
	}
	p.process(job)
	if job.Branch != "feature" || !job.BranchConfigured || defaultBranchRef != "master" {
		t.Fatalf("explicit branch or managed default branch was lost: %#v default_ref=%q", job, defaultBranchRef)
	}
}

func TestRefreshDoesNotClobberAnActiveReconnect(t *testing.T) {
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(500) })
	fixtureAccount(t, p, "alpha")
	account, _ := p.Store.account("alpha")
	account.Reauthorize = true
	_ = p.Store.saveAccount(account)
	job, _ := p.Store.enqueue("alpha", "connect", false)
	job.State, job.Stage = "authorization_pending", "authorize_on_github"
	_ = p.Store.saveJob(job)
	p.refreshAccounts()
	job, _ = p.Store.job("alpha")
	if job.State != "authorization_pending" || job.Stage != "authorize_on_github" {
		t.Fatalf("active OAuth clobbered: %#v", job)
	}
	job.State, job.Stage = "queued", "queued"
	_ = p.Store.saveJob(job)
	p.refreshAccounts()
	job, _ = p.Store.job("alpha")
	if job.State != "queued" || job.Stage != "queued" {
		t.Fatalf("freshly queued OAuth clobbered: %#v", job)
	}
}

func TestForcedRetryAfterFailedRunStartsNewVerification(t *testing.T) {
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(500) })
	job, _ := p.Store.enqueue("alpha", "provision", false)
	job.State, job.Error, job.RunID, job.RunConclusion = "failed", "workflow_run_failure", 99, "failure"
	job.DispatchAt, job.DispatchAccepted, job.DispatchRequestID = 1, true, "gt-old"
	_ = p.Store.saveJob(job)
	retried, err := p.Store.enqueue("alpha", "provision", true)
	if err != nil {
		t.Fatalf("forced retry: %v", err)
	}
	if retried.RunID != 0 || retried.RunConclusion != "" || retried.DispatchAt != 0 || retried.DispatchAccepted || retried.DispatchRequestID != "" {
		t.Fatalf("forced retry kept terminal run state: %#v", retried)
	}
}

func TestManagedFilesDeployAndVerifyDefaultAndTargetBranches(t *testing.T) {
	files := map[string][]byte{}
	branchCreated := false
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		base := "/repos/fixture/gh-tunnel"
		if strings.HasPrefix(r.URL.Path, base+"/git/ref/heads/") {
			name := strings.TrimPrefix(r.URL.Path, base+"/git/ref/heads/")
			if name == "feature" && !branchCreated {
				w.WriteHeader(404)
				return
			}
			json.NewEncoder(w).Encode(map[string]any{"object": map[string]string{"sha": "ref-" + name}})
			return
		}
		if r.URL.Path == base+"/git/refs" && r.Method == "POST" {
			branchCreated = true
			w.WriteHeader(201)
			json.NewEncoder(w).Encode(map[string]any{"ref": "refs/heads/feature"})
			return
		}
		if strings.HasPrefix(r.URL.Path, base+"/contents/") && r.Method == "GET" {
			key := r.URL.Query().Get("ref") + ":" + strings.TrimPrefix(r.URL.Path, base+"/contents/")
			data, ok := files[key]
			if !ok {
				w.WriteHeader(404)
				return
			}
			json.NewEncoder(w).Encode(map[string]any{"sha": gitBlobSHA(data), "content": base64.StdEncoding.EncodeToString(data), "type": "file"})
			return
		}
		if strings.HasPrefix(r.URL.Path, base+"/contents/") && r.Method == "PUT" {
			var body map[string]string
			_ = json.NewDecoder(r.Body).Decode(&body)
			raw, _ := base64.StdEncoding.DecodeString(body["content"])
			if body["branch"] != "main" && !branchCreated {
				t.Errorf("wrote target branch before creating it: %#v", body)
			}
			files[body["branch"]+":"+strings.TrimPrefix(r.URL.Path, base+"/contents/")] = raw
			w.WriteHeader(201)
			json.NewEncoder(w).Encode(map[string]any{"content": map[string]string{"sha": gitBlobSHA(raw)}})
			return
		}
		t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
		w.WriteHeader(500)
	})
	repo := &GitHubRepo{DefaultBranch: "main", Private: true}
	if failure := p.files(context.Background(), "token", "fixture", "feature", repo, true); failure != nil {
		t.Fatalf("deploy: %#v", failure)
	}
	for _, branch := range []string{"main", "feature"} {
		for _, name := range []string{".github/workflows/gt-rotate-dispatch.yml", "rotate/gh-account-rotator.mjs", "contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs"} {
			if _, ok := files[branch+":"+name]; !ok {
				t.Fatalf("missing %s on %s; files=%#v", name, branch, files)
			}
		}
	}
}

func TestDefaultBranchWorkflowMustMatchAndUserOwnedWorkflowIsRefused(t *testing.T) {
	userOwned := false
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		data := []byte("# Zirgozar managed file\n# managed-by: zirgozar-github-tunnel\ndifferent managed content\n")
		if userOwned {
			data = []byte("user-owned workflow\n")
		}
		json.NewEncoder(w).Encode(map[string]any{"sha": gitBlobSHA(data), "content": base64.StdEncoding.EncodeToString(data), "type": "file"})
	})
	if failure := p.verifyDefaultWorkflow(context.Background(), "token", "fixture", "main"); failure == nil || failure.Code != "workflow_default_branch_missing" {
		t.Fatalf("mismatched managed workflow accepted: %#v", failure)
	}
	userOwned = true
	if failure := p.file(context.Background(), "token", "fixture", "main", workflowPath); failure == nil || failure.Code != "workflow_owned_by_user" {
		t.Fatalf("user workflow accepted: %#v", failure)
	}
}

func TestInterruptedRefreshJournalForcesReauthorizationWithoutNetwork(t *testing.T) {
	calls := 0
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		calls++
		w.WriteHeader(500)
	})
	fixtureAccount(t, p, "alpha")
	account, _ := p.Store.account("alpha")
	account.ExpiresAt = time.Now().Unix() - 10
	if err := p.Store.saveAccount(account); err != nil {
		t.Fatal(err)
	}
	if err := p.Store.beginRefresh("alpha"); err != nil {
		t.Fatal(err)
	}
	job, _ := p.Store.enqueue("alpha", "connect", false)
	_, _, failure := p.token(context.Background(), job)
	if failure == nil || failure.Code != "reauthorization_required" {
		t.Fatalf("interrupted journal not detected: %#v", failure)
	}
	if calls != 0 {
		t.Fatalf("old refresh token was replayed after interrupted rotation: %d calls", calls)
	}
	after, _ := p.Store.account("alpha")
	if !after.Reauthorize || after.RefreshToken != "" || after.AccessToken != "" {
		t.Fatalf("unsafe account after interrupted refresh: %#v", after)
	}
	if p.Store.refreshInterrupted("alpha") {
		t.Fatal("journal was not cleared after marking reauthorization")
	}
}

func TestVisibilityPersistsInJobAndNeverConvertsExistingRepository(t *testing.T) {
	createdPrivate := false
	var createdBody map[string]any
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/user" {
			json.NewEncoder(w).Encode(map[string]any{"id": 42, "login": "fixture", "type": "User"})
			return
		}
		if r.URL.Path == "/repos/fixture/gh-tunnel" && r.Method == "GET" {
			json.NewEncoder(w).Encode(map[string]any{"name": "gh-tunnel", "private": true, "default_branch": "main", "owner": map[string]any{"id": 42, "login": "fixture"}})
			return
		}
		if r.URL.Path == "/user/repos" && r.Method == "POST" {
			_ = json.NewDecoder(r.Body).Decode(&createdBody)
			createdPrivate, _ = createdBody["private"].(bool)
			w.WriteHeader(201)
			json.NewEncoder(w).Encode(map[string]any{"name": "gh-tunnel", "private": createdPrivate, "default_branch": "main", "owner": map[string]any{"id": 42, "login": "fixture"}})
			return
		}
		if strings.Contains(r.URL.Path, "/contents/") && r.Method == "GET" {
			w.WriteHeader(404)
			return
		}
		w.WriteHeader(500)
	})
	fixtureAccount(t, p, "alpha")
	p.Config.Visibility = "public"
	p.Config.Private = false
	job, _ := p.Store.enqueue("alpha", "provision", false)
	job.Visibility = "public"
	job.RunID = 0
	p.process(job)
	if job.Visibility != "public" {
		t.Fatalf("visibility not retained: %#v", job)
	}
	if createdBody != nil || createdPrivate {
		t.Fatalf("existing private repo was converted or recreated: body=%#v job=%#v", createdBody, job)
	}
	// A private request against an existing public repository must fail closed.
	p.Config.Visibility = "private"
	p.Config.Private = true
	pub, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path == "/user" {
			json.NewEncoder(w).Encode(map[string]any{"id": 42, "login": "fixture", "type": "User"})
			return
		}
		if r.URL.Path == "/repos/fixture/gh-tunnel" {
			json.NewEncoder(w).Encode(map[string]any{"name": "gh-tunnel", "private": false, "default_branch": "main", "owner": map[string]any{"id": 42, "login": "fixture"}})
			return
		}
		w.WriteHeader(500)
	})
	fixtureAccount(t, pub, "beta")
	pjob, _ := pub.Store.enqueue("beta", "provision", false)
	pub.process(pjob)
	if pjob.State != "failed" || pjob.Error != "target_repository_is_not_private" {
		t.Fatalf("public repository accepted for private request: %#v", pjob)
	}
}

func TestSkippedOrIncompleteUnmanagedWorkflowJobIsRejected(t *testing.T) {
	jobs := []GitHubJob{{Name: "rotate", Status: "completed", Conclusion: "success", Steps: []GitHubStep{{Name: "Verify GitHub App control plane (no user token)", Status: "completed", Conclusion: "success"}}}, {Name: "extra", Status: "completed", Conclusion: "skipped"}}
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if strings.HasSuffix(r.URL.Path, "/jobs") {
			json.NewEncoder(w).Encode(map[string]any{"jobs": jobs})
			return
		}
		json.NewEncoder(w).Encode(map[string]any{"id": 99, "status": "completed", "conclusion": "success"})
	})
	fixtureAccount(t, p, "alpha")
	job := &ProvisionJob{Label: "alpha", RunID: 99}
	if failure := p.run(context.Background(), "fixture", "fixture", job); failure != nil {
		t.Fatalf("completed skipped companion job refused: %#v", failure)
	}
	jobs[1] = GitHubJob{Name: "extra", Status: "in_progress", Conclusion: ""}
	if failure := p.run(context.Background(), "fixture", "fixture", job); failure == nil || failure.Code != "workflow_run_pending" {
		t.Fatalf("running companion job accepted: %#v", failure)
	}
	jobs[1] = GitHubJob{Name: "extra", Status: "completed", Conclusion: "neutral"}
	if failure := p.run(context.Background(), "fixture", "fixture", job); failure == nil || failure.Code != "workflow_job_unconfirmed" {
		t.Fatalf("neutral companion job accepted: %#v", failure)
	}
}

func TestLegacyGitHubAppTokenPairMigratesWithoutDeletingSource(t *testing.T) {
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("unexpected network request during valid unexpired token migration: %s %s", r.Method, r.URL.Path)
	})
	if err := ensurePrivateDirectory(p.Config.TokenDir); err != nil {
		t.Fatal(err)
	}
	label := "legacy-app"
	pair := map[string]any{
		"version": 1, "auth_provider": "github_app_device_flow", "label": label,
		"access_token": "fixture-legacy-access", "refresh_token": "fixture-legacy-refresh",
		"expires_at": time.Now().Unix() + 3600, "refresh_token_expires_at": time.Now().Unix() + 7200,
		"client_id": "Iv1.legacy",
	}
	raw, err := json.Marshal(pair)
	if err != nil {
		t.Fatal(err)
	}
	pairPath := filepath.Join(p.Config.TokenDir, label+".pair")
	if err := os.WriteFile(pairPath, raw, 0600); err != nil {
		t.Fatal(err)
	}
	p.Config.ClientID = ""
	account, token, failure := p.token(context.Background(), &ProvisionJob{Label: label})
	if failure != nil || account == nil || account.Kind != "app" || account.ClientID != "Iv1.legacy" || token != "fixture-legacy-access" {
		t.Fatalf("legacy App pair was not safely imported: account=%#v token=%q failure=%#v", account, token, failure)
	}
	if _, err := os.Stat(pairPath); err != nil {
		t.Fatalf("legacy source pair must remain for rollback: %v", err)
	}
	stored, err := p.Store.account(label)
	if err != nil || stored == nil || stored.RefreshToken != "fixture-legacy-refresh" || stored.ClientID != "Iv1.legacy" {
		t.Fatalf("migrated private account state is incomplete: %#v %v", stored, err)
	}
}

func TestLegacyOAuthAppPairRequiresReauthorizationAndIsPreserved(t *testing.T) {
	p, _ := fixtureProvisioner(t, func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("legacy OAuth App credentials must not be used by the GitHub App client")
	})
	if err := ensurePrivateDirectory(p.Config.TokenDir); err != nil {
		t.Fatal(err)
	}
	label := "legacy-oauth"
	pair := map[string]any{
		"version": 1, "auth_provider": "legacy_oauth_app", "label": label,
		"access_token": "fixture-legacy-access", "refresh_token": "fixture-legacy-refresh",
		"expires_at": time.Now().Unix() + 3600, "refresh_token_expires_at": time.Now().Unix() + 7200,
		"client_id": "Iv1.legacy",
	}
	raw, err := json.Marshal(pair)
	if err != nil {
		t.Fatal(err)
	}
	pairPath := filepath.Join(p.Config.TokenDir, label+".pair")
	if err := os.WriteFile(pairPath, raw, 0600); err != nil {
		t.Fatal(err)
	}
	_, _, failure := p.token(context.Background(), &ProvisionJob{Label: label})
	if failure == nil || failure.Code != "reauthorization_required" {
		t.Fatalf("legacy OAuth App pair must require explicit new authorization: %#v", failure)
	}
	if _, err := os.Stat(pairPath); err != nil {
		t.Fatalf("legacy OAuth source pair must remain untouched: %v", err)
	}
	if _, err := os.Stat(filepath.Join(p.Config.TokenDir, label)); !os.IsNotExist(err) {
		t.Fatalf("legacy OAuth token must not be mirrored as a PAT: err=%v", err)
	}
}
