//! Configuration loading from UCI (`/etc/config/zirgozar`, section `brain`).
//!
//! Defaults are safe: the brain is disabled and active exploration is off.
//! Unknown keys are ignored and reported as warnings. Out-of-range numeric
//! values fall back to the default with a warning; they never reach the engine
//! unclamped.

use crate::bandit::BanditConfig;
use crate::context::AccessType;
use crate::safety::SafetyConfig;

#[derive(Debug, Clone, PartialEq)]
pub struct BrainConfig {
    /// `brain.enabled`: master switch. Default 0 (opt-in).
    pub enabled: bool,
    /// `brain.explore`: allow active exploration. Default 0.
    pub explore: bool,
    /// `brain.gamma`: discount factor in (0, 1]. Default 0.95.
    pub gamma: f64,
    /// `brain.probe_interval`: seconds between probe rounds. Minimum 60.
    pub probe_interval: u64,
    /// `brain.safe_mode`: stop adaptive changes. Default 0.
    pub safe_mode: bool,
    /// Advanced, safe defaults.
    pub alpha: f64,
    pub lkg_window_secs: u64,
    pub circuit_k: u32,
    pub min_confidence: f64,
    /// Explicit probe targets. Empty means no active probes are made.
    pub probe_tcp_targets: Vec<String>,
    pub probe_tls_targets: Vec<String>,
    pub probe_udp_targets: Vec<String>,
    /// Optional plain-HTTP endpoint (`host:port`) for the throughput-collapse
    /// probe. When empty, the first TLS target is used as before.
    pub probe_http_target: Option<String>,
    /// Optional plain DNS server (`ip:port`) and name for DNS integrity checks.
    pub probe_dns_server: Option<String>,
    pub probe_dns_name: Option<String>,
    /// Optional expected answers for that name (comma-separated IPs).
    pub probe_dns_expected: Vec<String>,
    /// Optional second, independently trusted resolver (`ip:port`). Answers
    /// that disagree with the first resolver mark `dns_mismatch`.
    pub probe_dns_trusted_server: Option<String>,
    /// Optional strategy context: ASN/access type used for anonymized cache
    /// keys and display. The raw ASN is never shown or persisted in clear.
    pub ctx_asn: Option<u32>,
    pub ctx_access: AccessType,
    pub state_dir: String,
    /// Real staged-apply integration (disabled by default). When enabled the
    /// daemon may apply a tuned desync preset through an external adapter and
    /// verify health before committing it. The LKG file and rollback command
    /// restore the previous configuration when verification fails.
    pub apply_enabled: bool,
    pub apply_config_path: String,
    pub apply_lkg_path: String,
    pub apply_validate_cmd: String,
    pub apply_apply_cmd: String,
    pub apply_health_cmd: String,
    pub apply_rollback_cmd: String,
    pub apply_timeout_ms: u64,
    /// Non-fatal notes collected while parsing.
    pub warnings: Vec<String>,
}

impl Default for BrainConfig {
    fn default() -> Self {
        BrainConfig {
            enabled: false,
            explore: false,
            gamma: 0.95,
            probe_interval: 300,
            safe_mode: false,
            alpha: 0.5,
            lkg_window_secs: 180,
            circuit_k: 3,
            min_confidence: 0.55,
            probe_tcp_targets: Vec::new(),
            probe_tls_targets: Vec::new(),
            probe_udp_targets: Vec::new(),
            probe_http_target: None,
            probe_dns_server: None,
            probe_dns_name: None,
            probe_dns_expected: Vec::new(),
            probe_dns_trusted_server: None,
            ctx_asn: None,
            ctx_access: AccessType::Unknown,
            state_dir: "/etc/zirgozar/brain-state".to_string(),
            apply_enabled: false,
            apply_config_path: String::new(),
            apply_lkg_path: String::new(),
            apply_validate_cmd: String::new(),
            apply_apply_cmd: String::new(),
            apply_health_cmd: String::new(),
            apply_rollback_cmd: String::new(),
            apply_timeout_ms: 5000,
            warnings: Vec::new(),
        }
    }
}

impl BrainConfig {
    pub fn bandit_config(&self) -> BanditConfig {
        BanditConfig {
            gamma: self.gamma,
            alpha: self.alpha,
            explore: self.explore,
            ..BanditConfig::default()
        }
        .sanitized()
    }

    pub fn apply_config(&self) -> crate::apply::ApplyConfig {
        let base = self.state_dir.trim_end_matches('/');
        crate::apply::ApplyConfig {
            config_path: self.apply_config_path.clone(),
            lkg_path: self.apply_lkg_path.clone(),
            validate_cmd: self.apply_validate_cmd.clone(),
            apply_cmd: self.apply_apply_cmd.clone(),
            health_cmd: self.apply_health_cmd.clone(),
            rollback_cmd: self.apply_rollback_cmd.clone(),
            timeout_ms: self.apply_timeout_ms.clamp(200, 30_000),
            confirm_window_secs: self.lkg_window_secs.clamp(1, 3600),
            confirm_interval_secs: 30,
            lock_path: format!("{base}/apply.lock"),
            journal_path: format!("{base}/apply-pending.json"),
            lock_wait_ms: 250,
        }
    }

    pub fn safety_config(&self) -> SafetyConfig {
        SafetyConfig {
            confirm_window_secs: self.lkg_window_secs,
            circuit_k: self.circuit_k,
            ..SafetyConfig::default()
        }
        .sanitized()
    }

    /// Parse the `brain` section from UCI text. Only options inside
    /// `config brain 'brain'` (or any `config brain`) are read.
    pub fn from_uci(text: &str) -> Self {
        let mut cfg = BrainConfig::default();
        let mut in_section = false;
        let mut seen: Vec<String> = Vec::new();
        for raw in text.lines() {
            let line = raw.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let mut parts = line.split_whitespace();
            let kw = match parts.next() {
                Some(k) => k,
                None => continue,
            };
            match kw {
                "config" => {
                    let kind = parts.next().unwrap_or("");
                    in_section = kind == "brain";
                }
                "option" | "list" if in_section => {
                    let key = parts.next().unwrap_or("");
                    let value = unquote(parts.collect::<Vec<_>>().join(" ").trim());
                    seen.push(key.to_string());
                    match key {
                        "enabled" => {
                            cfg.enabled = parse_bool(&value, cfg.enabled, key, &mut cfg.warnings)
                        }
                        "explore" => {
                            cfg.explore = parse_bool(&value, cfg.explore, key, &mut cfg.warnings)
                        }
                        "safe_mode" => {
                            cfg.safe_mode =
                                parse_bool(&value, cfg.safe_mode, key, &mut cfg.warnings)
                        }
                        "gamma" => {
                            cfg.gamma =
                                parse_f64_range(&value, cfg.gamma, 0.5, 1.0, key, &mut cfg.warnings)
                        }
                        "probe_interval" => {
                            cfg.probe_interval = parse_u64_range(
                                &value,
                                cfg.probe_interval,
                                60,
                                86_400,
                                key,
                                &mut cfg.warnings,
                            )
                        }
                        "alpha" => {
                            cfg.alpha =
                                parse_f64_range(&value, cfg.alpha, 0.0, 2.0, key, &mut cfg.warnings)
                        }
                        "lkg_window_secs" | "confirm_window_secs" => {
                            cfg.lkg_window_secs = parse_u64_range(
                                &value,
                                cfg.lkg_window_secs,
                                1,
                                3600,
                                key,
                                &mut cfg.warnings,
                            )
                        }
                        "circuit_k" => {
                            cfg.circuit_k = parse_u64_range(
                                &value,
                                cfg.circuit_k as u64,
                                1,
                                100,
                                key,
                                &mut cfg.warnings,
                            ) as u32
                        }
                        "min_confidence" => {
                            cfg.min_confidence = parse_f64_range(
                                &value,
                                cfg.min_confidence,
                                0.3,
                                0.99,
                                key,
                                &mut cfg.warnings,
                            )
                        }
                        "probe_tcp_targets" => {
                            cfg.probe_tcp_targets = parse_targets(&value, &mut cfg.warnings)
                        }
                        "probe_tls_targets" => {
                            cfg.probe_tls_targets = parse_targets(&value, &mut cfg.warnings)
                        }
                        "probe_udp_targets" => {
                            cfg.probe_udp_targets = parse_targets(&value, &mut cfg.warnings)
                        }
                        "probe_http_target" => {
                            if value.is_empty() {
                                cfg.probe_http_target = None;
                            } else if valid_target(&value) {
                                cfg.probe_http_target = Some(value);
                            } else {
                                cfg.warnings.push(
                                    "brain.probe_http_target: must be host:port; ignored".into(),
                                );
                            }
                        }
                        "probe_dns_server" => {
                            if value.is_empty() {
                                cfg.probe_dns_server = None;
                            } else if valid_dns_server(&value) {
                                cfg.probe_dns_server = Some(value);
                            } else {
                                cfg.warnings.push(
                                    "brain.probe_dns_server: must be a literal ip:port; ignored"
                                        .into(),
                                );
                            }
                        }
                        "probe_dns_name" => {
                            if value.is_empty() {
                                cfg.probe_dns_name = None;
                            } else if crate::probe::dns::build_query(&value, 0).is_ok() {
                                cfg.probe_dns_name = Some(value);
                            } else {
                                cfg.warnings
                                    .push("brain.probe_dns_name: invalid DNS name; ignored".into());
                            }
                        }
                        "probe_dns_trusted_server" => {
                            if value.is_empty() {
                                cfg.probe_dns_trusted_server = None;
                            } else if valid_dns_server(&value) {
                                cfg.probe_dns_trusted_server = Some(value);
                            } else {
                                cfg.warnings.push(
                                    "brain.probe_dns_trusted_server: must be a literal ip:port; ignored"
                                        .into(),
                                );
                            }
                        }
                        "probe_dns_expected" => {
                            let mut expected = Vec::new();
                            for item in value.split(',').map(str::trim).filter(|s| !s.is_empty()) {
                                if item.parse::<std::net::IpAddr>().is_ok() {
                                    if !expected.contains(&item.to_string()) {
                                        expected.push(item.to_string());
                                    }
                                } else {
                                    cfg.warnings.push(
                                        "brain.probe_dns_expected: invalid IP address ignored"
                                            .into(),
                                    );
                                }
                            }
                            cfg.probe_dns_expected = expected;
                        }
                        "context_asn" => {
                            if value.is_empty() {
                                cfg.ctx_asn = None;
                            } else {
                                match value.parse::<u32>() {
                                    Ok(v) if v > 0 => cfg.ctx_asn = Some(v),
                                    _ => cfg.warnings.push(
                                        "brain.context_asn: invalid ASN (expected 1..4294967295); ignored"
                                            .into(),
                                    ),
                                }
                            }
                        }
                        "context_access" => match value.as_str() {
                            "mobile" | "fixed" | "unknown" | "" => {
                                cfg.ctx_access = AccessType::from_str(&value)
                            }
                            _ => cfg.warnings.push(
                                "brain.context_access: expected mobile, fixed or unknown; ignored"
                                    .into(),
                            ),
                        },
                        "state_dir" => {
                            if value.starts_with('/') && !value.contains("..") {
                                cfg.state_dir = value;
                            } else {
                                cfg.warnings
                                    .push("brain.state_dir: ignored non-absolute path".into());
                            }
                        }
                        "apply_enabled" => {
                            cfg.apply_enabled =
                                parse_bool(&value, cfg.apply_enabled, key, &mut cfg.warnings)
                        }
                        "apply_timeout_ms" => {
                            cfg.apply_timeout_ms = parse_u64_range(
                                &value,
                                cfg.apply_timeout_ms,
                                200,
                                30_000,
                                key,
                                &mut cfg.warnings,
                            )
                        }
                        "apply_config_path" | "apply_lkg_path" | "apply_validate_cmd"
                        | "apply_apply_cmd" | "apply_health_cmd" | "apply_rollback_cmd" => {
                            if value.is_empty()
                                || (value.starts_with('/')
                                    && !value.contains("..")
                                    && !value.contains(char::is_whitespace))
                            {
                                match key {
                                    "apply_config_path" => cfg.apply_config_path = value,
                                    "apply_lkg_path" => cfg.apply_lkg_path = value,
                                    "apply_validate_cmd" => cfg.apply_validate_cmd = value,
                                    "apply_apply_cmd" => cfg.apply_apply_cmd = value,
                                    "apply_health_cmd" => cfg.apply_health_cmd = value,
                                    "apply_rollback_cmd" => cfg.apply_rollback_cmd = value,
                                    _ => {}
                                }
                            } else {
                                cfg.warnings
                                    .push(format!("brain.{key}: ignored invalid absolute path"));
                            }
                        }
                        // Legacy aliases kept for forward/backward compatibility.
                        "interval" => {
                            cfg.probe_interval = parse_u64_range(
                                &value,
                                cfg.probe_interval,
                                60,
                                86_400,
                                "interval",
                                &mut cfg.warnings,
                            )
                        }
                        _ => cfg
                            .warnings
                            .push(format!("brain.{key}: unknown option ignored")),
                    }
                }
                _ => {}
            }
        }
        let _ = seen;
        cfg.gamma = cfg.gamma.clamp(0.5, 1.0);
        cfg.probe_interval = cfg.probe_interval.clamp(60, 86_400);
        cfg
    }

    pub fn read(path: &std::path::Path) -> std::io::Result<Self> {
        let text = std::fs::read_to_string(path)?;
        Ok(Self::from_uci(&text))
    }
}

fn unquote(s: &str) -> String {
    let s = s.trim();
    if s.len() >= 2
        && ((s.starts_with('\'') && s.ends_with('\'')) || (s.starts_with('"') && s.ends_with('"')))
    {
        s[1..s.len() - 1].to_string()
    } else {
        s.to_string()
    }
}

fn parse_bool(value: &str, default: bool, key: &str, warnings: &mut Vec<String>) -> bool {
    match value {
        "1" | "true" | "yes" | "on" => true,
        "0" | "false" | "no" | "off" | "" => false,
        _ => {
            warnings.push(format!("brain.{key}: invalid boolean, using default"));
            default
        }
    }
}

fn parse_u64_range(
    value: &str,
    default: u64,
    min: u64,
    max: u64,
    key: &str,
    warnings: &mut Vec<String>,
) -> u64 {
    match value.parse::<u64>() {
        Ok(v) if (min..=max).contains(&v) => v,
        _ => {
            warnings.push(format!(
                "brain.{key}: value out of range [{min}, {max}], using default"
            ));
            default
        }
    }
}

fn parse_f64_range(
    value: &str,
    default: f64,
    min: f64,
    max: f64,
    key: &str,
    warnings: &mut Vec<String>,
) -> f64 {
    match value.parse::<f64>() {
        Ok(v) if v.is_finite() && (min..=max).contains(&v) => v,
        _ => {
            warnings.push(format!(
                "brain.{key}: value out of range [{min}, {max}], using default"
            ));
            default
        }
    }
}

/// Targets are `host:port`. Only syntactically valid entries are kept; invalid
/// entries are reported and dropped so a typo never becomes unsolicited traffic.
fn parse_targets(value: &str, warnings: &mut Vec<String>) -> Vec<String> {
    let mut out = Vec::new();
    for item in value.split(|c: char| c == ',' || c.is_whitespace()) {
        let item = item.trim();
        if item.is_empty() {
            continue;
        }
        if valid_target(item) {
            if !out.contains(&item.to_string()) {
                out.push(item.to_string());
            }
        } else {
            warnings.push(format!(
                "invalid probe target ignored: {}",
                crate::privacy::redact_token(item)
            ));
        }
    }
    out
}

/// DNS probe server addresses must be literal `ip:port`: no hostname lookup
/// is done for them (that would need a resolver, which is the thing under
/// test).
fn valid_dns_server(t: &str) -> bool {
    valid_target(t) && t.parse::<std::net::SocketAddr>().is_ok()
}

pub fn valid_target(t: &str) -> bool {
    if t.len() > 255 || t.contains("://") || t.contains('/') || t.contains('@') {
        return false;
    }
    let (host, port) = match t.rsplit_once(':') {
        Some((h, p)) => (h, p),
        None => return false,
    };
    if host.is_empty() || host.starts_with('-') {
        return false;
    }
    let port_ok = port.parse::<u16>().map(|p| p > 0).unwrap_or(false);
    if !port_ok {
        return false;
    }
    host.chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | ':' | '[' | ']'))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defaults_are_safe() {
        let c = BrainConfig::default();
        assert!(!c.enabled);
        assert!(!c.explore);
        assert!(!c.safe_mode);
        assert_eq!(c.probe_interval, 300);
        assert_eq!(c.lkg_window_secs, 180);
        assert!(c.probe_tcp_targets.is_empty());
    }

    #[test]
    fn parses_uci_section_and_ignores_other_sections() {
        let text = r#"
config zirgozar 'main'
	option enabled '1'
	option explore '1'

config brain 'brain'
	option enabled '1'
	option explore '0'
	option gamma '0.9'
	option probe_interval '120'
	option safe_mode '0'
	option probe_tcp_targets 'example.com:443, bad target, 1.1.1.1:443'
	option mystery 'x'
"#;
        let c = BrainConfig::from_uci(text);
        assert!(c.enabled);
        assert!(!c.explore);
        assert!((c.gamma - 0.9).abs() < 1e-9);
        assert_eq!(c.probe_interval, 120);
        assert_eq!(c.probe_tcp_targets, vec!["example.com:443", "1.1.1.1:443"]);
        assert!(c.warnings.iter().any(|w| w.contains("mystery")));
        assert!(c
            .warnings
            .iter()
            .any(|w| w.contains("invalid probe target")));
    }

    #[test]
    fn clamps_bad_values_to_defaults() {
        let text = r#"
config brain 'brain'
	option gamma '7'
	option probe_interval '1'
	option circuit_k '0'
	option enabled 'maybe'
	option state_dir '../etc'
"#;
        let c = BrainConfig::from_uci(text);
        assert_eq!(c.gamma, 0.95);
        assert_eq!(c.probe_interval, 300);
        assert_eq!(c.circuit_k, 3);
        assert!(!c.enabled);
        assert_eq!(c.state_dir, "/etc/zirgozar/brain-state");
        assert!(c.warnings.len() >= 5);
    }

    #[test]
    fn dns_and_context_options_validate() {
        let text = r#"
config brain 'brain'
	option probe_dns_server '1.1.1.1:53'
	option probe_dns_name 'example.com'
	option probe_dns_trusted_server '9.9.9.9:53'
	option probe_dns_expected '93.184.216.34, 2606:2800:220:1:248:1893:25c8:1946'
	option context_asn '12345'
	option context_access 'mobile'
"#;
        let c = BrainConfig::from_uci(text);
        assert_eq!(c.probe_dns_server.as_deref(), Some("1.1.1.1:53"));
        assert_eq!(c.probe_dns_name.as_deref(), Some("example.com"));
        assert_eq!(c.probe_dns_trusted_server.as_deref(), Some("9.9.9.9:53"));
        assert_eq!(c.probe_dns_expected.len(), 2);
        assert_eq!(c.ctx_asn, Some(12345));
        assert_eq!(c.ctx_access, AccessType::Mobile);
        assert!(c.warnings.is_empty(), "{:?}", c.warnings);

        let bad = r#"
config brain 'brain'
	option probe_dns_server 'resolver.example.com:53'
	option probe_dns_name 'bad..name'
	option probe_dns_trusted_server 'not-an-address'
	option context_asn '0'
	option context_access 'satellite'
"#;
        let c = BrainConfig::from_uci(bad);
        assert!(c.probe_dns_server.is_none());
        assert!(c.probe_dns_name.is_none());
        assert!(c.probe_dns_trusted_server.is_none());
        assert!(c.ctx_asn.is_none());
        assert_eq!(c.ctx_access, AccessType::Unknown);
        assert_eq!(c.warnings.len(), 5, "{:?}", c.warnings);
    }

    #[test]
    fn dns_expected_rejects_non_ip_entries() {
        let text = r#"
config brain 'brain'
	option probe_dns_expected '93.184.216.34, not-an-ip, 93.184.216.34, 2606:2800:220:1:248:1893:25c8:1946'
"#;
        let c = BrainConfig::from_uci(text);
        assert_eq!(c.probe_dns_expected.len(), 2);
        assert_eq!(c.probe_dns_expected[0], "93.184.216.34");
        assert!(c.probe_dns_expected[1].contains(':'));
        assert_eq!(c.warnings.len(), 1, "{:?}", c.warnings);
        assert!(c.warnings[0].contains("probe_dns_expected"));
    }

    #[test]
    fn http_probe_target_is_optional_and_validated() {
        let c = BrainConfig::from_uci("config brain 'brain'\n");
        assert!(c.probe_http_target.is_none());
        let c = BrainConfig::from_uci(
            "config brain 'brain'\n\toption probe_http_target 'example.com:8080'\n",
        );
        assert_eq!(c.probe_http_target.as_deref(), Some("example.com:8080"));
        assert!(c.warnings.is_empty(), "{:?}", c.warnings);
        let c = BrainConfig::from_uci(
            "config brain 'brain'\n\toption probe_http_target 'http://bad/path'\n",
        );
        assert!(c.probe_http_target.is_none());
        assert!(c.warnings.iter().any(|w| w.contains("probe_http_target")));
    }

    #[test]
    fn target_validation() {
        assert!(valid_target("example.com:443"));
        assert!(valid_target("1.1.1.1:53"));
        assert!(valid_target("[2606:4700:4700::1111]:443"));
        assert!(!valid_target("http://example.com:443"));
        assert!(!valid_target("user@example.com:443"));
        assert!(!valid_target("example.com"));
        assert!(!valid_target("example.com:0"));
        assert!(!valid_target("-bad.com:443"));
    }
}
