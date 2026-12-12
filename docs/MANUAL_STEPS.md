# Manual steps and operator boundaries

This file records the only operator steps required by the current experimental PR. There is no supported production setup yet.

1. Review [docs/POLICY_RISK.md](POLICY_RISK.md) and the official provider terms before using any external runner, relay, or tunnel.
2. Do **not** set `ZERO_BILLING_ENFORCED=verified-free-allowance` to re-enable the removed long-lived GitHub-hosted workflow. That setting was never an automated quota meter, and the hosted tunnel workload is blocked by the policy gate.
3. The included GitHub Actions workflow is for project syntax/unit tests only. It does not provision an account, create a private repository, run cloudflared, or start a user tunnel.
4. Do not enter GitHub credentials into the sample agent or copy the broad OAuth scopes shown in the supplied recording. No Device Flow client is implemented here.
5. Before any future production implementation, an operator must select a compute/network provider that explicitly permits the intended workload and verify actual billing, acceptable-use rules, data handling, and service dependencies. If the requirement remains “no paid server and no provider-approved free execution environment,” the project must report that deployment is unavailable rather than bypass a provider limit.

No GitHub account, OAuth authorization, private repository, workflow run, or paid service was created by this PR update.
