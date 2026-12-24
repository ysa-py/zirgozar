// SPDX-License-Identifier: AGPL-3.0-or-later
// GitHub OAuth Device Flow client with explicit owner consent, least-privilege
// scope checking, fail-closed parsing and redaction-safe audit logging.
//
// The flow never touches a token until GitHub itself reports the owner
// approved the code in a browser: this module only asks for a code, hands the
// operator the verification URI, and polls. Nothing here can grant access on
// the owner's behalf, and no token value is ever passed to the audit logger.

const DEVICE_CODE_ENDPOINT = "https://github.com/login/device/code";
const ACCESS_TOKEN_ENDPOINT = "https://github.com/login/oauth/access_token";
const GRANT_TYPE = "urn:ietf:params:oauth:grant-type:device_code";
const SLOW_DOWN_SECONDS = 5;
const MAX_POLLS = 200;

export const STAGE_CODES = Object.freeze({
  CONSENT_REQUIRED: "E_CONSENT_REQUIRED",
  CONSENT_DENIED: "E_CONSENT_DENIED",
  DEVICE_EXPIRED: "E_DEVICE_EXPIRED",
  POLL_EXPIRED: "E_POLL_EXPIRED",
  SCOPE_ESCALATION: "E_SCOPE_ESCALATION",
  MALFORMED: "E_MALFORMED",
  TRANSPORT: "E_TRANSPORT",
  REJECTED: "E_REJECTED",
});

export class DeviceFlowError extends Error {
  constructor(stage, detail) {
    super(`${stage}: ${detail}`);
    this.name = "DeviceFlowError";
    this.stage = stage;
    this.detail = detail;
  }
}

/** Token-shaped runs are redacted before any event reaches a sink. */
export function redact(text) {
  return String(text).replace(/[A-Za-z0-9_=-]{24,}/g, "<redacted>");
}

/**
 * Append one redacted JSON line to the audit sink. The sink receives events
 * only - callers pass scopes, stages and statuses, never credentials; the
 * redaction pass is the second line of defence if a detail ever carries a
 * token-shaped run.
 */
export function createAuditLogger({ write, now = Date.now }) {
  if (typeof write !== "function") {
    throw new DeviceFlowError(STAGE_CODES.MALFORMED, "audit sink is not writable");
  }
  return function audit(event, data = {}) {
    const record = { time: now(), event: redact(event) };
    for (const [key, value] of Object.entries(data)) {
      if (key === "access_token" || key === "device_code" || key === "refresh_token") {
        continue;
      }
      record[key] = typeof value === "string" ? redact(value) : value;
    }
    write(`${JSON.stringify(record)}\n`);
  };
}

function requireString(object, field, stage) {
  const value = object?.[field];
  if (typeof value !== "string" || value.length === 0) {
    throw new DeviceFlowError(stage, `missing ${field}`);
  }
  return value;
}

function parseJson(response, stage) {
  if (typeof response?.json !== "function") {
    throw new DeviceFlowError(stage, "response is not decodable");
  }
  return response.json().catch(() => {
    throw new DeviceFlowError(stage, "response is not JSON");
  });
}

/**
 * Ask GitHub for a device code. Consent is explicit: the caller must state
 * that the operator will approve the code in the browser, and the returned
 * user_code is only ever displayed - never submitted anywhere by this module.
 */
export async function startDeviceFlow({
  fetchImpl = globalThis.fetch,
  clientId,
  scopes,
  consentAcknowledged = false,
  endpoint = DEVICE_CODE_ENDPOINT,
  audit = () => {},
}) {
  if (consentAcknowledged !== true) {
    throw new DeviceFlowError(STAGE_CODES.CONSENT_REQUIRED,
      "the owner must approve the device code in a browser before polling may start");
  }
  if (typeof clientId !== "string" || clientId.length === 0) {
    throw new DeviceFlowError(STAGE_CODES.MALFORMED, "clientId is required");
  }
  if (!Array.isArray(scopes) || scopes.length === 0 || scopes.some((s) => typeof s !== "string" || !s)) {
    throw new DeviceFlowError(STAGE_CODES.MALFORMED, "a non-empty scope list is required");
  }
  let response;
  try {
    response = await fetchImpl(endpoint, {
      method: "POST",
      headers: {
        Accept: "application/json",
        "Content-Type": "application/x-www-form-urlencoded",
      },
      body: new URLSearchParams({ client_id: clientId, scope: scopes.join(" ") }).toString(),
    });
  } catch (error) {
    audit("device-flow.transport", { stage: STAGE_CODES.TRANSPORT });
    throw new DeviceFlowError(STAGE_CODES.TRANSPORT, redact(error?.message ?? error));
  }
  const body = await parseJson(response, STAGE_CODES.MALFORMED);
  if (typeof body?.error === "string" && body.error) {
    audit("device-flow.rejected", { status: response.status, error: body.error });
    throw new DeviceFlowError(STAGE_CODES.REJECTED, body.error);
  }
  const deviceCode = requireString(body, "device_code", STAGE_CODES.MALFORMED);
  const userCode = requireString(body, "user_code", STAGE_CODES.MALFORMED);
  const verificationUri = requireString(body, "verification_uri", STAGE_CODES.MALFORMED);
  const expiresIn = Number(body.expires_in);
  const interval = Number(body.interval);
  if (!Number.isFinite(expiresIn) || expiresIn <= 0 || !Number.isFinite(interval) || interval <= 0) {
    throw new DeviceFlowError(STAGE_CODES.MALFORMED, "invalid expiry or interval");
  }
  audit("device-flow.code-issued", { scopes: scopes.join(" "), expiresIn, interval });
  return { deviceCode, userCode, verificationUri, expiresIn, interval };
}

function scopeSet(scope) {
  return new Set(String(scope).split(/[\s,]+/).filter(Boolean));
}

function scopesWithin(requested, granted) {
  const want = scopeSet(requested);
  const have = scopeSet(granted);
  for (const scope of want) {
    if (!have.has(scope)) return false;
  }
  // Granting more than was asked for is an escalation, not a bonus.
  for (const scope of have) {
    if (!want.has(scope)) return false;
  }
  return true;
}

/**
 * Poll until the owner approves, the device code expires, or GitHub rejects
 * the poll. Every failure is a stage code; success is the only path that
 * returns a token, and only after the granted scope matches the request
 * exactly - an escalated grant fails closed.
 */
export async function pollForToken({
  fetchImpl = globalThis.fetch,
  clientId,
  deviceCode,
  requestedScopes,
  interval,
  sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms)),
  endpoint = ACCESS_TOKEN_ENDPOINT,
  audit = () => {},
  maxPolls = MAX_POLLS,
}) {
  if (typeof clientId !== "string" || typeof deviceCode !== "string" || !deviceCode) {
    throw new DeviceFlowError(STAGE_CODES.MALFORMED, "clientId and deviceCode are required");
  }
  if (!Array.isArray(requestedScopes) || requestedScopes.length === 0) {
    throw new DeviceFlowError(STAGE_CODES.MALFORMED, "requested scopes are required");
  }
  let waitMs = Math.max(1, Number(interval) || 5) * 1000;
  const requested = requestedScopes.join(" ");
  for (let poll = 0; poll < maxPolls; poll += 1) {
    await sleep(waitMs);
    let response;
    try {
      response = await fetchImpl(endpoint, {
        method: "POST",
        headers: {
          Accept: "application/json",
          "Content-Type": "application/x-www-form-urlencoded",
        },
        body: new URLSearchParams({
          client_id: clientId,
          device_code: deviceCode,
          grant_type: GRANT_TYPE,
        }).toString(),
      });
    } catch (error) {
      audit("device-flow.transport", { stage: STAGE_CODES.TRANSPORT, poll });
      throw new DeviceFlowError(STAGE_CODES.TRANSPORT, redact(error?.message ?? error));
    }
    const body = await parseJson(response, STAGE_CODES.MALFORMED);
    switch (body?.error) {
      case undefined:
        break;
      case "authorization_pending":
        audit("device-flow.pending", { poll });
        continue;
      case "slow_down":
        waitMs += SLOW_DOWN_SECONDS * 1000;
        audit("device-flow.slow-down", { poll, waitMs });
        continue;
      case "access_denied":
        audit("device-flow.denied", { poll });
        throw new DeviceFlowError(STAGE_CODES.CONSENT_DENIED, "the owner declined the request");
      case "expired_token":
        audit("device-flow.expired", { poll });
        throw new DeviceFlowError(STAGE_CODES.DEVICE_EXPIRED, "the device code expired");
      default:
        audit("device-flow.rejected", { poll, error: String(body.error) });
        throw new DeviceFlowError(STAGE_CODES.REJECTED, String(body.error));
    }
    const accessToken = requireString(body, "access_token", STAGE_CODES.MALFORMED);
    const granted = requireString(body, "scope", STAGE_CODES.MALFORMED);
    if (!scopesWithin(requested, granted)) {
      audit("device-flow.scope-escalation", { requested, granted });
      throw new DeviceFlowError(STAGE_CODES.SCOPE_ESCALATION,
        `granted scope "${granted}" does not match the requested "${requested}"`);
    }
    audit("device-flow.approved", { scopes: granted, poll });
    return {
      accessToken,
      scope: granted,
      tokenType: typeof body.token_type === "string" ? body.token_type : "bearer",
      expiresIn: Number.isFinite(Number(body.expires_in)) ? Number(body.expires_in) : null,
    };
  }
  audit("device-flow.poll-exhausted", { maxPolls });
  throw new DeviceFlowError(STAGE_CODES.POLL_EXPIRED, "polling budget exhausted");
}
