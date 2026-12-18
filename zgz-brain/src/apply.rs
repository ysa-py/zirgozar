//! Real staged configuration apply with Last-Known-Good (LKG) backup,
//! a genuine timed confirmation window, persistent pending journal, verified
//! rollback and a cross-process apply lock.
//!
//! The adaptive engine must never write management paths (UCI config, init
//! scripts, firewall, DNS, SSH/dropbear, provisioning tokens). Candidate
//! configuration is staged in a separate same-filesystem file, validated there
//! while the live configuration is still unchanged, then activated atomically.
//! The pending journal survives a daemon/CLI crash or router reboot.

use std::fs::{File, OpenOptions};
use std::io::ErrorKind;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::json::{self, Value};
use crate::safety::{LkgState, Safety, SafetyError};
use crate::sha256;
use crate::tuner::{DesyncParams, Tuner};

/// Paths the adaptive engine must never write.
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
    /// Genuine timed confirmation window (default 180 seconds).
    pub confirm_window_secs: u64,
    /// Time between independent health checks inside the window.
    pub confirm_interval_secs: u64,
    /// Cross-process lock path; empty derives it beside the active config.
    pub lock_path: String,
    /// Persistent pending-transaction journal; empty derives it beside LKG.
    pub journal_path: String,
    /// Bounded wait to acquire the cross-process lock before failing closed.
    pub lock_wait_ms: u64,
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
            confirm_window_secs: 180,
            confirm_interval_secs: 30,
            lock_path: String::new(),
            journal_path: String::new(),
            lock_wait_ms: 250,
        }
    }
}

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
    pub fn is_configured(&self) -> bool {
        !self.config_path.is_empty() && !self.apply_cmd.is_empty() && !self.health_cmd.is_empty()
    }

    pub fn lkg_path(&self) -> String {
        if self.lkg_path.is_empty() {
            format!("{}.lkg", self.config_path)
        } else {
            self.lkg_path.clone()
        }
    }

    pub fn stage_path(&self) -> String {
        format!("{}.candidate", self.config_path)
    }

    pub fn journal_path(&self) -> String {
        if self.journal_path.is_empty() {
            format!("{}.pending.json", self.lkg_path())
        } else {
            self.journal_path.clone()
        }
    }

    pub fn lock_path(&self) -> String {
        if self.lock_path.is_empty() {
            format!("{}.apply.lock", self.config_path)
        } else {
            self.lock_path.clone()
        }
    }

    pub fn is_valid(&self) -> bool {
        let lkg = self.lkg_path();
        let journal = self.journal_path();
        let lock = self.lock_path();
        let stage = self.stage_path();
        self.is_configured()
            && !is_protected(&self.config_path)
            && valid_path(&self.config_path)
            && !is_protected(&lkg)
            && valid_path(&lkg)
            && !is_protected(&stage)
            && !is_protected(&journal)
            && valid_path(&journal)
            && !is_protected(&lock)
            && valid_path(&lock)
            && lkg != self.config_path
            && journal != self.config_path
            && lock != self.config_path
            && valid_path(&self.apply_cmd)
            && valid_path(&self.health_cmd)
            && (self.validate_cmd.is_empty() || valid_path(&self.validate_cmd))
            && (self.rollback_cmd.is_empty() || valid_path(&self.rollback_cmd))
            && self.confirm_window_secs >= 1
            && self.confirm_window_secs <= 3600
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum ApplyStatus {
    Committed { candidate: DesyncParams },
    RecoveredCommitted { reason: String },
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
            ApplyStatus::RecoveredCommitted { .. } => "committed_recovered",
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
/// use an in-memory backend so rollback, journal and failure paths are
/// deterministic.
pub trait ApplyBackend {
    fn read(&mut self, path: &str) -> Result<Option<String>, String>;
    fn write_atomic(&mut self, path: &str, content: &str) -> Result<(), String>;
    fn remove(&mut self, path: &str) -> Result<(), String>;
    fn run(&mut self, cmd: &str, timeout_ms: u64) -> Result<bool, String>;
    fn health(&mut self, cmd: &str, timeout_ms: u64) -> Result<bool, String>;

    /// Validate a staged candidate. The staged path is passed explicitly as
    /// argv[1] and in `ZGZ_CANDIDATE`; the production implementation never
    /// points the validator at the live configuration.
    fn validate(
        &mut self,
        cmd: &str,
        candidate_path: &str,
        timeout_ms: u64,
    ) -> Result<bool, String> {
        let _ = candidate_path;
        self.run(cmd, timeout_ms)
    }
}

pub struct FileBackend;

fn run_bounded(
    cmd: &str,
    args: &[&str],
    candidate: Option<&str>,
    timeout_ms: u64,
) -> Result<bool, String> {
    let mut command = Command::new(cmd);
    command
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    if let Some(path) = candidate {
        command.env("ZGZ_CANDIDATE", path);
    }
    let mut child = command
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
                if meta.len() > 128 * 1024 {
                    return Err("config file is larger than 128 KiB".into());
                }
            }
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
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
        match std::fs::symlink_metadata(path) {
            Ok(meta) if meta.file_type().is_symlink() || !meta.file_type().is_file() => {
                Err(format!("refusing to remove non-regular path {}", path))
            }
            Ok(_) => {
                std::fs::remove_file(path).map_err(|e| format!("remove {}: {}", path, e.kind()))
            }
            Err(e) if e.kind() == ErrorKind::NotFound => Ok(()),
            Err(e) => Err(format!("remove {}: {}", path, e.kind())),
        }
    }

    fn run(&mut self, cmd: &str, timeout_ms: u64) -> Result<bool, String> {
        run_bounded(cmd, &[], None, timeout_ms)
    }

    fn health(&mut self, cmd: &str, timeout_ms: u64) -> Result<bool, String> {
        run_bounded(cmd, &[], None, timeout_ms)
    }

    fn validate(
        &mut self,
        cmd: &str,
        candidate_path: &str,
        timeout_ms: u64,
    ) -> Result<bool, String> {
        run_bounded(cmd, &[candidate_path], Some(candidate_path), timeout_ms)
    }
}

pub trait ConfirmClock {
    fn now(&mut self) -> u64;
    fn sleep(&mut self, secs: u64);
}

pub struct RealClock {
    start: u64,
    offset: u64,
}

impl ConfirmClock for RealClock {
    fn now(&mut self) -> u64 {
        let wall = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(self.start);
        wall.max(self.start.saturating_add(self.offset))
    }

    fn sleep(&mut self, secs: u64) {
        let secs = secs.max(1);
        std::thread::sleep(Duration::from_secs(secs));
        self.offset = self.offset.saturating_add(secs);
    }
}

/// Cross-process advisory lock using flock(2). The lock file is opened with
/// O_NOFOLLOW and must be a regular private file. A live lock is never removed.
pub struct ApplyFileLock {
    file: File,
}

extern "C" {
    fn flock(fd: i32, operation: i32) -> i32;
}

const LOCK_EX: i32 = 2;
const LOCK_NB: i32 = 4;
const LOCK_UN: i32 = 8;
const O_NOFOLLOW: i32 = 0o400000;

impl ApplyFileLock {
    pub fn acquire(path: &str, wait_ms: u64) -> Result<Self, SafetyError> {
        if !valid_path(path) || is_protected(path) {
            return Err(SafetyError::InvalidConfig);
        }
        let p = Path::new(path);
        let parent = p.parent().unwrap_or_else(|| Path::new("/"));
        match std::fs::symlink_metadata(parent) {
            Ok(meta) if meta.file_type().is_dir() && !meta.file_type().is_symlink() => {}
            _ => return Err(SafetyError::InvalidConfig),
        }
        let mut opts = OpenOptions::new();
        opts.read(true)
            .write(true)
            .create(true)
            .custom_flags(O_NOFOLLOW)
            .mode(0o600);
        let file = opts.open(p).map_err(|e| {
            if e.kind() == ErrorKind::AlreadyExists {
                SafetyError::ChangePending
            } else {
                SafetyError::InvalidConfig
            }
        })?;
        let meta = file.metadata().map_err(|_| SafetyError::InvalidConfig)?;
        if !meta.is_file() {
            return Err(SafetyError::InvalidConfig);
        }
        let started = Instant::now();
        loop {
            // SAFETY: valid open file descriptor for the lifetime of `file`.
            let rc = unsafe {
                flock(
                    std::os::unix::io::AsRawFd::as_raw_fd(&file),
                    LOCK_EX | LOCK_NB,
                )
            };
            if rc == 0 {
                return Ok(ApplyFileLock { file });
            }
            let err = std::io::Error::last_os_error();
            if err.kind() != ErrorKind::WouldBlock && err.raw_os_error() != Some(11) {
                return Err(SafetyError::InvalidConfig);
            }
            if started.elapsed() >= Duration::from_millis(wait_ms.min(10_000)) {
                return Err(SafetyError::ChangePending);
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    }
}

impl Drop for ApplyFileLock {
    fn drop(&mut self) {
        // SAFETY: valid file descriptor until `file` is dropped below.
        let _ = unsafe { flock(std::os::unix::io::AsRawFd::as_raw_fd(&self.file), LOCK_UN) };
    }
}

#[derive(Debug, Clone)]
struct PendingJournal {
    version: u64,
    state: String,
    operation: String,
    backup_lkg_path: String,
    config_path: String,
    lkg_path: String,
    stage_path: String,
    previous: String,
    previous_sha256: String,
    candidate_sha256: String,
    apply_cmd: String,
    health_cmd: String,
    rollback_cmd: String,
    timeout_ms: u64,
    started_at: u64,
    deadline: u64,
    health_checks: u32,
    last_health_ok: bool,
}

impl PendingJournal {
    fn to_value(&self) -> Value {
        let mut o = Value::obj();
        o.set("version", Value::Num(self.version as f64));
        o.set("state", Value::Str(self.state.clone()));
        o.set("operation", Value::Str(self.operation.clone()));
        o.set("backup_lkg_path", Value::Str(self.backup_lkg_path.clone()));
        o.set("config_path", Value::Str(self.config_path.clone()));
        o.set("lkg_path", Value::Str(self.lkg_path.clone()));
        o.set("stage_path", Value::Str(self.stage_path.clone()));
        o.set("previous", Value::Str(self.previous.clone()));
        o.set("previous_sha256", Value::Str(self.previous_sha256.clone()));
        o.set(
            "candidate_sha256",
            Value::Str(self.candidate_sha256.clone()),
        );
        o.set("apply_cmd", Value::Str(self.apply_cmd.clone()));
        o.set("health_cmd", Value::Str(self.health_cmd.clone()));
        o.set("rollback_cmd", Value::Str(self.rollback_cmd.clone()));
        o.set("timeout_ms", Value::Num(self.timeout_ms as f64));
        o.set("started_at", Value::Num(self.started_at as f64));
        o.set("deadline", Value::Num(self.deadline as f64));
        o.set("health_checks", Value::Num(self.health_checks as f64));
        o.set("last_health_ok", Value::Bool(self.last_health_ok));
        o
    }

    fn from_text(text: &str) -> Option<Self> {
        if text.len() > 512 * 1024 {
            return None;
        }
        let v = json::parse(text).ok()?;
        let num = |k: &str| v.get(k)?.as_f64();
        let s = |k: &str| v.get(k)?.as_str().map(str::to_string);
        let version = num("version")? as u64;
        if version != 1 {
            return None;
        }
        let previous = s("previous")?;
        let previous_sha256 = s("previous_sha256")?;
        if sha256::hex_digest(previous.as_bytes()) != previous_sha256 {
            return None;
        }
        let state = s("state").unwrap_or_else(|| "PENDING_CONFIRM".to_string());
        let lkg_path = s("lkg_path")?;
        let backup_lkg_path = s("backup_lkg_path").unwrap_or_else(|| format!("{lkg_path}.prev"));
        Some(PendingJournal {
            version,
            state,
            operation: s("operation")?,
            backup_lkg_path,
            config_path: s("config_path")?,
            lkg_path,
            stage_path: s("stage_path")?,
            previous,
            previous_sha256,
            candidate_sha256: s("candidate_sha256")?,
            apply_cmd: s("apply_cmd")?,
            health_cmd: s("health_cmd")?,
            rollback_cmd: s("rollback_cmd")?.to_string(),
            timeout_ms: num("timeout_ms")? as u64,
            started_at: num("started_at")? as u64,
            deadline: num("deadline")? as u64,
            health_checks: num("health_checks")? as u32,
            last_health_ok: v.get("last_health_ok")?.as_bool()?,
        })
    }
}

fn save_journal<B: ApplyBackend>(
    backend: &mut B,
    path: &str,
    journal: &PendingJournal,
) -> Result<(), String> {
    let mut raw = journal.to_value().to_json_string();
    raw.push('\n');
    backend.write_atomic(path, &raw)
}

fn clear_pending(safety: &mut Safety) {
    safety.pending = None;
    if safety.state == LkgState::PendingConfirm {
        safety.state = LkgState::Idle;
    }
}

fn candidate_text(params: &DesyncParams) -> String {
    format!("{}\n", params.label())
}

/// Production entry point: a genuine timed transaction using the real clock.
pub fn apply_tuned<B: ApplyBackend>(
    tuner: &mut Tuner,
    safety: &mut Safety,
    backend: &mut B,
    cfg: &ApplyConfig,
    round: u64,
    now: u64,
) -> ApplyStatus {
    let mut clock = RealClock {
        start: now,
        offset: 0,
    };
    apply_tuned_clock(tuner, safety, backend, cfg, round, now, &mut clock)
}

/// Full timed transaction with an injectable clock for deterministic tests.
pub fn apply_tuned_clock<B: ApplyBackend>(
    tuner: &mut Tuner,
    safety: &mut Safety,
    backend: &mut B,
    cfg: &ApplyConfig,
    round: u64,
    now: u64,
    clock: &mut dyn ConfirmClock,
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
    let lock = match ApplyFileLock::acquire(&cfg.lock_path(), cfg.lock_wait_ms) {
        Ok(lock) => lock,
        Err(e) => return ApplyStatus::SafetyBlocked(e),
    };
    let _lock = lock;
    let id = format!("desync:{}", candidate.label());
    if let Err(e) = safety.begin_change(&id, now) {
        return ApplyStatus::SafetyBlocked(e);
    }
    let deadline = safety
        .pending
        .as_ref()
        .map(|p| p.deadline)
        .unwrap_or(now.saturating_add(cfg.confirm_window_secs));

    let lkg_path = cfg.lkg_path();
    let stage_path = cfg.stage_path();
    let journal_path = cfg.journal_path();
    let previous = match backend.read(&cfg.config_path) {
        Ok(Some(prev)) => prev,
        Ok(None) => {
            clear_pending(safety);
            return ApplyStatus::ReadFailed(
                "no current configuration baseline exists; refusing to apply".into(),
            );
        }
        Err(e) => {
            clear_pending(safety);
            return ApplyStatus::ReadFailed(e);
        }
    };

    // Baseline LKG must be durably stored and verified before any change.
    if let Err(e) = backend.write_atomic(&lkg_path, &previous) {
        clear_pending(safety);
        return ApplyStatus::ReadFailed(format!("cannot write baseline LKG: {e}"));
    }
    match backend.read(&lkg_path) {
        Ok(Some(v)) if v == previous => {}
        _ => {
            clear_pending(safety);
            return ApplyStatus::ReadFailed("baseline LKG verification failed".into());
        }
    }
    // Keep an independent copy of the verified previous baseline until the
    // commit outcome is durable. The commit-intent phase overwrites only the
    // primary LKG, so a failed confirmation or crash can still roll back.
    let backup_lkg_path = format!("{lkg_path}.prev");
    if backend.write_atomic(&backup_lkg_path, &previous).is_err()
        || backend.read(&backup_lkg_path).ok().flatten().as_deref() != Some(previous.as_str())
    {
        let _ = backend.remove(&backup_lkg_path);
        clear_pending(safety);
        return ApplyStatus::ReadFailed("cannot store independent previous LKG baseline".into());
    }

    let next = candidate_text(&candidate);
    if let Err(e) = backend.write_atomic(&stage_path, &next) {
        let _ = backend.remove(&backup_lkg_path);
        clear_pending(safety);
        return ApplyStatus::ReadFailed(format!("cannot stage candidate: {e}"));
    }
    if !cfg.validate_cmd.is_empty() {
        let valid = backend.validate(&cfg.validate_cmd, &stage_path, cfg.timeout_ms);
        // The live configuration must still be byte-identical to the baseline.
        if !matches!(valid, Ok(true))
            || backend.read(&cfg.config_path).ok().flatten().as_deref() != Some(previous.as_str())
        {
            let _ = backend.remove(&stage_path);
            let _ = backend.remove(&backup_lkg_path);
            clear_pending(safety);
            return ApplyStatus::ValidationFailed;
        }
    }

    let mut journal = PendingJournal {
        version: 1,
        state: "CANDIDATE_STAGED".into(),
        operation: id,
        backup_lkg_path: backup_lkg_path.clone(),
        config_path: cfg.config_path.clone(),
        lkg_path: lkg_path.clone(),
        stage_path: stage_path.clone(),
        previous: previous.clone(),
        previous_sha256: sha256::hex_digest(previous.as_bytes()),
        candidate_sha256: sha256::hex_digest(next.as_bytes()),
        apply_cmd: cfg.apply_cmd.clone(),
        health_cmd: cfg.health_cmd.clone(),
        rollback_cmd: cfg.rollback_cmd.clone(),
        timeout_ms: cfg.timeout_ms,
        started_at: clock.now(),
        deadline,
        health_checks: 0,
        last_health_ok: false,
    };
    // Persist the journal BEFORE the live configuration changes. A crash from
    // here on is recovered by `recover_pending`.
    if let Err(e) = save_journal(backend, &journal_path, &journal) {
        let _ = backend.remove(&stage_path);
        let _ = backend.remove(&backup_lkg_path);
        clear_pending(safety);
        return ApplyStatus::ReadFailed(format!("cannot write pending journal: {e}"));
    }

    let rollback_now = |backend: &mut B,
                        safety: &mut Safety,
                        journal: &mut PendingJournal,
                        allow_new_sha: Option<&str>,
                        clock: &mut dyn ConfirmClock|
     -> (bool, String) {
        journal.state = "ROLLBACK_REQUIRED".into();
        let _ = save_journal(backend, &journal_path, journal);
        let verified = restore(backend, cfg, &previous, true, allow_new_sha);
        if verified {
            journal.state = "ROLLBACK_VERIFIED".into();
            let _ = save_journal(backend, &journal_path, journal);
        }
        finish_transaction(
            backend,
            &journal_path,
            &stage_path,
            &backup_lkg_path,
            verified,
        );
        safety.record_rollback(verified, clock.now());
        let reason = if verified {
            "rollback verified".into()
        } else {
            "rollback could not be verified; safe mode entered".into()
        };
        (verified, reason)
    };

    // Atomic activation of the validated candidate.
    if backend.write_atomic(&cfg.config_path, &next).is_err()
        || backend.read(&cfg.config_path).ok().flatten().as_deref() != Some(next.as_str())
    {
        let _ = rollback_now(backend, safety, &mut journal, None, clock);
        return ApplyStatus::ApplyFailed;
    }
    journal.state = "CANDIDATE_ACTIVE".into();
    if let Err(_e) = save_journal(backend, &journal_path, &journal) {
        let _ = rollback_now(backend, safety, &mut journal, None, clock);
        return ApplyStatus::ApplyFailed;
    }

    if backend.run(&cfg.apply_cmd, cfg.timeout_ms) != Ok(true) {
        let _ = rollback_now(backend, safety, &mut journal, None, clock);
        return ApplyStatus::ApplyFailed;
    }

    // Enter PENDING_CONFIRM with repeated independent health checks during the
    // configured window. One successful check is never enough.
    journal.state = "PENDING_CONFIRM".into();
    let mut all_ok = true;
    let checks_result = confirm_health(backend, cfg, &next, deadline, clock, &mut journal);
    if checks_result.is_err() {
        all_ok = false;
    }
    if journal.health_checks < 2 || !journal.last_health_ok {
        all_ok = false;
    }
    if !all_ok {
        let (verified, _) = rollback_now(backend, safety, &mut journal, None, clock);
        let reason = if clock.now() >= deadline {
            "confirmation window expired without repeated healthy checks"
        } else {
            "health check failed inside the confirmation window"
        };
        return ApplyStatus::RolledBack {
            verified,
            reason: reason.into(),
        };
    }

    // Two-phase commit: HEALTHY_READY -> COMMIT_INTENT (prepare new LKG and
    // confirm) -> COMMITTED journal. The independent previous baseline stays
    // available until the committed journal state is durable.
    for state in ["HEALTHY_READY", "COMMIT_INTENT"] {
        journal.state = state.into();
        if let Err(_e) = save_journal(backend, &journal_path, &journal) {
            let (verified, _) = rollback_now(backend, safety, &mut journal, None, clock);
            return ApplyStatus::RolledBack {
                verified,
                reason: format!("cannot record {state} journal state"),
            };
        }
    }
    let candidate_sha = journal.candidate_sha256.clone();
    let new_lkg_ok = backend.write_atomic(&lkg_path, &next).is_ok()
        && matches!(backend.read(&lkg_path), Ok(Some(v)) if v == next);
    if !new_lkg_ok {
        let (verified, _) = rollback_now(
            backend,
            safety,
            &mut journal,
            Some(candidate_sha.as_str()),
            clock,
        );
        return ApplyStatus::RolledBack {
            verified,
            reason: "could not durably store the new LKG".into(),
        };
    }
    if let Err(e) = safety.confirm(clock.now()) {
        let (verified, _) = rollback_now(
            backend,
            safety,
            &mut journal,
            Some(candidate_sha.as_str()),
            clock,
        );
        return ApplyStatus::RolledBack {
            verified,
            reason: format!("confirmation rejected: {e}"),
        };
    }
    journal.state = "COMMITTED".into();
    if let Err(e) = save_journal(backend, &journal_path, &journal) {
        let (verified, _) = rollback_now(
            backend,
            safety,
            &mut journal,
            Some(candidate_sha.as_str()),
            clock,
        );
        return ApplyStatus::RolledBack {
            verified,
            reason: format!("cannot durably record committed journal state: {e}"),
        };
    }
    // A delete failure must not silently become a commit: either the journal
    // is gone or the durable COMMITTED journal remains readable for startup
    // finalization. Only then can this report COMMITTED.
    if !finish_committed(backend, &journal_path, &stage_path, &backup_lkg_path) {
        let (verified, _) = rollback_now(
            backend,
            safety,
            &mut journal,
            Some(candidate_sha.as_str()),
            clock,
        );
        return ApplyStatus::RolledBack {
            verified,
            reason: "committed journal finalization could not be proven durable".into(),
        };
    }
    ApplyStatus::Committed { candidate }
}

fn finish_committed<B: ApplyBackend>(
    backend: &mut B,
    journal_path: &str,
    stage_path: &str,
    backup_path: &str,
) -> bool {
    let removed = backend.remove(journal_path).is_ok();
    let _ = backend.remove(stage_path);
    let _ = backend.remove(backup_path);
    if removed {
        return true;
    }
    matches!(
        backend.read(journal_path),
        Ok(Some(raw)) if PendingJournal::from_text(&raw).map(|j| j.state == "COMMITTED").unwrap_or(false)
    )
}

fn finish_transaction<B: ApplyBackend>(
    backend: &mut B,
    journal_path: &str,
    stage_path: &str,
    backup_path: &str,
    verified: bool,
) {
    if verified {
        let _ = backend.remove(journal_path);
        let _ = backend.remove(backup_path);
    }
    let _ = backend.remove(stage_path);
}

fn confirm_health<B: ApplyBackend>(
    backend: &mut B,
    cfg: &ApplyConfig,
    candidate: &str,
    deadline: u64,
    clock: &mut dyn ConfirmClock,
    journal: &mut PendingJournal,
) -> Result<(), String> {
    let interval = cfg
        .confirm_interval_secs
        .clamp(1, cfg.confirm_window_secs.max(1));
    loop {
        let healthy = matches!(backend.health(&cfg.health_cmd, cfg.timeout_ms), Ok(true))
            && backend.read(&cfg.config_path).ok().flatten().as_deref() == Some(candidate);
        journal.health_checks = journal.health_checks.saturating_add(1);
        journal.last_health_ok = healthy;
        save_journal(backend, &cfg.journal_path(), journal)?;
        if !healthy {
            return Err("health check failed".into());
        }
        let now = clock.now();
        if now >= deadline {
            break;
        }
        let step = interval.min(deadline.saturating_sub(now).max(1));
        clock.sleep(step);
        // Final check at/after the deadline is performed on the next loop
        // iteration (the loop condition is the clock, not a single timer).
    }
    Ok(())
}

/// Restore and independently verify rollback proof. A missing/corrupt LKG or
/// unreadable current configuration is never accepted as a verified rollback.
/// `expected_new_sha` permits the exact new candidate written during commit
/// intent to be replaced from the verified independent previous baseline; any
/// other LKG content is corruption and fails closed. Commands are always taken
/// from the current trusted ApplyConfig, never from the journal.
fn restore<B: ApplyBackend>(
    backend: &mut B,
    cfg: &ApplyConfig,
    previous: &str,
    run_rollback_cmd: bool,
    expected_new_sha: Option<&str>,
) -> bool {
    let lkg_path = cfg.lkg_path();
    let backup_path = format!("{lkg_path}.prev");
    let backup = backend.read(&backup_path).ok().flatten();
    if let Some(b) = backup.as_deref() {
        if b != previous {
            return false;
        }
    }
    let lkg = backend.read(&lkg_path).ok().flatten();
    if lkg.as_deref() != Some(previous) {
        let is_our_new_lkg = match (lkg.as_deref(), expected_new_sha) {
            (Some(current), Some(expected)) => sha256::hex_digest(current.as_bytes()) == expected,
            _ => false,
        };
        if !(is_our_new_lkg && backup.as_deref() == Some(previous)) {
            return false;
        }
        if backend.write_atomic(&lkg_path, previous).is_err()
            || backend.read(&lkg_path).ok().flatten().as_deref() != Some(previous)
        {
            return false;
        }
    }
    if backend.write_atomic(&cfg.config_path, previous).is_err() {
        return false;
    }
    if backend.read(&cfg.config_path).ok().flatten().as_deref() != Some(previous) {
        return false;
    }
    if run_rollback_cmd
        && !cfg.rollback_cmd.is_empty()
        && backend.run(&cfg.rollback_cmd, cfg.timeout_ms) != Ok(true)
    {
        return false;
    }
    if backend.read(&lkg_path).ok().flatten().as_deref() != Some(previous) {
        return false;
    }
    if let Some(b) = backend.read(&backup_path).ok().flatten() {
        if b != previous {
            return false;
        }
    }
    matches!(backend.health(&cfg.health_cmd, cfg.timeout_ms), Ok(true))
}

/// Startup recovery for a pending journal left by a crash, power loss or
/// router reboot. An unconfirmed transaction is restored to its verified
/// previous baseline; a transaction whose COMMITTED/ROLLBACK_VERIFIED journal
/// is durable is finalized without rolling back a committed configuration.
pub fn recover_pending<B: ApplyBackend>(
    backend: &mut B,
    cfg: &ApplyConfig,
    safety: &mut Safety,
    now: u64,
) -> Option<ApplyStatus> {
    if !cfg.is_configured() || !cfg.is_valid() {
        return None;
    }
    let journal_path = cfg.journal_path();
    let raw = match backend.read(&journal_path) {
        Ok(Some(raw)) => raw,
        Ok(None) => return None,
        Err(e) => {
            safety.enter_safe_mode();
            return Some(ApplyStatus::RolledBack {
                verified: false,
                reason: format!("pending journal is unreadable: {e}"),
            });
        }
    };
    let journal = match PendingJournal::from_text(&raw) {
        Some(j)
            if j.config_path == cfg.config_path
                && j.lkg_path == cfg.lkg_path()
                && j.stage_path == cfg.stage_path()
                && j.apply_cmd == cfg.apply_cmd
                && j.health_cmd == cfg.health_cmd
                && j.rollback_cmd == cfg.rollback_cmd
                && j.timeout_ms == cfg.timeout_ms
                && j.deadline >= j.started_at =>
        {
            j
        }
        _ => {
            safety.enter_safe_mode();
            return Some(ApplyStatus::RolledBack {
                verified: false,
                reason: "pending journal is corrupt or does not match the trusted configuration"
                    .into(),
            });
        }
    };
    let lock = match ApplyFileLock::acquire(&cfg.lock_path(), cfg.lock_wait_ms) {
        Ok(lock) => lock,
        Err(e) => return Some(ApplyStatus::SafetyBlocked(e)),
    };
    let _lock = lock;
    let lkg_path = cfg.lkg_path();
    let backup_path = journal.backup_lkg_path.clone();
    let candidate_matches = |backend: &mut B, path: &str| {
        backend
            .read(path)
            .ok()
            .flatten()
            .map(|v| sha256::hex_digest(v.as_bytes()) == journal.candidate_sha256)
            .unwrap_or(false)
    };
    if journal.state == "COMMITTED" {
        if candidate_matches(backend, &cfg.config_path) && candidate_matches(backend, &lkg_path) {
            finish_transaction(
                backend,
                &journal_path,
                &journal.stage_path,
                &backup_path,
                true,
            );
            clear_pending(safety);
            return Some(ApplyStatus::RecoveredCommitted {
                reason: format!("finalized committed transaction {}", journal.operation),
            });
        }
        safety.enter_safe_mode();
        return Some(ApplyStatus::RolledBack {
            verified: false,
            reason: "committed journal does not match the committed configuration/LKG".into(),
        });
    }
    if journal.state == "ROLLBACK_VERIFIED" {
        let previous_ok = backend.read(&cfg.config_path).ok().flatten().as_deref()
            == Some(journal.previous.as_str())
            && backend.read(&lkg_path).ok().flatten().as_deref() == Some(journal.previous.as_str());
        if previous_ok {
            finish_transaction(
                backend,
                &journal_path,
                &journal.stage_path,
                &backup_path,
                true,
            );
            clear_pending(safety);
            safety.record_rollback(true, now);
            return Some(ApplyStatus::RolledBack {
                verified: true,
                reason: format!("finalized verified rollback {}", journal.operation),
            });
        }
        safety.enter_safe_mode();
        return Some(ApplyStatus::RolledBack {
            verified: false,
            reason: "verified rollback journal does not match the restored configuration".into(),
        });
    }
    let _ = save_journal(
        backend,
        &journal_path,
        &PendingJournal {
            state: "ROLLBACK_REQUIRED".into(),
            ..journal.clone()
        },
    );
    let verified = restore(
        backend,
        cfg,
        &journal.previous,
        true,
        Some(journal.candidate_sha256.as_str()),
    );
    if verified {
        let _ = save_journal(
            backend,
            &journal_path,
            &PendingJournal {
                state: "ROLLBACK_VERIFIED".into(),
                ..journal.clone()
            },
        );
    }
    finish_transaction(
        backend,
        &journal_path,
        &journal.stage_path,
        &backup_path,
        verified,
    );
    clear_pending(safety);
    safety.record_rollback(verified, now);
    Some(ApplyStatus::RolledBack {
        verified,
        reason: format!(
            "recovered unconfirmed transaction {} in state {} ({} health checks, deadline {})",
            journal.operation, journal.state, journal.health_checks, journal.deadline
        ),
    })
}

/// True when the safety state machine reports a pending change whose window
/// expired and still needs rollback.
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
        fail_new_lkg: bool,
        fail_remove_journal: bool,
        tamper_lkg_on_rollback: bool,
        applied: bool,
        seen_validate_content: Option<String>,
        live_at_validate: Option<String>,
        health_calls: u32,
        failed_unhealthy: Option<u32>,
    }

    impl ApplyBackend for MemBackend {
        fn read(&mut self, path: &str) -> Result<Option<String>, String> {
            Ok(self.files.get(path).cloned())
        }
        fn write_atomic(&mut self, path: &str, content: &str) -> Result<(), String> {
            if self.fail_new_lkg && path.ends_with(".lkg") && !content.contains("original") {
                return Err("simulated LKG write failure".into());
            }
            self.files.insert(path.to_string(), content.to_string());
            Ok(())
        }
        fn remove(&mut self, path: &str) -> Result<(), String> {
            if self.fail_remove_journal && path.ends_with("pending.json") {
                return Err("simulated journal remove failure".into());
            }
            self.files.remove(path);
            Ok(())
        }
        fn run(&mut self, cmd: &str, _timeout_ms: u64) -> Result<bool, String> {
            self.commands.push(cmd.to_string());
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
            self.health_calls += 1;
            if self.fail_health_always {
                return Ok(false);
            }
            if let Some(n) = self.failed_unhealthy {
                let is_candidate = self
                    .files
                    .get("/tmp/desync.conf")
                    .map(|v| v.contains("split_pos=36"))
                    .unwrap_or(false);
                if self.health_calls >= n && is_candidate {
                    return Ok(false);
                }
            }
            if self.fail_health_after_apply && self.applied {
                let is_candidate = self
                    .files
                    .get("/tmp/desync.conf")
                    .map(|v| v.contains("split_pos=36"))
                    .unwrap_or(false);
                return Ok(!is_candidate);
            }
            Ok(true)
        }
        fn validate(
            &mut self,
            cmd: &str,
            candidate_path: &str,
            _timeout_ms: u64,
        ) -> Result<bool, String> {
            self.commands.push(cmd.to_string());
            self.seen_validate_content = self.files.get(candidate_path).cloned();
            self.live_at_validate = self.files.get("/tmp/desync.conf").cloned();
            Ok(!self.fail_validate)
        }
    }

    struct FakeClock {
        t: u64,
        sleeps: Vec<u64>,
    }

    impl ConfirmClock for FakeClock {
        fn now(&mut self) -> u64 {
            self.t
        }
        fn sleep(&mut self, secs: u64) {
            self.sleeps.push(secs);
            self.t = self.t.saturating_add(secs);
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
            confirm_window_secs: 180,
            confirm_interval_secs: 30,
            lock_path: unique_lock_path(),
            journal_path: unique_journal_path(),
            lock_wait_ms: 50,
        }
    }

    fn unique_lock_path() -> String {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir =
            std::env::temp_dir().join(format!("zgz-apply-lock-{}-{}", std::process::id(), nanos));
        let _ = std::fs::create_dir_all(&dir);
        dir.join("apply.lock").to_string_lossy().to_string()
    }

    fn unique_journal_path() -> String {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "zgz-apply-journal-{}-{}",
            std::process::id(),
            nanos
        ));
        let _ = std::fs::create_dir_all(&dir);
        dir.join("pending.json").to_string_lossy().to_string()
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
        let mut clock = FakeClock {
            t: 0,
            sleeps: vec![],
        };
        assert_eq!(
            apply_tuned_clock(
                &mut t,
                &mut s,
                &mut b,
                &ApplyConfig::default(),
                0,
                0,
                &mut clock
            ),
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
                apply_tuned_clock(&mut t, &mut s, &mut b, &c, 0, 0, &mut clock),
                ApplyStatus::InvalidConfig
            );
        }
        assert!(b.files.is_empty() && b.commands.is_empty());
    }

    #[test]
    fn staged_validation_leaves_live_config_unchanged_and_confirms_after_full_window() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend::default();
        b.files
            .insert("/tmp/desync.conf".into(), "split_pos=32\n".into());
        let c = cfg();
        let mut clock = FakeClock {
            t: 100,
            sleeps: vec![],
        };
        let out = apply_tuned_clock(&mut t, &mut s, &mut b, &c, 0, 100, &mut clock);
        assert!(matches!(out, ApplyStatus::Committed { .. }), "{out:?}");
        assert_eq!(s.state, LkgState::Committed);
        let active = b.files.get("/tmp/desync.conf").cloned().unwrap_or_default();
        assert!(active.contains("split_pos=36"), "{active}");
        assert_eq!(
            b.files.get("/tmp/desync.conf.lkg").map(String::as_str),
            Some(active.as_str())
        );
        // Validator saw the staged candidate while the live config was still
        // the old baseline.
        let validated = b.seen_validate_content.clone().unwrap_or_default();
        assert!(
            validated.contains("split_pos=36"),
            "validator saw {validated:?}"
        );
        assert_eq!(b.live_at_validate.as_deref(), Some("split_pos=32\n"));
        // Genuine window: repeated health checks, real elapsed time >= 180 s.
        assert!(b.health_calls >= 2, "only {} health checks", b.health_calls);
        assert!(clock.t - 100 >= 180, "elapsed {} s", clock.t - 100);
        assert!(clock.sleeps.iter().sum::<u64>() >= 180);
        assert!(!b.files.contains_key(&c.journal_path()));
        assert!(!b.files.contains_key(&c.stage_path()));
        assert!(!b.commands.contains(&"/bin/rollback".to_string()));
    }

    #[test]
    fn validation_failure_never_touches_live_config() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend {
            fail_validate: true,
            ..Default::default()
        };
        b.files
            .insert("/tmp/desync.conf".into(), "original\n".into());
        let c = cfg();
        let mut clock = FakeClock {
            t: 100,
            sleeps: vec![],
        };
        let out = apply_tuned_clock(&mut t, &mut s, &mut b, &c, 0, 100, &mut clock);
        assert_eq!(out, ApplyStatus::ValidationFailed);
        assert_eq!(
            b.files.get("/tmp/desync.conf").map(String::as_str),
            Some("original\n")
        );
        assert!(s.pending.is_none());
        assert!(!b.files.contains_key(&c.stage_path()));
        assert!(!b.files.contains_key(&c.journal_path()));
        assert_eq!(b.commands, vec!["/bin/validate"]);
    }

    #[test]
    fn missing_baseline_refuses_apply() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend::default();
        let c = cfg();
        let mut clock = FakeClock {
            t: 100,
            sleeps: vec![],
        };
        let out = apply_tuned_clock(&mut t, &mut s, &mut b, &c, 0, 100, &mut clock);
        assert!(matches!(out, ApplyStatus::ReadFailed(_)), "{out:?}");
        assert!(b.files.is_empty());
        assert!(s.pending.is_none());
    }

    #[test]
    fn failed_apply_is_rolled_back_to_verified_lkg() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend {
            fail_apply: true,
            ..Default::default()
        };
        b.files
            .insert("/tmp/desync.conf".into(), "original\n".into());
        let c = cfg();
        let mut clock = FakeClock {
            t: 100,
            sleeps: vec![],
        };
        let out = apply_tuned_clock(&mut t, &mut s, &mut b, &c, 0, 100, &mut clock);
        assert_eq!(out, ApplyStatus::ApplyFailed);
        assert_eq!(
            b.files.get("/tmp/desync.conf").map(String::as_str),
            Some("original\n")
        );
        assert_eq!(s.last_rollback_verified, Some(true));
        assert_eq!(s.state, LkgState::RolledBack);
        assert!(!s.safe_mode);
        assert!(!b.files.contains_key(&c.journal_path()));
    }

    #[test]
    fn unhealthy_inside_window_rolls_back_and_corrupt_lkg_enters_safe_mode() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend {
            failed_unhealthy: Some(3),
            ..Default::default()
        };
        b.files
            .insert("/tmp/desync.conf".into(), "original\n".into());
        let c = cfg();
        let mut clock = FakeClock {
            t: 100,
            sleeps: vec![],
        };
        let out = apply_tuned_clock(&mut t, &mut s, &mut b, &c, 0, 100, &mut clock);
        assert!(
            matches!(out, ApplyStatus::RolledBack { verified: true, .. }),
            "{out:?}"
        );
        assert!(b.health_calls < 7, "should fail inside the window");
        assert_eq!(
            b.files.get("/tmp/desync.conf").map(String::as_str),
            Some("original\n")
        );

        let mut t2 = Tuner::new();
        let mut s2 = safety();
        let mut b2 = MemBackend {
            fail_health_after_apply: true,
            tamper_lkg_on_rollback: true,
            ..Default::default()
        };
        b2.files
            .insert("/tmp/desync.conf".into(), "original\n".into());
        let c2 = cfg();
        let mut clock2 = FakeClock {
            t: 100,
            sleeps: vec![],
        };
        let out2 = apply_tuned_clock(&mut t2, &mut s2, &mut b2, &c2, 0, 100, &mut clock2);
        assert!(
            matches!(
                out2,
                ApplyStatus::RolledBack {
                    verified: false,
                    ..
                }
            ),
            "corrupted LKG must fail rollback verification: {out2:?}"
        );
        assert!(s2.safe_mode);
        assert_eq!(s2.state, LkgState::RollbackFailed);
    }

    #[test]
    fn lkg_write_failure_can_never_report_committed() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend {
            fail_new_lkg: true,
            ..Default::default()
        };
        b.files
            .insert("/tmp/desync.conf".into(), "original\n".into());
        let c = cfg();
        let mut clock = FakeClock {
            t: 100,
            sleeps: vec![],
        };
        let out = apply_tuned_clock(&mut t, &mut s, &mut b, &c, 0, 100, &mut clock);
        assert!(
            matches!(out, ApplyStatus::RolledBack { verified: true, .. }),
            "LKG persistence failure must not commit: {out:?}"
        );
        assert_eq!(
            b.files.get("/tmp/desync.conf").map(String::as_str),
            Some("original\n")
        );
        assert_eq!(s.state, LkgState::RolledBack);
    }

    #[test]
    fn recovery_restores_unconfirmed_crash_transaction_and_corrupt_journal_fails_closed() {
        let c = cfg();
        let previous = "original\n".to_string();
        let candidate = "split_pos=36\n".to_string();
        let journal = PendingJournal {
            version: 1,
            state: "PENDING_CONFIRM".into(),
            backup_lkg_path: format!("{}.prev", c.lkg_path()),
            operation: "desync:test".into(),
            config_path: c.config_path.clone(),
            lkg_path: c.lkg_path(),
            stage_path: c.stage_path(),
            previous: previous.clone(),
            previous_sha256: sha256::hex_digest(previous.as_bytes()),
            candidate_sha256: sha256::hex_digest(candidate.as_bytes()),
            apply_cmd: "/bin/apply".into(),
            health_cmd: "/bin/health".into(),
            rollback_cmd: "/bin/rollback".into(),
            timeout_ms: 500,
            started_at: 100,
            deadline: 280,
            health_checks: 2,
            last_health_ok: true,
        };
        let mut b = MemBackend::default();
        b.files.insert(c.config_path.clone(), candidate);
        b.files.insert(c.lkg_path(), previous.clone());
        save_journal(&mut b, &c.journal_path(), &journal).unwrap();
        let mut s = safety();
        let out = recover_pending(&mut b, &c, &mut s, 500).expect("journal recovery");
        assert!(
            matches!(out, ApplyStatus::RolledBack { verified: true, .. }),
            "{out:?}"
        );
        assert_eq!(
            b.files.get(&c.config_path).map(String::as_str),
            Some(previous.as_str())
        );
        assert!(!b.files.contains_key(&c.journal_path()));
        assert!(!s.safe_mode);

        let mut b2 = MemBackend::default();
        b2.files.insert(c.journal_path(), "{not-json".into());
        let mut s2 = safety();
        let out2 = recover_pending(&mut b2, &c, &mut s2, 500).expect("corrupt journal");
        assert!(matches!(
            out2,
            ApplyStatus::RolledBack {
                verified: false,
                ..
            }
        ));
        assert!(s2.safe_mode);
    }

    struct OvershootClock {
        t: u64,
        over: u64,
    }

    impl ConfirmClock for OvershootClock {
        fn now(&mut self) -> u64 {
            self.t
        }
        fn sleep(&mut self, secs: u64) {
            self.t = self.t.saturating_add(secs).saturating_add(self.over);
        }
    }

    #[test]
    fn failed_safety_confirm_rolls_back_with_independent_previous_lkg() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend::default();
        b.files
            .insert("/tmp/desync.conf".into(), "original\n".into());
        let c = cfg();
        // The clock overshoots the confirmation deadline, so safety.confirm
        // must reject. Commit-intent already wrote the new LKG, but the
        // independent previous baseline must still make rollback possible.
        let mut clock = OvershootClock { t: 100, over: 1 };
        let out = apply_tuned_clock(&mut t, &mut s, &mut b, &c, 0, 100, &mut clock);
        assert!(
            matches!(out, ApplyStatus::RolledBack { verified: true, .. }),
            "failed confirmation must roll back, got {out:?}"
        );
        assert_eq!(
            b.files.get("/tmp/desync.conf").map(String::as_str),
            Some("original\n")
        );
        assert_eq!(
            b.files.get(&c.lkg_path()).map(String::as_str),
            Some("original\n")
        );
        assert!(!s.safe_mode);
        assert!(!b.files.contains_key(&c.journal_path()));
        assert!(!b.files.contains_key(&format!("{}.prev", c.lkg_path())));
    }

    #[test]
    fn journal_cleanup_failure_after_commit_is_finalized_not_rolled_back() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend {
            fail_remove_journal: true,
            ..Default::default()
        };
        b.files
            .insert("/tmp/desync.conf".into(), "original\n".into());
        let c = cfg();
        let mut clock = FakeClock {
            t: 100,
            sleeps: vec![],
        };
        let out = apply_tuned_clock(&mut t, &mut s, &mut b, &c, 0, 100, &mut clock);
        assert!(matches!(out, ApplyStatus::Committed { .. }), "{out:?}");
        let committed = b.files.get(&c.config_path).cloned().unwrap_or_default();
        assert!(committed.contains("split_pos=36"));
        assert!(
            b.files.contains_key(&c.journal_path()),
            "journal should remain committed"
        );
        // Simulated reboot: cleanup works now. Recovery must finalize the
        // committed transaction, not roll it back.
        b.fail_remove_journal = false;
        let mut s2 = safety();
        let out2 = recover_pending(&mut b, &c, &mut s2, 500).expect("committed recovery");
        assert!(
            matches!(out2, ApplyStatus::RecoveredCommitted { .. }),
            "expected committed finalization, got {out2:?}"
        );
        assert_eq!(
            b.files.get(&c.config_path).map(String::as_str),
            Some(committed.as_str())
        );
        assert_eq!(
            b.files.get(&c.lkg_path()).map(String::as_str),
            Some(committed.as_str())
        );
        assert!(!b.files.contains_key(&c.journal_path()));
        assert!(!s2.safe_mode);
    }

    #[test]
    fn crash_during_commit_intent_rolls_back_from_independent_lkg() {
        let c = cfg();
        let previous = "original\n".to_string();
        let candidate = "split_pos=36\n".to_string();
        let backup = format!("{}.prev", c.lkg_path());
        let journal = PendingJournal {
            version: 1,
            state: "COMMIT_INTENT".into(),
            backup_lkg_path: backup.clone(),
            operation: "desync:test".into(),
            config_path: c.config_path.clone(),
            lkg_path: c.lkg_path(),
            stage_path: c.stage_path(),
            previous: previous.clone(),
            previous_sha256: sha256::hex_digest(previous.as_bytes()),
            candidate_sha256: sha256::hex_digest(candidate.as_bytes()),
            apply_cmd: c.apply_cmd.clone(),
            health_cmd: c.health_cmd.clone(),
            rollback_cmd: c.rollback_cmd.clone(),
            timeout_ms: c.timeout_ms,
            started_at: 100,
            deadline: 280,
            health_checks: 6,
            last_health_ok: true,
        };
        let mut b = MemBackend::default();
        b.files.insert(c.config_path.clone(), candidate.clone());
        b.files.insert(c.lkg_path(), candidate);
        b.files.insert(backup.clone(), previous.clone());
        save_journal(&mut b, &c.journal_path(), &journal).unwrap();
        let mut s = safety();
        let out = recover_pending(&mut b, &c, &mut s, 500).expect("commit-intent recovery");
        assert!(
            matches!(out, ApplyStatus::RolledBack { verified: true, .. }),
            "{out:?}"
        );
        assert_eq!(
            b.files.get(&c.config_path).map(String::as_str),
            Some(previous.as_str())
        );
        assert_eq!(
            b.files.get(&c.lkg_path()).map(String::as_str),
            Some(previous.as_str())
        );
        assert!(!b.files.contains_key(&backup));
        assert!(!b.files.contains_key(&c.journal_path()));
        assert!(!s.safe_mode);
    }

    #[test]
    fn journal_with_tampered_commands_or_paths_fails_closed() {
        let c = cfg();
        let previous = "original\n";
        let candidate = "split_pos=36\n";
        let journal = PendingJournal {
            version: 1,
            state: "PENDING_CONFIRM".into(),
            backup_lkg_path: format!("{}.prev", c.lkg_path()),
            operation: "desync:test".into(),
            config_path: c.config_path.clone(),
            lkg_path: c.lkg_path(),
            stage_path: c.stage_path(),
            previous: previous.into(),
            previous_sha256: sha256::hex_digest(previous.as_bytes()),
            candidate_sha256: sha256::hex_digest(candidate.as_bytes()),
            apply_cmd: "/bin/evil".into(),
            health_cmd: c.health_cmd.clone(),
            rollback_cmd: c.rollback_cmd.clone(),
            timeout_ms: c.timeout_ms,
            started_at: 100,
            deadline: 280,
            health_checks: 2,
            last_health_ok: true,
        };
        let mut b = MemBackend::default();
        b.files.insert(c.config_path.clone(), candidate.into());
        b.files.insert(c.lkg_path(), previous.into());
        save_journal(&mut b, &c.journal_path(), &journal).unwrap();
        let mut s = safety();
        let out = recover_pending(&mut b, &c, &mut s, 500).expect("tampered journal");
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
        assert!(b.commands.is_empty(), "untrusted journal command executed");
        assert_eq!(
            b.files.get(&c.config_path).map(String::as_str),
            Some(candidate)
        );
    }

    #[test]
    fn cross_process_lock_blocks_second_apply_until_released() {
        let mut t = Tuner::new();
        let mut s = safety();
        let mut b = MemBackend::default();
        b.files
            .insert("/tmp/desync.conf".into(), "split_pos=32\n".into());
        let c = cfg();
        let held = ApplyFileLock::acquire(&c.lock_path(), 0).expect("first lock");
        let mut clock = FakeClock {
            t: 100,
            sleeps: vec![],
        };
        let blocked = apply_tuned_clock(&mut t, &mut s, &mut b, &c, 0, 100, &mut clock);
        assert_eq!(
            blocked,
            ApplyStatus::SafetyBlocked(SafetyError::ChangePending),
            "{blocked:?}"
        );
        assert_eq!(
            b.files.get("/tmp/desync.conf").map(String::as_str),
            Some("split_pos=32\n")
        );
        drop(held);
        let mut s2 = safety();
        let out = apply_tuned_clock(&mut t, &mut s2, &mut b, &c, 0, 100, &mut clock);
        assert!(matches!(out, ApplyStatus::Committed { .. }), "{out:?}");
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
        let mut clock = FakeClock {
            t: 0,
            sleeps: vec![],
        };
        assert_eq!(
            apply_tuned_clock(&mut t, &mut s, &mut b, &c, 0, 0, &mut clock),
            ApplyStatus::NotConfigured
        );
    }
}
