// SPDX-License-Identifier: AGPL-3.0-or-later
// Small HTTP boundary for authenticated runner-control commands; separated for real socket tests.
import { verifyCommand } from './command-auth.mjs';
import { parseStrictJson } from './strict-json.mjs';

const MAX_BODY_BYTES = 4096;
const ALLOWED_ROUTES = new Set(['/x', '/x/stop']);

function reply(res, code, payload = null, headers = {}) {
    const body = payload == null ? '' : JSON.stringify(payload);
    res.writeHead(code, {
        ...(payload == null ? {} : { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body) }),
        'Cache-Control': 'no-store',
        ...headers,
    });
    res.end(body);
}

function rejectAndClose(req, res, code) {
    if (res.headersSent) { req.destroy(); return; }
    res.once('finish', () => req.destroy());
    reply(res, code, null, { Connection: 'close' });
}

/**
 * Create a POST-only handler. `acceptRequest` must durably reserve a replay ID before returning
 * accepted; `execute` performs one bounded action; `sealResponse` must encrypt the response for
 * the session client. All other routes/methods fail closed.
 */
export function createCommandHandler({ commandKey, acceptRequest, execute, sealResponse, now = Date.now, bodyTimeoutMs = 15_000 } = {}) {
    if (typeof acceptRequest !== 'function' || typeof execute !== 'function' || typeof sealResponse !== 'function' || typeof now !== 'function' ||
        !Number.isSafeInteger(bodyTimeoutMs) || bodyTimeoutMs < 100 || bodyTimeoutMs > 60_000) {
        throw new Error('command server dependencies are required');
    }
    let requestTimes = [];
    const handleCommand = async function handleCommand(req, res) {
        let url;
        try { url = new URL(req.url || '/', 'http://status'); }
        catch { reply(res, 400); return; }
        if (req.method !== 'POST' || !ALLOWED_ROUTES.has(url.pathname) || url.search || url.hash) { reply(res, 404); return; }
        if (Number(req.headers['content-length'] || 0) > MAX_BODY_BYTES) { rejectAndClose(req, res, 413); return; }

        const instant = now();
        let raw = Buffer.alloc(0);
        let bodyTimer;
        try {
            bodyTimer = setTimeout(() => rejectAndClose(req, res, 408), bodyTimeoutMs);
            bodyTimer.unref?.();
            const chunks = [];
            for await (const chunk of req) {
                chunks.push(chunk);
                raw = Buffer.concat(chunks);
                if (raw.length > MAX_BODY_BYTES) { clearTimeout(bodyTimer); bodyTimer = null; rejectAndClose(req, res, 413); return; }
            }
            clearTimeout(bodyTimer); bodyTimer = null;
            const requestId = String(req.headers['x-gt-request-id'] || '');
            const expiryHeader = String(req.headers['x-gt-expires'] || '');
            const expiresAt = /^(0|[1-9][0-9]{0,15})$/.test(expiryHeader) ? Number(expiryHeader) : NaN;
            const auth = verifyCommand(commandKey, {
                method: req.method, pathname: url.pathname, requestId, expiresAt,
                body: raw, signature: String(req.headers['x-gt-auth'] || ''), now: instant,
            });
            if (!auth.ok) { reply(res, 401); return; }

            // Count every authenticated attempt, including cached replays and malformed commands;
            // otherwise a client holding the key can bypass the intended pressure limit by replaying.
            requestTimes = requestTimes.filter((time) => time > instant - 60_000);
            if (requestTimes.length >= 20) { reply(res, 429, null, { 'Retry-After': '60' }); return; }
            requestTimes.push(instant);

            const command = parseStrictJson(raw);
            if (!command || typeof command !== 'object' || Array.isArray(command)) { reply(res, 400); return; }
            if (url.pathname === '/x') {
                if (Object.keys(command).some((key) => !['cc', 'provider'].includes(key)) ||
                    typeof command.cc !== 'string' || !/^[A-Za-z]{2}$/.test(command.cc) ||
                    (Object.hasOwn(command, 'provider') && typeof command.provider !== 'string') ||
                    (command.provider != null && !['', 'psiphon', 'vpngate'].includes(command.provider))) {
                    reply(res, 400); return;
                }
            } else if (Object.keys(command).some((key) => key !== 'id') ||
                typeof command.id !== 'string' || !/^x[1-6]$/.test(command.id)) { reply(res, 400); return; }

            let accepted;
            try { accepted = acceptRequest(requestId, expiresAt, auth.digest, instant); }
            catch { reply(res, 503); return; }
            if (!accepted?.ok) { reply(res, accepted?.replay ? 409 : 400); return; }
            if (accepted.replay) {
                if (!accepted.response) { reply(res, 409); return; }
                try { reply(res, accepted.response.code, sealResponse(accepted.response.extra, instant)); }
                catch { reply(res, 500); }
                return;
            }

            let response;
            try {
                const extra = await execute(url.pathname, command);
                response = { code: 200, extra: extra || {} };
            } catch (error) {
                const status = Number.isInteger(error?.status) && error.status >= 400 && error.status <= 599 ? error.status : 500;
                response = { code: status, extra: { askError: String(error?.message || error).slice(0, 160) } };
            }
            try { accepted.save(response); }
            catch { reply(res, 503); return; }
            try { reply(res, response.code, sealResponse(response.extra, instant)); }
            catch { reply(res, 500); }
        } catch {
            if (bodyTimer) clearTimeout(bodyTimer);
            if (!res.headersSent) reply(res, 400);
        }
    };
    handleCommand.close = () => { if (typeof acceptRequest.close === 'function') acceptRequest.close(); };
    return handleCommand;
}
