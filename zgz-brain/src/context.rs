//! Strategy context: `(ASN, access_type, 6-hour time bucket)`.
//!
//! Persisted keys are anonymized by default (SHA-256 of the tuple). The raw ASN
//! is never written to disk and is not shown in `explain`/`status`.

use crate::json::Value;
use crate::sha256;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AccessType {
    Mobile,
    Fixed,
    Unknown,
}

impl AccessType {
    pub fn as_str(self) -> &'static str {
        match self {
            AccessType::Mobile => "mobile",
            AccessType::Fixed => "fixed",
            AccessType::Unknown => "unknown",
        }
    }

    #[allow(clippy::should_implement_trait)]
    pub fn from_str(s: &str) -> AccessType {
        match s {
            "mobile" => AccessType::Mobile,
            "fixed" => AccessType::Fixed,
            _ => AccessType::Unknown,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Context {
    /// Autonomous system number, when reliably known. `None` => unknown.
    pub asn: Option<u32>,
    pub access: AccessType,
    /// 6-hour bucket in 0..=3 (UTC hour / 6).
    pub bucket: u8,
}

impl Context {
    pub fn new(asn: Option<u32>, access: AccessType, utc_hour: u8) -> Self {
        Context {
            asn,
            access,
            bucket: (utc_hour / 6) % 4,
        }
    }

    pub fn unknown() -> Self {
        Context {
            asn: None,
            access: AccessType::Unknown,
            bucket: 0,
        }
    }

    /// Build the context for a Unix timestamp: the 6-hour bucket follows UTC.
    pub fn for_now(asn: Option<u32>, access: AccessType, now_unix: u64) -> Self {
        let utc_hour = ((now_unix / 3600) % 24) as u8;
        Context::new(asn, access, utc_hour)
    }

    /// Anonymized stable key, safe to persist and display.
    pub fn anonymized_key(&self) -> String {
        let raw = format!(
            "zgz-brain-ctx-v1|{}|{}|{}",
            self.asn
                .map(|a| a.to_string())
                .unwrap_or_else(|| "unknown".into()),
            self.access.as_str(),
            self.bucket
        );
        sha256::hex_digest(raw.as_bytes())[..16].to_string()
    }

    /// Display form without revealing a raw ASN (ASN is shown only as present/absent).
    pub fn display_safe(&self) -> String {
        format!(
            "asn={}, access={}, bucket={}",
            if self.asn.is_some() {
                "known"
            } else {
                "unknown"
            },
            self.access.as_str(),
            self.bucket
        )
    }

    pub fn to_json(&self) -> Value {
        let mut o = Value::obj();
        o.set("key", Value::Str(self.anonymized_key()));
        o.set("asn_known", Value::Bool(self.asn.is_some()));
        o.set("access", Value::Str(self.access.as_str().to_string()));
        o.set("bucket", Value::Num(self.bucket as f64));
        o
    }

    pub fn from_json(v: &Value) -> Option<Context> {
        let _ = v;
        // Context is reconstructed from the anonymized key only for cache lookup;
        // raw context is not persisted. Callers use `anonymized_key()` directly.
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn buckets_are_six_hours() {
        assert_eq!(Context::new(Some(1), AccessType::Fixed, 0).bucket, 0);
        assert_eq!(Context::new(Some(1), AccessType::Fixed, 5).bucket, 0);
        assert_eq!(Context::new(Some(1), AccessType::Fixed, 6).bucket, 1);
        assert_eq!(Context::new(Some(1), AccessType::Fixed, 23).bucket, 3);
    }

    #[test]
    fn for_now_uses_utc_six_hour_buckets() {
        // 2026-01-01T00:00:00Z = 1767225600, bucket 0; +7h = bucket 1.
        let base = 1_767_225_600u64;
        assert_eq!(Context::for_now(Some(1), AccessType::Fixed, base).bucket, 0);
        assert_eq!(
            Context::for_now(Some(1), AccessType::Fixed, base + 7 * 3600).bucket,
            1
        );
        assert_eq!(
            Context::for_now(Some(1), AccessType::Fixed, base + 23 * 3600).bucket,
            3
        );
    }

    #[test]
    fn anonymized_key_is_stable_and_hides_asn() {
        let c = Context::new(Some(12345), AccessType::Mobile, 7);
        let k = c.anonymized_key();
        assert_eq!(k.len(), 16);
        assert_eq!(k, c.anonymized_key());
        assert!(!k.contains("12345"));
        assert!(!c.display_safe().contains("12345"));
        assert_ne!(
            k,
            Context::new(Some(54321), AccessType::Mobile, 7).anonymized_key()
        );
        assert_ne!(
            k,
            Context::new(Some(12345), AccessType::Fixed, 7).anonymized_key()
        );
    }
}
