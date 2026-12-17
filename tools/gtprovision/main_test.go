// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/blake2b"
	"golang.org/x/crypto/nacl/box"
)

// TestSealedSecretMatchesOpenBox checks that sealSecret produces the exact
// libsodium sealed-box layout by opening it with the recipient private key.
func TestSealedSecretMatchesOpenBox(t *testing.T) {
	pub, priv, err := box.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	message := []byte(`{"alpha":"unit-test-credential-0123456789"}`)
	sealed, err := sealSecret(pub[:], message)
	if err != nil {
		t.Fatal(err)
	}
	if len(sealed) != 32+len(message)+box.Overhead {
		t.Fatalf("unexpected sealed length %d", len(sealed))
	}
	var ephemeralPub [32]byte
	copy(ephemeralPub[:], sealed[:32])
	hash, _ := blake2b.New(24, nil)
	_, _ = hash.Write(ephemeralPub[:])
	_, _ = hash.Write(pub[:])
	var nonce [24]byte
	copy(nonce[:], hash.Sum(nil))
	opened, ok := box.Open(nil, sealed[32:], &nonce, &ephemeralPub, priv)
	if !ok {
		t.Fatal("sealed secret did not authenticate")
	}
	if !bytes.Equal(opened, message) {
		t.Fatalf("opened message mismatch: %q", opened)
	}
	// Flipping one ciphertext byte must fail authentication.
	tampered := append([]byte(nil), sealed...)
	tampered[len(tampered)-1] ^= 0x01
	if _, ok := box.Open(nil, tampered[32:], &nonce, &ephemeralPub, priv); ok {
		t.Fatal("tampered sealed secret must not open")
	}
}

type fakeGitHub struct {
	mu              sync.Mutex
	t               *testing.T
	token           string
	login           string
	userID          int64
	repoName        string
	repoExists      bool
	repoPrivate     bool
	repoBranch      string
	files           map[string]string
	fileSHAs        map[string]string
	secrets         map[string]string
	secretKeyID     string
	keyPair         *[32]byte
	keyPriv         *[32]byte
	variables       map[string]string
	workflowID      int64
	workflowState   string
	workflowHidden  bool
	dispatched      bool
	runID           int64
	runConclusion   string
	runStatus       string
	runBranch       string
	dispatchInputs  map[string]string
	dispatchRef     string
	secretKeyReads  int
	denyScope       string
	requests        []string
	permissionError bool
}

func (f *fakeGitHub) handler(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.requests = append(f.requests, r.Method+" "+r.URL.Path)
	// Authenticate like GitHub's bearer-token API.
	if r.Header.Get("Authorization") != "Bearer "+f.token {
		writeGH(w, 401, map[string]string{"message": "Bad credentials"})
		return
	}
	if f.permissionError && strings.Contains(r.URL.Path, "/actions/secrets/public-key") {
		writeGH(w, 403, map[string]string{"message": "Resource not accessible by personal access token"})
		return
	}
	if f.denyScope != "" && strings.Contains(r.URL.Path, f.denyScope) {
		switch f.denyScope {
		case "/actions/secrets":
			writeGH(w, 403, map[string]string{"message": "Resource not accessible by integration"})
		case "/actions/workflows":
			writeGH(w, 403, map[string]string{"message": "Resource not accessible by personal access token"})
		default:
			writeGH(w, 403, map[string]string{"message": "Resource not accessible by personal access token"})
		}
		return
	}
	path := r.URL.Path
	readBody := func() map[string]any {
		var body map[string]any
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &body)
		return body
	}
	switch {
	case r.Method == "GET" && path == "/user":
		writeGH(w, 200, map[string]any{"login": f.login, "id": f.userID})
	case r.Method == "GET" && path == "/repos/"+f.login+"/"+f.repoName:
		if !f.repoExists {
			writeGH(w, 404, map[string]string{"message": "Not Found"})
			return
		}
		writeGH(w, 200, map[string]any{
			"full_name": f.login + "/" + f.repoName, "default_branch": f.repoBranch,
			"private": f.repoPrivate, "html_url": "https://github.com/" + f.login + "/" + f.repoName,
		})
	case r.Method == "POST" && path == "/user/repos":
		body := readBody()
		if body["name"] != f.repoName {
			writeGH(w, 422, map[string]string{"message": "Validation Failed"})
			return
		}
		if f.repoExists {
			writeGH(w, 422, map[string]string{"message": "Repository creation failed. name already exists on this account"})
			return
		}
		private, _ := body["private"].(bool)
		if !private {
			f.t.Errorf("new repository must be private by default")
		}
		f.repoExists = true
		f.repoPrivate = private
		if f.repoBranch == "" {
			f.repoBranch = "main"
		}
		writeGH(w, 201, map[string]any{
			"full_name": f.login + "/" + f.repoName, "default_branch": f.repoBranch,
			"private": f.repoPrivate, "html_url": "https://github.com/" + f.login + "/" + f.repoName,
		})
	case r.Method == "GET" && strings.HasPrefix(path, "/repos/"+f.login+"/"+f.repoName+"/branches/"):
		branch := strings.TrimPrefix(path, "/repos/"+f.login+"/"+f.repoName+"/branches/")
		if branch != f.repoBranch || f.repoBranch == "" {
			writeGH(w, 404, map[string]string{"message": "Branch not found"})
			return
		}
		writeGH(w, 200, map[string]any{"name": branch})
	case strings.HasPrefix(path, "/repos/"+f.login+"/"+f.repoName+"/contents/"):
		dest := strings.TrimPrefix(path, "/repos/"+f.login+"/"+f.repoName+"/contents/")
		if r.Method == "GET" {
			if f.repoBranch == "" || r.URL.Query().Get("ref") != f.repoBranch {
				writeGH(w, 404, map[string]string{"message": "Not Found"})
				return
			}
			if content, ok := f.files[dest]; ok {
				writeGH(w, 200, map[string]any{"sha": f.fileSHAs[dest], "content": base64.StdEncoding.EncodeToString([]byte(content)) + "\n", "encoding": "base64"})
				return
			}
			writeGH(w, 404, map[string]string{"message": "Not Found"})
			return
		}
		if r.Method == "PUT" {
			if f.repoBranch == "" {
				writeGH(w, 404, map[string]string{"message": "Branch not found"})
				return
			}
			body := readBody()
			encoded, _ := body["content"].(string)
			raw, err := base64.StdEncoding.DecodeString(encoded)
			if err != nil || len(raw) == 0 {
				writeGH(w, 422, map[string]string{"message": "Invalid content"})
				return
			}
			if _, exists := f.files[dest]; exists && body["sha"] == nil {
				writeGH(w, 422, map[string]string{"message": "sha wasn't supplied"})
				return
			}
			f.files[dest] = string(raw)
			f.fileSHAs[dest] = "sha-" + dest
			writeGH(w, 201, map[string]any{"content": map[string]any{"path": dest}})
			return
		}
		writeGH(w, 405, map[string]string{"message": "Method Not Allowed"})
	case r.Method == "GET" && path == "/repos/"+f.login+"/"+f.repoName+"/actions/secrets/public-key":
		f.secretKeyReads++
		writeGH(w, 200, map[string]any{"key_id": f.secretKeyID, "key": base64.StdEncoding.EncodeToString(f.keyPair[:])})
	case r.Method == "PUT" && path == "/repos/"+f.login+"/"+f.repoName+"/actions/secrets/GT_TOKENS_JSON":
		body := readBody()
		enc, _ := body["encrypted_value"].(string)
		sealed, err := base64.StdEncoding.DecodeString(enc)
		if err != nil || len(sealed) < 32+box.Overhead {
			writeGH(w, 422, map[string]string{"message": "Invalid encrypted value"})
			return
		}
		var eph [32]byte
		copy(eph[:], sealed[:32])
		hash, _ := blake2b.New(24, nil)
		_, _ = hash.Write(eph[:])
		_, _ = hash.Write(f.keyPair[:])
		var nonce [24]byte
		copy(nonce[:], hash.Sum(nil))
		opened, ok := box.Open(nil, sealed[32:], &nonce, &eph, f.keyPriv)
		if !ok {
			writeGH(w, 422, map[string]string{"message": "Could not decrypt value"})
			return
		}
		var secretMap map[string]string
		if json.Unmarshal(opened, &secretMap) != nil {
			writeGH(w, 422, map[string]string{"message": "Invalid secret JSON"})
			return
		}
		if body["key_id"] != f.secretKeyID {
			writeGH(w, 422, map[string]string{"message": "key_id mismatch"})
			return
		}
		f.secrets["GT_TOKENS_JSON"] = string(opened)
		writeGH(w, 201, map[string]any{})
	case r.Method == "GET" && path == "/repos/"+f.login+"/"+f.repoName+"/actions/secrets/GT_TOKENS_JSON":
		if _, ok := f.secrets["GT_TOKENS_JSON"]; !ok {
			writeGH(w, 404, map[string]string{"message": "Not Found"})
			return
		}
		writeGH(w, 200, map[string]any{"name": "GT_TOKENS_JSON"})
	case strings.HasPrefix(path, "/repos/"+f.login+"/"+f.repoName+"/actions/variables"):
		switch r.Method {
		case "POST":
			body := readBody()
			name, _ := body["name"].(string)
			value, _ := body["value"].(string)
			if _, exists := f.variables[name]; exists {
				writeGH(w, 409, map[string]string{"message": "Variable already exists"})
				return
			}
			f.variables[name] = value
			writeGH(w, 201, map[string]any{})
		case "PATCH":
			name := strings.TrimPrefix(path, "/repos/"+f.login+"/"+f.repoName+"/actions/variables/")
			body := readBody()
			value, _ := body["value"].(string)
			if _, exists := f.variables[name]; !exists {
				writeGH(w, 404, map[string]string{"message": "Not Found"})
				return
			}
			f.variables[name] = value
			writeGH(w, 204, map[string]any{})
		case "GET":
			name := strings.TrimPrefix(path, "/repos/"+f.login+"/"+f.repoName+"/actions/variables/")
			value, exists := f.variables[name]
			if !exists {
				writeGH(w, 404, map[string]string{"message": "Not Found"})
				return
			}
			writeGH(w, 200, map[string]any{"name": name, "value": value})
		}
	case r.Method == "GET" && path == "/repos/"+f.login+"/"+f.repoName+"/actions/workflows":
		list := []map[string]any{}
		if f.repoExists && !f.workflowHidden {
			state := f.workflowState
			if state == "" {
				state = "active"
			}
			list = append(list, map[string]any{"id": f.workflowID, "path": ".github/workflows/gt-rotate-dispatch.yml", "state": state})
		}
		writeGH(w, 200, map[string]any{"total_count": len(list), "workflows": list})
	case r.Method == "POST" && path == "/repos/"+f.login+"/"+f.repoName+"/actions/workflows/"+itoa(f.workflowID)+"/dispatches":
		body := readBody()
		ref, _ := body["ref"].(string)
		inputs, _ := body["inputs"].(map[string]any)
		f.dispatchRef = ref
		f.dispatchInputs = map[string]string{}
		for k, v := range inputs {
			if s, ok := v.(string); ok {
				f.dispatchInputs[k] = s
			}
		}
		f.dispatched = true
		writeGH(w, 204, map[string]any{})
	case r.Method == "GET" && path == "/repos/"+f.login+"/"+f.repoName+"/actions/workflows/"+itoa(f.workflowID)+"/runs":
		runs := []map[string]any{}
		if f.dispatched {
			branch := f.runBranch
			if branch == "" {
				branch = f.repoBranch
			}
			runs = append(runs, map[string]any{
				"id": f.runID, "status": f.runStatus, "conclusion": f.runConclusion,
				"created_at":  time.Now().UTC().Format(time.RFC3339),
				"head_branch": branch, "event": "workflow_dispatch",
			})
		}
		writeGH(w, 200, map[string]any{"workflow_runs": runs})
	default:
		writeGH(w, 404, map[string]string{"message": "Not Found: " + path})
	}
}

func itoa(v int64) string {
	raw, _ := json.Marshal(v)
	return string(raw)
}

func writeGH(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

func newFakeGitHub(t *testing.T) *fakeGitHub {
	t.Helper()
	pub, priv, err := box.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return &fakeGitHub{
		t: t, token: "unit-test-alpha-credential-0123456789", login: "acct-alpha", userID: 424242,
		repoName: "gh-tunnel", repoPrivate: true,
		files: map[string]string{}, fileSHAs: map[string]string{},
		secrets: map[string]string{}, secretKeyID: "key-1", keyPair: pub, keyPriv: priv,
		variables: map[string]string{}, workflowID: 77, workflowState: "active",
		runID: 9001, runConclusion: "success", runStatus: "completed",
	}
}

func writeTempSource(t *testing.T, dir string) (workflow, rotator string) {
	t.Helper()
	workflow = filepath.Join(dir, "workflow.yml")
	rotator = filepath.Join(dir, "rotator.mjs")
	if err := os.WriteFile(workflow, []byte("name: GitHub Tunnel rotation\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(rotator, []byte("export const version = 1;\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	return workflow, rotator
}

func TestProvisionCreatesPrivateRepoMinimalFilesSecretAndVerifies(t *testing.T) {
	fake := newFakeGitHub(t)
	server := httptest.NewServer(http.HandlerFunc(fake.handler))
	defer server.Close()
	dir := t.TempDir()
	tokenFile := filepath.Join(dir, "tokens", "alpha")
	if err := os.MkdirAll(filepath.Dir(tokenFile), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(tokenFile, []byte(fake.token), 0o600); err != nil {
		t.Fatal(err)
	}
	workflow, rotator := writeTempSource(t, dir)
	stateDir := filepath.Join(dir, "run")
	opts := provisionOptions{
		Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: "main",
		Workflow: workflow, Rotator: rotator, StateDir: stateDir, APIBase: server.URL,
		EnableRotation: true, VerifyRun: true, VerifyTimeout: 5 * time.Second,
	}
	st, err := runProvision(opts)
	if err != nil {
		t.Fatalf("provision failed: %v (%s)", err, st.Error)
	}
	if st.Status != "ok" || st.Login != "acct-alpha" || st.Repo != "acct-alpha/gh-tunnel" {
		t.Fatalf("unexpected state: %+v", st)
	}
	if !st.RepoCreated || st.RepoReused || !st.WorkflowDeployed || !st.WorkflowVisible || !st.SecretConfigured || !st.VariableConfigured {
		t.Fatalf("missing provisioning evidence: %+v", st)
	}
	if !fake.repoExists || !fake.repoPrivate {
		t.Fatal("repository was not created as private")
	}
	if len(fake.files) != 2 {
		t.Fatalf("only the two managed files may be deployed, got %v", fake.files)
	}
	if _, ok := fake.files[".github/workflows/gt-rotate-dispatch.yml"]; !ok {
		t.Fatal("workflow file missing")
	}
	if _, ok := fake.files["contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs"]; !ok {
		t.Fatal("rotator file missing")
	}
	// The secret is sealed for GitHub and holds only this account.
	if fake.secrets["GT_TOKENS_JSON"] != `{"alpha":"`+fake.token+`"}` {
		t.Fatalf("unexpected secret payload: %q", fake.secrets["GT_TOKENS_JSON"])
	}
	if fake.variables["GT_ROTATE_ENABLED"] != "true" {
		t.Fatal("GT_ROTATE_ENABLED variable was not set")
	}
	if !fake.dispatched || fake.dispatchInputs["dry_run"] != "true" {
		t.Fatalf("safe dry-run verification was not dispatched: %+v", fake.dispatchInputs)
	}
	if st.VerificationRunID != 9001 || st.VerificationConclusion != "success" {
		t.Fatalf("verification run was not recorded: %+v", st)
	}
	// Public state must never contain the token.
	raw, err := os.ReadFile(filepath.Join(stateDir, "provision-alpha.json"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(raw), fake.token) {
		t.Fatal("token leaked into the public state file")
	}
	if fi, err := os.Stat(filepath.Join(stateDir, "provision-alpha.json")); err != nil || fi.Mode().Perm()&0o022 != 0 {
		t.Fatalf("state file must not be group/world writable: %v", fi.Mode())
	}
}

func TestProvisionIsIdempotentAndReusesExistingRepository(t *testing.T) {
	fake := newFakeGitHub(t)
	fake.repoExists = true
	fake.repoBranch = "main"
	fake.files["README.md"] = "user-owned file\n"
	fake.files["contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs"] = "old rotator\n"
	fake.fileSHAs["README.md"] = "sha-readme"
	fake.fileSHAs["contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs"] = "sha-old"
	server := httptest.NewServer(http.HandlerFunc(fake.handler))
	defer server.Close()
	dir := t.TempDir()
	tokenFile := filepath.Join(dir, "tokens", "alpha")
	_ = os.MkdirAll(filepath.Dir(tokenFile), 0o700)
	_ = os.WriteFile(tokenFile, []byte(fake.token), 0o600)
	workflow, rotator := writeTempSource(t, dir)
	opts := provisionOptions{
		Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: "main",
		Workflow: workflow, Rotator: rotator, StateDir: filepath.Join(dir, "run"),
		APIBase: server.URL, VerifyRun: false,
	}
	first, err := runProvision(opts)
	if err != nil {
		t.Fatalf("first provisioning failed: %v (%s)", err, first.Error)
	}
	if first.RepoCreated || !first.RepoReused {
		t.Fatalf("existing repository must be reused: %+v", first)
	}
	if first.VariableConfigured {
		t.Fatal("variable must not be set unless explicitly requested")
	}
	if fake.files["README.md"] != "user-owned file\n" {
		t.Fatal("unrelated repository file was changed")
	}
	if fake.files["contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs"] == "old rotator\n" {
		t.Fatal("managed file was not updated through the Contents API")
	}
	requestsAfterFirst := len(fake.requests)
	// Second run: only GET requests plus the secret update; no duplicate repo
	// creation and no redundant commit for identical managed files.
	second, err := runProvision(opts)
	if err != nil {
		t.Fatalf("second provisioning failed: %v (%s)", err, second.Error)
	}
	if !second.RepoReused || second.RepoCreated {
		t.Fatalf("second run must reuse the repository: %+v", second)
	}
	for _, req := range fake.requests[requestsAfterFirst:] {
		if req == "POST /user/repos" {
			t.Fatal("second run tried to create the repository again")
		}
	}
}

func TestProvisionReportsExactPermissionFailuresAndNoTokenLeak(t *testing.T) {
	fake := newFakeGitHub(t)
	fake.permissionError = true
	server := httptest.NewServer(http.HandlerFunc(fake.handler))
	defer server.Close()
	dir := t.TempDir()
	tokenFile := filepath.Join(dir, "tokens", "alpha")
	_ = os.MkdirAll(filepath.Dir(tokenFile), 0o700)
	_ = os.WriteFile(tokenFile, []byte(fake.token), 0o600)
	workflow, rotator := writeTempSource(t, dir)
	st, err := runProvision(provisionOptions{
		Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: "main",
		Workflow: workflow, Rotator: rotator, StateDir: filepath.Join(dir, "run"),
		APIBase: server.URL, VerifyRun: false,
	})
	if err == nil {
		t.Fatal("provisioning must fail when the secrets permission is missing")
	}
	if st.Status != "failed" || st.ErrorCode != "missing_permission_secrets" {
		t.Fatalf("expected missing_permission_secrets, got %+v", st)
	}
	if strings.Contains(st.Error, fake.token) {
		t.Fatal("token leaked into the error message")
	}
	// Invalid token is distinct from a permission failure.
	fake2 := newFakeGitHub(t)
	fake2.token = "different-token"
	server2 := httptest.NewServer(http.HandlerFunc(fake2.handler))
	defer server2.Close()
	st2, err := runProvision(provisionOptions{
		Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: "main",
		Workflow: workflow, Rotator: rotator, StateDir: filepath.Join(dir, "run2"),
		APIBase: server2.URL, VerifyRun: false,
	})
	if err == nil || st2.ErrorCode != "invalid_token" {
		t.Fatalf("expected invalid_token, got %+v (%v)", st2, err)
	}
}

func TestProvisionClassifiesNetworkFailuresAndRejectsSymlinkToken(t *testing.T) {
	dir := t.TempDir()
	tokenFile := filepath.Join(dir, "token")
	_ = os.WriteFile(tokenFile, []byte("unit-test-alpha-credential-0123456789"), 0o600)
	workflow, rotator := writeTempSource(t, dir)
	// Closed local port -> connection refused.
	st, err := runProvision(provisionOptions{
		Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: "main",
		Workflow: workflow, Rotator: rotator, StateDir: filepath.Join(dir, "run"),
		APIBase: "http://127.0.0.1:1", VerifyRun: false,
	})
	if err == nil || st.ErrorCode != "network_tcp" {
		t.Fatalf("expected network_tcp, got %+v (%v)", st, err)
	}
	link := filepath.Join(dir, "link")
	if err := os.Symlink(tokenFile, link); err != nil {
		t.Fatal(err)
	}
	st, err = runProvision(provisionOptions{
		Label: "alpha", TokenFile: link, Repo: "gh-tunnel", Branch: "main",
		Workflow: workflow, Rotator: rotator, StateDir: filepath.Join(dir, "run2"),
		APIBase: "http://127.0.0.1:1", VerifyRun: false,
	})
	if err == nil || st.ErrorCode != "token_file_invalid" {
		t.Fatalf("symlink token must be refused, got %+v (%v)", st, err)
	}
}

func TestRedactAndOneLine(t *testing.T) {
	secret := "unit-test-alpha-credential-0123456789"
	cases := map[string]string{
		"authorization failed for " + secret:                   "authorization failed for ***",
		"leaked ghp_abcdefghijklmnopqrstuvwxyz0123456789 here": "leaked *** here",
		"newline\ninjection":                                   "newline injection",
	}
	for input, want := range cases {
		if got := oneLine(redact(input, secret)); got != want {
			t.Fatalf("redact(%q) = %q, want %q", input, got, want)
		}
	}
}

func TestDeviceFlowStartPollAndProvision(t *testing.T) {
	fake := newFakeGitHub(t)
	// One extra pending response before the token is issued, plus a slow_down.
	deviceServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = r.ParseForm()
		switch r.URL.Path {
		case "/login/device/code":
			if r.Form.Get("client_id") != "Iv1.testclientid" || r.Form.Get("scope") != "repo workflow" {
				writeGH(w, 400, map[string]string{"error": "bad_request"})
				return
			}
			writeGH(w, 200, map[string]any{
				"device_code": "device-code-secret-0123456789", "user_code": "ABCD-1234",
				"verification_uri": "https://github.com/login/device",
				"expires_in":       900, "interval": 1,
			})
		case "/login/oauth/access_token":
			if r.Form.Get("device_code") != "device-code-secret-0123456789" {
				writeGH(w, 200, map[string]string{"error": "incorrect_device_code", "error_description": "bad"})
				return
			}
			fake.mu.Lock()
			call := fake.secretKeyReads // reuse as poll counter is not reliable; use dispatches flag
			_ = call
			fake.mu.Unlock()
			if !fake.dispatched {
				// First poll: pending; second: issue token only after pending.
				if fake.runStatus != "pending-seen" {
					fake.runStatus = "pending-seen"
					writeGH(w, 200, map[string]string{"error": "authorization_pending"})
					return
				}
				fake.runStatus = "completed"
				writeGH(w, 200, map[string]any{"access_token": fake.token, "token_type": "bearer", "scope": "repo workflow"})
				return
			}
			writeGH(w, 200, map[string]any{"access_token": fake.token, "token_type": "bearer", "scope": "repo workflow"})
		case "/api/user":
			writeGH(w, 200, map[string]any{"login": fake.login, "id": fake.userID})
		default:
			http.NotFound(w, r)
		}
	}))
	defer deviceServer.Close()
	// Bridge the fake GitHub REST API under the same test server prefix by
	// using a second server for the API base.
	apiServer := httptest.NewServer(http.HandlerFunc(fake.handler))
	defer apiServer.Close()

	dir := t.TempDir()
	stateDir := filepath.Join(dir, "run")
	tokenDir := filepath.Join(dir, "tokens")
	workflow, rotator := writeTempSource(t, dir)
	start, err := runDeviceStart(deviceStartOptions{
		Label: "alpha", ClientID: "Iv1.testclientid", StateDir: stateDir,
		GitHubURL: deviceServer.URL, APIBase: apiServer.URL, TokenDir: tokenDir,
		Repo: "gh-tunnel", Branch: "main", Workflow: workflow, Rotator: rotator,
		Enable: true, VerifyRun: true,
	})
	if err != nil {
		t.Fatalf("device start failed: %v", err)
	}
	if start.Status != "pending" || start.UserCode != "ABCD-1234" || start.VerificationURI == "" {
		t.Fatalf("unexpected device start status: %+v", start)
	}
	// The pending secret file must be private and the public file must not
	// contain the device code.
	secretRaw, err := os.ReadFile(filepath.Join(stateDir, "oauth-alpha.secret.json"))
	if err != nil {
		t.Fatal(err)
	}
	if fi, _ := os.Stat(filepath.Join(stateDir, "oauth-alpha.secret.json")); fi.Mode().Perm() != 0o600 {
		t.Fatalf("device secret file mode is %o, want 0600", fi.Mode().Perm())
	}
	publicRaw, err := os.ReadFile(filepath.Join(stateDir, "oauth-alpha.json"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(publicRaw), "device-code-secret") {
		t.Fatal("device code leaked into the public status file")
	}
	_ = secretRaw

	// Speed up the test by rewriting the interval in the secret state.
	var secret oauthSecret
	_ = json.Unmarshal(secretRaw, &secret)
	secret.Interval = 0
	secretRaw, _ = json.Marshal(secret)
	if err := writeFileAtomic(filepath.Join(stateDir, "oauth-alpha.secret.json"), secretRaw, 0o600); err != nil {
		t.Fatal(err)
	}
	// Interval 0 becomes 5s in runDevicePoll; use a tiny expires window and
	// shorten the wait by patching the state to allow immediate polls.
	done := make(chan struct{})
	var final *OAuthStatus
	var pollErr error
	go func() {
		final, pollErr = runDevicePoll(devicePollOptions{StateDir: stateDir, Label: "alpha", MaxWait: 30 * time.Second})
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(30 * time.Second):
		t.Fatal("device poll did not finish")
	}
	if pollErr != nil {
		t.Fatalf("device poll failed: %v (%+v)", pollErr, final)
	}
	if final.Status != "ok" || final.Login != "acct-alpha" || final.RepoURL == "" {
		t.Fatalf("device poll did not provision: %+v", final)
	}
	if fake.secrets["GT_TOKENS_JSON"] != `{"alpha":"`+fake.token+`"}` {
		t.Fatalf("device poll did not provision the secret: %q", fake.secrets["GT_TOKENS_JSON"])
	}
	stored, err := os.ReadFile(filepath.Join(tokenDir, "alpha"))
	if err != nil || string(stored) != fake.token {
		t.Fatalf("access token was not stored: %v", err)
	}
	if fi, _ := os.Stat(filepath.Join(tokenDir, "alpha")); fi.Mode().Perm() != 0o600 {
		t.Fatalf("token file mode is %o, want 0600", fi.Mode().Perm())
	}
	if fi, _ := os.Stat(tokenDir); fi.Mode().Perm() != 0o700 {
		t.Fatalf("token dir mode is %o, want 0700", fi.Mode().Perm())
	}
	if _, err := os.Stat(filepath.Join(stateDir, "oauth-alpha.secret.json")); !os.IsNotExist(err) {
		t.Fatal("device secret file must be removed after authorization")
	}
}

func setupProvision(t *testing.T, mutate func(*fakeGitHub), verify bool, timeout time.Duration) (*fakeGitHub, *State, error, string) {
	t.Helper()
	fake := newFakeGitHub(t)
	if mutate != nil {
		mutate(fake)
	}
	server := httptest.NewServer(http.HandlerFunc(fake.handler))
	t.Cleanup(server.Close)
	dir := t.TempDir()
	tokenFile := filepath.Join(dir, "tokens", "alpha")
	if err := os.MkdirAll(filepath.Dir(tokenFile), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(tokenFile, []byte(fake.token), 0o600); err != nil {
		t.Fatal(err)
	}
	workflow, rotator := writeTempSource(t, dir)
	stateDir := filepath.Join(dir, "run")
	st, err := runProvision(provisionOptions{
		Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: "main",
		Workflow: workflow, Rotator: rotator, StateDir: stateDir, APIBase: server.URL,
		VerifyRun: verify, VerifyTimeout: timeout,
	})
	return fake, st, err, stateDir
}

func TestProvisionWithoutVerificationIsMarkedUnverified(t *testing.T) {
	_, st, err, stateDir := setupProvision(t, nil, false, 0)
	if err != nil {
		t.Fatalf("provision failed: %v (%s)", err, st.Error)
	}
	if st.Status != "unverified" || st.State != StateUnverified {
		t.Fatalf("expected PROVISIONED_UNVERIFIED, got status=%q state=%q", st.Status, st.State)
	}
	if st.VerificationConclusion != "" {
		t.Fatalf("unverified provisioning must not record a conclusion: %+v", st)
	}
	raw, err := os.ReadFile(filepath.Join(stateDir, "provision-alpha.json"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), `"state":"PROVISIONED_UNVERIFIED"`) {
		t.Fatalf("state file does not carry the explicit state: %s", raw)
	}
}

func TestProvisionNonSuccessConclusionsNeverReportSuccess(t *testing.T) {
	cases := []struct {
		name       string
		status     string
		conclusion string
	}{
		{"failure", "completed", "failure"},
		{"cancelled", "completed", "cancelled"},
		{"skipped", "completed", "skipped"},
		{"timed_out", "completed", "timed_out"},
		{"neutral", "completed", "neutral"},
		{"action_required", "completed", "action_required"},
		{"missing_conclusion", "completed", ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, st, err, _ := setupProvision(t, func(f *fakeGitHub) {
				f.runStatus = tc.status
				f.runConclusion = tc.conclusion
			}, true, 3*time.Second)
			if err == nil {
				t.Fatalf("non-success conclusion %q must fail provisioning: %+v", tc.conclusion, st)
			}
			if st.Status == "ok" || st.State == StateVerificationPassed || st.State == StateWorkflowActive {
				t.Fatalf("false success for conclusion %q: %+v", tc.conclusion, st)
			}
			if st.State != StateVerificationFailed || st.ErrorCode != "verification_failed" {
				t.Fatalf("expected VERIFICATION_FAILED, got %+v", st)
			}
		})
	}
}

func TestProvisionVerificationTimeoutPreservesRunID(t *testing.T) {
	_, st, err, _ := setupProvision(t, func(f *fakeGitHub) {
		f.runStatus = "in_progress"
		f.runConclusion = ""
	}, true, 300*time.Millisecond)
	if err == nil {
		t.Fatal("an unfinished verification run must not report success")
	}
	if st.Status == "ok" || st.State != StateVerificationTimed || st.ErrorCode != "verification_timed_out" {
		t.Fatalf("expected VERIFICATION_TIMED_OUT, got %+v", st)
	}
	if st.VerificationRunID != 9001 {
		t.Fatalf("timed-out verification must preserve the run id, got %d", st.VerificationRunID)
	}
}

func TestProvisionRequiresListedActiveWorkflow(t *testing.T) {
	_, st, err, _ := setupProvision(t, func(f *fakeGitHub) {
		f.workflowHidden = true
	}, true, 2*time.Second)
	if err == nil || st.State != StateWorkflowNotFound || st.ErrorCode != "workflow_not_found" || st.Status == "ok" {
		t.Fatalf("missing workflow must fail with WORKFLOW_NOT_FOUND: %+v (%v)", st, err)
	}
	_, st2, err2, _ := setupProvision(t, func(f *fakeGitHub) {
		f.workflowState = "disabled_manually"
	}, true, 2*time.Second)
	if err2 == nil || st2.State != StateWorkflowDisabled || st2.ErrorCode != "workflow_disabled" || st2.Status == "ok" {
		t.Fatalf("disabled workflow must fail with WORKFLOW_DISABLED: %+v (%v)", st2, err2)
	}
}

func TestProvisionRejectsRunFromWrongBranch(t *testing.T) {
	_, st, err, _ := setupProvision(t, func(f *fakeGitHub) {
		f.runBranch = "other-branch"
	}, true, 400*time.Millisecond)
	if err == nil || st.State != StateVerificationTimed || st.VerificationConclusion != "" {
		t.Fatalf("a run on another branch must not verify the workflow: %+v (%v)", st, err)
	}
}

func TestProvisionRefusesDuplicateNumericIdentity(t *testing.T) {
	dir := t.TempDir()
	stateDir := filepath.Join(dir, "run")
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		t.Fatal(err)
	}
	other := `{"version":1,"label":"other","status":"ok","state":"VERIFICATION_PASSED","user_id":424242,"updated_at":1}`
	if err := os.WriteFile(filepath.Join(stateDir, "provision-other.json"), []byte(other), 0o644); err != nil {
		t.Fatal(err)
	}
	fake := newFakeGitHub(t)
	server := httptest.NewServer(http.HandlerFunc(fake.handler))
	defer server.Close()
	tokenFile := filepath.Join(dir, "tokens", "alpha")
	_ = os.MkdirAll(filepath.Dir(tokenFile), 0o700)
	_ = os.WriteFile(tokenFile, []byte(fake.token), 0o600)
	workflow, rotator := writeTempSource(t, dir)
	st, err := runProvision(provisionOptions{
		Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: "main",
		Workflow: workflow, Rotator: rotator, StateDir: stateDir, APIBase: server.URL,
		VerifyRun: false,
	})
	if err == nil || st.ErrorCode != "duplicate_account" || st.State != StateRepositoryFailed {
		t.Fatalf("duplicate numeric identity must be refused: %+v (%v)", st, err)
	}
	if st.DuplicateAccountLabel != "other" {
		t.Fatalf("duplicate label was not reported: %+v", st)
	}
	if fake.repoExists {
		t.Fatal("a duplicate identity must not create another repository")
	}
}

func TestProvisionExpiredStoredTokenRequiresReauthorization(t *testing.T) {
	dir := t.TempDir()
	tokenFile := filepath.Join(dir, "tokens", "alpha")
	_ = os.MkdirAll(filepath.Dir(tokenFile), 0o700)
	_ = os.WriteFile(tokenFile, []byte("unit-test-alpha-credential-0123456789"), 0o600)
	_ = os.WriteFile(tokenFile+".expires", []byte("1\n"), 0o600)
	workflow, rotator := writeTempSource(t, dir)
	st, err := runProvision(provisionOptions{
		Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: "main",
		Workflow: workflow, Rotator: rotator, StateDir: filepath.Join(dir, "run"),
		APIBase: "http://127.0.0.1:1", VerifyRun: false,
	})
	if err == nil || st.ErrorCode != "token_expired" || st.State != StateReauthorization {
		t.Fatalf("expired token must require reauthorization: %+v (%v)", st, err)
	}
	// A future expiry still works (it only fails later at the network step).
	_ = os.WriteFile(tokenFile+".expires", []byte("9999999999\n"), 0o600)
	st2, _ := runProvision(provisionOptions{
		Label: "alpha", TokenFile: tokenFile, Repo: "gh-tunnel", Branch: "main",
		Workflow: workflow, Rotator: rotator, StateDir: filepath.Join(dir, "run2"),
		APIBase: "http://127.0.0.1:1", VerifyRun: false,
	})
	if st2.ErrorCode == "token_expired" {
		t.Fatalf("a non-expired token must not be rejected as expired: %+v", st2)
	}
}

func TestStoreOAuthTokenPairStoresSecretsPrivatelyAndRejectsSymlink(t *testing.T) {
	dir := t.TempDir()
	tokenDir := filepath.Join(dir, "tokens")
	if err := storeOAuthTokenPair(tokenDir, "alpha", "unit-test-alpha-credential-0123456789", "unit-test-refresh-0123456789", 1999999999); err != nil {
		t.Fatal(err)
	}
	for name, want := range map[string]string{
		"alpha":         "unit-test-alpha-credential-0123456789",
		"alpha.refresh": "unit-test-refresh-0123456789",
		"alpha.expires": "1999999999\n",
	} {
		p := filepath.Join(tokenDir, name)
		raw, err := os.ReadFile(p)
		if err != nil || string(raw) != want {
			t.Fatalf("%s: got %q, %v", name, raw, err)
		}
		if fi, _ := os.Stat(p); fi.Mode().Perm() != 0o600 {
			t.Fatalf("%s mode is %o, want 0600", name, fi.Mode().Perm())
		}
	}
	link := filepath.Join(tokenDir, "beta.refresh")
	if err := os.Symlink(filepath.Join(tokenDir, "alpha"), link); err != nil {
		t.Fatal(err)
	}
	if err := storeOAuthTokenPair(tokenDir, "beta", "unit-test-beta-credential-0123456789", "unit-test-refresh-0123456789", 0); err == nil {
		t.Fatal("symlinked token destination must be refused")
	}
}

func TestDevicePollInvalidGrantIsTerminal(t *testing.T) {
	device := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		writeGH(w, 200, map[string]string{"error": "invalid_grant", "error_description": "device code is no longer valid"})
	}))
	defer device.Close()
	dir := t.TempDir()
	stateDir := filepath.Join(dir, "run")
	if err := os.MkdirAll(stateDir, 0o700); err != nil {
		t.Fatal(err)
	}
	secret := oauthSecret{
		Version: 1, Label: "alpha", ClientID: "Iv1.testclientid",
		DeviceCode: "device-code-secret-0123456789",
		TokenURL:   device.URL, APIBase: device.URL, TokenDir: filepath.Join(dir, "tokens"),
		StateDir: stateDir, Interval: 0, ExpiresAt: time.Now().Unix() + 600,
	}
	if err := writeJSONAtomic(oauthSecretPath(stateDir, "alpha"), &secret, 0o600); err != nil {
		t.Fatal(err)
	}
	st, err := runDevicePoll(devicePollOptions{StateDir: stateDir, Label: "alpha", MaxWait: 5 * time.Second})
	if err == nil || st.ErrorCode != "invalid_grant" || st.Status != "expired" {
		t.Fatalf("invalid_grant must be terminal: %+v (%v)", st, err)
	}
	if _, statErr := os.Stat(oauthSecretPath(stateDir, "alpha")); !os.IsNotExist(statErr) {
		t.Fatal("the pending device secret must be removed after invalid_grant")
	}
}
