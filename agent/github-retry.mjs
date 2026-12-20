// SPDX-License-Identifier: AGPL-3.0-or-later
// Retry only transient transport/API failures; never turn permission denials into account fallbacks.
export function isRateLimited(status, headers, message = '') {
    if (status === 429) return true;
    if (status !== 403) return false;
    if (headers?.has?.('retry-after') || headers?.get?.('x-ratelimit-remaining') === '0') return true;
    return /secondary rate limit|abuse detection|rate limit exceeded/i.test(String(message));
}

export function retryDelay(headers, attempt, secondaryLimit = false, now = Date.now(), random = Math.random) {
    if (!Number.isSafeInteger(attempt) || attempt < 0 || attempt > 16 || typeof now !== 'number' || !Number.isFinite(now) || typeof random !== 'function') {
        throw new Error('invalid retry backoff input');
    }
    const jitter = random();
    if (!Number.isFinite(jitter) || jitter < 0 || jitter >= 1) throw new Error('invalid retry jitter source');
    const exponential = 750 * (2 ** attempt) + Math.floor(jitter * 500);
    let providerDelay = null;
    if (headers) {
        if (headers.has('retry-after')) {
            const retryAfter = headers.get('retry-after') || '';
            const seconds = Number(retryAfter);
            const parsed = retryAfter.trim() !== '' && Number.isFinite(seconds) && seconds >= 0
                ? seconds * 1000
                : Date.parse(retryAfter) - now;
            if (!Number.isFinite(parsed) || parsed < 0) return Number.POSITIVE_INFINITY;
            providerDelay = parsed;
        }
        if (headers.get('x-ratelimit-remaining') === '0') {
            const resetText = headers.get('x-ratelimit-reset');
            const reset = Number(resetText);
            if (!resetText || !Number.isFinite(reset) || reset <= 0) return Number.POSITIVE_INFINITY;
            providerDelay = Math.max(providerDelay || 0, reset * 1000 - now);
        }
    }
    // Honor provider reset deadlines even when longer than a session's remaining lifetime;
    // the caller must stop instead of retrying early or switching accounts/providers.
    if (secondaryLimit) providerDelay = Math.max(providerDelay || 0, 60_000);
    if (providerDelay !== null) return Math.max(250, providerDelay);
    return Math.max(250, Math.min(5 * 60 * 1000, exponential));
}
