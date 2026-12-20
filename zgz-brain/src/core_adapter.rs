//! Real core adapters for `zgz-brain`.
//!
//! Each adapter describes one core that Zirgozar already packages and runs. It
//! uses the core's own command-line contract: its version probe, its
//! configuration validator, the existing Zirgozar reload/health/connectivity
//! commands, and atomic same-filesystem staging. A descriptor alone never marks
//! a core available or healthy: detection must find an executable with a valid,
//! supported version; validation must run the real validator; activation must
//! pass reload, health and end-to-end connectivity checks before the arm is
//! reported healthy. A failed activation restores and verifies the previous
//! configuration.
//!
//! Configuration generation does not invent a schema. The candidate comes from
//! the existing Zirgozar generator output (`CoreInput::generated`) or from an
//! explicitly configured generator command. The defaults for the reload,
//! health and connectivity hooks are the existing Zirgozar scripts
//! (`/etc/init.d/zirgozar reload`, `zgz-test current`, `zgz-test live`).
//!
//! Host-side unit tests use mock executables through `SystemRunner`. They
//! verify adapter logic, not a real core runtime; real-core validation remains
//! a separate runtime step.

use std::io::Read;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use crate::apply::{self, ApplyFileLock};
use crate::state;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum CoreKind {
    Xray,
    SingBox,
    SingBoxLx,
    Mihomo,
    Wireguard,
    AmneziaWg,
    Warp,
}

impl CoreKind {
    pub const ALL: [CoreKind; 7] = [
        CoreKind::Xray,
        CoreKind::SingBox,
        CoreKind::SingBoxLx,
        CoreKind::Mihomo,
        CoreKind::Wireguard,
        CoreKind::AmneziaWg,
        CoreKind::Warp,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            CoreKind::Xray => "xray",
            CoreKind::SingBox => "sing-box",
            CoreKind::SingBoxLx => "sing-box-lx",
            CoreKind::Mihomo => "mihomo",
            CoreKind::Wireguard => "wireguard",
            CoreKind::AmneziaWg => "amneziawg",
            CoreKind::Warp => "warp",
        }
    }

    #[allow(clippy::should_implement_trait)]
    pub fn from_str(s: &str) -> Option<CoreKind> {
        CoreKind::ALL.iter().copied().find(|k| k.as_str() == s)
    }
}

/// Lifecycle states of one core on this router. Only `Healthy` means a real
/// working data path was measured. `Unsupported` means the installed
/// implementation cannot satisfy the adapter contract (for example a missing
/// version or a missing non-invasive validator).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SupportState {
    Inventoried,
    Available,
    Validated,
    Active,
    Healthy,
    Unsupported,
}

impl SupportState {
    pub fn as_str(self) -> &'static str {
        match self {
            SupportState::Inventoried => "INVENTORIED",
            SupportState::Available => "AVAILABLE",
            SupportState::Validated => "VALIDATED",
            SupportState::Active => "ACTIVE",
            SupportState::Healthy => "HEALTHY",
            SupportState::Unsupported => "UNSUPPORTED",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunOutcome {
    pub success: bool,
    pub stdout: String,
    pub stderr: String,
    pub timed_out: bool,
}

pub trait CommandRunner {
    fn run(&mut self, program: &str, args: &[&str], timeout_ms: u64) -> Result<RunOutcome, String>;
    fn run_shell(&mut self, script: &str, timeout_ms: u64) -> Result<RunOutcome, String>;
}

pub struct SystemRunner;

fn run_bounded(program: &str, args: &[String], timeout_ms: u64) -> Result<RunOutcome, String> {
    let mut child = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("spawn failed: {:?}", e.kind()))?;
    let mut out = child.stdout.take();
    let mut err = child.stderr.take();
    let out_reader = thread::spawn(move || {
        let mut s = String::new();
        if let Some(pipe) = out.as_mut() {
            let _ = pipe.read_to_string(&mut s);
        }
        s
    });
    let err_reader = thread::spawn(move || {
        let mut s = String::new();
        if let Some(pipe) = err.as_mut() {
            let _ = pipe.read_to_string(&mut s);
        }
        s
    });
    let deadline = Instant::now() + Duration::from_millis(timeout_ms.clamp(50, 60_000));
    let mut timed_out = false;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) => {
                if Instant::now() >= deadline {
                    timed_out = true;
                    let _ = child.kill();
                    let _ = child.wait();
                    break None;
                }
                thread::sleep(Duration::from_millis(10));
            }
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
        }
    };
    let stdout = out_reader.join().unwrap_or_default();
    let stderr = err_reader.join().unwrap_or_default();
    Ok(RunOutcome {
        success: !timed_out && status.map(|s| s.success()).unwrap_or(false),
        stdout,
        stderr,
        timed_out,
    })
}

impl CommandRunner for SystemRunner {
    fn run(&mut self, program: &str, args: &[&str], timeout_ms: u64) -> Result<RunOutcome, String> {
        let owned: Vec<String> = args.iter().map(|s| (*s).to_string()).collect();
        run_bounded(program, &owned, timeout_ms)
    }

    fn run_shell(&mut self, script: &str, timeout_ms: u64) -> Result<RunOutcome, String> {
        run_bounded(
            "/bin/sh",
            &["-c".to_string(), script.to_string()],
            timeout_ms,
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AdapterError {
    Disabled,
    SafeMode,
    InvalidPath,
    ProtectedPath,
    LockBusy,
    NoBaseline,
    Unsupported(String),
    NoGenerator,
    EmptyConfig,
    ConfigTooLarge,
    ValidationFailed(String),
    StageFailed(String),
    ReloadFailed(String),
    HealthFailed(String),
    ConnectivityFailed(String),
    RollbackFailed(String),
    MissingCommand(&'static str),
    Io(String),
}

impl AdapterError {
    pub fn as_str(&self) -> &'static str {
        match self {
            AdapterError::Disabled => "disabled",
            AdapterError::SafeMode => "safe_mode",
            AdapterError::InvalidPath => "invalid_path",
            AdapterError::ProtectedPath => "protected_path",
            AdapterError::LockBusy => "lock_busy",
            AdapterError::NoBaseline => "no_baseline",
            AdapterError::Unsupported(_) => "unsupported",
            AdapterError::NoGenerator => "no_generator",
            AdapterError::EmptyConfig => "empty_config",
            AdapterError::ConfigTooLarge => "config_too_large",
            AdapterError::ValidationFailed(_) => "validation_failed",
            AdapterError::StageFailed(_) => "stage_failed",
            AdapterError::ReloadFailed(_) => "reload_failed",
            AdapterError::HealthFailed(_) => "health_failed",
            AdapterError::ConnectivityFailed(_) => "connectivity_failed",
            AdapterError::RollbackFailed(_) => "rollback_failed",
            AdapterError::MissingCommand(_) => "missing_command",
            AdapterError::Io(_) => "io",
        }
    }
}

/// Candidate configuration supplied to an adapter. `generated` carries the
/// output of the existing Zirgozar configuration generator. `generator_args`
/// runs a configured generator command instead.
#[derive(Debug, Clone, Default)]
pub struct CoreInput {
    pub generated: Option<String>,
    pub generator_args: Vec<String>,
}

/// Adapter configuration. `for_kind` fills the real Zirgozar binary, config,
/// version-arg and validator-arg defaults; every path and command remains
/// overridable by the operator.
#[derive(Debug, Clone)]
pub struct BinaryCoreAdapter {
    pub kind: CoreKind,
    pub binary: String,
    pub config_path: String,
    pub stage_path: String,
    pub lkg_path: String,
    pub lock_path: String,
    pub version_args: Vec<String>,
    pub validator_program: Option<String>,
    pub validator_args: Vec<String>,
    pub generator_program: Option<String>,
    pub reload_cmd: String,
    pub health_cmd: String,
    pub connectivity_cmd: String,
    pub min_version: String,
    pub timeout_ms: u64,
    pub required_arch: Option<String>,
    pub lock_wait_ms: u64,
}

impl BinaryCoreAdapter {
    pub fn for_kind(kind: CoreKind) -> Self {
        let (binary, config_path, version_args, validator, min_version) = match kind {
            CoreKind::Xray => (
                "/usr/libexec/zirgozar/xray",
                "/var/etc/zirgozar.json",
                vec!["version"],
                Some((
                    "/usr/libexec/zirgozar/xray",
                    vec!["run", "-test", "-config"],
                )),
                "1.8.0",
            ),
            CoreKind::SingBox => (
                "/usr/libexec/zirgozar/sing-box",
                "/var/etc/zirgozar.json",
                vec!["version"],
                Some(("/usr/libexec/zirgozar/sing-box", vec!["check", "-c"])),
                "1.10.0",
            ),
            CoreKind::SingBoxLx => (
                "/usr/libexec/zirgozar/sing-box-lx",
                "/var/etc/zirgozar.json",
                vec!["version"],
                Some(("/usr/libexec/zirgozar/sing-box-lx", vec!["check", "-c"])),
                "1.14.0",
            ),
            CoreKind::Mihomo => (
                "/usr/libexec/zirgozar/mihomo",
                "/var/etc/zirgozar-mihomo.yaml",
                vec!["-v"],
                Some(("/usr/libexec/zirgozar/mihomo", vec!["-t", "-f"])),
                "1.18.0",
            ),
            CoreKind::Wireguard => (
                "/usr/bin/wg",
                "/etc/wireguard/zirgozar.conf",
                vec!["--version"],
                Some(("wg-quick", vec!["strip"])),
                "1.0.0",
            ),
            CoreKind::AmneziaWg => (
                "/usr/bin/awg",
                "/etc/amneziawg/zirgozar.conf",
                vec!["--version"],
                Some(("awg-quick", vec!["strip"])),
                "1.0.0",
            ),
            // warp-plus has no non-invasive configuration validator; an
            // operator may still supply validator_program explicitly.
            CoreKind::Warp => (
                "/usr/libexec/zirgozar/warp-plus",
                "/var/etc/zirgozar-warp.conf",
                vec!["version"],
                None,
                "1.0.0",
            ),
        };
        let (validator_program, validator_args) = match validator {
            Some((prog, args)) => (
                Some(prog.to_string()),
                args.into_iter().map(str::to_string).collect(),
            ),
            None => (None, Vec::new()),
        };
        BinaryCoreAdapter {
            kind,
            binary: binary.to_string(),
            config_path: config_path.to_string(),
            stage_path: format!("{}.zgz-stage", config_path),
            lkg_path: format!("{}.lkg", config_path),
            lock_path: format!("{}.lock", config_path),
            version_args: version_args.into_iter().map(str::to_string).collect(),
            validator_program,
            validator_args,
            generator_program: None,
            reload_cmd: "/etc/init.d/zirgozar reload".to_string(),
            health_cmd: "/usr/libexec/zirgozar/zgz-test current".to_string(),
            connectivity_cmd: "/usr/libexec/zirgozar/zgz-test live".to_string(),
            min_version: min_version.to_string(),
            timeout_ms: 5_000,
            required_arch: None,
            lock_wait_ms: 200,
        }
    }

    pub fn validate_candidate(
        &self,
        runner: &mut dyn CommandRunner,
        candidate_path: &str,
    ) -> Result<(), AdapterError> {
        let Some(program) = self.validator_program.as_deref() else {
            return Err(AdapterError::Unsupported(format!(
                "{} has no non-invasive configuration validator",
                self.kind.as_str()
            )));
        };
        if !is_executable(Path::new(program)) {
            return Err(AdapterError::Unsupported(format!(
                "{} validator {} is not installed",
                self.kind.as_str(),
                program
            )));
        }
        let mut args: Vec<&str> = self.validator_args.iter().map(String::as_str).collect();
        args.push(candidate_path);
        let outcome = runner
            .run(program, &args, self.timeout_ms)
            .map_err(AdapterError::StageFailed)?;
        if outcome.timed_out || !outcome.success {
            let detail = if outcome.timed_out {
                "validator timed out".to_string()
            } else {
                let text = format!("{} {}", outcome.stdout, outcome.stderr);
                let line = text
                    .lines()
                    .map(str::trim)
                    .rfind(|l| !l.is_empty())
                    .unwrap_or("validator rejected the candidate");
                line.chars().take(160).collect()
            };
            return Err(AdapterError::ValidationFailed(detail));
        }
        Ok(())
    }

    pub fn generate_candidate(
        &self,
        runner: &mut dyn CommandRunner,
        input: &CoreInput,
    ) -> Result<String, AdapterError> {
        let text = if let Some(text) = &input.generated {
            text.clone()
        } else if let Some(program) = &self.generator_program {
            if !is_executable(Path::new(program)) {
                return Err(AdapterError::NoGenerator);
            }
            let args: Vec<&str> = input.generator_args.iter().map(String::as_str).collect();
            let outcome = runner
                .run(program, &args, self.timeout_ms)
                .map_err(|_| AdapterError::NoGenerator)?;
            if outcome.timed_out || !outcome.success || outcome.stdout.trim().is_empty() {
                return Err(AdapterError::NoGenerator);
            }
            outcome.stdout
        } else {
            return Err(AdapterError::NoGenerator);
        };
        if text.trim().is_empty() {
            return Err(AdapterError::EmptyConfig);
        }
        if text.len() > 4 * 1024 * 1024 {
            return Err(AdapterError::ConfigTooLarge);
        }
        Ok(text)
    }

    pub fn detect(&self, runner: &mut dyn CommandRunner) -> CoreDetection {
        if !is_executable(Path::new(&self.binary)) {
            return CoreDetection {
                kind: self.kind,
                installed: false,
                version: String::new(),
                state: SupportState::Unsupported,
                detail: "binary is not installed".to_string(),
            };
        }
        if let Some(arch) = &self.required_arch {
            if arch != std::env::consts::ARCH {
                return CoreDetection {
                    kind: self.kind,
                    installed: true,
                    version: String::new(),
                    state: SupportState::Unsupported,
                    detail: format!(
                        "package architecture mismatch: expected {}, host is {}",
                        arch,
                        std::env::consts::ARCH
                    ),
                };
            }
        }
        let args: Vec<&str> = self.version_args.iter().map(String::as_str).collect();
        let outcome = match runner.run(&self.binary, &args, self.timeout_ms) {
            Ok(o) => o,
            Err(error) => {
                return CoreDetection {
                    kind: self.kind,
                    installed: true,
                    version: String::new(),
                    state: SupportState::Unsupported,
                    detail: format!("binary could not be started ({error})"),
                };
            }
        };
        if outcome.timed_out {
            return CoreDetection {
                kind: self.kind,
                installed: true,
                version: String::new(),
                state: SupportState::Unsupported,
                detail: "version probe timed out".to_string(),
            };
        }
        let text = format!("{}\n{}", outcome.stdout, outcome.stderr);
        let Some(version) = extract_version(&text) else {
            return CoreDetection {
                kind: self.kind,
                installed: true,
                version: String::new(),
                state: SupportState::Unsupported,
                detail: "version output is not recognizable".to_string(),
            };
        };
        if !version_at_least(&version, &self.min_version) {
            return CoreDetection {
                kind: self.kind,
                installed: true,
                version: version.clone(),
                state: SupportState::Unsupported,
                detail: format!(
                    "version {} is older than the supported minimum {}",
                    version, self.min_version
                ),
            };
        }
        if self.validator_program.is_none() {
            return CoreDetection {
                kind: self.kind,
                installed: true,
                version: version.clone(),
                state: SupportState::Unsupported,
                detail: "no non-invasive validator is available".to_string(),
            };
        }
        if let Some(program) = &self.validator_program {
            if !is_executable(Path::new(program)) {
                return CoreDetection {
                    kind: self.kind,
                    installed: true,
                    version: version.clone(),
                    state: SupportState::Unsupported,
                    detail: format!("validator {} is not installed", program),
                };
            }
        }
        CoreDetection {
            kind: self.kind,
            installed: true,
            version,
            state: SupportState::Available,
            detail: "executable, version and validator are available".to_string(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CoreDetection {
    pub kind: CoreKind,
    pub installed: bool,
    pub version: String,
    pub state: SupportState,
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApplyReport {
    pub kind: CoreKind,
    pub state: SupportState,
    pub version: String,
    pub activated_sha256: Option<String>,
    pub rolled_back: bool,
    pub detail: String,
}

fn path_is_safe(path: &str) -> bool {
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

fn is_executable(path: &Path) -> bool {
    match std::fs::metadata(path) {
        Ok(meta) => meta.is_file() && meta.permissions().mode() & 0o111 != 0,
        Err(_) => false,
    }
}

fn read_regular(path: &str) -> Result<Option<Vec<u8>>, AdapterError> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                return Err(AdapterError::InvalidPath);
            }
            if meta.len() > 4 * 1024 * 1024 {
                return Err(AdapterError::ConfigTooLarge);
            }
            std::fs::read(path)
                .map(Some)
                .map_err(|e| AdapterError::Io(e.kind().to_string()))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(AdapterError::Io(e.kind().to_string())),
    }
}

/// Apply one core candidate with real validation, staged activation, health
/// and connectivity verification, and verified rollback on failure.
///
/// The management/data path is never changed while the brain is disabled or in
/// safe mode. Protected management paths are rejected before any write.
pub fn apply_core(
    adapter: &BinaryCoreAdapter,
    runner: &mut dyn CommandRunner,
    input: &CoreInput,
    enabled: bool,
    safe_mode: bool,
) -> Result<ApplyReport, AdapterError> {
    if !enabled {
        return Err(AdapterError::Disabled);
    }
    if safe_mode {
        return Err(AdapterError::SafeMode);
    }
    for p in [
        adapter.config_path.as_str(),
        adapter.stage_path.as_str(),
        adapter.lkg_path.as_str(),
        adapter.lock_path.as_str(),
    ] {
        if !path_is_safe(p) {
            return Err(AdapterError::InvalidPath);
        }
        if apply::is_protected(p) {
            return Err(AdapterError::ProtectedPath);
        }
    }
    if adapter.reload_cmd.trim().is_empty() {
        return Err(AdapterError::MissingCommand("reload"));
    }
    if adapter.health_cmd.trim().is_empty() {
        return Err(AdapterError::MissingCommand("health"));
    }
    if adapter.connectivity_cmd.trim().is_empty() {
        return Err(AdapterError::MissingCommand("connectivity"));
    }
    let detection = adapter.detect(runner);
    if detection.state != SupportState::Available {
        return Err(AdapterError::Unsupported(detection.detail));
    }
    let _lock = ApplyFileLock::acquire(&adapter.lock_path, adapter.lock_wait_ms)
        .map_err(|_| AdapterError::LockBusy)?;
    // A verified previous configuration is the mandatory fallback. Never
    // activate a candidate without a baseline that rollback can restore.
    let baseline = read_regular(&adapter.config_path)?.ok_or(AdapterError::NoBaseline)?;
    let candidate = adapter.generate_candidate(runner, input)?;
    let candidate_hash = crate::sha256::hex_digest(candidate.as_bytes());
    // Stage atomically beside the live config, then validate the staged file
    // while the live configuration is still untouched.
    state::write_atomic(Path::new(&adapter.stage_path), candidate.as_bytes())
        .map_err(|e| AdapterError::StageFailed(e.kind().to_string()))?;
    if let Err(err) = adapter.validate_candidate(runner, &adapter.stage_path) {
        let _ = std::fs::remove_file(&adapter.stage_path);
        return Err(err);
    }
    // Keep the previous baseline in the LKG file before touching the live file.
    state::write_atomic(Path::new(&adapter.lkg_path), &baseline)
        .map_err(|e| AdapterError::StageFailed(e.kind().to_string()))?;
    let activation = (|| -> Result<(), AdapterError> {
        state::write_atomic(Path::new(&adapter.config_path), candidate.as_bytes())
            .map_err(|e| AdapterError::StageFailed(e.kind().to_string()))?;
        let reload = runner
            .run_shell(&adapter.reload_cmd, adapter.timeout_ms)
            .map_err(AdapterError::ReloadFailed)?;
        if reload.timed_out || !reload.success {
            return Err(AdapterError::ReloadFailed(if reload.timed_out {
                "reload timed out".to_string()
            } else {
                "reload command failed".to_string()
            }));
        }
        let health = runner
            .run_shell(&adapter.health_cmd, adapter.timeout_ms)
            .map_err(AdapterError::HealthFailed)?;
        if health.timed_out || !health.success {
            return Err(AdapterError::HealthFailed(if health.timed_out {
                "core health check timed out".to_string()
            } else {
                "core health check failed".to_string()
            }));
        }
        let connectivity = runner
            .run_shell(&adapter.connectivity_cmd, adapter.timeout_ms)
            .map_err(AdapterError::ConnectivityFailed)?;
        if connectivity.timed_out || !connectivity.success {
            return Err(AdapterError::ConnectivityFailed(
                if connectivity.timed_out {
                    "connectivity test timed out".to_string()
                } else {
                    "end-to-end connectivity test failed".to_string()
                },
            ));
        }
        Ok(())
    })();
    if let Err(failure) = activation {
        // Restore the baseline and prove the restore with the health check.
        state::write_atomic(Path::new(&adapter.config_path), &baseline)
            .map_err(|e| AdapterError::RollbackFailed(format!("restore failed: {}", e.kind())))?;
        let reload = runner
            .run_shell(&adapter.reload_cmd, adapter.timeout_ms)
            .map_err(AdapterError::RollbackFailed)?;
        if reload.timed_out || !reload.success {
            return Err(AdapterError::RollbackFailed(
                "rollback reload command failed".to_string(),
            ));
        }
        let health = runner
            .run_shell(&adapter.health_cmd, adapter.timeout_ms)
            .map_err(AdapterError::RollbackFailed)?;
        if health.timed_out || !health.success {
            return Err(AdapterError::RollbackFailed(
                "health check failed after rollback".to_string(),
            ));
        }
        let _ = std::fs::remove_file(&adapter.stage_path);
        return Ok(ApplyReport {
            kind: adapter.kind,
            state: SupportState::Available,
            version: detection.version,
            activated_sha256: None,
            rolled_back: true,
            detail: format!("{}; rollback verified", failure.as_str()),
        });
    }
    let _ = std::fs::remove_file(&adapter.stage_path);
    Ok(ApplyReport {
        kind: adapter.kind,
        state: SupportState::Healthy,
        version: detection.version,
        activated_sha256: Some(candidate_hash),
        rolled_back: false,
        detail: "validated, activated, healthy and connectivity verified".to_string(),
    })
}

/// Manifest entries for the compatibility report.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ManifestEntry {
    pub kind: CoreKind,
    pub state: SupportState,
    pub version: String,
    pub detail: String,
}

/// Compatibility manifest for every supported core kind. States come from real
/// host detection: a descriptor alone never reports AVAILABLE or HEALTHY.
pub fn manifest_json() -> crate::json::Value {
    let mut runner = SystemRunner;
    let mut list = Vec::new();
    for kind in CoreKind::ALL {
        let adapter = BinaryCoreAdapter::for_kind(kind);
        let entry = manifest(&adapter, &mut runner);
        let mut o = crate::json::Value::obj();
        o.set("core", crate::json::Value::Str(kind.as_str().to_string()));
        o.set(
            "state",
            crate::json::Value::Str(entry.state.as_str().to_string()),
        );
        o.set("version", crate::json::Value::Str(entry.version));
        o.set("detail", crate::json::Value::Str(entry.detail));
        list.push(o);
    }
    crate::json::Value::Arr(list)
}

pub fn manifest(adapter: &BinaryCoreAdapter, runner: &mut dyn CommandRunner) -> ManifestEntry {
    let detection = adapter.detect(runner);
    ManifestEntry {
        kind: detection.kind,
        state: detection.state,
        version: detection.version,
        detail: detection.detail,
    }
}

fn extract_version(text: &str) -> Option<String> {
    for token in text.split_whitespace() {
        let Some(start) = token.find(|c: char| c.is_ascii_digit()) else {
            continue;
        };
        let mut version = String::new();
        for ch in token[start..].chars() {
            if ch.is_ascii_digit() || ch == '.' {
                version.push(ch);
            } else {
                break;
            }
        }
        let version = version.trim_matches('.').to_string();
        if version.contains('.') && version.chars().next().is_some_and(|c| c.is_ascii_digit()) {
            return Some(version);
        }
    }
    None
}

fn version_parts(version: &str) -> Vec<u64> {
    version
        .split('.')
        .map(|p| {
            p.chars()
                .take_while(|c| c.is_ascii_digit())
                .collect::<String>()
                .parse::<u64>()
                .unwrap_or(0)
        })
        .collect()
}

fn version_at_least(version: &str, minimum: &str) -> bool {
    let have = version_parts(version);
    let need = version_parts(minimum);
    let len = have.len().max(need.len());
    for i in 0..len {
        let a = have.get(i).copied().unwrap_or(0);
        let b = need.get(i).copied().unwrap_or(0);
        if a != b {
            return a > b;
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    static COUNTER: AtomicU64 = AtomicU64::new(0);

    struct VersionOnlyRunner;

    impl CommandRunner for VersionOnlyRunner {
        fn run(
            &mut self,
            _program: &str,
            _args: &[&str],
            _timeout_ms: u64,
        ) -> Result<RunOutcome, String> {
            Ok(RunOutcome {
                success: true,
                stdout: "refs/tags/v1.2.6\n".to_string(),
                stderr: String::new(),
                timed_out: false,
            })
        }

        fn run_shell(&mut self, _script: &str, _timeout_ms: u64) -> Result<RunOutcome, String> {
            Err("missing-validator detection must not execute shell hooks".to_string())
        }
    }

    fn unique_dir(name: &str) -> PathBuf {
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        let dir =
            std::env::temp_dir().join(format!("zgz-core-{}-{}-{}", name, std::process::id(), n));
        let _ = fs::create_dir_all(&dir);
        dir
    }

    fn write_exec(path: &Path, body: &str) {
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        fs::write(path, body).expect("write mock");
        let mut perms = fs::metadata(path).expect("meta").permissions();
        perms.set_mode(0o755);
        fs::set_permissions(path, perms).expect("chmod");
    }

    struct MockRig {
        dir: PathBuf,
        adapter: BinaryCoreAdapter,
        config: PathBuf,
        reload_log: PathBuf,
        reload_mode: PathBuf,
        health_mode: PathBuf,
        conn_mode: PathBuf,
        version_file: PathBuf,
    }

    fn version_text(kind: CoreKind) -> &'static str {
        match kind {
            CoreKind::Xray => "Xray 26.9.9 (test-mock)",
            CoreKind::SingBox => "sing-box version 1.14.2",
            CoreKind::SingBoxLx => "sing-box version 1.15.0-lx.1",
            CoreKind::Mihomo => "Mihomo Meta v1.19.32 linux arm",
            CoreKind::Wireguard => "wireguard-tools v1.0.20210914",
            CoreKind::AmneziaWg => "amneziawg-tools v1.0.20241201",
            CoreKind::Warp => "refs/tags/v1.2.6",
        }
    }

    fn setup(kind: CoreKind) -> MockRig {
        let dir = unique_dir(kind.as_str());
        let bin = dir.join("core");
        let validator = dir.join("validator");
        let config = dir.join("live.conf");
        let reload_log = dir.join("reload.log");
        let reload_mode = dir.join("reload.mode");
        let health_mode = dir.join("health.mode");
        let conn_mode = dir.join("conn.mode");
        let version_file = dir.join("version.txt");
        fs::write(&version_file, version_text(kind)).unwrap();
        fs::write(&config, "baseline-good\n").unwrap();
        fs::write(&reload_mode, "ok").unwrap();
        fs::write(&health_mode, "config").unwrap();
        fs::write(&conn_mode, "ok").unwrap();
        write_exec(
            &bin,
            &format!("#!/bin/sh\ncat '{}'\n", version_file.display()),
        );
        write_exec(
            &validator,
            "#!/bin/sh\nfor a in \"$@\"; do last=\"$a\"; done\nif grep -q INVALID \"$last\" 2>/dev/null; then echo 'rejected by mock validator' >&2; exit 1; fi\nexit 0\n",
        );
        let reload_cmd = format!(
            "echo reload >> '{}'; mode=$(cat '{}'); if [ \"$mode\" = fail ]; then exit 1; fi; if [ \"$mode\" = firstfail ] && [ \"$(wc -l < '{}')\" -le 1 ]; then exit 1; fi; if [ \"$mode\" = secondfail ] && [ \"$(wc -l < '{}')\" -gt 1 ]; then exit 1; fi; exit 0",
            reload_log.display(),
            reload_mode.display(),
            reload_log.display(),
            reload_log.display()
        );
        let health_cmd = format!(
            "mode=$(cat '{}'); if [ \"$mode\" = fail ]; then exit 1; fi; if [ \"$mode\" = config ] && grep -q bad '{}'; then exit 1; fi; exit 0",
            health_mode.display(),
            config.display()
        );
        let conn_cmd = format!(
            "mode=$(cat '{}'); [ \"$mode\" = ok ] || exit 1; exit 0",
            conn_mode.display()
        );
        let mut adapter = BinaryCoreAdapter::for_kind(kind);
        adapter.binary = bin.to_string_lossy().to_string();
        adapter.validator_program = Some(validator.to_string_lossy().to_string());
        adapter.validator_args = vec!["check".to_string()];
        adapter.config_path = config.to_string_lossy().to_string();
        adapter.stage_path = format!("{}.stage", adapter.config_path);
        adapter.lkg_path = format!("{}.lkg", adapter.config_path);
        adapter.lock_path = format!("{}.lock", adapter.config_path);
        adapter.reload_cmd = reload_cmd;
        adapter.health_cmd = health_cmd;
        adapter.connectivity_cmd = conn_cmd;
        adapter.timeout_ms = 2_000;
        adapter.lock_wait_ms = 100;
        MockRig {
            dir,
            adapter,
            config,
            reload_log,
            reload_mode,
            health_mode,
            conn_mode,
            version_file,
        }
    }

    fn candidate(text: &str) -> CoreInput {
        CoreInput {
            generated: Some(text.to_string()),
            generator_args: Vec::new(),
        }
    }

    fn all_six_kinds() -> [CoreKind; 6] {
        [
            CoreKind::Xray,
            CoreKind::SingBox,
            CoreKind::SingBoxLx,
            CoreKind::Mihomo,
            CoreKind::Wireguard,
            CoreKind::AmneziaWg,
        ]
    }

    #[test]
    fn every_adapter_detects_missing_binary_and_wrong_version() {
        let mut runner = SystemRunner;
        for kind in all_six_kinds() {
            let rig = setup(kind);
            let mut a = rig.adapter.clone();
            a.binary = rig.dir.join("missing").to_string_lossy().to_string();
            let d = a.detect(&mut runner);
            assert_eq!(d.state, SupportState::Unsupported);
            assert!(!d.installed);

            fs::write(&rig.version_file, "bogus output without a version\n").unwrap();
            let d = rig.adapter.detect(&mut runner);
            assert_eq!(d.state, SupportState::Unsupported);
            assert!(d.installed);

            fs::write(&rig.version_file, "Xray 1.0.0 ancient\n").unwrap();
            let mut old = rig.adapter.clone();
            old.min_version = "99.0.0".to_string();
            let d = old.detect(&mut runner);
            assert_eq!(d.state, SupportState::Unsupported);
            assert!(d.detail.contains("older than"));

            fs::write(&rig.version_file, version_text(kind)).unwrap();
            let d = rig.adapter.detect(&mut runner);
            assert_eq!(d.state, SupportState::Available, "{:?}", d);
        }
    }

    #[test]
    fn architecture_mismatch_is_unsupported() {
        let mut runner = SystemRunner;
        let rig = setup(CoreKind::Xray);
        let mut a = rig.adapter.clone();
        a.required_arch = Some("arm".to_string());
        let d = a.detect(&mut runner);
        assert_eq!(d.state, SupportState::Unsupported);
        assert!(d.detail.contains("architecture"));
    }

    #[test]
    fn detect_reports_spawn_error_kind_for_an_executable_with_a_missing_interpreter() {
        let rig = setup(CoreKind::SingBoxLx);
        write_exec(
            Path::new(&rig.adapter.binary),
            "#!/definitely/missing/zirgozar-test-interpreter\\nexit 0\\n",
        );
        let mut runner = SystemRunner;
        let detection = rig.adapter.detect(&mut runner);
        assert_eq!(
            detection.state,
            SupportState::Unsupported,
            "{:?}",
            detection
        );
        assert!(detection.installed, "{:?}", detection);
        assert!(
            detection.detail.contains("spawn failed: NotFound"),
            "{:?}",
            detection
        );
    }

    #[test]
    fn warp_without_validator_is_unsupported() {
        // This contract test must not depend on a real shell version probe:
        // process-spawn pressure previously hid the actual failing diagnostic.
        let mut runner = VersionOnlyRunner;
        let rig = setup(CoreKind::Warp);
        let mut a = rig.adapter.clone();
        let real = BinaryCoreAdapter::for_kind(CoreKind::Warp);
        a.validator_program = real.validator_program.clone();
        let d = a.detect(&mut runner);
        assert_eq!(d.state, SupportState::Unsupported, "{:?}", d);
        assert!(d.detail.contains("validator"), "{:?}", d);
        let err = apply_core(&a, &mut runner, &candidate("x"), true, false).unwrap_err();
        match err {
            AdapterError::Unsupported(detail) => assert!(detail.contains("validator"), "{detail}"),
            other => panic!("unexpected adapter error: {other:?}"),
        }
    }

    #[test]
    fn every_adapter_validates_stages_and_activates_with_mock_executables() {
        let mut runner = SystemRunner;
        for kind in all_six_kinds() {
            let rig = setup(kind);
            let report = apply_core(
                &rig.adapter,
                &mut runner,
                &candidate("new-good\n"),
                true,
                false,
            )
            .unwrap_or_else(|e| panic!("{}: {:?}", kind.as_str(), e));
            assert_eq!(report.state, SupportState::Healthy);
            assert!(!report.rolled_back);
            assert!(report.activated_sha256.is_some());
            assert_eq!(fs::read_to_string(&rig.config).unwrap(), "new-good\n");
            assert_eq!(
                fs::read_to_string(&rig.adapter.lkg_path).unwrap(),
                "baseline-good\n"
            );
            assert!(!Path::new(&rig.adapter.stage_path).exists());
            assert_eq!(
                fs::read_to_string(&rig.reload_log).unwrap().lines().count(),
                1
            );
        }
    }

    #[test]
    fn validation_failure_never_touches_live_config_or_reloads() {
        let mut runner = SystemRunner;
        let rig = setup(CoreKind::Xray);
        let err = apply_core(
            &rig.adapter,
            &mut runner,
            &candidate("INVALID\n"),
            true,
            false,
        )
        .unwrap_err();
        assert!(matches!(err, AdapterError::ValidationFailed(_)));
        assert_eq!(fs::read_to_string(&rig.config).unwrap(), "baseline-good\n");
        assert!(!rig.reload_log.exists());
        assert!(!Path::new(&rig.adapter.lkg_path).exists());
    }

    #[test]
    fn invalid_minus_empty_and_oversize_candidates_fail() {
        let mut runner = SystemRunner;
        let rig = setup(CoreKind::Xray);
        let err =
            apply_core(&rig.adapter, &mut runner, &candidate("  \n"), true, false).unwrap_err();
        assert!(matches!(err, AdapterError::EmptyConfig));
        let err = apply_core(
            &rig.adapter,
            &mut runner,
            &CoreInput::default(),
            true,
            false,
        )
        .unwrap_err();
        assert!(matches!(err, AdapterError::NoGenerator));
        let mut a = rig.adapter.clone();
        a.generator_program = Some(
            rig.dir
                .join("missing-generator")
                .to_string_lossy()
                .to_string(),
        );
        let err = apply_core(&a, &mut runner, &CoreInput::default(), true, false).unwrap_err();
        assert!(matches!(err, AdapterError::NoGenerator));
    }

    #[test]
    fn reload_health_and_connectivity_failures_roll_back_and_verify() {
        let mut runner = SystemRunner;
        for (kind, trigger) in [
            (CoreKind::Xray, "reload"),
            (CoreKind::SingBox, "health"),
            (CoreKind::Mihomo, "connectivity"),
        ] {
            let rig = setup(kind);
            let candidate_text = match trigger {
                "health" => "candidate-bad\n",
                _ => "new-good\n",
            };
            match trigger {
                "reload" => fs::write(&rig.reload_mode, "firstfail").unwrap(),
                "health" => fs::write(&rig.health_mode, "config").unwrap(),
                "connectivity" => fs::write(&rig.conn_mode, "fail").unwrap(),
                _ => {}
            }
            let report = apply_core(
                &rig.adapter,
                &mut runner,
                &candidate(candidate_text),
                true,
                false,
            )
            .unwrap_or_else(|e| panic!("{} {}", kind.as_str(), e.as_str()));
            assert!(report.rolled_back, "{}", kind.as_str());
            assert_ne!(report.state, SupportState::Healthy);
            assert!(report.activated_sha256.is_none());
            assert_eq!(fs::read_to_string(&rig.config).unwrap(), "baseline-good\n");
        }
    }

    #[test]
    fn reload_failure_rolls_back_once_and_rollback_failure_is_explicit() {
        let mut runner = SystemRunner;
        let rig = setup(CoreKind::SingBox);
        // First reload fails, rollback reload fails too (mode=alwaysfail is
        // emulated with "fail" making every reload fail).
        fs::write(&rig.reload_mode, "fail").unwrap();
        let err = apply_core(
            &rig.adapter,
            &mut runner,
            &candidate("new-good\n"),
            true,
            false,
        )
        .unwrap_err();
        assert!(matches!(err, AdapterError::RollbackFailed(_)));
        assert_eq!(fs::read_to_string(&rig.config).unwrap(), "baseline-good\n");
    }

    #[test]
    fn missing_baseline_refuses_activation() {
        let mut runner = SystemRunner;
        let rig = setup(CoreKind::Xray);
        fs::remove_file(&rig.config).unwrap();
        let err = apply_core(
            &rig.adapter,
            &mut runner,
            &candidate("new-good\n"),
            true,
            false,
        )
        .unwrap_err();
        assert!(matches!(err, AdapterError::NoBaseline));
        assert!(!rig.reload_log.exists());
    }

    #[test]
    fn disabled_safe_mode_protected_path_and_concurrent_apply_refuse() {
        let mut runner = SystemRunner;
        let rig = setup(CoreKind::Xray);
        let err = apply_core(
            &rig.adapter,
            &mut runner,
            &candidate("new-good\n"),
            false,
            false,
        )
        .unwrap_err();
        assert!(matches!(err, AdapterError::Disabled));
        let err = apply_core(
            &rig.adapter,
            &mut runner,
            &candidate("new-good\n"),
            true,
            true,
        )
        .unwrap_err();
        assert!(matches!(err, AdapterError::SafeMode));
        let mut protected = rig.adapter.clone();
        protected.config_path = "/etc/config/zirgozar".to_string();
        let err = apply_core(
            &protected,
            &mut runner,
            &candidate("new-good\n"),
            true,
            false,
        )
        .unwrap_err();
        assert!(matches!(err, AdapterError::ProtectedPath));
        let _held = ApplyFileLock::acquire(&rig.adapter.lock_path, 10).unwrap();
        let err = apply_core(
            &rig.adapter,
            &mut runner,
            &candidate("new-good\n"),
            true,
            false,
        )
        .unwrap_err();
        assert!(matches!(err, AdapterError::LockBusy));
        assert_eq!(fs::read_to_string(&rig.config).unwrap(), "baseline-good\n");
        assert!(!rig.reload_log.exists());
    }

    #[test]
    fn staged_config_is_rejected_when_symlinked() {
        let mut runner = SystemRunner;
        let rig = setup(CoreKind::Xray);
        let target = rig.dir.join("target");
        fs::write(&target, "keep\n").unwrap();
        std::os::unix::fs::symlink(&target, &rig.adapter.stage_path).unwrap();
        let err = apply_core(
            &rig.adapter,
            &mut runner,
            &candidate("new-good\n"),
            true,
            false,
        )
        .unwrap_err();
        assert!(matches!(err, AdapterError::StageFailed(_)));
        assert_eq!(fs::read_to_string(&target).unwrap(), "keep\n");
        assert_eq!(fs::read_to_string(&rig.config).unwrap(), "baseline-good\n");
    }

    #[test]
    fn manifest_reports_real_state_not_descriptor_only() {
        let mut runner = SystemRunner;
        let rig = setup(CoreKind::Mihomo);
        let entry = manifest(&rig.adapter, &mut runner);
        assert_eq!(entry.state, SupportState::Available);
        assert_eq!(entry.version, "1.19.32");
        let mut missing = rig.adapter.clone();
        missing.binary = rig.dir.join("absent").to_string_lossy().to_string();
        let entry = manifest(&missing, &mut runner);
        assert_eq!(entry.state, SupportState::Unsupported);
    }

    #[test]
    fn version_parser_handles_real_core_banners() {
        assert_eq!(
            extract_version("Xray 26.9.9 (Xray, Penetrates)").as_deref(),
            Some("26.9.9")
        );
        assert_eq!(
            extract_version("sing-box version 1.14.2").as_deref(),
            Some("1.14.2")
        );
        assert_eq!(
            extract_version("Mihomo Meta v1.19.32 linux arm").as_deref(),
            Some("1.19.32")
        );
        assert_eq!(
            extract_version("refs/tags/v1.2.6").as_deref(),
            Some("1.2.6")
        );
        assert_eq!(extract_version("no version here"), None);
        assert!(version_at_least("1.19.32", "1.18.0"));
        assert!(!version_at_least("1.17.9", "1.18.0"));
    }
}
