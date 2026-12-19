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
		return errors.New("github requires status, connect, provision, diagnose, connectivity, retry, disconnect, poll, refresh, once or worker")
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
		return printJSON(map[string]any{"ok": true, "label": label, "removed": true})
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
	job, err := p.Store.job(label)
	if err != nil {
		return errors.New("cannot read GitHub provisioning state")
	}
	paths := []string{filepath.Join(p.Store.Root, "accounts", label+".json"), filepath.Join(p.Config.TokenDir, label)}
	for _, path := range paths {
		if _, err := checkPrivateRemoval(path); err != nil {
			return errors.New("cannot safely remove stored account credentials")
		}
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
	fmt.Fprintln(os.Stderr, "       zgz-gt-crypto github status|connect [LABEL]|provision LABEL|diagnose LABEL|connectivity|retry LABEL|disconnect LABEL|poll LABEL|refresh LABEL|once|worker")
}
