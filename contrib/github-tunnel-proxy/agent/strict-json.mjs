// SPDX-License-Identifier: AGPL-3.0-or-later
// Minimal strict JSON boundary: valid UTF-8, scalar Unicode, no duplicate keys, bounded depth.
const MAX_DEPTH = 64;
const JSON_WS = /[ \t\r\n]/;

function validateText(text, maxDepth) {
    let offset = 0;
    const whitespace = () => { while (offset < text.length && JSON_WS.test(text[offset])) offset++; };
    const string = () => {
        const start = offset;
        if (text[offset++] !== '"') throw new Error('invalid JSON string');
        while (offset < text.length) {
            const char = text[offset++];
            if (char === '"') {
                const decoded = JSON.parse(text.slice(start, offset));
                for (let i = 0; i < decoded.length; i++) {
                    const unit = decoded.charCodeAt(i);
                    if (unit >= 0xd800 && unit <= 0xdbff) {
                        const low = decoded.charCodeAt(++i);
                        if (!(low >= 0xdc00 && low <= 0xdfff)) throw new Error('unpaired Unicode surrogate');
                    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
                        throw new Error('unpaired Unicode surrogate');
                    }
                }
                return decoded;
            }
            if (char === '\\') offset++;
            else if (char.charCodeAt(0) < 0x20) throw new Error('invalid JSON string');
        }
        throw new Error('unterminated JSON string');
    };
    const value = (depth) => {
        whitespace();
        if (text[offset] === '{') {
            if (depth >= maxDepth) throw new Error('JSON nesting exceeds limit');
            offset++;
            whitespace();
            const keys = new Set();
            if (text[offset] === '}') { offset++; return; }
            while (offset < text.length) {
                whitespace();
                const key = string();
                if (keys.has(key)) throw new Error('duplicate JSON object key');
                keys.add(key);
                whitespace();
                if (text[offset++] !== ':') throw new Error('invalid JSON object');
                value(depth + 1);
                whitespace();
                if (text[offset] === '}') { offset++; return; }
                if (text[offset++] !== ',') throw new Error('invalid JSON object');
            }
            throw new Error('unterminated JSON object');
        }
        if (text[offset] === '[') {
            if (depth >= maxDepth) throw new Error('JSON nesting exceeds limit');
            offset++;
            whitespace();
            if (text[offset] === ']') { offset++; return; }
            while (offset < text.length) {
                value(depth + 1);
                whitespace();
                if (text[offset] === ']') { offset++; return; }
                if (text[offset++] !== ',') throw new Error('invalid JSON array');
            }
            throw new Error('unterminated JSON array');
        }
        if (text[offset] === '"') { string(); return; }
        const start = offset;
        while (offset < text.length && !/[\s,}\]]/.test(text[offset])) offset++;
        if (offset === start) throw new Error('invalid JSON value');
    };

    whitespace();
    value(0);
    whitespace();
    if (offset !== text.length) throw new Error('trailing JSON data');
}

export function parseStrictJson(bytes, { maxDepth = MAX_DEPTH } = {}) {
    if (!Number.isSafeInteger(maxDepth) || maxDepth < 1 || maxDepth > MAX_DEPTH) {
        throw new Error('invalid JSON depth limit');
    }
    const raw = Buffer.isBuffer(bytes) ? bytes : Buffer.from(String(bytes), 'utf8');
    const text = new TextDecoder('utf-8', { fatal: true }).decode(raw);
    validateText(text, maxDepth);
    return JSON.parse(text);
}
