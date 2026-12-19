// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"
)

type ProvisionConfig struct {
	Root              string `json:"-"`
	TokenDir          string `json:"-"`
	SourceDir         string `json:"-"`
	ClientSecretFile  string `json:"-"`
	ClientID          string `json:"client_id"`
	AutoProvision     bool   `json:"auto_provision"`
	Repo              string `json:"repo"`
	Branch            string `json:"branch"`
	Private           bool   `json:"private"`
	Visibility        string `json:"visibility,omitempty"`
	Rotate            bool   `json:"rotate"`
	Proxy             string `json:"proxy,omitempty"`
	Interface         string `json:"interface,omitempty"`
	Timeout           int    `json:"timeout"`
}

type Account struct {
	Label            string `json:"label"`
	ID               int64  `json:"id,omitempty"`
	Login            string `json:"login,omitempty"`
	Kind             string `json:"kind,omitempty"`
	ClientID         string `json:"client_id,omitempty"`
	AccessToken      string `json:"access_token,omitempty"`
	RefreshToken     string `json:"refresh_token,omitempty"`
	ExpiresAt        int64  `json:"expires_at,omitempty"`
	RefreshExpiresAt int64  `json:"refresh_expires_at,omitempty"`
	Reauthorize      bool   `json:"reauthorize,omitempty"`
}

type ProvisionJob struct {
	ID                      string `json:"id"`
	Label                   string `json:"label"`
	Kind                    string `json:"kind"`
	State                   string `json:"state"`
	Stage                   string `json:"stage,omitempty"`
	Attempt                 int    `json:"attempt,omitempty"`
	NextAt                  int64  `json:"next_at,omitempty"`
	LastAttempt             int64  `json:"last_attempt,omitempty"`
	Error                   string `json:"error,omitempty"`
	AccountID               int64  `json:"account_id,omitempty"`
	Login                   string `json:"login,omitempty"`
	IdentityVerified        bool   `json:"identity_verified,omitempty"`
	RepoURL                 string `json:"repo_url,omitempty"`
	RepoCreated             bool   `json:"repo_created,omitempty"`
	RepoName                string `json:"repo_name,omitempty"`
	TokenDir                string `json:"token_dir,omitempty"`
	Branch                  string `json:"branch,omitempty"`
	BranchConfigured        bool   `json:"branch_configured,omitempty"`
	Visibility              string `json:"visibility,omitempty"`
	AutoProvisionConfigured bool   `json:"auto_provision_configured,omitempty"`
	AutoProvision           bool   `json:"auto_provision,omitempty"`
	RotateConfigured        bool   `json:"rotate_configured,omitempty"`
	Rotate                  bool   `json:"rotate,omitempty"`
	DeviceClientID          string `json:"device_client_id,omitempty"`
	FilesState              string `json:"files_state,omitempty"`
	SecretState             string `json:"secret_state,omitempty"`
	SecretAcknowledged      bool   `json:"secret_acknowledged,omitempty"`
	VariableState           string `json:"variable_state,omitempty"`
	WorkflowState           string `json:"workflow_state,omitempty"`
	RunID                   int64  `json:"run_id,omitempty"`
	RunURL                  string `json:"run_url,omitempty"`
	RunConclusion           string `json:"run_conclusion,omitempty"`
	UserCode                string `json:"user_code,omitempty"`
	VerificationURL         string `json:"verification_uri,omitempty"`
	DeviceSecret            string `json:"device_secret,omitempty"`
	DeviceExpiresAt         int64  `json:"device_expires_at,omitempty"`
	PendingAccessToken      string `json:"pending_access_token,omitempty"`
	PendingRefreshToken     string `json:"pending_refresh_token,omitempty"`
	PendingExpiresAt        int64  `json:"pending_expires_at,omitempty"`
	PendingRefreshExpiresAt int64  `json:"pending_refresh_expires_at,omitempty"`
	Interval                int    `json:"interval,omitempty"`
	DispatchAt              int64  `json:"dispatch_at,omitempty"`
	DispatchRequestID       string `json:"dispatch_request_id,omitempty"`
	DispatchAccepted        bool   `json:"dispatch_accepted,omitempty"`
	RunDeadline             int64  `json:"run_deadline,omitempty"`
}

type ProvisionStore struct{ Root string }

func boolEnv(value string, fallback bool) bool {
	if value == "" {
		return fallback
	}
	switch strings.ToLower(value) {
	case "1", "true", "yes", "on":
		return true
	case "0", "false", "no", "off":
		return false
	}
	return fallback
}

func envOr(name, fallback string) string {
	if value := os.Getenv(name); value != "" {
		return value
	}
	return fallback
}

func configFromEnv() ProvisionConfig {
	cfg := ProvisionConfig{Root: envOr("GT_PROVISION_ROOT", "/etc/zirgozar/gt-provision"), TokenDir: envOr("GT_TOKEN_DIR", "/etc/zirgozar/gt-tokens"), SourceDir: envOr("GT_PROVISION_SOURCE", "/usr/share/zirgozar/github-tunnel"), ClientSecretFile: envOr("GT_GITHUB_APP_CLIENT_SECRET_FILE", "/etc/zirgozar/github-app-client-secret"), ClientID: os.Getenv("GT_GITHUB_CLIENT_ID"), AutoProvision: boolEnv(os.Getenv("GT_PROVISION_AUTO"), false), Repo: envOr("GT_PROVISION_REPO", "gh-tunnel"), Branch: os.Getenv("GT_PROVISION_BRANCH"), Private: boolEnv(os.Getenv("GT_PROVISION_PRIVATE"), true), Rotate: boolEnv(os.Getenv("GT_PROVISION_ROTATE"), false), Proxy: os.Getenv("GT_GITHUB_PROXY"), Interface: os.Getenv("GT_GITHUB_INTERFACE"), Timeout: 15}
	cfg.Visibility = strings.ToLower(strings.TrimSpace(os.Getenv("GT_PROVISION_VISIBILITY")))
	if cfg.Visibility == "" {
		if cfg.Private {
			cfg.Visibility = "private"
		} else {
			cfg.Visibility = "public"
		}
	}
	if value := os.Getenv("GT_GITHUB_TIMEOUT"); value != "" {
		if n, err := strconvSafe(value); err == nil && n >= 2 && n <= 60 {
			cfg.Timeout = n
		}
	}
	return cfg
}

func strconvSafe(value string) (int, error) {
	var n int
	for _, c := range value {
		if c < '0' || c > '9' {
			return 0, errors.New("not a whole number")
		}
		n = n*10 + int(c-'0')
		if n > 1000000 {
			return 0, errors.New("number too large")
		}
	}
	return n, nil
}

func ensurePrivateDirectory(path string) error {
	if !filepath.IsAbs(path) || strings.Contains(path, "..") {
		return errors.New("state path must be absolute without dot-dot components")
	}
	path = filepath.Clean(path)
	current := string(filepath.Separator)
	for _, component := range strings.Split(strings.TrimPrefix(path, current), current) {
		if component == "" {
			continue
		}
		current = filepath.Join(current, component)
		info, err := os.Lstat(current)
		if os.IsNotExist(err) {
			if err := os.Mkdir(current, 0700); err != nil {
				return err
			}
			info, err = os.Lstat(current)
		}
		if err != nil || !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
			return errors.New("state path contains a symlink or is not a directory")
		}
		if current != path && info.Mode().Perm()&0022 != 0 && info.Mode()&os.ModeSticky == 0 {
			return errors.New("state ancestor is writable without sticky protection")
		}
		if current == path {
			owner, ok := fileOwner(info)
			if !ok || owner != uint32(os.Geteuid()) || info.Mode().Perm()&0077 != 0 {
				if ok && owner == uint32(os.Geteuid()) && info.Mode().Perm()&0022 == 0 {
					if err := os.Chmod(current, 0700); err != nil {
						return err
					}
				} else {
					return errors.New("state directory is not owned by the effective user or is writable by others")
				}
			}
		}
	}
	return nil
}

func newProvisionStore(root string) (*ProvisionStore, error) {
	for _, path := range []string{root, filepath.Join(root, "jobs"), filepath.Join(root, "accounts"), filepath.Join(root, "locks")} {
		if err := ensurePrivateDirectory(path); err != nil {
			return nil, err
		}
	}
	return &ProvisionStore{Root: root}, nil
}

func (s *ProvisionStore) lock(name string) (*os.File, error) {
	if !labelPattern.MatchString(name) {
		return nil, errors.New("invalid lock label")
	}
	path := filepath.Join(s.Root, "locks", name)
	fd, err := syscall.Open(path, syscall.O_RDWR|syscall.O_CREAT|syscall.O_CLOEXEC|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	f := os.NewFile(uintptr(fd), path)
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 {
		f.Close()
		return nil, errors.New("unsafe lock file")
	}
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		f.Close()
		return nil, err
	}
	return f, nil
}

func unlock(f *os.File) {
	if f == nil {
		return
	}
	_ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
	_ = f.Close()
}

func (s *ProvisionStore) read(path string, out any) error {
	data, err := readPrivateFile(path, 64*1024)
	if err != nil {
		return err
	}
	if err := validateJSONNoDuplicateKeys(data); err != nil {
		return errors.New("state contains duplicate JSON keys")
	}
	return json.Unmarshal(data, out)
}

func (s *ProvisionStore) save(path string, value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	if old, err := readPrivateFile(path, 64*1024); err == nil && string(old) == string(data) {
		return nil
	}
	return atomicPrivateWrite(path, data)
}

func (s *ProvisionStore) account(label string) (*Account, error) {
	if !labelPattern.MatchString(label) {
		return nil, errors.New("invalid account label")
	}
	var account Account
	if err := s.read(filepath.Join(s.Root, "accounts", label+".json"), &account); err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	return &account, nil
}

func (s *ProvisionStore) saveAccount(account *Account) error {
	if account == nil || !labelPattern.MatchString(account.Label) {
		return errors.New("invalid account")
	}
	return s.save(filepath.Join(s.Root, "accounts", account.Label+".json"), account)
}

// A refresh exchange is single-use. This marker is written before the request
// and removed only after the replacement access/refresh pair is persisted, so
// a crash can never leave the old, possibly consumed refresh token looking
// safe to use again.
func (s *ProvisionStore) refreshJournalPath(label string) string {
	return filepath.Join(s.Root, "accounts", label+".refresh-pending")
}

func (s *ProvisionStore) beginRefresh(label string) error {
	return atomicPrivateWrite(s.refreshJournalPath(label), []byte("rotating\n"))
}

func (s *ProvisionStore) clearRefresh(label string) error {
	path := s.refreshJournalPath(label)
	if _, err := checkPrivateRemoval(path); err != nil {
		return err
	}
	return removePrivateFile(path)
}

func (s *ProvisionStore) refreshInterrupted(label string) bool {
	_, err := os.Lstat(s.refreshJournalPath(label))
	return err == nil
}

func (s *ProvisionStore) accounts() ([]Account, error) {
	entries, err := os.ReadDir(filepath.Join(s.Root, "accounts"))
	if err != nil {
		return nil, err
	}
	out := []Account{}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		var account Account
		if err := s.read(filepath.Join(s.Root, "accounts", entry.Name()), &account); err != nil {
			return nil, err
		}
		out = append(out, account)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Label < out[j].Label })
	return out, nil
}

func (s *ProvisionStore) job(label string) (*ProvisionJob, error) {
	if !labelPattern.MatchString(label) {
		return nil, errors.New("invalid job label")
	}
	var job ProvisionJob
	if err := s.read(filepath.Join(s.Root, "jobs", label+".json"), &job); err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	return &job, nil
}

func (s *ProvisionStore) saveJob(job *ProvisionJob) error {
	if job == nil || !labelPattern.MatchString(job.Label) || job.ID == "" {
		return errors.New("invalid provisioning job")
	}
	return s.save(filepath.Join(s.Root, "jobs", job.Label+".json"), job)
}

func (s *ProvisionStore) jobs() ([]ProvisionJob, error) {
	entries, err := os.ReadDir(filepath.Join(s.Root, "jobs"))
	if err != nil {
		return nil, err
	}
	out := []ProvisionJob{}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		var job ProvisionJob
		if err := s.read(filepath.Join(s.Root, "jobs", entry.Name()), &job); err != nil {
			return nil, err
		}
		out = append(out, job)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Label < out[j].Label })
	return out, nil
}

func jobID() string {
	var data [8]byte
	if _, err := rand.Read(data[:]); err != nil {
		return fmt.Sprintf("gt-%d", time.Now().UnixNano())
	}
	return "gt-" + hex.EncodeToString(data[:])
}

func (s *ProvisionStore) enqueue(label, kind string, force bool) (*ProvisionJob, error) {
	return s.enqueueWithConfig(label, kind, force, nil)
}

// enqueueWithConfig snapshots worker settings while the per-account queue lock
// is held. A worker can therefore never observe a new job before its repository,
// credential-directory and branch intent are durable.
func (s *ProvisionStore) enqueueWithConfig(label, kind string, force bool, cfg *ProvisionConfig) (*ProvisionJob, error) {
	if label == "" {
		label = "github-" + jobID()[3:11]
	}
	if !labelPattern.MatchString(label) || (kind != "connect" && kind != "provision" && kind != "diagnose") {
		return nil, errors.New("invalid account label or job kind")
	}
	lock, err := s.lock(label)
	if err != nil {
		return nil, errors.New("another operation is running for this account")
	}
	defer unlock(lock)
	old, err := s.job(label)
	if err != nil {
		return nil, err
	}
	if old != nil && !force && (old.State == "queued" || old.State == "running" || old.State == "retry" || old.State == "authorization_pending") {
		return old, nil
	}
	job := &ProvisionJob{ID: jobID(), Label: label, Kind: kind, State: "queued", Stage: "queued", LastAttempt: time.Now().Unix()}
	if old != nil && force {
		*job = *old
		job.Kind, job.State, job.Stage, job.Error = kind, "queued", "queued", ""
		job.Attempt, job.NextAt, job.LastAttempt = 0, 0, time.Now().Unix()
		// A forced retry starts a new correlated dry-run verification. Keeping a
		// terminal (failed) run ID would make dispatch and run() re-check the same
		// failed run forever, so the retry could never recover.
		job.RunID, job.RunURL, job.RunConclusion, job.DispatchAt, job.RunDeadline = 0, "", "", 0, 0
		job.DispatchRequestID, job.DispatchAccepted = "", false
		if old.State == "reauthorization_required" {
			job.IdentityVerified, job.AccountID = false, 0
			job.DeviceSecret, job.UserCode, job.VerificationURL, job.DeviceClientID = "", "", "", ""
			job.PendingAccessToken, job.PendingRefreshToken, job.PendingExpiresAt, job.PendingRefreshExpiresAt = "", "", 0, 0
			job.RunID, job.RunURL, job.RunConclusion, job.DispatchAt, job.RunDeadline = 0, "", "", 0, 0
			job.DispatchRequestID, job.DispatchAccepted = "", false
			if account, err := s.account(label); old.Kind == "connect" || (err == nil && account != nil && account.Kind == "app") {
				job.Stage = "reconnect"
			}
		} else {
			if old.Kind == "connect" && old.AccountID > 0 {
				job.IdentityVerified = true // migrate jobs saved before this field existed
			}
			if old.State == "failed" && old.Stage == "authorize_on_github" {
				job.DeviceSecret, job.UserCode, job.VerificationURL, job.DeviceClientID = "", "", "", ""
				job.PendingAccessToken, job.PendingRefreshToken, job.PendingExpiresAt, job.PendingRefreshExpiresAt = "", "", 0, 0
			}
			if old.Stage == "identity_verified" || old.Stage == "repository" || old.Stage == "files" || old.Stage == "secrets" || old.Stage == "variables" || old.Stage == "workflow" || old.Stage == "verification" {
				job.Stage = old.Stage
			} else if old.Kind == "connect" && job.IdentityVerified {
				job.Stage = "identity_verified"
			}
			if old.Error == "existing_secret_unmodified" && old.SecretState == "existing_unmodified" {
				job.SecretAcknowledged = true // only an explicit administrator retry acknowledges it
			}
		}
	}
	if cfg != nil && (old == nil || !force) {
		job.RepoName = cfg.Repo
		job.TokenDir = cfg.TokenDir
		job.Branch = strings.TrimSpace(cfg.Branch)
		job.BranchConfigured = true
		job.Visibility = cfg.Visibility
		job.AutoProvisionConfigured = true
		job.AutoProvision = cfg.AutoProvision
		job.RotateConfigured = true
		job.Rotate = cfg.Rotate
		if kind == "connect" {
			// The client ID is public, but must remain bound to this Device Flow
			// across worker restarts and later UCI changes.
			job.DeviceClientID = cfg.ClientID
		}
	}
	if err := s.saveJob(job); err != nil {
		return nil, err
	}
	return job, nil
}

func safeJob(job ProvisionJob) ProvisionJob {
	job.DeviceSecret = ""
	job.PendingAccessToken, job.PendingRefreshToken = "", ""
	return job
}

func safeAccount(account Account) Account {
	account.AccessToken = ""
	account.RefreshToken = ""
	return account
}

func (s *ProvisionStore) status() (map[string]any, error) {
	accounts, err := s.accounts()
	if err != nil {
		return nil, err
	}
	jobs, err := s.jobs()
	if err != nil {
		return nil, err
	}
	for i := range accounts {
		accounts[i] = safeAccount(accounts[i])
	}
	for i := range jobs {
		jobs[i] = safeJob(jobs[i])
	}
	return map[string]any{"ok": true, "accounts": accounts, "jobs": jobs}, nil
}
