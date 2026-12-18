// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/rand"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const userAgent = "zirgozar-gt-provision/1"

type apiError struct {
	Status  int
	Code    string
	Message string
}

func (e *apiError) Error() string {
	return e.Message
}

// apiClient talks to the GitHub REST API with bounded retries. It never logs
// or stores the bearer token.
type apiClient struct {
	base      string
	token     string
	label     string
	http      *http.Client
	paths     *pathManager
	pathsErr  error
	attempts  int
	maxTries  int
	retryBase time.Duration
	onRetry   func(attempt int, reason string)
}

func newAPIClient(base, token, label string) *apiClient {
	paths, pathErr := pathManagerFromEnv()
	return &apiClient{
		base:      strings.TrimRight(base, "/"),
		token:     token,
		label:     label,
		http:      &http.Client{Timeout: 20 * time.Second},
		paths:     paths,
		pathsErr:  pathErr,
		maxTries:  3,
		retryBase: time.Second,
	}
}

type ghErrorBody struct {
	Message string `json:"message"`
}

func classifyTransport(err error) (string, string) {
	text := strings.ToLower(err.Error())
	switch {
	case strings.Contains(text, "no such host"), strings.Contains(text, "server misbehaving"):
		return "network_dns", "DNS resolution for the GitHub endpoint failed"
	case strings.Contains(text, "certificate"), strings.Contains(text, "x509"), strings.Contains(text, "tls"):
		return "network_tls", "TLS negotiation with the GitHub endpoint failed"
	case strings.Contains(text, "timeout"), strings.Contains(text, "deadline exceeded"):
		return "network_timeout", "the GitHub endpoint did not answer in time"
	default:
		return "network_tcp", "the GitHub endpoint could not be reached"
	}
}

func (c *apiClient) do(method, path string, body any, idempotent bool) (int, []byte, http.Header, error) {
	if c.pathsErr != nil {
		return 0, nil, nil, &apiError{Code: "connectivity_config_invalid", Message: c.pathsErr.Error()}
	}
	var encoded []byte
	if body != nil {
		var err error
		encoded, err = json.Marshal(body)
		if err != nil {
			return 0, nil, nil, &apiError{Code: "request_encode_failed", Message: "cannot encode the request body"}
		}
	}
	tries := 1
	if idempotent || method == http.MethodGet {
		tries = c.maxTries
	}
	var lastErr error
	var lastStatus int
	var lastBody []byte
	var lastHeader http.Header
	for attempt := 1; attempt <= tries; attempt++ {
		c.attempts++
		reqURL := c.base + path
		var reader io.Reader
		if encoded != nil {
			reader = bytes.NewReader(encoded)
		}
		req, err := http.NewRequest(method, reqURL, reader)
		if err != nil {
			return 0, nil, nil, &apiError{Code: "request_build_failed", Message: "cannot build the request"}
		}
		req.Header.Set("Accept", "application/vnd.github+json")
		req.Header.Set("X-GitHub-Api-Version", "2022-11-28")
		req.Header.Set("User-Agent", userAgent)
		req.Header.Set("Authorization", "Bearer "+c.token)
		if encoded != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		client := c.http
		pathName := ""
		if c.paths != nil {
			pc, pname, _, perr := c.paths.SelectClient(time.Now())
			if perr != nil {
				lastErr = perr
				if attempt < tries && c.onRetry != nil {
					c.onRetry(attempt, "network_all_paths_failed")
				}
				if attempt < tries {
					time.Sleep(c.backoff(attempt, ""))
					continue
				}
				return 0, nil, nil, lastErr
			}
			client = pc
			pathName = pname
		}
		started := time.Now()
		resp, err := client.Do(req)
		elapsed := time.Since(started)
		if err != nil {
			if c.paths != nil {
				c.paths.Record(pathName, err, elapsed, 0)
			}
			code, msg := classifyTransport(err)
			lastErr = &apiError{Code: code, Message: msg + " (" + method + " " + path + ")"}
			if attempt < tries && c.onRetry != nil {
				c.onRetry(attempt, code)
			}
			if attempt < tries {
				time.Sleep(c.backoff(attempt, ""))
				continue
			}
			return 0, nil, nil, lastErr
		}
		data, readErr := io.ReadAll(io.LimitReader(resp.Body, 4*1024*1024))
		_ = resp.Body.Close()
		if readErr != nil {
			if c.paths != nil {
				c.paths.Record(pathName, readErr, elapsed, 0)
			}
			return 0, nil, nil, &apiError{Code: "network_tcp", Message: "the GitHub response was cut short"}
		}
		if c.paths != nil {
			c.paths.Record(pathName, nil, elapsed, resp.StatusCode)
		}
		lastStatus, lastBody, lastHeader = resp.StatusCode, data, resp.Header
		if resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode >= 500 {
			if resp.StatusCode == http.StatusTooManyRequests {
				lastErr = &apiError{Status: resp.StatusCode, Code: "github_rate_limited", Message: "GitHub API rate limit reached; retry later"}
			} else {
				lastErr = &apiError{Status: resp.StatusCode, Code: "github_unavailable", Message: fmt.Sprintf("GitHub API answered %d", resp.StatusCode)}
			}
			if attempt < tries {
				if c.onRetry != nil {
					c.onRetry(attempt, lastErr.(*apiError).Code)
				}
				time.Sleep(c.backoff(attempt, resp.Header.Get("Retry-After")))
				continue
			}
			return lastStatus, lastBody, lastHeader, lastErr
		}
		return lastStatus, lastBody, lastHeader, nil
	}
	if lastErr == nil {
		lastErr = &apiError{Status: lastStatus, Code: "network_tcp", Message: "the GitHub request failed"}
	}
	return lastStatus, lastBody, lastHeader, lastErr
}

func (c *apiClient) backoff(attempt int, retryAfter string) time.Duration {
	base := c.retryBase
	if base <= 0 {
		base = time.Millisecond
	}
	if secs, err := strconv.Atoi(strings.TrimSpace(retryAfter)); err == nil && secs > 0 {
		if secs > 30 {
			secs = 30
		}
		return time.Duration(secs) * time.Second
	}
	delay := base << (attempt - 1)
	// Deterministic-enough small jitter so retries from many routers do not
	// align; bounded to 20% of the delay.
	jitter := time.Duration(rand.Int63n(int64(delay/5) + 1))
	return delay + jitter
}

func decodeMessage(body []byte) string {
	var parsed ghErrorBody
	if json.Unmarshal(body, &parsed) == nil && strings.TrimSpace(parsed.Message) != "" {
		return parsed.Message
	}
	text := strings.TrimSpace(string(body))
	if len(text) > 200 {
		text = text[:200]
	}
	if text == "" {
		text = "empty response"
	}
	return text
}

// permissionPreflight names the endpoint-specific permission and corrective
// action for a step. GitHub App permissions come from the App registration and
// the user's existing access; OAuth/PAT scopes are not used for GitHub Apps.
type permissionRequirement struct {
	Operation             string `json:"operation"`
	Endpoint              string `json:"endpoint"`
	RequiredPermission    string `json:"required_permission"`
	AlternativePermission string `json:"alternative_permission,omitempty"`
	MetadataPermission    string `json:"metadata_permission,omitempty"`
	Granted               string `json:"granted"`
	CorrectiveAction      string `json:"corrective_action"`
	SafeRetry             bool   `json:"safe_retry"`
}

func permissionPreflight(step, provider string) permissionRequirement {
	p := permissionRequirement{Operation: step, Granted: "denied_or_not_granted"}
	switch step {
	case "identity":
		p.Endpoint = "GET /user"
		p.RequiredPermission = "Metadata: read"
		p.CorrectiveAction = "Grant Metadata read on the GitHub App and authorize the account; retry is safe."
		p.SafeRetry = true
	case "repository":
		// POST /user/repos accepts either permission for a GitHub App user
		// token. Prefer the narrower Repository creation permission and keep
		// Administration as an explicit alternative; never demand both.
		p.Endpoint = "POST /user/repos; GET /repos/{owner}/{repo}"
		p.RequiredPermission = "Repository creation: write (POST /user/repos)"
		p.AlternativePermission = "Administration: write (POST /user/repos)"
		p.MetadataPermission = "Metadata: read (GET /repos/{owner}/{repo})"
		p.CorrectiveAction = "Grant Repository creation: write on the GitHub App (Administration: write is the accepted alternative), keep Metadata: read, then retry; repository creation reconciles existing state first."
		p.SafeRetry = true
	case "contents":
		p.Endpoint = "PUT /repos/{owner}/{repo}/contents/{path}"
		p.RequiredPermission = "Contents: write and Workflows: write (workflow file)"
		p.CorrectiveAction = "Grant Contents write and Workflows write on the GitHub App; file deployment is idempotent."
		p.SafeRetry = true
	case "secret":
		p.Endpoint = "GET /repos/{owner}/{repo}/actions/secrets/public-key; PUT .../secrets/GT_TOKENS_JSON"
		p.RequiredPermission = "Secrets: write (Actions secrets)"
		p.CorrectiveAction = "Grant Secrets write on the GitHub App; the secret PUT is not blindly replayed (check sync marker first)."
		p.SafeRetry = false
	case "variable":
		p.Endpoint = "POST/PATCH /repos/{owner}/{repo}/actions/variables"
		p.RequiredPermission = "Variables: write (Actions variables)"
		p.CorrectiveAction = "Grant Variables write on the GitHub App; the variable update is idempotent."
		p.SafeRetry = true
	case "workflow":
		p.Endpoint = "GET /repos/{owner}/{repo}/actions/workflows"
		p.RequiredPermission = "Actions: read (list workflows)"
		p.CorrectiveAction = "Grant Actions read on the GitHub App and ensure the workflow is active."
		p.SafeRetry = true
	case "verification":
		p.Endpoint = "POST .../actions/workflows/{id}/dispatches; GET .../runs"
		p.RequiredPermission = "Actions: write (workflow dispatch) and Actions: read (run status)"
		p.CorrectiveAction = "Grant Actions write on the GitHub App; do not redispatch until the prior run ID is reconciled."
		p.SafeRetry = false
	default:
		p.RequiredPermission = step
		p.CorrectiveAction = "Check the GitHub App registration and repository permissions."
		p.SafeRetry = false
	}
	if provider == AuthProviderGitHubApp {
		p.RequiredPermission = "GitHub App permission: " + p.RequiredPermission
	}
	return p
}

// permissionScope maps a failed step to the stable error-code suffix used by
// existing tests and status values. The human-readable endpoint permission is
// carried by permissionPreflight.
func permissionScope(step string) string {
	switch step {
	case "identity":
		return "metadata"
	case "repository":
		return "repository_creation"
	case "contents":
		return "contents_or_workflows"
	case "secret":
		return "secrets"
	case "variable":
		return "variables"
	case "workflow", "verification":
		return "actions"
	default:
		return step
	}
}

func apiFailure(step string, status int, body []byte) *apiError {
	msg := oneLine(redact(decodeMessage(body), ""))
	lower := strings.ToLower(msg)
	base := &apiError{Status: status}
	switch {
	case status == http.StatusUnauthorized:
		base.Code = "invalid_token"
		base.Message = "GitHub rejected the token (invalid, expired or revoked); reauthorization required"
	case status == http.StatusForbidden && (strings.Contains(lower, "rate limit") || strings.Contains(lower, "secondary rate")):
		base.Code = "github_rate_limited"
		base.Message = "GitHub API rate limit reached: " + msg
	case status == http.StatusForbidden || status == http.StatusNotFound:
		if strings.Contains(lower, "saml") || strings.Contains(lower, "sso") {
			base.Code = "saml_sso_required"
			base.Message = "the account owner must authorize the token for this organization (SAML SSO): " + msg
		} else if strings.Contains(lower, "organization") && strings.Contains(lower, "policy") {
			base.Code = "organization_restricted"
			base.Message = "the organization policy blocks this operation: " + msg
		} else {
			p := permissionPreflight(step, "")
			base.Code = "missing_permission_" + permissionScope(step)
			alternative := ""
			if p.AlternativePermission != "" {
				alternative = " or " + p.AlternativePermission
			}
			base.Message = fmt.Sprintf("GitHub refused the %s operation (needs %s%s): %s. %s", step, p.RequiredPermission, alternative, msg, p.CorrectiveAction)
		}
	default:
		base.Code = "github_api_error"
		base.Message = fmt.Sprintf("GitHub answered %d during %s: %s", status, step, msg)
	}
	return base
}

func apiErrorCode(err error) (string, string) {
	var ae *apiError
	if errors.As(err, &ae) {
		if ae.Message == "" && ae.Code == "" {
			return "github_api_error", "GitHub request failed"
		}
		if ae.Message == "" {
			return ae.Code, ae.Code
		}
		return ae.Code, ae.Message
	}
	code, msg := classifyTransport(err)
	return code, msg
}

func formRequest(client *http.Client, endpoint string, values url.Values) (int, []byte, error) {
	req, err := http.NewRequest(http.MethodPost, endpoint, strings.NewReader(values.Encode()))
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("User-Agent", userAgent)
	resp, err := client.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, 1024*1024))
	if err != nil {
		return resp.StatusCode, nil, err
	}
	return resp.StatusCode, data, nil
}
