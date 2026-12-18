// SPDX-License-Identifier: AGPL-3.0-or-later
//
// zgz-gt-provision - OpenWrt GitHub Tunnel account onboarding helper.
//
// It implements the official GitHub App device flow (no App private key or
// client secret is stored on the router; legacy OAuth App flow is explicit)
// and idempotent repository provisioning through the
// GitHub REST API: only the minimal control-plane files are deployed, the
// account token is sealed for the Actions secrets API, and a safe dry-run
// workflow verification is performed. It never prints, logs or returns a token.
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"time"
)

func usage() {
	fmt.Fprintln(os.Stderr, "usage: zgz-gt-provision <provision|device-start|device-poll|refresh|connectivity|version> [flags]")
	os.Exit(2)
}

func printJSON(v any) {
	raw, err := json.Marshal(v)
	if err != nil {
		fmt.Fprintln(os.Stderr, "zgz-gt-provision: cannot encode output")
		os.Exit(2)
	}
	fmt.Println(string(raw))
}

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	switch os.Args[1] {
	case "version":
		fmt.Println("zgz-gt-provision 1")
	case "provision":
		fs := flag.NewFlagSet("provision", flag.ExitOnError)
		var opts provisionOptions
		fs.StringVar(&opts.Label, "label", "", "account label")
		fs.StringVar(&opts.TokenFile, "token-file", "", "path to the mode-0600 token file")
		fs.StringVar(&opts.Repo, "repo", "gh-tunnel", "target repository name")
		fs.StringVar(&opts.Branch, "branch", "", "target branch (empty follows the repository default)")
		fs.StringVar(&opts.Visibility, "visibility", "private", "target repository visibility: private (default) or public")
		fs.StringVar(&opts.Workflow, "workflow", "", "local workflow file to deploy")
		fs.StringVar(&opts.Rotator, "rotator", "", "local rotator helper to deploy")
		fs.StringVar(&opts.StateDir, "state-dir", "/etc/zirgozar/gt-provision", "persistent state directory")
		fs.StringVar(&opts.StateFile, "state-file", "", "override the provisioning state file")
		fs.StringVar(&opts.APIBase, "api-base", "https://api.github.com", "GitHub REST API base URL")
		fs.BoolVar(&opts.EnableRotation, "enable-rotation", false, "set GT_ROTATE_ENABLED=true after deployment")
		fs.BoolVar(&opts.VerifyRun, "verify-run", true, "dispatch and read a safe dry-run verification")
		verifySeconds := fs.Int("verify-timeout", 90, "seconds to wait for the verification run")
		_ = fs.Parse(os.Args[2:])
		opts.VerifyTimeout = time.Duration(*verifySeconds) * time.Second
		st, err := runProvision(opts)
		printJSON(st)
		if err != nil {
			os.Exit(4)
		}
	case "device-start":
		fs := flag.NewFlagSet("device-start", flag.ExitOnError)
		var opts deviceStartOptions
		fs.StringVar(&opts.Label, "label", "", "account label")
		fs.StringVar(&opts.ClientID, "client-id", "", "GitHub App client ID (or legacy OAuth App client ID); public identifier")
		fs.StringVar(&opts.Provider, "provider", AuthProviderGitHubApp, "auth model: github_app_device_flow (default) or legacy_oauth_app")
		fs.StringVar(&opts.StateDir, "state-dir", "/etc/zirgozar/gt-provision", "persistent state directory")
		fs.StringVar(&opts.GitHubURL, "github-base", "https://github.com", "GitHub web/device-flow base URL")
		fs.StringVar(&opts.APIBase, "api-base", "https://api.github.com", "GitHub REST API base URL")
		fs.StringVar(&opts.TokenDir, "token-dir", "/etc/zirgozar/gt-tokens", "token directory")
		fs.StringVar(&opts.Repo, "repo", "gh-tunnel", "target repository name")
		fs.StringVar(&opts.Branch, "branch", "", "target branch")
		fs.StringVar(&opts.Visibility, "visibility", "private", "target repository visibility: private (default) or public")
		fs.StringVar(&opts.Workflow, "workflow", "", "local workflow file to deploy")
		fs.StringVar(&opts.Rotator, "rotator", "", "local rotator helper to deploy")
		fs.BoolVar(&opts.Enable, "enable-rotation", false, "set GT_ROTATE_ENABLED=true after deployment")
		fs.BoolVar(&opts.VerifyRun, "verify-run", true, "dispatch and read a safe dry-run verification")
		_ = fs.Parse(os.Args[2:])
		st, err := runDeviceStart(opts)
		if st != nil {
			printJSON(st)
		}
		if err != nil {
			os.Exit(4)
		}
	case "device-poll":
		fs := flag.NewFlagSet("device-poll", flag.ExitOnError)
		var opts devicePollOptions
		fs.StringVar(&opts.StateDir, "state-dir", "/etc/zirgozar/gt-provision", "persistent state directory")
		fs.StringVar(&opts.Label, "label", "", "account label")
		maxWait := fs.Int("max-wait", 0, "test hook: stop waiting after this many seconds (0 = until expiry)")
		_ = fs.Parse(os.Args[2:])
		if *maxWait > 0 {
			opts.MaxWait = time.Duration(*maxWait) * time.Second
		}
		st, err := runDevicePoll(opts)
		if st != nil {
			printJSON(st)
		}
		if err != nil {
			os.Exit(4)
		}
	case "connectivity":
		paths, err := pathManagerFromEnv()
		if err != nil {
			fmt.Fprintln(os.Stderr, "zgz-gt-provision: invalid GT_PATHS_JSON configuration")
			os.Exit(4)
		}
		if paths == nil {
			fmt.Fprintln(os.Stderr, "zgz-gt-provision: GT_PATHS_JSON is not configured")
			os.Exit(4)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
		paths.ProbeAll(ctx)
		cancel()
		printJSON(paths.Status())
	case "refresh":
		fs := flag.NewFlagSet("refresh", flag.ExitOnError)
		var opts tokenRefreshOptions
		fs.StringVar(&opts.Label, "label", "", "account label")
		fs.StringVar(&opts.StateDir, "state-dir", "/etc/zirgozar/gt-provision", "persistent state directory")
		fs.StringVar(&opts.TokenDir, "token-dir", "/etc/zirgozar/gt-tokens", "token directory")
		fs.StringVar(&opts.APIBase, "api-base", "https://api.github.com", "GitHub REST API base URL")
		fs.StringVar(&opts.ClientID, "client-id", "", "GitHub App/OAuth App public client ID (optional if stored with the token pair)")
		fs.StringVar(&opts.TokenURL, "token-url", "", "OAuth token endpoint override")
		fs.BoolVar(&opts.Force, "force", false, "refresh even if the access token is not near expiry")
		fs.BoolVar(&opts.UpdateSecret, "update-secret", false, "update GT_TOKENS_JSON in the provisioned repository after refresh")
		skew := fs.Int64("skew-seconds", 300, "refresh this many seconds before access-token expiry")
		_ = fs.Parse(os.Args[2:])
		opts.SkewSecs = *skew
		st, err := runTokenRefresh(opts)
		if st != nil {
			printJSON(st)
		}
		if err != nil {
			os.Exit(4)
		}
	default:
		usage()
	}
}
