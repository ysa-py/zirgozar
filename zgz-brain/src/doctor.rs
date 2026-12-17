//! Local diagnostics and bounded quick-fix.
//!
//! `check` is read-only: it inspects configuration, the state directory and the
//! snapshot, and reports findings. It never sends network traffic and never
//! changes configuration. `fix` applies only safe local repairs: create or
//! tighten the private state directory, remove stale temporary files left by an
//! interrupted atomic write, and quarantine an invalid snapshot beside the
//! original file (mode 0600) instead of deleting it.

use std::path::{Path, PathBuf};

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

/// Read-only diagnostics.
pub fn check(cfg: &BrainConfig, state_path: &Path) -> Vec<Finding> {
    let mut out = Vec::new();
    out.push(if cfg.enabled {
        Finding {
            id: "enabled",
            severity: Severity::Ok,
            detail: "brain.enabled=1".into(),
        }
    } else {
        Finding {
            id: "enabled",
            severity: Severity::Ok,
            detail: "brain.enabled=0 (disabled; no adaptive behaviour runs)".into(),
        }
    });
    for w in &cfg.warnings {
        out.push(Finding {
            id: "config",
            severity: Severity::Warn,
            detail: w.clone(),
        });
    }
    if !state_dir_is_safe(cfg) {
        out.push(Finding {
            id: "state_dir",
            severity: Severity::Error,
            detail: "brain.state_dir must be an absolute path without '..'".into(),
        });
    } else {
        let dir = Path::new(&cfg.state_dir);
        match std::fs::metadata(dir) {
            Ok(meta) if !meta.is_dir() => out.push(Finding {
                id: "state_dir",
                severity: Severity::Error,
                detail: "brain.state_dir exists but is not a directory".into(),
            }),
            Ok(meta) => {
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    let mode = meta.permissions().mode() & 0o777;
                    if mode & 0o077 != 0 {
                        out.push(Finding {
                            id: "state_dir",
                            severity: Severity::Warn,
                            detail: format!(
                                "state directory permissions are {:04o}; expected 0700",
                                mode
                            ),
                        });
                    } else {
                        out.push(Finding {
                            id: "state_dir",
                            severity: Severity::Ok,
                            detail: "state directory exists with private permissions".into(),
                        });
                    }
                }
                #[cfg(not(unix))]
                {
                    let _ = meta;
                    out.push(Finding {
                        id: "state_dir",
                        severity: Severity::Ok,
                        detail: "state directory exists".into(),
                    });
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => out.push(Finding {
                id: "state_dir",
                severity: Severity::Ok,
                detail: "state directory not created yet".into(),
            }),
            Err(e) => out.push(Finding {
                id: "state_dir",
                severity: Severity::Warn,
                detail: format!("state directory cannot be read: {e}"),
            }),
        }
    }
    match read_snapshot(state_path) {
        Ok(_) => out.push(Finding {
            id: "snapshot",
            severity: Severity::Ok,
            detail: "snapshot checksum and version are valid".into(),
        }),
        Err(StateError::Missing) => out.push(Finding {
            id: "snapshot",
            severity: Severity::Ok,
            detail: "no snapshot yet".into(),
        }),
        Err(e) => out.push(Finding {
            id: "snapshot",
            severity: Severity::Error,
            detail: format!("snapshot rejected: {e} (original file preserved)"),
        }),
    }
    if cfg.safe_mode {
        out.push(Finding {
            id: "safe_mode",
            severity: Severity::Warn,
            detail: "safe mode is active: adaptive changes stopped, management access kept".into(),
        });
    } else {
        out.push(Finding {
            id: "safe_mode",
            severity: Severity::Ok,
            detail: "safe mode is off".into(),
        });
    }
    let targets = cfg.probe_tcp_targets.len()
        + cfg.probe_tls_targets.len()
        + cfg.probe_udp_targets.len()
        + usize::from(cfg.probe_dns_server.is_some() && cfg.probe_dns_name.is_some());
    out.push(if targets == 0 {
        Finding {
            id: "probe_targets",
            severity: Severity::Ok,
            detail: "no probe targets configured; no active probe traffic is generated".into(),
        }
    } else {
        Finding {
            id: "probe_targets",
            severity: Severity::Ok,
            detail: format!("{targets} probe target(s) configured"),
        }
    });
    out
}

pub fn has_errors(findings: &[Finding]) -> bool {
    findings.iter().any(|f| f.severity == Severity::Error)
}

/// Safe local repairs. Returns `(actions, error)`; no network, no UCI change.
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
        if let Err(e) = read_snapshot(state_path) {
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
    fn check_reports_defaults_clean() {
        let dir = temp_dir("clean");
        let cfg = BrainConfig {
            state_dir: dir.join("state").to_string_lossy().to_string(),
            ..BrainConfig::default()
        };
        let findings = check(&cfg, &dir.join("state").join("state.json"));
        assert!(!has_errors(&findings));
        assert!(findings.iter().any(|f| f.id == "probe_targets"));
        assert!(findings.iter().any(|f| f.id == "snapshot"));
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
    fn fix_creates_private_dir_and_removes_stale_temp_files() {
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
        }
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
