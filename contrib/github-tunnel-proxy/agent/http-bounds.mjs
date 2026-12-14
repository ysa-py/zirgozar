// SPDX-License-Identifier: AGPL-3.0-or-later
// Bounded streaming reads for HTTP responses; never trust Content-Length alone.
export async function readBoundedResponse(response, maxBytes, label = 'HTTP response') {
    if (!Number.isSafeInteger(maxBytes) || maxBytes < 0 || !response) {
        throw new Error('invalid bounded response input');
    }
    const announced = Number(response.headers?.get?.('content-length'));
    if (Number.isFinite(announced) && announced > maxBytes) {
        try { await response.body?.cancel(); } catch {}
        throw new Error(`${label} exceeds size limit`);
    }
    if (!response.body) return Buffer.alloc(0);

    const reader = response.body.getReader();
    const chunks = [];
    let total = 0;
    try {
        for (;;) {
            const { done, value } = await reader.read();
            if (done) break;
            const chunk = Buffer.from(value);
            total += chunk.length;
            if (total > maxBytes) {
                try { await reader.cancel(); } catch {}
                throw new Error(`${label} exceeds size limit`);
            }
            chunks.push(chunk);
        }
    } finally {
        try { reader.releaseLock(); } catch {}
    }
    return Buffer.concat(chunks, total);
}

export async function cancelResponseBody(response) {
    try { await response?.body?.cancel(); } catch {}
}
