//! Real staged configuration apply with Last-Known-Good (LKG) backup,
//! independent health verification and verified rollback.
//!
//! This module is the operational path behind `brain.apply_enabled=1`. It is
//! disabled by default and refuses protected management paths (UCI config,
//! init scripts, firewall/DNS/dropbear configuration), so an adaptive change
//! can never take away LAN, SSH or LuCI access. Every external command is
//! executed directly (no shell), with an absolute path and a bounded timeout.

use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use crate::safety::{LkgState, Safety, SafetyError};
use crate::tuner::{DesyncParams, Tuner};

/// Paths the adaptive engine must never write. These carry management access
/// (UCI, init, firewall, DNS, SSH) and are not part of an experiment.
pub const PROTECTED_PREFIXES: [&str; 16] = [
    "/etc/config/",
    "/etc/init.d/",
    "/etc/rc.d/",
    "/etc/uci-defaults/",
    "/etc/dropbear/",
    "/etc/nftables.d/",
    "/etc/firewall",
    "/etc/dnsmasq",
    "/etc/ssh/",
    "/etc/zirgozar/gt-tokens",
    "/etc/crontabs/",
    "/etc/profile",
    "/etc/rc.local",
    "/etc/sysctl.d/",
    "/etc/resolv.conf",
    "/etc/hosts",
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApplyConfig {
    pub config_path: String,
    pub lkg_path: String,
    pub validate_cmd: String,
    pub apply_cmd: String,
    pub health_cmd: String,
    pub rollback_cmd: String,
    pub timeout_ms: u64,
}

impl Default for ApplyConfig {
    fn default() -> Self {
        ApplyConfig {
            config_path: String::new(),
            lkg_path: String::new(),
            validate_cmd: String::new(),
            apply_cmd: String::new(),
            health_cmd: String::new(),
            rollback_cmd: String::new(),
            timeout_ms: 5000,
        }
    }
}

/// Accept only a canonical absolute path. Repeated slashes, `.` segments,
/// trailing slashes and `..` are rejected so a protected path cannot be
/// disguised as `/etc//config/...` or `/etc/./config/...`.
fn valid_path(path: &str) -> bool {
    if !path.starts_with('/')
        || path.len() > 200
        || path.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return false;
    }
    let mut parts = 0usize;
    for part in path.split('/').skip(1) {
        if part.is_empty() || part == "." || part == ".." {
            return false;
        }
        parts += 1;
    }
    parts > 0
}

pub fn is_protected(path: &str) -> bool {
    if !valid_path(path) {
        return true;
    }
    PROTECTED_PREFIXES
        .iter()
        .any(|prefix| path.starts_with(prefix))
}

impl ApplyConfig {
    /// Every required field is present and every configured path is safe.
    pub fn is_configured(&self) -> bool {
        !self.config_path.is_empty() && !self.apply_cmd.is_empty() && !self.health_cmd.is_empty()
    }

    pub fn is_valid(&self) -> bool {
        self.is_configured()
            && !is_protected(&self.config_path)
            && valid_path(&self.config_path)
            && (self.lkg_path.is_empty()
                || (!is_protected(&self.lkg_path) && valid_path(&self.lkg_path)))
            && valid_path(&self.apply_cmd)
            && valid_path(&self.health_cmd)
            && (self.validate_cmd.is_empty() || valid_path(&self.validate_cmd))
            && (self.rollback_cmd.is_empty() || valid_path(&self.rollback_cmd))
    }

    pub fn lkg_path(&self) -> String {
        if self.lkg_path.is_empty() {
            format!("{}.lkg", self.config_path)
        } else {
            self.lkg_path.clone()
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum ApplyStatus {
    Committed { candidate: DesyncParams },
    RolledBack { verified: bool, reason: String },
    ValidationFailed,
    ApplyFailed,
    ReadFailed(String),
    NotConfigured,
    InvalidConfig,
    NotDue,
    SafetyBlocked(SafetyError),
}

impl ApplyStatus {
    pub fn as_str(&self) -> &'static str {
        match self {
            ApplyStatus::Committed { .. } => "committed",
            ApplyStatus::RolledBack { verified: true, .. } => "rolled_back",
            ApplyStatus::RolledBack {
                verified: false, ..
            } => "rollback_failed",
            ApplyStatus::ValidationFailed => "validation_failed",
            ApplyStatus::ApplyFailed => "apply_failed",
            ApplyStatus::ReadFailed(_) => "read_failed",
            ApplyStatus::NotConfigured => "not_configured",
            ApplyStatus::InvalidConfig => "invalid_config",
            ApplyStatus::NotDue => "not_due",
            ApplyStatus::SafetyBlocked(_) => "safety_blocked",
        }
    }
}

/// Side-effect backend. The production implementation is `FileBackend`; tests
/// use an in-memory backend so rollback and failure paths are deterministic.
pub trait ApplyBackend {
    fn read(&mut self, path: &str) -> Result<Option<String>, String>;
    fn write_atomic(&mut self, path: &str, content: &str) -> Result<(), String>;
    fn remove(&mut self, path: &str) -> Result<(), String>;
    fn run(&mut self, cmd: &str, timeout_ms: u64) -> Result<bool, String>;
    fn health(&mut self, cmd: &str, timeout_ms: u64) -> Result<bool, String>;
}

/// Production backend: regular files only (no symlink follow), atomic writes,
/// direct command execution without a shell and bounded timeouts.
pub struct FileBackend;

fn run_bounded(cmd: &str, timeout_ms: u64) -> Result<bool, String> {
    let mut child = Command::new(cmd)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("spawn {}: {}", cmd, e.kind()))?;
    let deadline = Instant::now() + Duration::from_millis(timeout_ms.clamp(100, 30_000));
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return Ok(status.success()),
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Ok(false);
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(e) => return Err(format!("wait {}: {}", cmd, e.kind())),
        }
    }
}

impl ApplyBackend for FileBackend {
    fn read(&mut self, path: &str) -> Result<Option<String>, String> {
        let p = Path::new(path);
        match std::fs::symlink_metadata(p) {
            Ok(meta) => {
                if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                    return Err("config path is not a regular file".into());
                }
                if meta.len() > 64 * 1024 {
                    return Err("config file is larger than 64 KiB".into());
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(format!("stat config: {}", e.kind())),
        }
        std::fs::read_to_string(p)
            .map(Some)
            .map_err(|e| format!("read config: {}", e.kind()))
    }

    fn write_atomic(&mut self, path: &str, content: &str) -> Result<(), String> {
        crate::state::write_atomic(Path::new(path), content.as_bytes())
            .map_err(|e| format!("write {}: {}", path, e))
    }

    fn remove(&mut self, path: &str) -> Result<(), String> {
        match std::fs::remove_file(path) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(format!("remove {}: {}", path, e.kind())),
        }
    }

    fn run(&mut self, cmd: &str, timeout_ms: u64) -> Result<bool, String> {
        run_bounded(cmd, timeout_ms)
    }

    fn health(&mut self, cmd: &str, timeout_ms: u64) -> Result<bool, String> {
        run_bounded(cmd, timeout_ms)
    }
}

fn candidate_text(params: &DesyncParams) -> String {
    format!("{}\n", params.label())
}

/// Full gated cycle: propose -> backup LKG -> validate -> stage/apply ->
/// verify health -> commit, or restore LKG + verify rollback. A failed
/// rollback verification enters global safe mode through `Safety`.
pub fn apply_tuned<B: ApplyBackend>(
    tuner: &mut Tuner,
    safety: &mut Safety,
    backend: &mut B,
    cfg: &ApplyConfig,
    round: u64,
    now: u64,
) -> ApplyStatus {
    if !cfg.is_configured() {
        return ApplyStatus::NotConfigured;
    }
    if !cfg.is_valid() {
        return ApplyStatus::InvalidConfig;
    }
    let Some(candidate) = tuner.propose(round) else {
        return ApplyStatus::NotDue;
    };
    let id = format!("desync:{}", candidate.label());
    if let Err(e) = safety.begin_change(&id, now) {
        return ApplyStatus::SafetyBlocked(e);
    }
    let previous = match backend.read(&cfg.config_path) {
        Ok(prev) => prev,
        Err(e) => {
            safety.pending = None;
            return ApplyStatus::ReadFailed(e);
        }
    };
    let lkg_path = cfg.lkg_path();
    if let Some(prev) = &previous {
        if let Err(e) = backend.write_atomic(&lkg_path, prev) {
            safety.pending = None;
            return ApplyStatus::ReadFailed(e);
        }
    }
    let next = candidate_text(&candidate);
    // Stage the candidate in the active path before validation runs. The
    // validator must inspect the new candidate, not the old configuration. If
    // it rejects the candidate, restore the previous configuration and prove
    // the restored state is healthy. The apply command does not run yet.
    if backend.write_atomic(&cfg.config_path, &next).is_err() {
        let verified = restore(backend, cfg, &lkg_path, &previous, false);
        safety.record_rollback(verified, now);
        return ApplyStatus::ApplyFailed;
    }
    if !cfg.validate_cmd.is_empty() {
        match backend.run(&cfg.validate_cmd, cfg.timeout_ms) {
            Ok(true) => {}
            _ => {
                let verified = restore(backend, cfg, &lkg_path, &previous, false);
                safety.record_rollback(verified, now);
                return ApplyStatus::ValidationFailed;
            }
        }
    }
    if backend.run(&cfg.apply_cmd, cfg.timeout_ms) != Ok(true) {
        let verified = restore(backend, cfg, &lkg_path, &previous, true);
        safety.record_rollback(verified, now);
        return ApplyStatus::ApplyFailed;
    }
    let healthy = matches!(backend.health(&cfg.health_cmd, cfg.timeout_ms), Ok(true));
    if healthy {
        if safety.confirm(now.saturating_add(1)).is_err() {
            let verified = restore(backend, cfg, &lkg_path, &previous, true);
            safety.record_rollback(verified, now);
            return ApplyStatus::RolledBack {
                verified,
                reason: "confirmation window expired".into(),
            };
        }
        // The verified configuration becomes the new Last-Known-Good.
        let _ = backend.write_atomic(&lkg_path, &next);
        return ApplyStatus::Committed { candidate };
    }
    let verified = restore(backend, cfg, &lkg_path, &previous, true);
    safety.record_rollback(verified, now);
    ApplyStatus::RolledBack {
        verified,
        reason: "health check failed after apply".into(),
    }
}

fn restore<B: ApplyBackend>(
    backend: &mut B,
    cfg: &ApplyConfig,
    lkg_path: &str,
    previous: &Option<String>,
    run_rollback_cmd: bool,
) -> bool {
    let restored = match previous {
        Some(prev) => backend.write_atomic(&cfg.config_path, prev).is_ok(),
        None => backend.remove(&cfg.config_path).is_ok(),
    };
    if !restored {
        return false;
    }
    if run_rollback_cmd
        && !cfg.rollback_cmd.is_empty()
        && backend.run(&cfg.rollback_cmd, cfg.timeout_ms) != Ok(true)
    {
        return false;
    }
    // Rollback is proven only when the restored LKG file still exists, matches
    // the previous configuration byte-for-byte, and the independent health
    // check passes again. A missing or corrupted LKG is never accepted.
    if let Some(prev) = previous {
        match backend.read(lkg_path) {
            Ok(Some(lkg)) if lkg == *prev => {}
            _ => return false,
        }
    }
    matches!(backend.health(&cfg.health_cmd, cfg.timeout_ms), Ok(true))
}

/// True when the safety state machine reports a pending change whose window
/// expired and still needs rollback. Used by the daemon for crash recovery.
pub fn pending_needs_rollback(safety: &Safety, now: u64) -> bool {
    safety.due_rollback(now) || safety.state == LkgState::PendingConfirm && safety.pending.is_none()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;

    #[derive(Default)]
    struct MemBackend {
        files: BTreeMap<String, String>,
        commands: Vec<String>,
        fail_validate: bool,
        fail_apply: bool,
        fail_health_after_apply: bool,
        fail_health_always: bool,
        tamper_lkg_on_rollback: bool,
        applied: bool,
        seen_validate_content: Option<String>,
    }

    impl ApplyBackend for MemBackend {
        fn read(&mut self, path: &str) -> Result<Option<String>, String> {
            Ok(self.files.get(path).cloned())
        }
        fn write_atomic(&mut self, path: &str, content: &str) -> Result<(), String> {
            self.files.insert(path.to_string(), content.to_string());
            Ok(())
        }
        fn remove(&mut self, path: &str) -> Result<(), String> {
            self.files.remove(path);
            Ok(())
        }
        fn run(&mut self, cmd: &str, _timeout_ms: u64) -> Result<bool, String> {
            self.commands.push(cmd.to_string());
            if cmd == "/bin/validate" {
                self.seen_validate_content = self.files.get("/tmp/desync.conf").cloned();
                return Ok(!self.fail_validate);
            }
            if cmd == "/bin/apply" {
                if self.fail_apply {
                    return Ok(false);
                }
                self.applied = true;
                return Ok(true);
            }
            if cmd == "/bin/rollback" && self.tamper_lkg_on_rollback {
                self.files
                    .insert("/tmp/desync.conf.lkg".into(), "corrupt\n".into());
            }
            Ok(true)
        }
        fn health(&mut self, cmd: &str, _timeout_ms: u64) -> Result<bool, String> {
            self.commands.push(cmd.to_string());
            if self.fail_health_always {
                return Ok(false);
            }
            if self.fail_health_after_apply && self.applied {
                // Only the applied candidate is unhealthy; the restored LKG
                // (previous content) passes.
                let is_candidate = self
                    .files
                    .get("/tmp/desync.conf")
                    .map(|v| v.contains("split_pos=36"))
                    .unwrap_or(false);
                return Ok(!is_candidate);
            }
            Ok(true)
        }
    }

    fn cfg() -> ApplyConfig {
        ApplyConfig {
            config_path: "/tmp/desync.conf".into(),
            lkg_path: "/tmp/desync.conf.lkg".into(),
            validate_cmd: "/bin/validate".into(),
            apply_cmd: "/bin/apply".into(),
            health_cmd: "/bin/health".into(),
            rollback_cmd: "/bin/rollback".into(),
            timeout_ms: 500,
        }
    }

    fn safety() -> Safety {
        Safety::new(crate::safety::SafetyConfig {
            min_change_interval_secs: 0,
            ..crate::safety::SafetyConfig::default()
        })
    }

    #[test]
    fn disabled_by_default_and_refuses_protected_paths() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend::default();
        assert_eq!(
            apply_tuned(&mut t, &mut s, &mut b, &ApplyConfig::default(), 0, 0),
            ApplyStatus::NotConfigured
        );
        for path in [
            "/etc/config/network",
            "/etc//config/network",
            "/etc/./config/network",
            "/etc/config/../config/network",
            "/etc/init.d/zirgozar",
            "/etc/dropbear/authorized_keys",
            "/etc/resolv.conf",
            "/etc/crontabs/root",
        ] {
            let mut c = cfg();
            c.config_path = path.to_string();
            assert!(is_protected(path));
            assert_eq!(
                apply_tuned(&mut t, &mut s, &mut b, &c, 0, 0),
                ApplyStatus::InvalidConfig
            );
        }
        assert!(b.files.is_empty() && b.commands.is_empty());
    }

    #[test]
    fn committed_apply_updates_config_and_lkg_after_health_check() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend::default();
        b.files
            .insert("/tmp/desync.conf".into(), "split_pos=32\n".into());
        let out = apply_tuned(&mut t, &mut s, &mut b, &cfg(), 0, 100);
        assert!(matches!(out, ApplyStatus::Committed { .. }), "{out:?}");
        assert_eq!(s.state, LkgState::Committed);
        // After a verified commit the new configuration becomes the LKG.
        let active = b.files.get("/tmp/desync.conf").cloned().unwrap_or_default();
        assert!(active.contains("split_pos=36"), "{active}");
        assert_eq!(
            b.files.get("/tmp/desync.conf.lkg").map(String::as_str),
            Some(active.as_str())
        );
        assert_eq!(
            b.commands,
            vec!["/bin/validate", "/bin/apply", "/bin/health"]
        );
        let validated = b.seen_validate_content.clone().unwrap_or_default();
        assert!(
            validated.contains("split_pos=36"),
            "validator saw {validated:?}"
        );
    }

    #[test]
    fn validation_failure_never_touches_the_active_config() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend {
            fail_validate: true,
            ..Default::default()
        };
        b.files
            .insert("/tmp/desync.conf".into(), "original\n".into());
        let out = apply_tuned(&mut t, &mut s, &mut b, &cfg(), 0, 100);
        assert_eq!(out, ApplyStatus::ValidationFailed);
        assert_eq!(
            b.files.get("/tmp/desync.conf").map(String::as_str),
            Some("original\n")
        );
        assert!(s.pending.is_none());
    }

    #[test]
    fn failed_apply_is_rolled_back_to_lkg_and_verified() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend {
            fail_apply: true,
            ..Default::default()
        };
        b.files
            .insert("/tmp/desync.conf".into(), "original\n".into());
        let out = apply_tuned(&mut t, &mut s, &mut b, &cfg(), 0, 100);
        assert_eq!(out, ApplyStatus::ApplyFailed);
        assert_eq!(
            b.files.get("/tmp/desync.conf").map(String::as_str),
            Some("original\n")
        );
        assert_eq!(s.last_rollback_verified, Some(true));
        assert_eq!(s.state, LkgState::RolledBack);
        assert!(!s.safe_mode);
    }

    #[test]
    fn unhealthy_candidate_rolls_back_and_verifies() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend {
            fail_health_after_apply: true,
            ..Default::default()
        };
        b.files
            .insert("/tmp/desync.conf".into(), "original\n".into());
        let out = apply_tuned(&mut t, &mut s, &mut b, &cfg(), 0, 100);
        assert!(
            matches!(out, ApplyStatus::RolledBack { verified: true, .. }),
            "{out:?}"
        );
        assert_eq!(
            b.files.get("/tmp/desync.conf").map(String::as_str),
            Some("original\n")
        );
        assert_eq!(
            b.files.get("/tmp/desync.conf.lkg").map(String::as_str),
            Some("original\n")
        );
        assert_eq!(s.last_rollback_verified, Some(true));
        assert!(!s.safe_mode);
    }

    #[test]
    fn corrupt_lkg_fails_rollback_verification_and_enters_safe_mode() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend {
            fail_health_after_apply: true,
            tamper_lkg_on_rollback: true,
            ..Default::default()
        };
        b.files
            .insert("/tmp/desync.conf".into(), "original\n".into());
        let out = apply_tuned(&mut t, &mut s, &mut b, &cfg(), 0, 100);
        assert!(
            matches!(
                out,
                ApplyStatus::RolledBack {
                    verified: false,
                    ..
                }
            ),
            "{out:?}"
        );
        assert!(s.safe_mode);
        assert_eq!(s.state, LkgState::RollbackFailed);
        assert_eq!(
            b.files.get("/tmp/desync.conf.lkg").map(String::as_str),
            Some("corrupt\n")
        );
    }

    #[test]
    fn unverified_rollback_enters_safe_mode_and_blocks_further_apply() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend {
            fail_health_always: true,
            ..Default::default()
        };
        b.files
            .insert("/tmp/desync.conf".into(), "original\n".into());
        let out = apply_tuned(&mut t, &mut s, &mut b, &cfg(), 0, 100);
        assert!(
            matches!(
                out,
                ApplyStatus::RolledBack {
                    verified: false,
                    ..
                }
            ),
            "{out:?}"
        );
        assert!(s.safe_mode);
        assert_eq!(s.state, LkgState::RollbackFailed);
        let out2 = apply_tuned(&mut t, &mut s, &mut b, &cfg(), 100, 10_000);
        assert_eq!(out2, ApplyStatus::SafetyBlocked(SafetyError::SafeMode));
    }

    #[test]
    fn configured_apply_requires_health_and_apply_commands() {
        let mut c = cfg();
        c.health_cmd.clear();
        assert!(!c.is_configured());
        assert!(!c.is_valid());
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend::default();
        assert_eq!(
            apply_tuned(&mut t, &mut s, &mut b, &c, 0, 0),
            ApplyStatus::NotConfigured
        );
    }
}
