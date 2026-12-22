//! `zgz-brain` command-line interface.
//!
//! Required commands: `status`, `explain`, `probe`, `reset`, `export` and the
//! global `--safe-mode` flag. Extra commands (`simulate`, `daemon`, `doctor`,
//! `quick-fix`, `snapshot`, `restore`, `support-bundle`) are local and bounded;
//! none of them touches the network except an explicit `probe` with configured
//! targets.

use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use zgz_brain::apply::{self, ApplyStatus};
use zgz_brain::compat;
use zgz_brain::config::BrainConfig;
use zgz_brain::context::Context;
use zgz_brain::core_adapter;
use zgz_brain::daemon;
use zgz_brain::doctor;
use zgz_brain::engine::Engine;
use zgz_brain::json::Value;
use zgz_brain::probe::{self, ProbeLimits};
use zgz_brain::simulator;
use zgz_brain::state::{
    encode, migrate_legacy_state, read_snapshot, write_atomic, write_atomic_export, StateError,
    StateStore,
};
use zgz_brain::{explain, gt_plan, privacy, VERSION};

const DEFAULT_CONFIG_PATH: &str = "/etc/config/zirgozar";
/// Largest document `analyze` and `gt-plan` accept on standard input (64 KiB).
const MAX_STDIN_BYTES: usize = 65_536;
// Command-line errors are fixed texts. An unknown argument can be anything a
// caller passed by mistake, a credential included, so it is never repeated.
const UNKNOWN_OPTION: &str = "unknown option - see zgz-brain --help";
const UNKNOWN_COMMAND: &str = "unknown command - see zgz-brain --help";
const UNEXPECTED_ARGUMENT: &str = "unexpected argument - see zgz-brain --help";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match run(&args) {
        Ok(code) => code,
        Err(msg) => {
            eprintln!("zgz-brain: {}", privacy::redact_line(&msg));
            ExitCode::from(2)
        }
    }
}

struct Options {
    command: String,
    json: bool,
    config_path: PathBuf,
    state_dir: Option<PathBuf>,
    safe_mode: bool,
    seeds: u64,
    once: bool,
    fix: bool,
    out: Option<PathBuf>,
    from: Option<PathBuf>,
    positionals: Vec<String>,
}

fn parse(args: &[String]) -> Result<Options, String> {
    let mut command = String::new();
    let mut json = false;
    let mut config_path = PathBuf::from(DEFAULT_CONFIG_PATH);
    let mut state_dir: Option<PathBuf> = None;
    let mut safe_mode = false;
    let mut seeds: u64 = 50;
    let mut once = false;
    let mut fix = false;
    let mut out: Option<PathBuf> = None;
    let mut from: Option<PathBuf> = None;
    let mut positionals: Vec<String> = Vec::new();
    let mut i = 0;
    while i < args.len() {
        let a = &args[i];
        match a.as_str() {
            "--json" => json = true,
            "--safe-mode" => safe_mode = true,
            "--once" => once = true,
            "--fix" => fix = true,
            "--config" => {
                i += 1;
                let p = args.get(i).ok_or("--config needs a path")?;
                config_path = PathBuf::from(p);
            }
            "--state-dir" => {
                i += 1;
                let p = args.get(i).ok_or("--state-dir needs a path")?;
                state_dir = Some(PathBuf::from(p));
            }
            "--out" => {
                i += 1;
                let p = args.get(i).ok_or("--out needs a path")?;
                out = Some(PathBuf::from(p));
            }
            "--from" => {
                i += 1;
                let p = args.get(i).ok_or("--from needs a path")?;
                from = Some(PathBuf::from(p));
            }
            "--seeds" => {
                i += 1;
                let s = args.get(i).ok_or("--seeds needs a number")?;
                seeds = s
                    .parse::<u64>()
                    .map_err(|_| "invalid --seeds value")?
                    .clamp(1, 1000);
            }
            "-h" | "--help" => {
                print_help();
                std::process::exit(0);
            }
            "--version" => {
                println!("zgz-brain {VERSION}");
                std::process::exit(0);
            }
            other if other.starts_with('-') => {
                return Err(UNKNOWN_OPTION.to_string());
            }
            other => {
                if command.is_empty() {
                    command = other.to_string();
                } else {
                    positionals.push(other.to_string());
                }
            }
        }
        i += 1;
    }
    if safe_mode && command.is_empty() {
        command = "safe-mode".into();
    }
    if command == "quick-fix" {
        fix = true;
        command = "doctor".into();
    }
    if command.is_empty() {
        command = "status".into();
    }
    Ok(Options {
        command,
        json,
        config_path,
        state_dir,
        safe_mode,
        seeds,
        once,
        fix,
        out,
        from,
        positionals,
    })
}

fn print_help() {
    println!(
        "zgz-brain {VERSION} - local adaptive network-strategy engine\n\n\
         Usage: zgz-brain [command] [options]\n\n\
         Commands:\n  \
           status            Show regime, arms, probe evidence and safety state\n  \
           explain           Explain the current state and last action\n  \
           probe             Run one bounded probe round against configured targets\n  \
           apply             Apply one tuned preset through the gated LKG adapter\n  \
           reset             Reset learned state (classifier, bandit, tuner)\n  \
           export            Export a redacted JSON snapshot of current state\n  \
           safe-mode         Enter global safe mode (stops adaptive changes)\n  \
           recover           Independent startup LKG recovery (ignores brain.enabled/apply_enabled)\n  \
           daemon            Opt-in probe loop (only when brain.enabled=1)\n  \
           doctor            Local checks (use --fix or quick-fix for safe repairs)\n  \
           quick-fix         Safe local repairs: state dir, temp files, bad snapshot\n  \
           snapshot          Save a checksummed copy of current state (--out PATH)\n  \
           restore           Restore a checksummed snapshot file (--from PATH)\n  \
           support-bundle    Redacted local diagnostics for support (no secrets)\n  \
           simulate          Run the deterministic regime-shift simulator\n  \
           gt-plan           Rotation advice for one JSON ring document on stdin (offline)\n\n\
         Options:\n  \
           --json            Print JSON\n  \
           --config PATH     UCI config file (default {DEFAULT_CONFIG_PATH})\n  \
           --state-dir PATH  Override brain.state_dir\n  \
           --safe-mode       Enter safe mode before running the command\n  \
           --once            With daemon: run one cycle and exit\n  \
           --fix             With doctor: apply safe local repairs\n  \
           --out PATH        With snapshot: destination file\n  \
           --from PATH       With restore: source snapshot file\n  \
           --seeds N         Simulator seeds (default 50)\n  \
           --version         Print version\n  \
           --help            Print this help"
    );
}

/// Read standard input, stopping one byte past the limit: enough for the
/// caller to see that a document is too large without buffering all of it.
fn read_stdin() -> std::io::Result<Vec<u8>> {
    let mut input = Vec::new();
    std::io::stdin()
        .lock()
        .take(MAX_STDIN_BYTES as u64 + 1)
        .read_to_end(&mut input)?;
    Ok(input)
}

fn load_config(opts: &Options) -> BrainConfig {
    let mut cfg = BrainConfig::read(&opts.config_path).unwrap_or_default();
    if let Some(dir) = &opts.state_dir {
        cfg.state_dir = dir.to_string_lossy().to_string();
    }
    if opts.safe_mode {
        cfg.safe_mode = true;
    }
    cfg
}

fn state_path(cfg: &BrainConfig) -> PathBuf {
    Path::new(&cfg.state_dir).join("state.json")
}

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Strategy context from optional UCI values plus the current UTC 6-hour bucket.
fn build_context(cfg: &BrainConfig, now: u64) -> Context {
    Context::for_now(cfg.ctx_asn, cfg.ctx_access, now)
}

fn load_engine(cfg: &BrainConfig) -> Result<(Engine, bool), String> {
    let path = state_path(cfg);
    let ctx = build_context(cfg, now_secs());
    match read_snapshot(&path) {
        Ok(v) => {
            match Engine::from_json(cfg.clone(), ctx, &v) {
                Some(e) => Ok((e, true)),
                None => {
                    eprintln!("zgz-brain: snapshot rejected (incompatible or corrupt); using safe defaults");
                    Ok((Engine::with_default_arms(cfg.clone(), ctx), false))
                }
            }
        }
        Err(StateError::Missing) => Ok((Engine::with_default_arms(cfg.clone(), ctx), false)),
        Err(e) => {
            eprintln!("zgz-brain: snapshot rejected ({e}); using safe defaults");
            Ok((Engine::with_default_arms(cfg.clone(), ctx), false))
        }
    }
}

fn run_doctor(opts: &Options, cfg: &BrainConfig) -> Result<ExitCode, String> {
    let path = state_path(cfg);
    if !opts.positionals.is_empty() {
        // Compatibility with the 5.9 shell doctor in PR #22, which passes
        // route/meta/rules paths as positional arguments and always reads JSON.
        let findings = doctor::check(cfg, &path);
        let mut j = Value::obj();
        j.set("ok", Value::Bool(!doctor::has_errors(&findings)));
        j.set(
            "findings",
            Value::Arr(findings.iter().map(doctor::Finding::to_json).collect()),
        );
        println!("{}", privacy::redact_json(&j).to_json_string());
        return if doctor::has_errors(&findings) {
            Ok(ExitCode::from(1))
        } else {
            Ok(ExitCode::SUCCESS)
        };
    }
    let mut actions: Vec<String> = Vec::new();
    if opts.fix {
        actions = doctor::fix(cfg, &path)?;
    }
    let findings = doctor::check(cfg, &path);
    if opts.json {
        let mut j = Value::obj();
        j.set(
            "findings",
            Value::Arr(findings.iter().map(doctor::Finding::to_json).collect()),
        );
        j.set(
            "fix_actions",
            Value::Arr(actions.iter().map(|a| Value::Str(a.clone())).collect()),
        );
        j.set("ok", Value::Bool(!doctor::has_errors(&findings)));
        println!("{}", privacy::redact_json(&j).to_json_string());
    } else {
        for a in &actions {
            println!("fixed: {}", privacy::redact_line(a));
        }
        for f in &findings {
            println!(
                "{} [{}] {}",
                f.severity.as_str(),
                f.id,
                privacy::redact_line(&f.detail)
            );
        }
    }
    if doctor::has_errors(&findings) {
        Ok(ExitCode::from(1))
    } else {
        Ok(ExitCode::SUCCESS)
    }
}

/// Read the bounded, sanitized boot-recovery record written by the init
/// script. It never contains credentials or configuration values.
fn recovery_status(cfg: &BrainConfig) -> Value {
    let path = Path::new(&cfg.state_dir).join("recovery-status.json");
    read_local_status(&path)
}

fn read_local_status(path: &Path) -> Value {
    let Ok(meta) = std::fs::symlink_metadata(path) else {
        return Value::Null;
    };
    if !meta.file_type().is_file() || meta.len() > 4096 {
        return Value::Null;
    }
    let Ok(raw) = std::fs::read_to_string(path) else {
        return Value::Null;
    };
    zgz_brain::json::parse(&raw).unwrap_or(Value::Null)
}

fn recover_transaction(cfg: &BrainConfig, engine: &mut Engine) -> Option<ApplyStatus> {
    let acfg = cfg.apply_config();
    if !acfg.is_configured() || !acfg.is_valid() {
        return None;
    }
    let _ = zgz_brain::state::ensure_private_dir(Path::new(&cfg.state_dir));
    let mut backend = apply::FileBackend;
    apply::recover_pending(&mut backend, &acfg, &mut engine.safety, now_secs())
}

fn run_recover(opts: &Options, cfg: &BrainConfig) -> Result<ExitCode, String> {
    let (mut engine, _) = load_engine(cfg)?;
    // Recovery runs regardless of brain.enabled and apply_enabled, probes,
    // targets or network state.
    let status = recover_transaction(cfg, &mut engine);
    let mut store = StateStore::new(state_path(cfg));
    let save_error = store.save_if_changed(&engine.to_json()).err();
    if opts.json {
        let mut j = Value::obj();
        j.set(
            "result",
            Value::Str(
                status
                    .as_ref()
                    .map(|s| s.as_str().to_string())
                    .unwrap_or_else(|| "none".into()),
            ),
        );
        j.set("safe_mode", Value::Bool(engine.safe_mode()));
        j.set(
            "save_error",
            save_error
                .map(|e| Value::Str(e.to_string()))
                .unwrap_or(Value::Null),
        );
        println!("{}", privacy::redact_json(&j).to_json_string());
    } else if let Some(status) = status {
        println!("recovery result: {}", status.as_str());
    } else {
        println!("recovery result: none");
    }
    Ok(ExitCode::SUCCESS)
}

fn run_apply(opts: &Options, cfg: &BrainConfig) -> Result<ExitCode, String> {
    let (mut engine, restored) = load_engine(cfg)?;
    let acfg = cfg.apply_config();
    // Recover any unconfirmed transaction from a crash or reboot before
    // considering a new adaptive change. This is independent of brain.enabled
    // and apply_enabled.
    let recovered = recover_transaction(cfg, &mut engine);
    let status = if let Some(status) = recovered {
        status
    } else if !cfg.apply_enabled {
        ApplyStatus::NotConfigured
    } else if !cfg.enabled || engine.safe_mode() {
        ApplyStatus::SafetyBlocked(zgz_brain::safety::SafetyError::SafeMode)
    } else {
        let mut backend = apply::FileBackend;
        apply::apply_tuned(
            &mut engine.tuner,
            &mut engine.safety,
            &mut backend,
            &acfg,
            engine.rounds,
            now_secs(),
        )
    };
    let committed = matches!(
        status,
        ApplyStatus::Committed { .. } | ApplyStatus::RecoveredCommitted { .. }
    );
    let mut store = StateStore::new(state_path(cfg));
    let save_error = store.save_if_changed(&engine.to_json()).err();
    if opts.json {
        let mut j = Value::obj();
        j.set("enabled", Value::Bool(cfg.enabled));
        j.set("apply_enabled", Value::Bool(cfg.apply_enabled));
        j.set("snapshot_restored", Value::Bool(restored));
        j.set("result", Value::Str(status.as_str().to_string()));
        j.set("committed", Value::Bool(committed));
        j.set("safe_mode", Value::Bool(engine.safe_mode()));
        j.set(
            "save_error",
            save_error
                .map(|e| Value::Str(e.to_string()))
                .unwrap_or(Value::Null),
        );
        println!("{}", privacy::redact_json(&j).to_json_string());
    } else {
        println!("apply result: {}", status.as_str());
        if engine.safe_mode() {
            println!("safe mode is active; no adaptive change was made");
        }
    }
    Ok(ExitCode::SUCCESS)
}

fn run_daemon(opts: &Options, cfg: &BrainConfig) -> Result<ExitCode, String> {
    // Run independent startup recovery before the enabled gate.
    {
        let (mut engine, _) = load_engine(cfg)?;
        let recovery = recover_transaction(cfg, &mut engine);
        if let Some(status) = recovery {
            let mut store = StateStore::new(state_path(cfg));
            let _ = store.save_if_changed(&engine.to_json());
            if opts.json {
                let mut j = Value::obj();
                j.set("recovery", Value::Str(status.as_str().to_string()));
                j.set("safe_mode", Value::Bool(engine.safe_mode()));
                println!("{}", privacy::redact_json(&j).to_json_string());
            } else {
                println!("startup recovery: {}", status.as_str());
            }
        }
    }
    if !cfg.enabled {
        if opts.json {
            let mut j = Value::obj();
            j.set("running", Value::Bool(false));
            j.set("reason", Value::Str("brain.enabled=0".into()));
            println!("{}", j.to_json_string());
        } else {
            println!("brain.enabled=0; daemon not started");
        }
        return Ok(ExitCode::SUCCESS);
    }
    let (mut engine, _) = load_engine(cfg)?;
    let mut store = StateStore::new(state_path(cfg));
    loop {
        let live = load_config(opts);
        if !live.enabled {
            if !opts.json && !opts.once {
                println!("brain.enabled=0; daemon stops");
            }
            break;
        }
        if live.safe_mode && !engine.safe_mode() {
            engine.safety.enter_safe_mode();
        }
        engine.config = live.clone();
        let r = daemon::run_cycle(&live, &mut engine, &mut store, now_secs());
        if opts.json {
            println!("{}", privacy::redact_json(&r.to_json()).to_json_string());
        } else {
            println!(
                "daemon: probed={} reason={}",
                r.probed,
                privacy::redact_line(&r.reason)
            );
        }
        if let Some(e) = &r.save_error {
            eprintln!(
                "zgz-brain: could not save state ({})",
                privacy::redact_line(e)
            );
        }
        if r.stop || opts.once {
            break;
        }
        std::thread::sleep(Duration::from_secs(live.probe_interval.clamp(60, 86_400)));
    }
    Ok(ExitCode::SUCCESS)
}

fn run_snapshot(opts: &Options, cfg: &BrainConfig) -> Result<ExitCode, String> {
    let out = opts.out.as_ref().ok_or("snapshot needs --out PATH")?;
    let (engine, _) = load_engine(cfg)?;
    let encoded = encode(&engine.to_json());
    write_atomic_export(out, encoded.as_bytes()).map_err(|e| format!("{e}"))?;
    if opts.json {
        let mut j = Value::obj();
        j.set("snapshot", Value::Str(out.to_string_lossy().to_string()));
        j.set("ok", Value::Bool(true));
        println!("{}", j.to_json_string());
    } else {
        println!("snapshot saved: {}", out.display());
    }
    Ok(ExitCode::SUCCESS)
}

fn run_restore(opts: &Options, cfg: &BrainConfig) -> Result<ExitCode, String> {
    let from = opts.from.as_ref().ok_or("restore needs --from PATH")?;
    let v = read_snapshot(from).map_err(|e| format!("snapshot rejected: {e}"))?;
    if Engine::from_json(cfg.clone(), build_context(cfg, now_secs()), &v).is_none() {
        return Err("snapshot rejected: incompatible or malformed engine state".into());
    }
    let encoded = encode(&v);
    write_atomic(&state_path(cfg), encoded.as_bytes()).map_err(|e| format!("{e}"))?;
    if opts.json {
        let mut j = Value::obj();
        j.set("restored", Value::Bool(true));
        j.set("from", Value::Str(from.to_string_lossy().to_string()));
        println!("{}", j.to_json_string());
    } else {
        println!("state restored from {}", from.display());
    }
    Ok(ExitCode::SUCCESS)
}

fn support_bundle(opts: &Options, cfg: &BrainConfig) -> Result<ExitCode, String> {
    let (engine, restored) = load_engine(cfg)?;
    let findings = doctor::check(cfg, &state_path(cfg));
    let mut config = Value::obj();
    config.set("enabled", Value::Bool(cfg.enabled));
    config.set("explore", Value::Bool(cfg.explore));
    config.set("gamma", Value::Num(cfg.gamma));
    config.set("probe_interval", Value::Num(cfg.probe_interval as f64));
    config.set("safe_mode", Value::Bool(cfg.safe_mode));
    config.set("state_dir", Value::Str(cfg.state_dir.clone()));
    config.set("asn_known", Value::Bool(cfg.ctx_asn.is_some()));
    config.set("access", Value::Str(cfg.ctx_access.as_str().to_string()));
    config.set(
        "probe_targets_configured",
        Value::Num(
            (cfg.probe_tcp_targets.len()
                + cfg.probe_tls_targets.len()
                + cfg.probe_udp_targets.len()
                + usize::from(cfg.probe_http_target.is_some())
                + usize::from(cfg.probe_dns_server.is_some() && cfg.probe_dns_name.is_some()))
                as f64,
        ),
    );
    let mut bundle = Value::obj();
    bundle.set("bundle_version", Value::Num(1.0));
    bundle.set("version", Value::Str(VERSION.to_string()));
    bundle.set("generated_at", Value::Num(now_secs() as f64));
    bundle.set("config", config);
    bundle.set("snapshot_restored", Value::Bool(restored));
    bundle.set("status", engine.status_json());
    bundle.set("recovery", recovery_status(cfg));
    bundle.set("core_adapters", core_adapter::manifest_json());
    bundle.set(
        "migration",
        read_local_status(&Path::new(&cfg.state_dir).join("migration-v1.json")),
    );
    bundle.set(
        "doctor",
        Value::Arr(findings.iter().map(doctor::Finding::to_json).collect()),
    );
    let bundle = privacy::redact_json(&bundle);
    if opts.json {
        println!("{}", bundle.to_json_string());
    } else {
        println!("zgz-brain support bundle {VERSION}");
        println!("generated_at: {}", now_secs());
        println!("snapshot_restored: {restored}");
        println!(
            "enabled={} safe_mode={} probe_interval={}",
            cfg.enabled,
            engine.safe_mode(),
            cfg.probe_interval
        );
        for f in &findings {
            println!(
                "{} [{}] {}",
                f.severity.as_str(),
                f.id,
                privacy::redact_line(&f.detail)
            );
        }
        print!("{}", explain::explain(&engine));
    }
    Ok(ExitCode::SUCCESS)
}

fn run(args: &[String]) -> Result<ExitCode, String> {
    let opts = parse(args)?;
    if opts.command == "analyze" {
        if !opts.positionals.is_empty() {
            return Err(UNEXPECTED_ARGUMENT.to_string());
        }
        let input = read_stdin().map_err(|_| "cannot read sample input".to_string())?;
        println!("{}", compat::analyze(&input)?);
        return Ok(ExitCode::SUCCESS);
    }
    if opts.command == "lkg" {
        println!("{}", compat::lkg_command(&opts.positionals)?);
        return Ok(ExitCode::SUCCESS);
    }
    if opts.command == "gt-plan" {
        // Pure local computation over one bounded JSON document on stdin:
        // no config, no state, no network and no token material. The shell
        // ring (gt-rotate-local-rr.sh plan) is the usual caller; the output
        // is always one JSON object so a caller can parse it without flags.
        if !opts.positionals.is_empty() {
            return Err(UNEXPECTED_ARGUMENT.to_string());
        }
        let input = read_stdin().map_err(|_| "cannot read gt-plan input".to_string())?;
        if input.len() > MAX_STDIN_BYTES {
            return Err("gt-plan input exceeds the 64 KiB limit".to_string());
        }
        let text =
            String::from_utf8(input).map_err(|_| "gt-plan input is not valid UTF-8".to_string())?;
        let value = zgz_brain::json::parse(&text)
            .map_err(|e| format!("gt-plan input is not valid JSON: {e}"))?;
        let plan = gt_plan::plan(&value)?;
        println!("{}", plan.to_json_string());
        return Ok(ExitCode::SUCCESS);
    }
    if opts.command != "doctor" && !opts.positionals.is_empty() {
        return Err(UNEXPECTED_ARGUMENT.to_string());
    }
    let cfg = load_config(&opts);
    if cfg.state_dir == "/etc/zirgozar/brain-state" {
        if let Err(e) = migrate_legacy_state(
            Path::new("/var/run/zirgozar-brain"),
            Path::new(&cfg.state_dir),
        ) {
            eprintln!(
                "zgz-brain: legacy state migration did not run: {}",
                privacy::redact_line(&e)
            );
        }
    }

    match opts.command.as_str() {
        "status" | "explain" => {
            let (engine, restored) = load_engine(&cfg)?;
            if opts.json {
                let mut j = engine.status_json();
                j.set("version", Value::Str(VERSION.to_string()));
                j.set("snapshot_restored", Value::Bool(restored));
                j.set("recovery", recovery_status(&cfg));
                j.set("core_adapters", core_adapter::manifest_json());
                j.set(
                    "migration",
                    read_local_status(&Path::new(&cfg.state_dir).join("migration-v1.json")),
                );
                if !cfg.warnings.is_empty() {
                    j.set(
                        "config_warnings",
                        Value::Arr(cfg.warnings.iter().map(|w| Value::Str(w.clone())).collect()),
                    );
                }
                println!("{}", j.to_json_string());
            } else {
                println!("zgz-brain {VERSION}");
                if !cfg.enabled && !restored {
                    println!("  note: brain.enabled=0 (disabled); no adaptive behaviour runs");
                }
                for w in &cfg.warnings {
                    println!("  config_warning: {w}");
                }
                let rec = recovery_status(&cfg);
                if !matches!(rec, Value::Null) {
                    println!(
                        "  recovery: {}",
                        privacy::redact_json(&rec).to_json_string()
                    );
                }
                print!("{}", explain::explain(&engine));
            }
            Ok(ExitCode::SUCCESS)
        }
        "probe" => {
            // Master switch and safe mode gate all active probing, including
            // this explicit CLI action: disabled or safe-mode runs send no
            // traffic and never train or persist adaptive state.
            if !cfg.enabled {
                let reason = "brain.enabled=0; no traffic sent";
                if opts.json {
                    let mut j = Value::obj();
                    j.set("probed", Value::Bool(false));
                    j.set("reason", Value::Str(reason.into()));
                    println!("{}", j.to_json_string());
                } else {
                    println!("{reason}");
                }
                return Ok(ExitCode::SUCCESS);
            }
            let (mut engine, _) = load_engine(&cfg)?;
            if engine.safe_mode() {
                let reason = "safe mode is active; no probe sent and no adaptive change made";
                if opts.json {
                    let mut j = Value::obj();
                    j.set("probed", Value::Bool(false));
                    j.set("safe_mode", Value::Bool(true));
                    j.set("reason", Value::Str(reason.into()));
                    println!("{}", j.to_json_string());
                } else {
                    println!("{reason}");
                }
                return Ok(ExitCode::SUCCESS);
            }
            let limits = ProbeLimits::default();
            match probe::run_round(&cfg, limits) {
                None => {
                    if opts.json {
                        let mut j = Value::obj();
                        j.set("probed", Value::Bool(false));
                        j.set(
                            "reason",
                            Value::Str("no probe targets configured; no traffic sent".into()),
                        );
                        println!("{}", j.to_json_string());
                    } else {
                        println!("no probe targets configured; no traffic was sent");
                    }
                    Ok(ExitCode::SUCCESS)
                }
                Some(ev) => {
                    let pred = engine.observe_evidence(ev.clone());
                    let mut store = StateStore::new(state_path(&cfg));
                    let save = store.save_if_changed(&engine.to_json());
                    if let Err(e) = save {
                        eprintln!("zgz-brain: could not save state ({e})");
                    }
                    if opts.json {
                        let mut j = ev.to_json();
                        let mut rj = Value::obj();
                        rj.set("label", Value::Str(pred.regime.as_str().to_string()));
                        rj.set("confidence", Value::Num(pred.confidence));
                        rj.set("abstained", Value::Bool(pred.abstained));
                        j.set("prediction", rj);
                        println!("{}", privacy::redact_json(&j).to_json_string());
                    } else {
                        println!("probe summary: {}", privacy::redact_line(&ev.summary));
                        println!(
                            "regime: {} (confidence {:.2})",
                            pred.regime, pred.confidence
                        );
                        if ev.label.is_some() {
                            println!("model updated from the measured observation");
                        } else {
                            println!("evidence too weak for a label; model not updated");
                        }
                    }
                    Ok(ExitCode::SUCCESS)
                }
            }
        }
        "reset" => {
            let (mut engine, _) = load_engine(&cfg)?;
            engine.reset_learning();
            let mut store = StateStore::new(state_path(&cfg));
            store
                .save_if_changed(&engine.to_json())
                .map_err(|e| e.to_string())?;
            if opts.json {
                println!("{{\"reset\":true}}");
            } else {
                println!("learned state reset (safe-mode and safety state kept)");
            }
            Ok(ExitCode::SUCCESS)
        }
        "export" => {
            let (engine, _) = load_engine(&cfg)?;
            let redacted = privacy::redact_json(&engine.to_json());
            println!("{}", redacted.to_json_string());
            Ok(ExitCode::SUCCESS)
        }
        "safe-mode" => {
            let (mut engine, _) = load_engine(&cfg)?;
            engine.safety.enter_safe_mode();
            engine.config.safe_mode = true;
            let mut store = StateStore::new(state_path(&cfg));
            store
                .save_if_changed(&engine.to_json())
                .map_err(|e| e.to_string())?;
            if opts.json {
                println!("{{\"safe_mode\":true,\"management_preserved\":true}}");
            } else {
                println!("safe mode enabled: adaptive changes stopped; persistent config and management access preserved");
            }
            Ok(ExitCode::SUCCESS)
        }
        "apply" => run_apply(&opts, &cfg),
        "recover" => run_recover(&opts, &cfg),
        "daemon" => run_daemon(&opts, &cfg),
        "doctor" => run_doctor(&opts, &cfg),
        "snapshot" => run_snapshot(&opts, &cfg),
        "restore" => run_restore(&opts, &cfg),
        "support-bundle" => support_bundle(&opts, &cfg),
        "simulate" => {
            let phases = simulator::default_phases();
            let suite = simulator::run_suite(opts.seeds, &phases);
            if opts.json {
                println!("{}", suite.to_json().to_json_string());
            } else {
                let (ok, total) = suite.recovery_count();
                println!(
                    "deterministic regime-shift simulation (simulation assumptions, not real ISP measurements)"
                );
                println!("seeds: {}", suite.seeds);
                println!("recovered phases: {ok}/{total}");
                println!("misses: {}", suite.misses.len());
                println!("whitelist safe in all seeds: {}", suite.whitelist_all_ok());
                println!(
                    "management selectable in all seeds: {}",
                    suite.management_all_ok()
                );
                for (i, max) in suite.max_recovery_per_phase.iter().enumerate() {
                    println!(
                        "  phase {i} ({:?}): max recovery round = {:?}",
                        phases[i].regime, max
                    );
                }
            }
            let (ok, total) = suite.recovery_count();
            // Same acceptance rule as the library test: at least 98 % of the
            // non-whitelist phases recover, whitelist is always safe and the
            // management path is always selectable. Individual binomial misses
            // are reported above and in the JSON output, not hidden.
            if total > 0
                && ok * 100 >= total * 98
                && suite.whitelist_all_ok()
                && suite.management_all_ok()
            {
                Ok(ExitCode::SUCCESS)
            } else {
                Ok(ExitCode::from(1))
            }
        }
        _ => Err(UNKNOWN_COMMAND.to_string()),
    }
}
