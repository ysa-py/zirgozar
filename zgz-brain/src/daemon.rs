//! One bounded daemon cycle.
//!
//! The daemon is opt-in: the procd service starts it only when
//! `brain.enabled=1`. Each cycle re-reads the configuration, and stops when
//! the brain is disabled. In safe mode no probe is sent. In a whitelist-like
//! regime probes are suppressed to one controlled recovery pass per cooldown.
//! Every probe round is followed by a single atomic state save.

use crate::apply::{self, ApplyStatus};
use crate::arm::ArmId;
use crate::bandit::SelectContext;
use crate::config::BrainConfig;
use crate::engine::Engine;
use crate::json::Value;
use crate::probe::{self, ProbeLimits};
use crate::state::{ensure_private_dir, StateError, StateStore};
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CycleResult {
    pub probed: bool,
    pub save_error: Option<String>,
    pub reason: String,
    pub stop: bool,
}

impl CycleResult {
    pub fn to_json(&self) -> Value {
        let mut o = Value::obj();
        o.set("probed", Value::Bool(self.probed));
        o.set("stop", Value::Bool(self.stop));
        o.set("reason", Value::Str(self.reason.clone()));
        o.set(
            "save_error",
            self.save_error
                .as_ref()
                .map(|e| Value::Str(e.clone()))
                .unwrap_or(Value::Null),
        );
        o
    }
}

fn result(probed: bool, reason: &str, stop: bool) -> CycleResult {
    CycleResult {
        probed,
        save_error: None,
        reason: reason.to_string(),
        stop,
    }
}

pub fn run_cycle(
    cfg: &BrainConfig,
    engine: &mut Engine,
    store: &mut StateStore,
    now: u64,
) -> CycleResult {
    // Recover an unconfirmed apply transaction after a crash/reboot before any
    // probe, new change or enabled check. Recovery is independent of
    // brain.enabled, apply_enabled, probes and network availability. The
    // persistent journal is the source of truth.
    let acfg = cfg.apply_config();
    if acfg.is_configured() && acfg.is_valid() {
        let _ = ensure_private_dir(Path::new(&cfg.state_dir));
        let mut backend = apply::FileBackend;
        if let Some(recovery) = apply::recover_pending(&mut backend, &acfg, &mut engine.safety, now)
        {
            let save_error = store
                .save_if_changed(&engine.to_json())
                .err()
                .map(|e| e.to_string());
            return CycleResult {
                probed: false,
                save_error,
                reason: format!("apply recovery: {}", recovery.as_str()),
                stop: !cfg.enabled,
            };
        }
    }
    if !cfg.enabled {
        return result(false, "brain.enabled=0; daemon stops", true);
    }
    if cfg.safe_mode || engine.safe_mode() {
        return result(
            false,
            "safe mode is active; adaptive changes stopped",
            false,
        );
    }
    if engine.probes_suppressed() {
        engine.note_probe_suppressed();
        if !engine.probe_due(now) {
            return result(false, "probes suppressed (whitelist-like regime)", false);
        }
    } else if !engine.probe_due(now) {
        return result(false, "probe interval not elapsed", false);
    }
    let ev = match probe::run_round(cfg, ProbeLimits::default()) {
        None => return result(false, "no probe targets configured; no traffic sent", false),
        Some(ev) => ev,
    };
    let prediction = engine.observe_evidence(ev.clone());
    // Selection is part of the real cycle: choose an arm using the safety
    // policy, and only when an installed adapter is explicitly configured and
    // the selected arm is the desync preset with a real apply/vet path, run the
    // staged apply. A probe round by itself is never treated as an arm outcome.
    let mut apply_note = String::new();
    if !engine.safe_mode() {
        if let Some(sel) = engine.select_arm(now, SelectContext::default()) {
            if sel.arm == ArmId::DesyncPreset && cfg.apply_enabled {
                let acfg = cfg.apply_config();
                if acfg.is_configured() && acfg.is_valid() {
                    let mut backend = apply::FileBackend;
                    let status = apply::apply_tuned(
                        &mut engine.tuner,
                        &mut engine.safety,
                        &mut backend,
                        &acfg,
                        engine.rounds,
                        now,
                    );
                    match &status {
                        ApplyStatus::Committed { .. } => {
                            engine.record_outcome(ArmId::DesyncPreset, 1.0, true, now);
                        }
                        ApplyStatus::RolledBack { .. } | ApplyStatus::ApplyFailed => {
                            engine.record_outcome(ArmId::DesyncPreset, 0.0, false, now);
                        }
                        _ => {}
                    }
                    apply_note = format!("; apply={}", status.as_str());
                } else {
                    apply_note = "; apply=not_configured".into();
                }
            }
        }
    }
    engine.advance_round();
    let save_error = match store.save_if_changed(&engine.to_json()) {
        Ok(_) => None,
        Err(e) => Some(match e {
            StateError::Io(_) | StateError::TooLarge(_) => e.to_string(),
            other => other.to_string(),
        }),
    };
    CycleResult {
        probed: true,
        save_error,
        reason: format!(
            "probe round observed ({}) regime={}{}",
            ev.summary,
            prediction.regime.as_str(),
            apply_note
        ),
        stop: false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::context::Context;
    use std::net::TcpListener;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(tag: &str) -> std::path::PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "zgz-brain-daemon-{}-{}-{}",
            tag,
            std::process::id(),
            nanos
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn disabled_brain_stops_without_probing() {
        let dir = temp_dir("disabled");
        let cfg = BrainConfig::default();
        let mut e = Engine::with_default_arms(cfg.clone(), Context::unknown());
        let mut store = StateStore::new(dir.join("state.json"));
        let r = run_cycle(&cfg, &mut e, &mut store, 1000);
        assert!(r.stop);
        assert!(!r.probed);
        assert!(!dir.join("state.json").exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn no_targets_sends_no_traffic_and_does_not_save() {
        let dir = temp_dir("notargets");
        let cfg = BrainConfig {
            enabled: true,
            state_dir: dir.to_string_lossy().to_string(),
            ..BrainConfig::default()
        };
        let mut e = Engine::with_default_arms(cfg.clone(), Context::unknown());
        let mut store = StateStore::new(dir.join("state.json"));
        let r = run_cycle(&cfg, &mut e, &mut store, 1000);
        assert!(!r.probed);
        assert!(!r.stop);
        assert!(r.reason.contains("no probe targets"));
        assert!(!dir.join("state.json").exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn safe_mode_suppresses_probe() {
        let dir = temp_dir("safemode");
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let cfg = BrainConfig {
            enabled: true,
            safe_mode: true,
            state_dir: dir.to_string_lossy().to_string(),
            probe_tcp_targets: vec![addr.to_string()],
            ..BrainConfig::default()
        };
        let mut e = Engine::with_default_arms(cfg.clone(), Context::unknown());
        let mut store = StateStore::new(dir.join("state.json"));
        let r = run_cycle(&cfg, &mut e, &mut store, 1000);
        assert!(!r.probed);
        assert!(r.reason.contains("safe mode"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn config_safe_mode_blocks_probe_even_if_engine_not_marked() {
        let dir = temp_dir("cfgsafemode");
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let addr = listener.local_addr().unwrap();
        let mut cfg = BrainConfig {
            enabled: true,
            state_dir: dir.to_string_lossy().to_string(),
            probe_tcp_targets: vec![addr.to_string()],
            ..BrainConfig::default()
        };
        let mut e = Engine::with_default_arms(cfg.clone(), Context::unknown());
        cfg.safe_mode = true;
        let mut store = StateStore::new(dir.join("state.json"));
        let r = run_cycle(&cfg, &mut e, &mut store, 1000);
        assert!(!r.probed);
        assert!(r.reason.contains("safe mode"));
        match listener.accept() {
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {}
            other => panic!("safe-mode cycle sent traffic: {other:?}"),
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn safe_mode_never_applies_even_when_apply_is_configured() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let dir = temp_dir("safeapply");
        let cfg_path = dir.join("desync.conf");
        std::fs::write(&cfg_path, "original\n").unwrap();
        let cfg = BrainConfig {
            enabled: true,
            safe_mode: true,
            state_dir: dir.to_string_lossy().to_string(),
            probe_tcp_targets: vec![addr.to_string()],
            apply_enabled: true,
            apply_config_path: cfg_path.to_string_lossy().to_string(),
            apply_apply_cmd: "/bin/true".into(),
            apply_health_cmd: "/bin/true".into(),
            ..BrainConfig::default()
        };
        let mut e = Engine::with_default_arms(cfg.clone(), Context::unknown());
        let mut store = StateStore::new(dir.join("state.json"));
        let r = run_cycle(&cfg, &mut e, &mut store, 1000);
        assert!(!r.probed);
        assert_eq!(std::fs::read_to_string(&cfg_path).unwrap(), "original\n");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn cycle_records_arm_selection_and_advances_round() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let dir = temp_dir("select");
        let cfg = BrainConfig {
            enabled: true,
            state_dir: dir.to_string_lossy().to_string(),
            probe_tcp_targets: vec![addr.to_string()],
            ..BrainConfig::default()
        };
        let mut e = Engine::with_default_arms(cfg.clone(), Context::unknown());
        let mut store = StateStore::new(dir.join("state.json"));
        let r = run_cycle(&cfg, &mut e, &mut store, 1000);
        assert!(r.probed, "{r:?}");
        assert!(e.last_selection.is_some(), "cycle must select an arm");
        assert_eq!(e.rounds, 1);
        assert!(!cfg.apply_enabled, "apply stays disabled by default");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn one_cycle_probes_explicit_loopback_target_and_saves_once() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let dir = temp_dir("cycle");
        let cfg = BrainConfig {
            enabled: true,
            state_dir: dir.to_string_lossy().to_string(),
            probe_tcp_targets: vec![addr.to_string()],
            ..BrainConfig::default()
        };
        let mut e = Engine::with_default_arms(cfg.clone(), Context::unknown());
        let mut store = StateStore::new(dir.join("state.json"));
        let r = run_cycle(&cfg, &mut e, &mut store, 1000);
        assert!(r.probed, "{:?}", r);
        assert!(dir.join("state.json").exists());
        // Second cycle at the same time is not due (interval 300 s).
        let r2 = run_cycle(&cfg, &mut e, &mut store, 1001);
        assert!(!r2.probed);
        assert!(r2.reason.contains("interval"));
        let _ = listener;
        let _ = std::fs::remove_dir_all(&dir);
    }
}
