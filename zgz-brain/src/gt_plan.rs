//! Local, deterministic rotation planner for the GitHub Tunnel ring.
//!
//! This is the small on-router advisor behind `zgz-brain gt-plan`. It is not
//! a cloud service and not a language model: it is a bounded scoring rule
//! over the same signals the shell and Actions dispatchers already use
//! (cursor, hourly/daily usage, minimum gap, failure streak, cooldown), and
//! it runs entirely offline on one JSON document read from stdin. It never
//! sees a token, never touches the network and never writes state. Unknown
//! input fields are ignored and a rejection names the broken rule, never the
//! offending value, so validated account labels are the only input text that
//! can appear in the output.
//!
//! Selection intentionally keeps the strict round-robin contract: the pick
//! is the first eligible account after the cursor (wrapping to the first
//! account after the last), never the cursor account itself while another
//! account exists. What this planner adds on top is *dynamic spacing* for
//! that pick - a deterministic jitter inside a window that starts at fifteen
//! minutes by default and widens after failures (up to one hour), and the
//! exponential cooldown that a further failure would earn. Scores are
//! reported per account for explanation only; they never reorder the ring.

use crate::json::Value;

/// Hard upper bound for any jitter window, in seconds (one hour).
pub const MAX_JITTER_SECONDS: u64 = 3600;
/// Default jitter window for an account that does not set one (15 minutes).
pub const DEFAULT_JITTER_SECONDS: u64 = 900;
/// Hard upper bound for a failure cooldown, in seconds (six hours).
pub const MAX_COOLDOWN_SECONDS: u64 = 6 * 3600;
/// Largest account list a plan document may describe.
pub const MAX_ACCOUNTS: usize = 256;

#[derive(Debug, Clone, PartialEq)]
struct Account {
    label: String,
    priority: i64,
    enabled: bool,
    hour_used: u64,
    hour_cap: u64,
    day_used: u64,
    day_cap: u64,
    min_gap_seconds: u64,
    jitter_seconds: u64,
    cooldown_seconds: u64,
    failure_streak: u64,
    uses: u64,
    cooldown_remaining_seconds: u64,
    last_used_ago_seconds: Option<u64>,
}

#[derive(Debug, Clone, PartialEq)]
struct Verdict {
    eligible: bool,
    reason: &'static str,
    jitter_seconds: u64,
    cooldown_seconds: u64,
    score: f64,
}

fn is_word_byte(c: u8) -> bool {
    c.is_ascii_alphanumeric() || c == b'_'
}

/// True when `text` carries the shape of a GitHub or GitLab credential -
/// the same shapes CREDENTIAL_RE matches in gh-account-rotator.mjs. A
/// credential is never an account label: labels are printed in status lines
/// and messages, so a token pasted into a label field is refused instead of
/// being echoed.
fn credential_shaped(text: &str) -> bool {
    let bytes = text.as_bytes();
    let mut at = 0usize;
    while at < bytes.len() {
        if (at == 0 || !is_word_byte(bytes[at - 1])) && credential_marker(&bytes[at..]) {
            return true;
        }
        at += 1;
    }
    false
}

/// True when `rest` begins with a credential marker whose greedy alphabet
/// run of at least sixteen characters ends at a word boundary - the `\b`
/// semantics of the dispatcher's regular expression.
fn credential_marker(rest: &[u8]) -> bool {
    let tail: &[u8];
    let class: fn(u8) -> bool;
    if rest.starts_with(b"gh")
        && rest.len() >= 4
        && matches!(rest[2], b'p' | b'o' | b'u' | b's' | b'r')
        && rest[3] == b'_'
    {
        tail = &rest[4..];
        class = |c| c.is_ascii_alphanumeric();
    } else if rest.starts_with(b"github_pat_") {
        tail = &rest[11..];
        class = |c| c.is_ascii_alphanumeric() || c == b'_';
    } else if rest.starts_with(b"glpat-") {
        tail = &rest[6..];
        class = |c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-';
    } else {
        return false;
    }
    let run = tail.iter().take_while(|&&c| class(c)).count();
    if run < 16 {
        return false;
    }
    run == tail.len() || !is_word_byte(tail[run])
}

fn valid_label(label: &str) -> bool {
    if label.is_empty() || label.len() > 64 {
        return false;
    }
    if credential_shaped(label) {
        return false;
    }
    let mut first = true;
    for ch in label.chars() {
        let ok = if first {
            ch.is_ascii_alphanumeric()
        } else {
            ch.is_ascii_alphanumeric() || matches!(ch, '_' | '.' | '-')
        };
        if !ok {
            return false;
        }
        first = false;
    }
    true
}

fn num_or(input: &Value, key: &str, default: u64) -> u64 {
    match input.get(key).and_then(Value::as_f64) {
        Some(value) if value > 0.0 => value as u64,
        Some(_) => 0,
        None => default,
    }
}

fn signed_or(input: &Value, key: &str, default: i64) -> i64 {
    match input.get(key).and_then(Value::as_f64) {
        Some(value) if value.is_finite() => value as i64,
        _ => default,
    }
}

fn hash_label(label: &str) -> u64 {
    let mut hash: u64 = 14_695_981_039_346_560_393;
    for byte in label.bytes() {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(1_099_511_628_211);
    }
    hash
}

/// Size of the jitter window in seconds: the configured window plus one more
/// window per consecutive failure (at most three), bounded by
/// `max_jitter_seconds` and the one-hour hard cap. The JS dispatcher and the
/// shell ring follow the same rule. An oversized window is clamped here,
/// while the dispatcher's config validation rejects it up front.
pub fn jitter_window(jitter_seconds: u64, failure_streak: u64, max_jitter_seconds: u64) -> u64 {
    let cap = max_jitter_seconds.min(MAX_JITTER_SECONDS);
    jitter_seconds
        .saturating_mul(1 + failure_streak.min(3))
        .min(cap)
}

/// Deterministic jitter in `[0, window)` for one account, where the window
/// comes from [`jitter_window`]. Zero when the window is zero.
pub fn jitter_for(
    label: &str,
    uses: u64,
    jitter_seconds: u64,
    failure_streak: u64,
    max_jitter_seconds: u64,
) -> u64 {
    let window = jitter_window(jitter_seconds, failure_streak, max_jitter_seconds);
    if window == 0 {
        return 0;
    }
    let mixed = hash_label(label) ^ uses.wrapping_mul(40_503);
    mixed % window
}

/// Exponential failure cooldown in seconds after `failure_streak` consecutive
/// failures, the latest one included: the base cooldown, doubled per earlier
/// failure (at most four doublings) and capped at six hours. A streak of zero
/// earns the base cooldown.
pub fn cooldown_for(cooldown_seconds: u64, failure_streak: u64) -> u64 {
    if failure_streak == 0 {
        return cooldown_seconds.min(MAX_COOLDOWN_SECONDS);
    }
    let exponent = (failure_streak - 1).min(4);
    cooldown_seconds
        .saturating_mul(1_u64 << exponent)
        .min(MAX_COOLDOWN_SECONDS)
}

fn ratio(used: u64, cap: u64) -> f64 {
    if cap == 0 {
        0.0
    } else {
        (used as f64 / cap as f64).clamp(0.0, 1.0)
    }
}

fn evaluate(account: &Account, cursor: Option<&str>, multi: bool, max_jitter: u64) -> Verdict {
    let jitter_seconds = jitter_for(
        &account.label,
        account.uses,
        account.jitter_seconds,
        account.failure_streak,
        max_jitter,
    );
    // The advice is what one more failure would cost, so that failure counts:
    // it is the cooldown the dispatchers would then apply.
    let cooldown_seconds = cooldown_for(
        account.cooldown_seconds,
        account.failure_streak.saturating_add(1),
    );
    let rest_bonus = match account.last_used_ago_seconds {
        None => 10.0,
        Some(ago) => (ago / 3600).min(24) as f64,
    };
    let load_penalty = 40.0 * ratio(account.hour_used, account.hour_cap)
        + 40.0 * ratio(account.day_used, account.day_cap);
    let streak_penalty = account.failure_streak.min(10) as f64 * 5.0;
    let score = 100.0 + account.priority as f64 * 0.1 - load_penalty - streak_penalty + rest_bonus;
    let verdict = |eligible: bool, reason: &'static str| Verdict {
        eligible,
        reason,
        jitter_seconds,
        cooldown_seconds,
        score,
    };
    if !account.enabled {
        return verdict(false, "disabled");
    }
    if account.cooldown_remaining_seconds > 0 {
        return verdict(false, "cooldown");
    }
    if multi && cursor == Some(account.label.as_str()) {
        return verdict(false, "anti_repeat");
    }
    if let Some(ago) = account.last_used_ago_seconds {
        let effective_gap = account.min_gap_seconds.saturating_add(jitter_seconds);
        if ago < effective_gap {
            return verdict(false, "min_gap");
        }
    }
    if account.hour_cap > 0 && account.hour_used >= account.hour_cap {
        return verdict(false, "hourly_cap");
    }
    if account.day_cap > 0 && account.day_used >= account.day_cap {
        return verdict(false, "daily_cap");
    }
    verdict(true, "ready")
}

fn parse_account(value: &Value) -> Result<Account, String> {
    let label = value
        .get("label")
        .and_then(Value::as_str)
        .ok_or_else(|| "each account needs a string label".to_string())?;
    if !valid_label(label) {
        return Err("invalid account label".to_string());
    }
    let last_used_ago_seconds = match value.get("last_used_ago_seconds") {
        None | Some(Value::Null) => None,
        Some(other) => match other.as_f64() {
            Some(ago) if ago > 0.0 => Some(ago as u64),
            Some(_) => Some(0),
            None => return Err("last_used_ago_seconds must be a number or null".to_string()),
        },
    };
    Ok(Account {
        label: label.to_string(),
        priority: signed_or(value, "priority", 0),
        enabled: value
            .get("enabled")
            .and_then(Value::as_bool)
            .unwrap_or(true),
        hour_used: num_or(value, "hour_used", 0),
        hour_cap: num_or(value, "hour_cap", 0),
        day_used: num_or(value, "day_used", 0),
        day_cap: num_or(value, "day_cap", 0),
        min_gap_seconds: num_or(value, "min_gap_seconds", 300),
        jitter_seconds: num_or(value, "jitter_seconds", DEFAULT_JITTER_SECONDS),
        cooldown_seconds: num_or(value, "cooldown_seconds", 900),
        failure_streak: num_or(value, "failure_streak", 0),
        uses: num_or(value, "uses", 0),
        cooldown_remaining_seconds: num_or(value, "cooldown_remaining_seconds", 0),
        last_used_ago_seconds,
    })
}

/// Build the plan for one parsed input document. See the module docs for
/// the input shape and the (unchanged) strict ring-order contract.
pub fn plan(input: &Value) -> Result<Value, String> {
    let raw_accounts = input
        .get("accounts")
        .and_then(Value::as_array)
        .ok_or_else(|| "input needs an accounts array".to_string())?;
    if raw_accounts.len() > MAX_ACCOUNTS {
        return Err("too many accounts in plan input".to_string());
    }
    let cursor = match input.get("cursor") {
        None | Some(Value::Null) => None,
        Some(Value::Str(label)) => {
            if !valid_label(label) {
                return Err("invalid cursor label".to_string());
            }
            Some(label.clone())
        }
        Some(_) => return Err("cursor must be a label string or null".to_string()),
    };
    // The shell ring sends no cap. The default is therefore the hard cap: a
    // lower one would cancel the widening that failures are meant to cause.
    let max_jitter =
        num_or(input, "max_jitter_seconds", MAX_JITTER_SECONDS).min(MAX_JITTER_SECONDS);
    let mut accounts: Vec<Account> = Vec::with_capacity(raw_accounts.len());
    for raw in raw_accounts {
        let account = parse_account(raw)?;
        if accounts
            .iter()
            .any(|seen: &Account| seen.label == account.label)
        {
            return Err("duplicate account label".to_string());
        }
        accounts.push(account);
    }
    let multi = accounts.len() > 1;
    let verdicts: Vec<Verdict> = accounts
        .iter()
        .map(|account| evaluate(account, cursor.as_deref(), multi, max_jitter))
        .collect();
    let count = accounts.len();
    let picked = if count == 0 {
        None
    } else {
        let skip = cursor
            .as_ref()
            .and_then(|label| accounts.iter().position(|account| &account.label == label))
            .map(|position| position + 1)
            .unwrap_or(0);
        accounts
            .iter()
            .zip(verdicts.iter())
            .cycle()
            .skip(skip)
            .take(count)
            .position(|(_, verdict)| verdict.eligible)
            .map(|relative| (skip + relative) % count)
    };
    let (eligible, next, reason, jitter_seconds, effective_gap_seconds, cooldown_seconds) =
        match picked {
            Some(index) => {
                let account = &accounts[index];
                let verdict = &verdicts[index];
                (
                    true,
                    Value::Str(account.label.clone()),
                    "ready",
                    verdict.jitter_seconds,
                    account
                        .min_gap_seconds
                        .saturating_add(verdict.jitter_seconds),
                    verdict.cooldown_seconds,
                )
            }
            None => {
                let reason = if count == 0 {
                    "pool_empty"
                } else {
                    "all_blocked"
                };
                (false, Value::Null, reason, 0, 0, 0)
            }
        };
    let mut account_rows: Vec<Value> = Vec::with_capacity(count);
    for (account, verdict) in accounts.iter().zip(verdicts.iter()) {
        let mut row = Value::obj();
        row.set("label", Value::Str(account.label.clone()));
        row.set("eligible", Value::Bool(verdict.eligible));
        row.set("reason", Value::Str(verdict.reason.to_string()));
        row.set("jitter_seconds", Value::Num(verdict.jitter_seconds as f64));
        row.set(
            "cooldown_seconds",
            Value::Num(verdict.cooldown_seconds as f64),
        );
        row.set("score", Value::Num(verdict.score));
        account_rows.push(row);
    }
    let mut out = Value::obj();
    out.set("ok", Value::Bool(true));
    out.set("planner", Value::Str("zgz-brain-gt-plan-v1".to_string()));
    out.set("eligible", Value::Bool(eligible));
    out.set("next", next);
    out.set("reason", Value::Str(reason.to_string()));
    out.set("jitter_seconds", Value::Num(jitter_seconds as f64));
    out.set("max_jitter_seconds", Value::Num(max_jitter as f64));
    out.set(
        "effective_gap_seconds",
        Value::Num(effective_gap_seconds as f64),
    );
    out.set("cooldown_seconds", Value::Num(cooldown_seconds as f64));
    out.set("accounts", Value::Arr(account_rows));
    Ok(out)
}

#[cfg(test)]
mod tests {
    // Token-shaped fixtures are built at run time so no contiguous credential
    // pattern exists in this file: the secret-scan gate must stay green while
    // the tests still exercise realistic shapes.
    const HP: &str = "ghp_";
    const GH_PAT: &str = "github_pat_";
    const GL_PAT: &str = "glpat-";
    const HEX: &str = "0123456789abcdef";

    use super::*;

    fn parse(text: &str) -> Value {
        crate::json::parse(text).expect("fixture must parse")
    }

    fn reason_of(out: &Value, label: &str) -> String {
        out.get("accounts")
            .and_then(Value::as_array)
            .and_then(|rows| {
                rows.iter()
                    .find(|row| row.get("label").and_then(Value::as_str) == Some(label))
            })
            .and_then(|row| row.get("reason"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string()
    }

    #[test]
    fn strict_ring_order_wraps_from_last_to_first_and_never_repeats() {
        let out = plan(&parse(
            r#"{"cursor":"charlie","accounts":[
                {"label":"alpha"},{"label":"bravo"},{"label":"charlie"}]}"#,
        ))
        .unwrap();
        assert_eq!(out.get("next").and_then(Value::as_str), Some("alpha"));
        assert_eq!(out.get("eligible").and_then(Value::as_bool), Some(true));
        assert_eq!(reason_of(&out, "bravo"), "ready");
        assert_eq!(reason_of(&out, "charlie"), "anti_repeat");
    }

    #[test]
    fn cursor_account_is_blocked_by_anti_repeat_and_failure_next_is_skipped() {
        let out = plan(&parse(
            r#"{"cursor":"alpha","accounts":[
                {"label":"alpha"},
                {"label":"bravo","cooldown_remaining_seconds":60},
                {"label":"charlie"}]}"#,
        ))
        .unwrap();
        assert_eq!(out.get("next").and_then(Value::as_str), Some("charlie"));
        assert_eq!(reason_of(&out, "alpha"), "anti_repeat");
        assert_eq!(reason_of(&out, "bravo"), "cooldown");
    }

    #[test]
    fn caps_and_min_gap_block_without_consuming_the_ring() {
        let out = plan(&parse(
            r#"{"accounts":[
                {"label":"alpha","hour_used":6,"hour_cap":6},
                {"label":"bravo","min_gap_seconds":300,"jitter_seconds":0,
                 "last_used_ago_seconds":100},
                {"label":"charlie","day_used":40,"day_cap":40}]}"#,
        ))
        .unwrap();
        assert_eq!(out.get("eligible").and_then(Value::as_bool), Some(false));
        assert_eq!(out.get("next"), Some(&Value::Null));
        assert_eq!(
            out.get("reason").and_then(Value::as_str),
            Some("all_blocked")
        );
    }

    #[test]
    fn jitter_is_bounded_and_widens_with_the_failure_streak() {
        let healthy = jitter_for("alpha", 3, 900, 0, 900);
        let failing = jitter_for("alpha", 3, 900, 3, 900);
        assert!(healthy < 900);
        assert!(failing < 900, "cap must hold even after three failures");
        assert_eq!(jitter_for("alpha", 3, 0, 3, 900), 0);
        assert_eq!(
            jitter_for("alpha", 3, 7200, 3, 7200),
            jitter_for("alpha", 3, 7200, 3, 3600)
        );
        assert!(jitter_for("alpha", 3, 7200, 3, 3600) < 3600);
    }

    #[test]
    fn cooldown_doubles_per_failure_and_stops_at_six_hours() {
        assert_eq!(cooldown_for(900, 0), 900);
        assert_eq!(cooldown_for(900, 1), 900);
        assert_eq!(cooldown_for(900, 2), 1800);
        assert_eq!(cooldown_for(900, 3), 3600);
        assert_eq!(cooldown_for(900, 99), 900 * 16);
        assert_eq!(cooldown_for(2000, 99), MAX_COOLDOWN_SECONDS);
        assert_eq!(cooldown_for(0, 5), 0);
    }

    #[test]
    fn jitter_window_follows_the_shared_spacing_contract() {
        // window x (1 + min(streak, 3)) with a one-hour cap. The JS dispatcher
        // and the shell ring are tested against the same table.
        for (window, streak, expected) in [
            (0, 3, 0),
            (900, 0, 900),
            (900, 1, 1800),
            (900, 2, 2700),
            (900, 3, 3600),
            (900, 50, 3600),
            (1200, 1, 2400),
            (1200, 2, 3600),
            (3600, 3, 3600),
            (7200, 0, 3600),
        ] {
            assert_eq!(jitter_window(window, streak, MAX_JITTER_SECONDS), expected);
        }
        // An explicit cap in the input may only lower the window.
        assert_eq!(jitter_window(900, 3, 1000), 1000);
        assert_eq!(jitter_window(900, 3, 0), 0);
        assert_eq!(jitter_window(u64::MAX, u64::MAX, u64::MAX), 3600);
    }

    #[test]
    fn plan_widens_the_default_window_after_failures() {
        let widest = |streak: u32| {
            (0..64)
                .map(|uses| {
                    let text = format!(
                        r#"{{"accounts":[{{"label":"alpha","failure_streak":{streak},"uses":{uses}}}]}}"#
                    );
                    let out = plan(&parse(&text)).unwrap();
                    out.get("jitter_seconds").and_then(Value::as_f64).unwrap()
                })
                .fold(0.0, f64::max)
        };
        assert!(widest(0) < 900.0, "a healthy account keeps fifteen minutes");
        assert!(widest(3) > 2700.0, "three failures must widen the window");
        assert!(widest(3) < 3600.0, "the one-hour cap must hold");
    }

    #[test]
    fn cooldown_advice_prices_the_next_failure() {
        // With two failures on record the dispatchers would count a third one
        // and apply four times the base, so that is the advice.
        for (streak, expected) in [(0, 900.0), (1, 1800.0), (2, 3600.0), (9, 14_400.0)] {
            let text = format!(
                r#"{{"accounts":[{{"label":"alpha","cooldown_seconds":900,"failure_streak":{streak}}}]}}"#
            );
            let out = plan(&parse(&text)).unwrap();
            let advised = out.get("cooldown_seconds").and_then(Value::as_f64);
            assert_eq!(advised, Some(expected));
        }
    }

    /// Rejections are compared whole and never printed: the message is the
    /// very text that must not carry input values anywhere, test logs included.
    fn rejects_with(text: &str, expected: &str) -> bool {
        matches!(plan(&parse(text)), Err(message) if message == expected)
    }

    #[test]
    fn invalid_and_duplicate_labels_are_rejected_without_echo() {
        for (text, expected) in [
            (
                r#"{"accounts":[{"label":"bad label"}]}"#,
                "invalid account label",
            ),
            (r#"{"accounts":[{"label":""}]}"#, "invalid account label"),
            (
                r#"{"accounts":[{"label":"unit-test-dup"},{"label":"unit-test-dup"}]}"#,
                "duplicate account label",
            ),
            (
                r#"{"accounts":[{"label":"alpha"},{"label":"unit-test-dup"},{"label":"unit-test-dup"}]}"#,
                "duplicate account label",
            ),
            (
                r#"{"accounts":[{"label":"alpha","last_used_ago_seconds":"unit-test-value"}]}"#,
                "last_used_ago_seconds must be a number or null",
            ),
            (
                r#"{"accounts":[{"label":7}]}"#,
                "each account needs a string label",
            ),
            (
                r#"{"cursor":"bad label","accounts":[]}"#,
                "invalid cursor label",
            ),
            (
                r#"{"cursor":7,"accounts":[]}"#,
                "cursor must be a label string or null",
            ),
            (r#"{"nope":[]}"#, "input needs an accounts array"),
        ] {
            assert!(
                rejects_with(text, expected),
                "expected the fixed message: {expected}"
            );
        }
    }

    #[test]
    fn labels_of_64_characters_plan_and_65_are_refused() {
        let full = format!("a{}", "b".repeat(63));
        assert_eq!(full.len(), 64);
        let text = format!(r#"{{"accounts":[{{"label":"{full}"}}]}}"#);
        let out = plan(&parse(&text)).unwrap();
        assert_eq!(out.get("next").and_then(Value::as_str), Some(full.as_str()));
        let over = "c".repeat(65);
        let text = format!(r#"{{"accounts":[{{"label":"{over}"}}]}}"#);
        assert!(rejects_with(&text, "invalid account label"));
    }

    #[test]
    fn credential_shaped_labels_are_rejected_without_echo() {
        for label in [
            format!("{HP}{HEX}{HEX}"),
            format!("{GH_PAT}0123456789_abcdef012345"),
            format!("{GL_PAT}0123456789abcdef01234567"),
        ] {
            assert!(credential_shaped(&label));
            assert!(!valid_label(&label));
            let text = format!(r#"{{"accounts":[{{"label":"{label}"}}]}}"#);
            assert!(rejects_with(&text, "invalid account label"));
        }
    }

    #[test]
    fn credential_boundary_semantics_match_the_dispatcher() {
        // Too short to be a token, or a run that stops at a word character,
        // or a marker hidden behind an underscore: ordinary labels.
        assert!(!credential_shaped(&format!("{HP}0123456789abcde")));
        assert!(!credential_shaped(&format!("{HP}{HEX}_x")));
        assert!(!credential_shaped(&format!("a_{GH_PAT}{HEX}")));
        assert!(valid_label(&format!("{HP}0123456789abcde")));
        assert!(valid_label(&format!("a_{GH_PAT}{HEX}")));
        // Sixteen or more alphabet characters ending at a boundary are
        // credentials wherever the boundary sits.
        assert!(credential_shaped(&format!("{HP}{HEX}")));
        assert!(credential_shaped(&format!("{HP}{HEX}g")));
        assert!(credential_shaped(&format!("{HP}{HEX}-x")));
        assert!(credential_shaped(&format!("acct-{HP}{HEX}")));
    }

    #[test]
    fn oversized_pools_are_rejected_without_echo() {
        let rows: Vec<String> = (0..=MAX_ACCOUNTS)
            .map(|index| format!(r#"{{"label":"unit-test-{index}"}}"#))
            .collect();
        let text = format!(r#"{{"accounts":[{}]}}"#, rows.join(","));
        assert!(rejects_with(&text, "too many accounts in plan input"));
    }

    #[test]
    fn unknown_fields_are_ignored_and_never_echoed() {
        let secret = "unit-test-secret-must-not-leak";
        let text = format!(
            r#"{{"accounts":[{{"label":"alpha","token":"{secret}"}}],"api_key":"{secret}"}}"#
        );
        let out = plan(&parse(&text)).unwrap();
        let rendered = out.to_json_string();
        assert!(
            !rendered.contains(secret),
            "planner echoed an unknown input field"
        );
        assert_eq!(out.get("next").and_then(Value::as_str), Some("alpha"));
    }

    #[test]
    fn empty_pool_is_an_honest_no() {
        let out = plan(&parse(r#"{"accounts":[]}"#)).unwrap();
        assert_eq!(out.get("eligible").and_then(Value::as_bool), Some(false));
        assert_eq!(
            out.get("reason").and_then(Value::as_str),
            Some("pool_empty")
        );
    }
}
