//! Low-impact, bounded probes against explicitly configured targets.
//!
//! Every probe defines purpose, target selection, timeout, retry cap, a
//! per-target rate limit, jitter, maximum traffic volume and a side-effect
//! profile. With the default configuration no target is set and no packet is
//! sent. No broad scanning and no unsolicited probing of third-party systems.

pub mod active_probe;
pub mod dns;
pub mod rst;
pub mod sni;
pub mod tcp;
pub mod throughput;
pub mod tls;
pub mod udp_quic;

use std::net::ToSocketAddrs;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::classifier::Features;
use crate::config::BrainConfig;
use crate::regime::Regime;

/// Bounds applied to every active probe.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ProbeLimits {
    pub timeout_ms: u64,
    pub retries: u8,
    pub max_bytes: u32,
    pub rate_limit_ms: u64,
    pub jitter_ms: u64,
}

impl Default for ProbeLimits {
    fn default() -> Self {
        ProbeLimits {
            timeout_ms: 2000,
            retries: 1,
            max_bytes: 65_536,
            rate_limit_ms: 1000,
            jitter_ms: 200,
        }
    }
}

impl ProbeLimits {
    pub fn sanitized(self) -> Self {
        ProbeLimits {
            timeout_ms: self.timeout_ms.clamp(100, 10_000),
            retries: self.retries.min(2),
            max_bytes: self.max_bytes.clamp(1024, 262_144),
            rate_limit_ms: self.rate_limit_ms.max(250),
            jitter_ms: self.jitter_ms.min(2000),
        }
    }
}

/// Observable signals from one probe round. `None` means "not measured" and is
/// encoded as neutral (`0.0`) in the feature vector; it is never guessed.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct ProbeEvidence {
    pub tcp_ok: Option<bool>,
    pub tls_ok: Option<bool>,
    pub rst_indicator: Option<bool>,
    pub sni_specific: Option<bool>,
    pub udp_ok: Option<bool>,
    pub dns_mismatch: Option<bool>,
    pub throughput_collapse: Option<bool>,
    pub active_probe_indicator: Option<bool>,
    pub external_all_failed: Option<bool>,
    /// Rule-derived label and its confidence, when the evidence is strong enough.
    pub label: Option<(Regime, f64)>,
    /// Number of independent targets measured in this round.
    pub samples: u8,
    /// Unix seconds when the round finished.
    pub timestamp: u64,
    /// Redacted description of what was tested (host:port only, no secrets).
    pub summary: String,
}

impl ProbeEvidence {
    pub fn features(&self) -> Features {
        let enc = |v: Option<bool>| match v {
            Some(true) => 1.0,
            Some(false) => -1.0,
            None => 0.0,
        };
        Features([
            enc(self.tcp_ok),
            enc(self.tls_ok),
            enc(self.rst_indicator),
            enc(self.sni_specific),
            enc(self.udp_ok),
            enc(self.dns_mismatch),
            enc(self.throughput_collapse),
            enc(self.active_probe_indicator),
            enc(self.external_all_failed),
        ])
    }

    /// Conservative rule-derived label. Only strong, multi-signal patterns get
    /// a label with confidence >= 0.8; everything else stays unlabeled so an
    /// unrelated outage does not train the model.
    pub fn derive_label(&self) -> Option<(Regime, f64)> {
        // Whitelist mode: all external paths failed while domestic/DNS signals
        // do not explain a local failure. Requires explicit external_all_failed
        // plus at least one failed external transport signal.
        if self.external_all_failed == Some(true)
            && self.tcp_ok == Some(false)
            && self.tls_ok == Some(false)
        {
            return Some((Regime::WhitelistMode, 0.85));
        }
        if self.sni_specific == Some(true) && self.tls_ok == Some(false) {
            return Some((Regime::SniTlsBlocking, 0.9));
        }
        if self.active_probe_indicator == Some(true) && self.rst_indicator == Some(true) {
            return Some((Regime::ActiveProbingAndIpReputation, 0.85));
        }
        if self.udp_ok == Some(false)
            && self.tcp_ok == Some(true)
            && self.throughput_collapse == Some(true)
        {
            return Some((Regime::UdpThrottlingOrBlocking, 0.85));
        }
        if self.tcp_ok == Some(true)
            && self.tls_ok == Some(true)
            && self.udp_ok == Some(true)
            && self.dns_mismatch != Some(true)
            && self.throughput_collapse != Some(true)
        {
            return Some((Regime::Normal, 0.85));
        }
        None
    }

    pub fn to_json(&self) -> crate::json::Value {
        use crate::json::Value;
        let mut o = Value::obj();
        let opt = |v: Option<bool>| match v {
            Some(b) => Value::Bool(b),
            None => Value::Null,
        };
        o.set("tcp_ok", opt(self.tcp_ok));
        o.set("tls_ok", opt(self.tls_ok));
        o.set("rst_indicator", opt(self.rst_indicator));
        o.set("sni_specific", opt(self.sni_specific));
        o.set("udp_ok", opt(self.udp_ok));
        o.set("dns_mismatch", opt(self.dns_mismatch));
        o.set("throughput_collapse", opt(self.throughput_collapse));
        o.set("active_probe_indicator", opt(self.active_probe_indicator));
        o.set("external_all_failed", opt(self.external_all_failed));
        o.set("samples", Value::Num(self.samples as f64));
        o.set("timestamp", Value::Num(self.timestamp as f64));
        o.set(
            "summary",
            Value::Str(crate::privacy::redact_line(&self.summary)),
        );
        if let Some((r, c)) = self.label {
            o.set("label", Value::Str(r.as_str().to_string()));
            o.set("label_confidence", Value::Num(c));
        }
        o
    }

    pub fn from_json(v: &crate::json::Value) -> Option<Self> {
        let opt = |key: &str| -> Option<Option<bool>> {
            match v.get(key)? {
                crate::json::Value::Bool(b) => Some(Some(*b)),
                crate::json::Value::Null => Some(None),
                _ => None,
            }
        };
        let label = match v.get("label").and_then(crate::json::Value::as_str) {
            Some(s) => {
                let r = Regime::from_str(s)?;
                let c = v
                    .get("label_confidence")
                    .and_then(crate::json::Value::as_f64)?;
                if !(0.0..=1.0).contains(&c) {
                    return None;
                }
                Some((r, c))
            }
            None => None,
        };
        Some(ProbeEvidence {
            tcp_ok: opt("tcp_ok")?,
            tls_ok: opt("tls_ok")?,
            rst_indicator: opt("rst_indicator")?,
            sni_specific: opt("sni_specific")?,
            udp_ok: opt("udp_ok")?,
            dns_mismatch: opt("dns_mismatch")?,
            throughput_collapse: opt("throughput_collapse")?,
            active_probe_indicator: opt("active_probe_indicator")?,
            external_all_failed: opt("external_all_failed")?,
            label,
            samples: v.get("samples")?.as_f64()? as u8,
            timestamp: v.get("timestamp")?.as_f64()? as u64,
            summary: v
                .get("summary")
                .and_then(crate::json::Value::as_str)
                .unwrap_or("")
                .to_string(),
        })
    }
}

/// Per-runner rate limiter. At most one probe pass per `interval_ms`.
#[derive(Debug)]
pub struct RateLimiter {
    min_interval: Duration,
    last: Option<Instant>,
}

impl RateLimiter {
    pub fn new(min_interval_ms: u64) -> Self {
        RateLimiter {
            min_interval: Duration::from_millis(min_interval_ms.max(250)),
            last: None,
        }
    }

    pub fn allow(&mut self) -> bool {
        let now = Instant::now();
        match self.last {
            Some(t) if now.duration_since(t) < self.min_interval => false,
            _ => {
                self.last = Some(now);
                true
            }
        }
    }
}

pub fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Resolve `host:port` with a bounded number of addresses (max 2).
pub fn resolve(target: &str, timeout_ms: u64) -> Result<Vec<std::net::SocketAddr>, String> {
    if !crate::config::valid_target(target) {
        return Err("invalid target".into());
    }
    // `ToSocketAddrs` has no timeout. DNS failures return quickly in practice;
    // the TCP/UDP connect itself is bounded by the probe timeout.
    let addrs: Vec<std::net::SocketAddr> = target
        .to_socket_addrs()
        .map_err(|e| format!("resolve: {}", e.kind()))?
        .take(2)
        .collect();
    if addrs.is_empty() {
        return Err("resolve: no address".into());
    }
    let _ = timeout_ms;
    Ok(addrs)
}

/// Run one bounded probe round against the configured targets. Returns `None`
/// when no target is configured (no traffic is generated in that case).
pub fn run_round(config: &BrainConfig, limits: ProbeLimits) -> Option<ProbeEvidence> {
    let limits = limits.sanitized();
    let timeout = Duration::from_millis(limits.timeout_ms);
    let has_any = !config.probe_tcp_targets.is_empty()
        || !config.probe_tls_targets.is_empty()
        || !config.probe_udp_targets.is_empty()
        || config.probe_dns_server.is_some()
        || (config.probe_dns_name.is_some() && config.probe_dns_server.is_some());
    if !has_any {
        return None;
    }
    let mut ev = ProbeEvidence {
        timestamp: now_unix(),
        ..ProbeEvidence::default()
    };
    let mut notes: Vec<String> = Vec::new();
    let mut measured = 0u8;

    if let Some(target) = config.probe_tcp_targets.first() {
        let mut ok_any = false;
        let mut failed_any = false;
        for attempt in 0..=limits.retries {
            match tcp::probe(target, timeout) {
                tcp::TcpOutcome { ok: true, .. } => {
                    ok_any = true;
                    notes.push(format!("tcp {target} ok (attempt {attempt})"));
                    break;
                }
                tcp::TcpOutcome { ok: false, .. } => {
                    failed_any = true;
                }
            }
        }
        if ok_any {
            ev.tcp_ok = Some(true);
        } else if failed_any {
            ev.tcp_ok = Some(false);
        }
        measured += 1;
    }

    if let Some(target) = config.probe_tls_targets.first() {
        let host = target.rsplit_once(':').map(|(h, _)| h).unwrap_or(target);
        let outcome = tls::probe(target, host, timeout, limits.max_bytes);
        ev.tls_ok = Some(outcome.is_ok());
        if outcome.is_reset() {
            ev.rst_indicator = Some(true);
        } else if outcome.is_ok() || outcome.is_alert() {
            ev.rst_indicator = Some(false);
        }
        notes.push(format!("tls {target}: {}", outcome.label()));
        // Compare with a benign control SNI to test SNI-specific blocking.
        if !outcome.is_ok() && outcome.is_tcp_ok() {
            let decoy = sni::probe_with_decoy(target, host, "example.com", timeout);
            ev.sni_specific = Some(decoy.target_failed_but_decoy_ok);
            notes.push(format!(
                "sni decoy: target_failed_but_decoy_ok={}",
                decoy.target_failed_but_decoy_ok
            ));
        } else {
            ev.sni_specific = Some(false);
        }
        measured += 1;
    }

    if let Some(target) = config.probe_udp_targets.first() {
        let r = udp_quic::probe(target, timeout);
        ev.udp_ok = Some(r.reachable);
        notes.push(format!("udp {target}: {}", r.label()));
        measured += 1;
    }

    if let (Some(server), Some(name)) = (&config.probe_dns_server, &config.probe_dns_name) {
        let r = dns::query_a(server, name, timeout);
        match r {
            Ok(answers) => {
                if !config.probe_dns_expected.is_empty() {
                    let mismatch = config
                        .probe_dns_expected
                        .iter()
                        .all(|ip| !answers.contains(ip));
                    ev.dns_mismatch = Some(mismatch);
                } else {
                    ev.dns_mismatch = Some(answers.is_empty());
                }
                notes.push(format!("dns {name}: {} answers", answers.len()));
            }
            Err(e) => notes.push(format!("dns {name}: failed ({e})")),
        }
        measured += 1;
    }

    // Throughput collapse is only measured on the first TLS target (HTTP test
    // endpoint must be configured by the operator).
    if let Some(target) = config.probe_tls_targets.first() {
        if ev.tcp_ok.unwrap_or(true) && ev.tls_ok.unwrap_or(true) {
            let host = target.rsplit_once(':').map(|(h, _)| h).unwrap_or(target);
            let r = throughput::probe_http(target, host, timeout, limits.max_bytes);
            if let Some(collapse) = r.collapse {
                ev.throughput_collapse = Some(collapse);
                notes.push(format!("throughput {target}: {}", r.label()));
            }
            measured += 1;
        }
    }

    if ev.rst_indicator.is_some() || ev.tls_ok.is_some() {
        let indicator = active_probe::indicator(ev.rst_indicator, ev.tls_ok);
        ev.active_probe_indicator = Some(indicator);
    }

    // Whitelist heuristic requires an explicit "all external arms failed"
    // signal; a single failed probe never sets it.
    ev.external_all_failed = None;
    ev.samples = measured;
    ev.summary = crate::privacy::redact_line(&notes.join("; "));
    ev.label = ev.derive_label();
    Some(ev)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_targets_means_no_probe_and_no_traffic() {
        let cfg = BrainConfig::default();
        assert!(run_round(&cfg, ProbeLimits::default()).is_none());
    }

    #[test]
    fn evidence_features_encode_unknown_as_neutral() {
        let ev = ProbeEvidence::default();
        assert_eq!(ev.features().0, [0.0; 9]);
        let ev = ProbeEvidence {
            tcp_ok: Some(true),
            tls_ok: Some(false),
            ..ProbeEvidence::default()
        };
        let f = ev.features().0;
        assert_eq!(f[0], 1.0);
        assert_eq!(f[1], -1.0);
        assert_eq!(f[2], 0.0);
    }

    #[test]
    fn conservative_labels() {
        let mut ev = ProbeEvidence {
            tcp_ok: Some(false),
            tls_ok: Some(false),
            external_all_failed: Some(true),
            ..ProbeEvidence::default()
        };
        assert_eq!(ev.label, None);
        assert_eq!(ev.derive_label(), Some((Regime::WhitelistMode, 0.85)));
        ev.external_all_failed = None;
        assert_eq!(ev.derive_label(), None);
        let sni = ProbeEvidence {
            tcp_ok: Some(true),
            tls_ok: Some(false),
            sni_specific: Some(true),
            ..ProbeEvidence::default()
        };
        assert_eq!(sni.derive_label().unwrap().0, Regime::SniTlsBlocking);
        // Unknown/ambiguous evidence gets no label.
        let weak = ProbeEvidence {
            tcp_ok: Some(true),
            ..ProbeEvidence::default()
        };
        assert!(weak.derive_label().is_none());
    }

    #[test]
    fn evidence_json_round_trip() {
        let ev = ProbeEvidence {
            tcp_ok: Some(true),
            tls_ok: Some(false),
            sni_specific: Some(false),
            samples: 2,
            timestamp: 123,
            summary: "tcp example.com:443 ok".into(),
            label: Some((Regime::SniTlsBlocking, 0.9)),
            ..ProbeEvidence::default()
        };
        let j = ev.to_json();
        let ev2 = ProbeEvidence::from_json(&j).unwrap();
        assert_eq!(ev2.tcp_ok, Some(true));
        assert_eq!(ev2.sni_specific, Some(false));
        assert_eq!(ev2.label, ev.label);
        // Bounded summaries are redacted.
        assert!(crate::privacy::redact_line("tcp 1.1.1.1:443 ok") == "tcp 1.1.1.1:443 ok");
    }

    #[test]
    fn rate_limiter_blocks_fast_repeat() {
        let mut r = RateLimiter::new(500);
        assert!(r.allow());
        assert!(!r.allow());
    }
}
