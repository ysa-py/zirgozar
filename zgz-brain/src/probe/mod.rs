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
    /// QUIC Version Negotiation response seen on the configured UDP target.
    /// Informational only: a timeout is ambiguous and stays `None`.
    pub quic_vn: Option<bool>,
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
        o.set("quic_vn", opt(self.quic_vn));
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
        // `quic_vn` was added later; an older snapshot without it stays valid.
        let quic_vn = match v.get("quic_vn") {
            None | Some(crate::json::Value::Null) => None,
            Some(crate::json::Value::Bool(b)) => Some(*b),
            Some(_) => return None,
        };
        let samples = v.get("samples")?.as_f64()?;
        let timestamp = v.get("timestamp")?.as_f64()?;
        if !samples.is_finite() || !(0.0..=255.0).contains(&samples) {
            return None;
        }
        if !timestamp.is_finite() || timestamp < 0.0 {
            return None;
        }
        Some(ProbeEvidence {
            tcp_ok: opt("tcp_ok")?,
            tls_ok: opt("tls_ok")?,
            rst_indicator: opt("rst_indicator")?,
            sni_specific: opt("sni_specific")?,
            udp_ok: opt("udp_ok")?,
            quic_vn,
            dns_mismatch: opt("dns_mismatch")?,
            throughput_collapse: opt("throughput_collapse")?,
            active_probe_indicator: opt("active_probe_indicator")?,
            external_all_failed: opt("external_all_failed")?,
            label,
            samples: samples as u8,
            timestamp: timestamp as u64,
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

/// Derive the conservative "all external paths failed" signal only from
/// definitive measurements. A single failed probe is never enough: both TCP
/// and TLS must have been measured as failed, and no transport may have
/// succeeded. Unmeasured (`None`) or timed-out signals never flip it.
pub fn derive_external_all_failed(
    tcp_ok: Option<bool>,
    tls_ok: Option<bool>,
    udp_ok: Option<bool>,
) -> Option<bool> {
    if tcp_ok == Some(true) || tls_ok == Some(true) || udp_ok == Some(true) {
        return Some(false);
    }
    if tcp_ok == Some(false) && tls_ok == Some(false) {
        return Some(true);
    }
    None
}

/// Run one bounded probe round against the configured targets. Returns `None`
/// when no complete probe is configured (no traffic is generated in that
/// case). A DNS server without a name (or the reverse) counts as unconfigured.
pub fn run_round(config: &BrainConfig, limits: ProbeLimits) -> Option<ProbeEvidence> {
    let limits = limits.sanitized();
    let timeout = Duration::from_millis(limits.timeout_ms);
    let dns_configured = config.probe_dns_server.is_some() && config.probe_dns_name.is_some();
    let has_any = !config.probe_tcp_targets.is_empty()
        || !config.probe_tls_targets.is_empty()
        || !config.probe_udp_targets.is_empty()
        || config.probe_http_target.is_some()
        || dns_configured;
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
        // A plain UDP timeout is ambiguous and stays unmeasured (`None`)
        // instead of being reported as a working UDP path.
        ev.udp_ok = if r.responded {
            Some(true)
        } else if r.error {
            Some(false)
        } else {
            None
        };
        notes.push(format!("udp {target}: {}", r.label()));
        let q = udp_quic::probe_quic(target, timeout);
        ev.quic_vn = if q.vn_responded {
            Some(true)
        } else if q.error {
            Some(false)
        } else {
            None
        };
        notes.push(format!(
            "quic-vn {target}: {} ({} versions)",
            q.label(),
            q.versions.len()
        ));
        measured += 1;
    }

    if let (Some(server), Some(name)) = (&config.probe_dns_server, &config.probe_dns_name) {
        let udp_answers = dns::query_a(server, name, timeout);
        let tcp_answers = dns::query_a_tcp(server, name, timeout);
        let primary = udp_answers.as_ref().ok().or(tcp_answers.as_ref().ok());
        let mut mismatch = false;
        match (&udp_answers, &tcp_answers) {
            (Ok(u), Ok(t)) => {
                notes.push(format!(
                    "dns {name}: udp {} answers, tcp {} answers",
                    u.len(),
                    t.len()
                ));
                if dns::answers_disagree(Some(u), Some(t)) {
                    mismatch = true;
                    notes.push("dns udp/tcp answers differ".into());
                }
            }
            (Ok(u), Err(_)) => {
                notes.push(format!("dns {name}: udp {} answers, tcp failed", u.len()))
            }
            (Err(_), Ok(t)) => {
                notes.push(format!("dns {name}: udp failed, tcp {} answers", t.len()))
            }
            (Err(eu), Err(et)) => notes.push(format!("dns {name}: failed (udp {eu}; tcp {et})")),
        }
        if let Some(trusted) = &config.probe_dns_trusted_server {
            if trusted != server {
                let r = dns::query_a(trusted, name, timeout)
                    .or_else(|_| dns::query_a_tcp(trusted, name, timeout));
                match (&r, primary) {
                    (Ok(tr), Some(p)) => {
                        notes.push(format!("dns trusted resolver: {} answers", tr.len()));
                        if dns::answers_disagree(Some(p), Some(tr)) {
                            mismatch = true;
                            notes.push("dns answers differ from trusted resolver".into());
                        }
                    }
                    (Err(_), _) => notes.push("dns trusted resolver: failed".into()),
                    _ => {}
                }
            }
        }
        if let Some(answers) = primary {
            if !config.probe_dns_expected.is_empty() {
                if config
                    .probe_dns_expected
                    .iter()
                    .all(|ip| !answers.contains(ip))
                {
                    mismatch = true;
                }
            } else if answers.is_empty() {
                mismatch = true;
            }
            ev.dns_mismatch = Some(mismatch);
        } else if ev.dns_mismatch.is_none() {
            // Both queries failed: this is not a measured integrity result.
            ev.dns_mismatch = None;
        }
        measured += 1;
    }

    // Throughput collapse needs a plain-HTTP endpoint. Use the explicit
    // `probe_http_target` when set; otherwise keep the old fallback to the
    // first TLS target so existing configurations behave as before.
    let http_probe = match &config.probe_http_target {
        Some(target) => Some((target.as_str(), true)),
        None => config
            .probe_tls_targets
            .first()
            .map(|target| (target.as_str(), false)),
    };
    if let Some((target, explicit)) = http_probe {
        if explicit || (ev.tcp_ok.unwrap_or(true) && ev.tls_ok.unwrap_or(true)) {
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
    ev.external_all_failed = derive_external_all_failed(ev.tcp_ok, ev.tls_ok, ev.udp_ok);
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
    fn external_all_failed_requires_two_definitive_failures() {
        assert_eq!(
            derive_external_all_failed(Some(false), Some(false), None),
            Some(true)
        );
        assert_eq!(derive_external_all_failed(Some(false), None, None), None);
        assert_eq!(
            derive_external_all_failed(Some(true), Some(false), None),
            Some(false)
        );
        assert_eq!(
            derive_external_all_failed(Some(false), Some(false), Some(true)),
            Some(false)
        );
        assert_eq!(derive_external_all_failed(None, None, None), None);
        // A full failure pattern derives the whitelist label; a timeout-only
        // UDP signal never creates a false Normal label.
        let ev = ProbeEvidence {
            tcp_ok: Some(false),
            tls_ok: Some(false),
            ..ProbeEvidence::default()
        };
        assert_eq!(ev.derive_label(), None);
        let ev = ProbeEvidence {
            tcp_ok: Some(false),
            tls_ok: Some(false),
            external_all_failed: Some(true),
            ..ProbeEvidence::default()
        };
        assert_eq!(ev.derive_label().unwrap().0, Regime::WhitelistMode);
        let unknown_udp = ProbeEvidence {
            tcp_ok: Some(true),
            tls_ok: Some(true),
            udp_ok: None,
            ..ProbeEvidence::default()
        };
        assert_eq!(unknown_udp.derive_label(), None);
    }

    #[test]
    fn dns_server_without_name_is_not_a_probe_target() {
        let cfg = BrainConfig {
            probe_dns_server: Some("127.0.0.1:5353".into()),
            ..BrainConfig::default()
        };
        assert!(run_round(&cfg, ProbeLimits::default()).is_none());
        let cfg = BrainConfig {
            probe_dns_name: Some("example.com".into()),
            ..BrainConfig::default()
        };
        assert!(run_round(&cfg, ProbeLimits::default()).is_none());
    }

    #[test]
    fn quic_vn_json_field_is_optional_for_old_snapshots() {
        let ev = ProbeEvidence {
            tcp_ok: Some(true),
            udp_ok: Some(true),
            quic_vn: Some(true),
            samples: 1,
            timestamp: 1,
            summary: "probe".into(),
            ..ProbeEvidence::default()
        };
        let mut j = ev.to_json();
        assert!(ProbeEvidence::from_json(&j).unwrap().quic_vn == Some(true));
        if let crate::json::Value::Obj(map) = &mut j {
            map.remove("quic_vn");
        }
        assert_eq!(ProbeEvidence::from_json(&j).unwrap().quic_vn, None);
    }

    fn fast_then_stalled_server(
        listener: std::net::TcpListener,
    ) -> (
        std::thread::JoinHandle<()>,
        std::sync::Arc<std::sync::atomic::AtomicBool>,
    ) {
        use std::io::{Read, Write};
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::sync::Arc;
        let stop = Arc::new(AtomicBool::new(false));
        let flag = Arc::clone(&stop);
        let handle = std::thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            let mut buf = [0u8; 1024];
            let _ = s.read(&mut buf);
            let chunk = vec![b'a'; 40_000];
            let _ = s.write_all(&chunk);
            let _ = s.flush();
            let _ = s.write_all(&chunk);
            // Keep the socket open until the assertion finishes, instead of a
            // fixed sleep that can expire before a loaded test process reads.
            let start = std::time::Instant::now();
            while !flag.load(Ordering::Relaxed) && start.elapsed() < Duration::from_secs(10) {
                std::thread::sleep(Duration::from_millis(10));
            }
        });
        (handle, stop)
    }

    #[test]
    fn explicit_http_probe_target_is_used_without_tls_target() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let (handle, stop) = fast_then_stalled_server(listener);
        let cfg = BrainConfig {
            probe_http_target: Some(addr.to_string()),
            ..BrainConfig::default()
        };
        let limits = ProbeLimits {
            timeout_ms: 250,
            max_bytes: 131_072,
            ..ProbeLimits::default()
        };
        let ev = run_round(&cfg, limits).expect("explicit HTTP target is a probe target");
        assert_eq!(ev.throughput_collapse, Some(true), "{ev:?}");
        assert!(ev.summary.contains("throughput"), "{}", ev.summary);
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        handle.join().unwrap();
    }

    #[test]
    fn throughput_falls_back_to_tls_target_when_http_target_unset() {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = std::sync::Arc::clone(&stop);
        let handle = std::thread::spawn(move || {
            // First connection: TLS first-flight probe -> answer with a
            // handshake record. Second connection: old HTTP throughput probe.
            let (mut s, _) = listener.accept().unwrap();
            let mut buf = [0u8; 512];
            let _ = s.read(&mut buf);
            let _ = s.write_all(&[0x16, 0x03, 0x03, 0x00, 0x04, 0x02, 0x00, 0x00, 0x00]);
            let (mut s, _) = listener.accept().unwrap();
            let mut buf = [0u8; 1024];
            let _ = s.read(&mut buf);
            let chunk = vec![b'a'; 40_000];
            let _ = s.write_all(&chunk);
            let _ = s.flush();
            let _ = s.write_all(&chunk);
            let start = std::time::Instant::now();
            while !flag.load(std::sync::atomic::Ordering::Relaxed)
                && start.elapsed() < Duration::from_secs(10)
            {
                std::thread::sleep(Duration::from_millis(10));
            }
        });
        let cfg = BrainConfig {
            probe_tls_targets: vec![addr.to_string()],
            ..BrainConfig::default()
        };
        let limits = ProbeLimits {
            timeout_ms: 250,
            max_bytes: 131_072,
            ..ProbeLimits::default()
        };
        let ev = run_round(&cfg, limits).expect("TLS target is still a probe target");
        assert_eq!(ev.tls_ok, Some(true), "{ev:?}");
        assert_eq!(ev.throughput_collapse, Some(true), "{ev:?}");
        assert!(ev.summary.contains("throughput"), "{}", ev.summary);
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        handle.join().unwrap();
    }

    #[test]
    fn evidence_json_rejects_negative_or_oversized_counts() {
        let ev = ProbeEvidence {
            samples: 1,
            timestamp: 10,
            summary: "probe".into(),
            ..ProbeEvidence::default()
        };
        let base = ev.to_json();
        let mut bad = base.clone();
        bad.set("samples", crate::json::Value::Num(-1.0));
        assert!(ProbeEvidence::from_json(&bad).is_none());
        let mut bad = base.clone();
        bad.set("samples", crate::json::Value::Num(300.0));
        assert!(ProbeEvidence::from_json(&bad).is_none());
        let mut bad = base.clone();
        bad.set("timestamp", crate::json::Value::Num(-1.0));
        assert!(ProbeEvidence::from_json(&bad).is_none());
        assert!(ProbeEvidence::from_json(&base).is_some());
    }

    #[test]
    fn rate_limiter_blocks_fast_repeat() {
        let mut r = RateLimiter::new(500);
        assert!(r.allow());
        assert!(!r.allow());
    }
}
