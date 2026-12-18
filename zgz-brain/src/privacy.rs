//! Redaction helpers. Sensitive values are masked before they reach a logger,
//! a status document, an export or a support bundle.

use crate::json::Value;

const MASK: &str = "[redacted]";

/// Keys whose values must never be emitted.
pub fn is_sensitive_key(key: &str) -> bool {
    let k = key.to_ascii_lowercase();
    const NEEDLES: [&str; 16] = [
        "token",
        "secret",
        "password",
        "passwd",
        "apikey",
        "api_key",
        "authorization",
        "private_key",
        "privatekey",
        "subscription",
        "cookie",
        "credential",
        "uuid",
        "short_id",
        "client_secret",
        "refresh",
    ];
    NEEDLES.iter().any(|n| k.contains(n))
}

/// Redact credentials and private endpoints from a free-form line.
///
/// Conservative: anything that looks like a URL with userinfo or a query string,
/// a GitHub token, an Authorization header, a private key block, or a bearer
/// token is masked. Public URL schemes alone are kept.
pub fn redact_line(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    for (i, raw) in line.split_whitespace().enumerate() {
        if i > 0 {
            out.push(' ');
        }
        out.push_str(&redact_token(raw));
    }
    // Preserve rough whitespace shape is not required; secrets matter more.
    if out.trim().is_empty() && !line.trim().is_empty() {
        return MASK.to_string();
    }
    out
}

pub fn redact_token(tok: &str) -> String {
    let trimmed = tok.trim_matches(|c: char| matches!(c, ',' | ';' | ')' | ']' | '"' | '\''));
    let lower = trimmed.to_ascii_lowercase();

    // Authorization schemes.
    if lower.starts_with("bearer") || lower.starts_with("token") || lower.contains("authorization:")
    {
        return MASK.to_string();
    }
    // Well-known credential prefixes.
    const PREFIXES: [&str; 10] = [
        "ghp_",
        "gho_",
        "ghu_",
        "ghs_",
        "ghr_",
        "github_pat_",
        "ghp_",
        "glpat-",
        "sk-",
        "xoxb-",
    ];
    if PREFIXES.iter().any(|p| lower.starts_with(p)) {
        return MASK.to_string();
    }
    // Private key blocks.
    if lower.contains("begin") && lower.contains("private key") {
        return MASK.to_string();
    }
    // URL: mask if it has userinfo, a query string, or a sensitive path keyword.
    if let Some(rest) = trimmed
        .strip_prefix("https://")
        .or_else(|| trimmed.strip_prefix("http://"))
        .or_else(|| trimmed.strip_prefix("vless://"))
        .or_else(|| trimmed.strip_prefix("vmess://"))
        .or_else(|| trimmed.strip_prefix("trojan://"))
        .or_else(|| trimmed.strip_prefix("ss://"))
    {
        if rest.contains('@') || rest.contains('?') || rest.contains('#') {
            return MASK.to_string();
        }
    }
    // key=value or key: value sensitive assignments.
    for sep in ['=', ':'] {
        if let Some(pos) = trimmed.find(sep) {
            let key = trimmed[..pos].trim();
            if !key.is_empty() && is_sensitive_key(key) {
                return MASK.to_string();
            }
        }
    }
    // Long opaque blobs (>= 40 base64/hex-ish chars) are masked.
    if trimmed.len() >= 40
        && trimmed
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.'))
    {
        return MASK.to_string();
    }
    trimmed.to_string()
}

/// Recursively redact a JSON value before display/export. Sensitive keys become
/// the mask string; sensitive string values are masked by the token rules.
pub fn redact_json(value: &Value) -> Value {
    match value {
        Value::Obj(m) => {
            let mut out = std::collections::BTreeMap::new();
            for (k, v) in m {
                if is_sensitive_key(k) {
                    out.insert(k.clone(), Value::Str(MASK.to_string()));
                } else {
                    out.insert(k.clone(), redact_json(v));
                }
            }
            Value::Obj(out)
        }
        Value::Arr(a) => Value::Arr(a.iter().map(redact_json).collect()),
        Value::Str(s) => Value::Str(redact_line(s)),
        other => other.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn masks_credentials_and_private_urls() {
        assert_eq!(
            redact_token("ghp_abcdefghijklmnopqrstuvwxyz0123456789"),
            MASK
        );
        assert_eq!(
            redact_token("https://user:pass@example.com/sub?token=abc"),
            MASK
        );
        assert_eq!(
            redact_token("vless://uuid@host:443?security=reality#name"),
            MASK
        );
        assert_eq!(redact_token("token=abcdef"), MASK);
        assert_eq!(redact_token("password:hunter2"), MASK);
        assert_eq!(redact_token("AAAA".repeat(20).as_str()), MASK);
        assert_eq!(
            redact_token("https://example.com/status"),
            "https://example.com/status"
        );
        assert_eq!(redact_token("Normal"), "Normal");
    }

    #[test]
    fn redacts_json_keys() {
        let v =
            crate::json::parse(r#"{"token":"abc","regime":"Normal","nested":{"password":"x"}}"#)
                .unwrap();
        let r = redact_json(&v).to_json_string();
        assert!(!r.contains("abc"));
        assert!(!r.contains("\"x\""));
        assert!(r.contains("Normal"));
    }
}
