// SPDX-License-Identifier: AGPL-3.0-or-later
// Small deterministic state transition shared by runner health supervisors and tests.
export function recordHealth(state, healthy, missesToQuarantine = 2, healthKey = 'ok', missesKey = 'misses') {
    if (!state || typeof state !== 'object' || typeof healthy !== 'boolean' ||
        !Number.isSafeInteger(missesToQuarantine) || missesToQuarantine < 1 ||
        typeof healthKey !== 'string' || typeof missesKey !== 'string' || healthKey === missesKey) {
        throw new Error('invalid health transition input');
    }
    if (!Number.isSafeInteger(state[missesKey]) || state[missesKey] < 0) state[missesKey] = 0;
    if (healthy) {
        state[missesKey] = 0;
        const recovered = state[healthKey] !== true;
        state[healthKey] = true;
        return { changed: recovered, recovered, quarantine: false };
    }
    state[missesKey]++;
    const quarantine = state[missesKey] >= missesToQuarantine;
    const changed = quarantine && state[healthKey] === true;
    if (quarantine) state[healthKey] = false;
    return { changed, recovered: false, quarantine };
}
