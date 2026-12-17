//! Local diagnostics and bounded quick-fix.
//!
//! `check` is read-only: it inspects configuration, the state directory and the
//! snapshot, and reports findings. It never sends network traffic and never
//! changes configuration. `fix` applies only safe local repairs: create or
//! tighten the private state directory, remove stale temporary files left by an
//! interrupted atomic write, tighten a loose snapshot mode to 0600 and
//! quarantine an invalid snapshot beside the original file (mode 0600) instead
//! of deleting it.
//!
//! The check catalogue has 16 fixed checks: `enabled`, `config`, `state_dir`,
//! `state_dir_perms`, `state_dir_writable`, `snapshot`, `snapshot_perms`,
//! `safe_mode`, `probe_targets`, `dns_pair`, `probe_interval`, `lkg_window`,
//! `circuit_k`, `explore`, `context` and `clock`.

use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::config::BrainConfig;
use crate::json::Value;
use crate::privacy;
use crate::state::{read_snapshot, StateError};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Severity {
    Ok,
    Warn,
    Error,
}

impl Severity {
    pub fn as_str(self) -> &'static str {
        match self {
            Severity::Ok => "ok",
            Severity::Warn => "warn",
            Severity::Error => "error",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Finding {
    pub id: &'static str,
    pub severity: Severity,
    pub detail: String,
}

impl Finding {
    pub fn to_json(&self) -> Value {
        let mut o = Value::obj();
        o.set("id", Value::Str(self.id.to_string()));
        o.set("severity", Value::Str(self.severity.as_str().to_string()));
        o.set("detail", Value::Str(privacy::redact_line(&self.detail)));
        o
    }
}

fn state_dir_is_safe(cfg: &BrainConfig) -> bool {
    cfg.state_dir.starts_with('/') && !cfg.state_dir.contains("..")
}

fn ok(id: &'static str, detail: impl Into<String>) -> Finding {
    Finding {
        id,
        severity: Severity::Ok,
        detail: detail.into(),
    }
}

fn warn(id: &'static str, detail: impl Into<String>) -> Finding {
    Finding {
        id,
        severity: Severity::Warn,
        detail: detail.into(),
    }
}

fn error(id: &'static str, detail: impl Into<String>) -> Finding {
    Finding {
        id,
        severity: Severity::Error,
        detail: detail.into(),
    }
}

#[cfg(unix)]
fn file_mode(path: &Path) -> Option<u32> {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path)
        .ok()
        .map(|m| m.permissions().mode() & 0o777)
}

/// Read-only diagnostics.
pub fn check(cfg: &BrainConfig, state_path: &Path) -> Vec<Finding> {
    let mut out = Vec::new();

    // 1. enabled
    out.push(if cfg.enabled {
        ok("enabled", "brain.enabled=1")
    } else {
        ok(
            "enabled",
            "brain.enabled=0 (disabled; no adaptive behaviour runs)",
        )
    });

    // 2. config warnings (one finding per warning; one ok finding when clean)
    if cfg.warnings.is_empty() {
        out.push(ok("config", "no configuration warnings"));
    } else {
        for w in &cfg.warnings {
            out.push(warn("config", w.clone()));
        }
    }

    // 3. state_dir path / type
    if !state_dir_is_safe(cfg) {
        out.push(error(
            "state_dir",
            "brain.state_dir must be an absolute path without '..'",
        ));
    } else {
        let dir = Path::new(&cfg.state_dir);
        match std::fs::metadata(dir) {
            Ok(meta) if !meta.is_dir() => out.push(error(
                "state_dir",
                "brain.state_dir exists but is not a directory",
            )),
            Ok(_) => out.push(ok("state_dir", "state directory exists")),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                out.push(ok("state_dir", "state directory not created yet"))
            }
            Err(e) => out.push(warn(
                "state_dir",
                format!("state directory cannot be read: {e}"),
            )),
        }
    }

    // 4. state_dir permissions
    #[cfg(unix)]
    {
        let dir = Path::new(&cfg.state_dir);
        if state_dir_is_safe(cfg) {
            if let Some(mode) = file_mode(dir) {
                if std::fs::metadata(dir).map(|m| m.is_dir()).unwrap_or(false) {
                    if mode & 0o077 != 0 {
                        out.push(warn(
                            "state_dir_perms",
                            format!("state directory permissions are {mode:04o}; expected 0700"),
                        ));
                    } else {
                        out.push(ok(
                            "state_dir_perms",
                            "state directory has private permissions (0700)",
                        ));
                    }
                } else {
                    out.push(ok(
                        "state_dir_perms",
                        "not a directory; permissions not checked",
                    ));
                }
            } else {
                out.push(ok("state_dir_perms", "state directory not created yet"));
            }
        } else {
            out.push(warn(
                "state_dir_perms",
                "unsafe state directory path; permissions not checked",
            ));
        }
    }
    #[cfg(not(unix))]
    {
        out.push(ok(
            "state_dir_perms",
            "permissions not checked on this platform",
        ));
    }

    // 5. state_dir writable
    #[cfg(unix)]
    {
        let dir = Path::new(&cfg.state_dir);
        if state_dir_is_safe(cfg) {
            if let Some(mode) = file_mode(dir) {
                if std::fs::metadata(dir).map(|m| m.is_dir()).unwrap_or(false) {
                    if mode & 0o200 == 0 {
                        out.push(warn(
                            "state_dir_writable",
                            format!("state directory mode {mode:04o} has no owner write bit"),
                        ));
                    } else {
                        out.push(ok(
                            "state_dir_writable",
                            "state directory is writable by owner",
                        ));
                    }
                } else {
                    out.push(ok(
                        "state_dir_writable",
                        "not a directory; writability not checked",
                    ));
                }
            } else {
                out.push(ok("state_dir_writable", "state directory not created yet"));
            }
        } else {
            out.push(warn(
                "state_dir_writable",
                "unsafe state directory path; writability not checked",
            ));
        }
    }
    #[cfg(not(unix))]
    {
        out.push(ok(
            "state_dir_writable",
            "writability not checked on this platform",
        ));
    }

    // 6. snapshot validity
    match read_snapshot(state_path) {
        Ok(_) => out.push(ok("snapshot", "snapshot checksum and version are valid")),
        Err(StateError::Missing) => out.push(ok("snapshot", "no snapshot yet")),
        Err(e) => out.push(error(
            "snapshot",
            format!("snapshot rejected: {e} (original file preserved)"),
        )),
    }

    // 7. snapshot permissions
    #[cfg(unix)]
    {
        if state_path.exists() {
            match file_mode(state_path) {
                Some(mode) if mode & 0o077 != 0 => out.push(warn(
                    "snapshot_perms",
                    format!("snapshot permissions are {mode:04o}; expected 0600"),
                )),
                Some(mode) => out.push(ok(
                    "snapshot_perms",
                    format!("snapshot permissions are private ({mode:04o})"),
                )),
                None => out.push(warn(
                    "snapshot_perms",
                    "snapshot permissions cannot be read",
                )),
            }
        } else {
            out.push(ok("snapshot_perms", "no snapshot yet"));
        }
    }
    #[cfg(not(unix))]
    {
        out.push(ok(
            "snapshot_perms",
            "permissions not checked on this platform",
        ));
    }

    // 8. safe_mode
    if cfg.safe_mode {
        out.push(warn(
            "safe_mode",
            "safe mode is active: adaptive changes stopped, management access kept",
        ));
    } else {
        out.push(ok("safe_mode", "safe mode is off"));
    }

    // 9. probe_targets
    let targets = cfg.probe_tcp_targets.len()
        + cfg.probe_tls_targets.len()
        + cfg.probe_udp_targets.len()
        + usize::from(cfg.probe_http_target.is_some())
        + usize::from(cfg.probe_dns_server.is_some() && cfg.probe_dns_name.is_some());
    out.push(if targets == 0 {
        ok(
            "probe_targets",
            "no probe targets configured; no active probe traffic is generated",
        )
    } else {
        ok(
            "probe_targets",
            format!("{targets} probe target(s) configured"),
        )
    });

    // 10. dns_pair: a DNS server/name/trusted server must be paired
    let dns_pair_ok = matches!(
        (
            cfg.probe_dns_server.is_some(),
            cfg.probe_dns_name.is_some(),
            cfg.probe_dns_trusted_server.is_some(),
        ),
        (true, true, _) | (false, false, false)
    );
    out.push(if !dns_pair_ok {
        warn(
            "dns_pair",
            "DNS probe is incomplete: set probe_dns_server and probe_dns_name together (and probe_dns_trusted_server only with them)",
        )
    } else {
        ok(
            "dns_pair",
            if cfg.probe_dns_server.is_some() {
                "DNS probe pair is complete"
            } else {
                "no DNS probe configured"
            },
        )
    });

    // 11. probe_interval
    if (60..=86_400).contains(&cfg.probe_interval) {
        out.push(ok(
            "probe_interval",
            format!("probe_interval={}s", cfg.probe_interval),
        ));
    } else {
        out.push(warn(
            "probe_interval",
            format!("probe_interval={} outside [60, 86400]", cfg.probe_interval),
        ));
    }

    // 12. lkg_window
    if (1..=3600).contains(&cfg.lkg_window_secs) {
        out.push(ok(
            "lkg_window",
            format!("lkg_window_secs={}s", cfg.lkg_window_secs),
        ));
    } else {
        out.push(warn(
            "lkg_window",
            format!("lkg_window_secs={} outside [1, 3600]", cfg.lkg_window_secs),
        ));
    }

    // 13. circuit_k
    if (1..=100).contains(&cfg.circuit_k) {
        out.push(ok("circuit_k", format!("circuit_k={}", cfg.circuit_k)));
    } else {
        out.push(warn(
            "circuit_k",
            format!("circuit_k={} outside [1, 100]", cfg.circuit_k),
        ));
    }

    // 14. explore
    out.push(if cfg.explore && !cfg.enabled {
        warn(
            "explore",
            "brain.explore=1 has no effect while brain.enabled=0",
        )
    } else if cfg.explore {
        ok(
            "explore",
            "exploration is enabled (active probes only to configured targets)",
        )
    } else {
        ok("explore", "exploration is off")
    });

    // 15. context (display-safe; never prints the raw ASN)
    out.push(ok(
        "context",
        format!(
            "asn={}, access={} (bucketed by UTC 6-hour window)",
            if cfg.ctx_asn.is_some() {
                "known"
            } else {
                "unknown"
            },
            cfg.ctx_access.as_str()
        ),
    ));

    // 16. clock
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    if (1_700_000_000..=4_102_444_800).contains(&now) {
        out.push(ok("clock", "system clock is within the expected range"));
    } else {
        out.push(warn(
            "clock",
            "system clock is far from the expected range; timestamps may be wrong",
        ));
    }

    out
}

pub fn has_errors(findings: &[Finding]) -> bool {
    findings.iter().any(|f| f.severity == Severity::Error)
}

/// The 16 check ids this doctor always emits (plus one extra `config` finding
/// per additional configuration warning).
pub const CHECK_IDS: [&str; 16] = [
    "enabled",
    "config",
    "state_dir",
    "state_dir_perms",
    "state_dir_writable",
    "snapshot",
    "snapshot_perms",
    "safe_mode",
    "probe_targets",
    "dns_pair",
    "probe_interval",
    "lkg_window",
    "circuit_k",
    "explore",
    "context",
    "clock",
];

/// Safe local repairs. Returns the list of applied actions; no network, no UCI
/// change.
pub fn fix(cfg: &BrainConfig, state_path: &Path) -> Result<Vec<String>, String> {
    if !state_dir_is_safe(cfg) {
        return Err("brain.state_dir must be an absolute path without '..'".into());
    }
    let dir = Path::new(&cfg.state_dir);
    let mut actions = Vec::new();
    if !dir.exists() {
        crate::state::ensure_private_dir(dir).map_err(|e| format!("{e}"))?;
        actions.push(format!("created private state directory {}", cfg.state_dir));
    } else {
        if !dir.is_dir() {
            return Err("brain.state_dir exists but is not a directory".into());
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(dir)
                .map_err(|e| format!("{e}"))?
                .permissions()
                .mode()
                & 0o777;
            if mode & 0o077 != 0 {
                std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
                    .map_err(|e| format!("{e}"))?;
                actions.push("set state directory permissions to 0700".into());
            }
        }
    }
    let prefix = format!(
        ".{}.tmp.",
        state_path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("state.json")
    );
    if let Ok(entries) = std::fs::read_dir(dir) {
        for entry in entries.flatten() {
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if name.starts_with(&prefix) && std::fs::remove_file(entry.path()).is_ok() {
                actions.push(format!("removed stale temporary file {name}"));
            }
        }
    }
    if state_path.exists() {
        match read_snapshot(state_path) {
            Ok(_) => {
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    if let Some(mode) = file_mode(state_path) {
                        if mode & 0o077 != 0 {
                            std::fs::set_permissions(
                                state_path,
                                std::fs::Permissions::from_mode(0o600),
                            )
                            .map_err(|e| format!("{e}"))?;
                            actions.push(format!(
                                "tightened snapshot permissions from {mode:04o} to 0600"
                            ));
                        }
                    }
                }
            }
            Err(e) => {
                let quarantine = quarantine_path(state_path);
                if std::fs::rename(state_path, &quarantine).is_ok() {
                    #[cfg(unix)]
                    {
                        use std::os::unix::fs::PermissionsExt;
                        let _ = std::fs::set_permissions(
                            &quarantine,
                            std::fs::Permissions::from_mode(0o600),
                        );
                    }
                    actions.push(format!(
                        "quarantined invalid snapshot ({}); original kept as {}",
                        e,
                        quarantine
                            .file_name()
                            .and_then(|n| n.to_str())
                            .unwrap_or("state.json.corrupt")
                    ));
                }
            }
        }
    }
    Ok(actions)
}

fn quarantine_path(state_path: &Path) -> PathBuf {
    let mut name = state_path
        .file_name()
        .map(|n| n.to_os_string())
        .unwrap_or_else(|| "state.json".into());
    name.push(".corrupt");
    state_path.with_file_name(name)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "zgz-brain-doctor-{}-{}-{}",
            tag,
            std::process::id(),
            nanos
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn check_reports_defaults_clean_and_has_16_categories() {
        let dir = temp_dir("clean");
        let cfg = BrainConfig {
            state_dir: dir.join("state").to_string_lossy().to_string(),
            ..BrainConfig::default()
        };
        let findings = check(&cfg, &dir.join("state").join("state.json"));
        assert!(!has_errors(&findings));
        assert!(findings.iter().any(|f| f.id == "probe_targets"));
        assert!(findings.iter().any(|f| f.id == "snapshot"));
        for id in CHECK_IDS {
            assert!(findings.iter().any(|f| f.id == id), "missing check id {id}");
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn flags_loose_dir_snapshot_and_dns_pair() {
        let dir = temp_dir("loose");
        let state = dir.join("state");
        std::fs::create_dir_all(&state).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&state, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        let path = state.join("state.json");
        let cfg = BrainConfig {
            state_dir: state.to_string_lossy().to_string(),
            probe_dns_server: Some("1.1.1.1:53".into()),
            explore: true,
            ..BrainConfig::default()
        };
        let findings = check(&cfg, &path);
        for id in [
            "state_dir_perms",
            "snapshot_perms",
            "dns_pair",
            "explore",
            "context",
            "clock",
        ] {
            assert!(findings.iter().any(|f| f.id == id), "missing check id {id}");
        }
        assert!(findings
            .iter()
            .any(|f| f.id == "state_dir_perms" && f.severity == Severity::Warn));
        assert!(findings
            .iter()
            .any(|f| f.id == "dns_pair" && f.severity == Severity::Warn));
        assert!(findings
            .iter()
            .any(|f| f.id == "explore" && f.severity == Severity::Warn));
        // No raw ASN is ever printed in the context finding.
        let ctx_finding = findings.iter().find(|f| f.id == "context").unwrap();
        assert!(ctx_finding.detail.contains("access=unknown"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn check_flags_corrupt_snapshot_and_fix_quarantines_it() {
        let dir = temp_dir("corrupt");
        let state = dir.join("state");
        std::fs::create_dir_all(&state).unwrap();
        let path = state.join("state.json");
        std::fs::write(&path, b"not a snapshot").unwrap();
        let cfg = BrainConfig {
            state_dir: state.to_string_lossy().to_string(),
            ..BrainConfig::default()
        };
        let findings = check(&cfg, &path);
        assert!(has_errors(&findings));
        assert!(findings
            .iter()
            .any(|f| f.id == "snapshot" && f.severity == Severity::Error));
        let actions = fix(&cfg, &path).unwrap();
        assert!(actions.iter().any(|a| a.contains("quarantined")));
        assert!(!path.exists());
        let q = state.join("state.json.corrupt");
        assert!(q.exists());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&q).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
        let after = check(&cfg, &path);
        assert!(!has_errors(&after));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn fix_creates_private_dir_removes_stale_temp_and_tightens_snapshot() {
        let dir = temp_dir("fix");
        let state = dir.join("state");
        let cfg = BrainConfig {
            state_dir: state.to_string_lossy().to_string(),
            ..BrainConfig::default()
        };
        let path = state.join("state.json");
        let actions = fix(&cfg, &path).unwrap();
        assert!(actions.iter().any(|a| a.contains("created private")));
        std::fs::write(state.join(".state.json.tmp.123.456"), b"partial").unwrap();
        let actions2 = fix(&cfg, &path).unwrap();
        assert!(actions2.iter().any(|a| a.contains("removed stale")));
        assert!(!state.join(".state.json.tmp.123.456").exists());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&state).unwrap().permissions().mode() & 0o777,
                0o700
            );
            // A valid but world-readable snapshot is tightened, not deleted.
            let snap = crate::state::encode(&crate::json::Value::obj());
            std::fs::write(&path, snap.as_bytes()).unwrap();
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
            let actions3 = fix(&cfg, &path).unwrap();
            assert!(actions3.iter().any(|a| a.contains("tightened snapshot")));
            assert_eq!(
                std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn fix_refuses_state_dir_that_is_a_file() {
        let dir = temp_dir("notdir");
        let state = dir.join("state");
        std::fs::write(&state, b"not a directory").unwrap();
        let cfg = BrainConfig {
            state_dir: state.to_string_lossy().to_string(),
            ..BrainConfig::default()
        };
        let path = state.join("state.json");
        assert!(fix(&cfg, &path).is_err());
        // The file must be preserved untouched.
        assert_eq!(std::fs::read(&state).unwrap(), b"not a directory");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn rejects_unsafe_state_dir() {
        let cfg = BrainConfig {
            state_dir: "/etc/../tmp/x".into(),
            ..BrainConfig::default()
        };
        let findings = check(&cfg, Path::new("/tmp/none.json"));
        assert!(has_errors(&findings));
        assert!(fix(&cfg, Path::new("/tmp/none.json")).is_err());
    }
}
