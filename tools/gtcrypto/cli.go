// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

func githubCommand(args []string) error {
	if len(args) == 0 {
		return errors.New("github requires status, connect, provision, diagnose, connectivity, retry, disconnect, revoke, poll, refresh, once or worker")
	}
	cfg := configFromEnv()
	store, err := newProvisionStore(cfg.Root)
	if err != nil {
		return errors.New("cannot prepare private GitHub provisioning state")
	}
	p := &Provisioner{Store: store, Config: cfg}
	command := args[0]
	// Local status and disconnect do not require a GitHub network client.
	// All network operations share the configured single- or multi-path client.
	if command != "status" && command != "disconnect" {
		client, err := newGitHubClient(cfg.Proxy, cfg.Interface, time.Duration(cfg.Timeout)*time.Second)
		if err != nil {
			return err
		}
		p.Client = client
	}
	switch command {
	case "connectivity":
		if len(args) != 1 {
			return errors.New("connectivity takes no account label")
		}
		paths := p.Client.paths
		if paths == nil {
			kind := "direct"
			if cfg.Proxy != "" {
				kind = "proxy"
			} else if cfg.Interface != "" {
				kind = "interface"
			}
			paths, err = newPathManager([]pathConfig{{Name: "configured", Kind: kind, ProxyURL: cfg.Proxy, Interface: cfg.Interface}})
			if err != nil {
				return errors.New("configured connectivity path is invalid")
			}
		}
		timeout := time.Duration(cfg.Timeout) * time.Second
		if timeout <= 0 || timeout > 60*time.Second {
			timeout = 15 * time.Second
		}
		paths.probeTimeout, paths.requestTimeout = timeout, timeout
		ctx, cancel := context.WithTimeout(context.Background(), timeout)
		defer cancel()
		paths.ProbeAll(ctx)
		activePath, reason, ok := paths.Select(time.Now())
		status := paths.Status()
		if !ok {
			status.WANOutage = true
		}
		return printJSON(map[string]any{"ok": ok, "active_path": activePath, "selection_reason": reason, "connectivity": status})
	case "status":
		status, err := store.status()
		if err != nil {
			return errors.New("cannot read GitHub provisioning state")
		}
		return printJSON(status)
	case "connect", "provision", "diagnose", "retry":
		if len(args) > 2 {
			return errors.New("a single account label is required")
		}
		label := ""
		if len(args) == 2 {
			label = strings.TrimSpace(args[1])
		}
		if label == "" && command != "connect" {
			return errors.New("an account label is required")
		}
		if label != "" && !labelPattern.MatchString(label) {
			return errors.New("invalid account label")
		}
		if command == "connect" && cfg.ClientID == "" {
			return errors.New("GitHub App client ID is required")
		}
		if command == "provision" || (command == "connect" && cfg.AutoProvision) {
			if err := p.validateConfig(); err != nil {
				return err
			}
		}
		kind := command
		if command == "retry" {
			old, err := store.job(label)
			if err != nil || old == nil {
				return errors.New("no provisioning job exists for this account")
			}
			kind = old.Kind
			if old.State == "reauthorization_required" && kind == "connect" {
				kind = "connect"
			}
		}
		force := command == "retry"
		job, err := store.enqueueWithConfig(label, kind, force, &cfg)
		if err != nil {
			return err
		}
		return printJSON(map[string]any{"ok": true, "job": safeJob(*job)})
	case "poll":
		if len(args) != 2 || !labelPattern.MatchString(args[1]) {
			return errors.New("poll requires a valid account label")
		}
		job, err := store.job(args[1])
		if err != nil || job == nil {
			return errors.New("no provisioning job exists for this account")
		}
		p.process(job)
		latest, err := store.job(args[1])
		if err != nil || latest == nil {
			return errors.New("cannot read provisioning job state")
		}
		return printJSON(safeJob(*latest))
	case "refresh":
		if len(args) != 2 || !labelPattern.MatchString(args[1]) {
			return errors.New("refresh requires a valid account label")
		}
		return p.refreshOne(args[1])
	case "disconnect":
		if len(args) != 2 || !labelPattern.MatchString(args[1]) {
			return errors.New("a valid account label is required")
		}
		label := args[1]
		if err := p.disconnect(label); err != nil {
			return err
		}
		return printJSON(map[string]any{"ok": true, "label": label, "removed": true, "remote_revoked": false})
	case "revoke":
		if len(args) != 2 || !labelPattern.MatchString(args[1]) {
			return errors.New("revoke requires a valid account label")
		}
		if err := p.revoke(args[1]); err != nil {
			return err
		}
		return printJSON(map[string]any{"ok": true, "label": args[1], "removed": true, "remote_revoked": true})
	case "once":
		if err := p.once(); err != nil {
			return errors.New("cannot read GitHub provisioning queue")
		}
		return printJSON(map[string]any{"ok": true})
	case "worker":
		ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer cancel()
		return p.loop(ctx)
	default:
		return errors.New("unknown GitHub command")
	}
}

func printJSON(value any) error {
	return json.NewEncoder(os.Stdout).Encode(value)
}

func (p *Provisioner) disconnect(label string) error {
	lock, err := p.Store.lock(label)
	if err != nil {
		return errors.New("another operation is running for this account")
	}
	defer unlock(lock)
	return p.disconnectLocked(label)
}

func (p *Provisioner) revoke(label string) error {
	if !labelPattern.MatchString(label) {
		return errors.New("invalid account label")
	}
	lock, err := p.Store.lock(label)
	if err != nil {
		return errors.New("another operation is running for this account")
	}
	defer unlock(lock)

	account, err := p.Store.account(label)
	if err != nil || account == nil {
		return errors.New("GitHub App account state is unavailable")
	}
	if account.Kind != "app" {
		return errors.New("remote GitHub App grant revocation is supported only for GitHub App accounts; use GitHub settings for other credentials")
	}
	clientID := account.ClientID
	if clientID == "" {
		clientID = p.Config.ClientID
	}
	if !clientIDPattern.MatchString(clientID) || p.Config.ClientID == "" || clientID != p.Config.ClientID {
		return errors.New("configured GitHub App client ID does not match the stored account; local credentials were retained")
	}
	if account.ID <= 0 {
		return errors.New("stored GitHub numeric account ID is missing; remote revocation was not attempted")
	}
	accounts, err := p.Store.accounts()
	if err != nil {
		return errors.New("cannot inspect local account identities; remote revocation was not attempted")
	}
	for _, other := range accounts {
		if other.Label == label || other.Kind != "app" || other.ID != account.ID {
			continue
		}
		otherClientID := other.ClientID
		if otherClientID == "" {
			otherClientID = p.Config.ClientID
		}
		if otherClientID == clientID {
			return errors.New("multiple local labels map to this GitHub App identity; reconcile duplicate labels before revocation")
		}
	}
	if p.Client == nil {
		return errors.New("GitHub API client is unavailable; local credentials were retained")
	}
	if err := p.validateDisconnectFiles(label); err != nil {
		return errors.New("local credential files are unsafe; remote revocation was not attempted")
	}

	secretPath := p.Config.ClientSecretFile
	if secretPath == "" {
		secretPath = "/etc/zirgozar/github-app-client-secret"
	}
	secretBytes, err := readPrivateFile(secretPath, 4096)
	if err != nil {
		return errors.New("GitHub App client secret file is missing or unsafe; local credentials were retained")
	}
	defer wipe(secretBytes)
	secret := string(secretBytes)
	// Permit one conventional final newline (including CRLF) without accepting
	// embedded whitespace or an accidental multi-line secret.
	secret = strings.TrimSuffix(secret, "\n")
	secret = strings.TrimSuffix(secret, "\r")
	if len(secret) < 8 || strings.ContainsAny(secret, " \t\r\n") {
		return errors.New("GitHub App client secret file has an invalid value; local credentials were retained")
	}
	// The token helper refreshes an expiring App token using the already
	// authorized refresh grant. No secret is placed in argv, UCI, or job state.
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(p.Config.Timeout)*time.Second)
	defer cancel()
	_, accessToken, failure := p.token(ctx, &ProvisionJob{Label: label})
	if failure != nil || accessToken == "" {
		code := "github_app_token_unavailable"
		if failure != nil {
			code = failure.Code
		}
		return fmt.Errorf("cannot obtain a current GitHub App token (%s); local credentials were retained", code)
	}
	if failure := p.Client.RevokeAppGrant(ctx, clientID, secret, accessToken); failure != nil {
		return fmt.Errorf("GitHub App grant revocation failed (%s); local credentials were retained", failure.Code)
	}
	// Only a confirmed HTTP 204 reaches local cleanup. Ambiguous transport or
	// API failures deliberately leave local state intact for safe recovery.
	if err := p.disconnectLocked(label); err != nil {
		return errors.New("GitHub confirmed remote revocation, but local credential cleanup failed; run the local disconnect operation after inspecting filesystem permissions")
	}
	return nil
}

func (p *Provisioner) validateDisconnectFiles(label string) error {
	paths := []string{
		filepath.Join(p.Store.Root, "accounts", label+".json"),
		filepath.Join(p.Config.TokenDir, label),
		p.Store.refreshJournalPath(label),
	}
	for _, path := range paths {
		if _, err := checkPrivateRemoval(path); err != nil {
			return err
		}
	}
	return nil
}

func (p *Provisioner) disconnectLocked(label string) error {
	job, err := p.Store.job(label)
	if err != nil {
		return errors.New("cannot read GitHub provisioning state")
	}
	if err := p.validateDisconnectFiles(label); err != nil {
		return errors.New("cannot safely remove stored account credentials")
	}
	paths := []string{
		filepath.Join(p.Store.Root, "accounts", label+".json"),
		filepath.Join(p.Config.TokenDir, label),
		p.Store.refreshJournalPath(label),
	}
	if job != nil {
		job.State, job.Stage, job.NextAt = "cancelled", "disconnected", 0
		job.DeviceSecret, job.UserCode, job.VerificationURL, job.DeviceClientID = "", "", "", ""
		job.PendingAccessToken, job.PendingRefreshToken, job.PendingExpiresAt, job.PendingRefreshExpiresAt = "", "", 0, 0
		job.IdentityVerified = false
		if err := p.Store.saveJob(job); err != nil {
			return errors.New("cannot save GitHub provisioning state")
		}
	}
	for _, path := range paths {
		if err := removePrivateFile(path); err != nil && !os.IsNotExist(err) {
			return errors.New("cannot safely remove stored account credentials")
		}
	}
	return nil
}

func (p *Provisioner) refreshAccounts() {
	accounts, err := p.Store.accounts()
	if err != nil {
		return
	}
	for _, account := range accounts {
		if account.Kind != "app" {
			continue
		}
		if !account.Reauthorize && account.ExpiresAt > time.Now().Unix()+300 {
			if _, err := os.Lstat(filepath.Join(p.Config.TokenDir, account.Label)); !os.IsNotExist(err) {
				continue
			}
		}
		lock, err := p.Store.lock(account.Label)
		if err != nil {
			continue
		}
		failure := &GitHubError{Code: "reauthorization_required", Operation: "oauth"}
		if !account.Reauthorize {
			ctx, cancel := context.WithTimeout(context.Background(), time.Duration(p.Config.Timeout)*time.Second)
			_, _, failure = p.token(ctx, &ProvisionJob{Label: account.Label})
			cancel()
		}
		if failure != nil && (failure.Code == "reauthorization_required" || failure.Code == "invalid_or_revoked_token") {
			job, err := p.Store.job(account.Label)
			if err == nil && job != nil && job.State != "cancelled" && job.State != "reauthorization_required" && job.Stage != "reconnect" && job.Stage != "authorize_on_github" && !(job.Kind == "connect" && (job.State == "queued" || job.State == "running")) {
				job.State, job.Stage, job.Error = "reauthorization_required", "reconnect", failure.Code
				_ = p.Store.saveJob(job)
			}
		}
		unlock(lock)
	}
}

func githubUsage() {
	fmt.Fprintln(os.Stderr, "       zgz-gt-crypto github status|connect [LABEL]|provision LABEL|diagnose LABEL|connectivity|retry LABEL|disconnect LABEL|revoke LABEL|poll LABEL|refresh LABEL|once|worker")
}
