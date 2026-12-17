//! `zgz-brain` command-line interface.
//!
//! Required commands: `status`, `explain`, `probe`, `reset`, `export` and the
//! global `--safe-mode` flag. Extra commands (`simulate`) exist for offline
//! evidence and never touch the network.

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use zgz_brain::config::BrainConfig;
use zgz_brain::context::Context;
use zgz_brain::engine::Engine;
use zgz_brain::json::Value;
use zgz_brain::probe::{self, ProbeLimits};
use zgz_brain::simulator;
use zgz_brain::state::{read_snapshot, StateError, StateStore};
use zgz_brain::{explain, privacy, VERSION};

const DEFAULT_CONFIG_PATH: &str = "/etc/config/zirgozar";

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
}

fn parse(args: &[String]) -> Result<Options, String> {
    let mut command = String::new();
    let mut json = false;
    let mut config_path = PathBuf::from(DEFAULT_CONFIG_PATH);
    let mut state_dir: Option<PathBuf> = None;
    let mut safe_mode = false;
    let mut seeds: u64 = 50;
    let mut i = 0;
    while i < args.len() {
        let a = &args[i];
        match a.as_str() {
            "--json" => json = true,
            "--safe-mode" => safe_mode = true,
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
                return Err(format!("unknown option {other}"));
            }
            other => {
                if !command.is_empty() {
                    return Err(format!("unexpected argument {other}"));
                }
                command = other.to_string();
            }
        }
        i += 1;
    }
    if safe_mode && command.is_empty() {
        command = "safe-mode".into();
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
           reset             Reset learned state (classifier, bandit, tuner)\n  \
           export            Export a redacted JSON snapshot of current state\n  \
           safe-mode         Enter global safe mode (stops adaptive changes)\n  \
           simulate          Run the deterministic regime-shift simulator\n\n\
         Options:\n  \
           --json            Print JSON\n  \
           --config PATH     UCI config file (default {DEFAULT_CONFIG_PATH})\n  \
           --state-dir PATH  Override brain.state_dir\n  \
           --safe-mode       Enter safe mode before running the command\n  \
           --seeds N         Simulator seeds (default 50)\n  \
           --version         Print version\n  \
           --help            Print this help"
    );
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

fn load_engine(cfg: &BrainConfig) -> Result<(Engine, bool), String> {
    let path = state_path(cfg);
    let ctx = Context::unknown();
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

fn run(args: &[String]) -> Result<ExitCode, String> {
    let opts = parse(args)?;
    let cfg = load_config(&opts);

    match opts.command.as_str() {
        "status" | "explain" => {
            let (engine, restored) = load_engine(&cfg)?;
            if opts.json {
                let mut j = engine.status_json();
                j.set("version", Value::Str(VERSION.to_string()));
                j.set("snapshot_restored", Value::Bool(restored));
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
                print!("{}", explain::explain(&engine));
            }
            Ok(ExitCode::SUCCESS)
        }
        "probe" => {
            let (mut engine, _) = load_engine(&cfg)?;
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
        other => Err(format!("unknown command {other}")),
    }
}
