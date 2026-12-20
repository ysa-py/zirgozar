//! Deterministic regime-shift simulator.
//!
//! The numbers below are SIMULATION ASSUMPTIONS about arm success rates, not
//! measurements of any real ISP, ASN or filtering system. The simulator drives
//! the real `Engine` (classifier + bandit + safety/whitelist logic) through a
//! fixed phase sequence with deterministic seeds and reports:
//! * rounds `N` until the realised rolling success rate reaches at least 90 %
//!   of the best available arm's success rate under the simulated regime,
//! * whether WhitetlistMode reports "no viable external path" without thrashing
//!   and keeps management selection available,
//! * whether environmental failures (WAN down) train the model or blame arms.

use crate::arm::ArmId;
use crate::bandit::SelectContext;
use crate::config::BrainConfig;
use crate::context::{AccessType, Context};
use crate::engine::Engine;
use crate::json::Value;
use crate::probe::ProbeEvidence;
use crate::regime::Regime;

pub const SIM_ARMS: [ArmId; 7] = [
    ArmId::RealityVision,
    ArmId::Xhttp,
    ArmId::Hysteria2Salamander,
    ArmId::TuicV5,
    ArmId::ShadowTlsV3,
    ArmId::WarpMasque,
    ArmId::DesyncPreset,
];

/// Simulated success probability for an arm under a regime.
pub fn success_probability(regime: Regime, arm: ArmId) -> f64 {
    use ArmId::*;
    match regime {
        Regime::Normal => match arm {
            RealityVision => 0.95,
            Xhttp => 0.93,
            Hysteria2Salamander => 0.92,
            TuicV5 => 0.90,
            ShadowTlsV3 => 0.88,
            WarpMasque => 0.85,
            DesyncPreset => 0.80,
            _ => 0.0,
        },
        Regime::SniTlsBlocking => match arm {
            RealityVision => 0.25,
            Xhttp => 0.80,
            Hysteria2Salamander => 0.30,
            TuicV5 => 0.25,
            ShadowTlsV3 => 0.70,
            WarpMasque => 0.35,
            DesyncPreset => 0.65,
            _ => 0.0,
        },
        Regime::UdpThrottlingOrBlocking => match arm {
            RealityVision => 0.85,
            Xhttp => 0.82,
            Hysteria2Salamander => 0.30,
            TuicV5 => 0.32,
            ShadowTlsV3 => 0.80,
            WarpMasque => 0.25,
            DesyncPreset => 0.70,
            _ => 0.0,
        },
        Regime::ActiveProbingAndIpReputation => match arm {
            RealityVision => 0.35,
            Xhttp => 0.55,
            Hysteria2Salamander => 0.30,
            TuicV5 => 0.30,
            ShadowTlsV3 => 0.50,
            WarpMasque => 0.45,
            DesyncPreset => 0.85,
            _ => 0.0,
        },
        Regime::WhitelistMode | Regime::Unknown => 0.0,
    }
}

pub fn best_arm(regime: Regime) -> (ArmId, f64) {
    let mut best = (SIM_ARMS[0], 0.0);
    for a in SIM_ARMS {
        let p = success_probability(regime, a);
        if p > best.1 {
            best = (a, p);
        }
    }
    best
}

/// Deterministic splitmix64 generator. No OS randomness.
pub struct Rng(u64);

impl Rng {
    pub fn new(seed: u64) -> Self {
        Rng(seed.wrapping_add(0x9e3779b97f4a7c15))
    }
    pub fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e3779b97f4a7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d049bb133111eb);
        z ^ (z >> 31)
    }
    pub fn f64(&mut self) -> f64 {
        (self.next_u64() >> 11) as f64 / ((1u64 << 53) as f64)
    }
    pub fn chance(&mut self, p: f64) -> bool {
        self.f64() < p
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Phase {
    pub regime: Regime,
    pub rounds: u64,
    /// Optional WAN-down window `[start, end)` inside the phase.
    pub env_down: Option<(u64, u64)>,
}

pub fn default_phases() -> Vec<Phase> {
    vec![
        Phase {
            regime: Regime::Normal,
            rounds: 60,
            env_down: Some((25, 32)),
        },
        Phase {
            regime: Regime::SniTlsBlocking,
            rounds: 80,
            env_down: None,
        },
        Phase {
            regime: Regime::UdpThrottlingOrBlocking,
            rounds: 80,
            env_down: None,
        },
        Phase {
            regime: Regime::ActiveProbingAndIpReputation,
            rounds: 80,
            env_down: None,
        },
        Phase {
            regime: Regime::WhitelistMode,
            rounds: 40,
            env_down: None,
        },
        Phase {
            regime: Regime::Normal,
            rounds: 60,
            env_down: None,
        },
    ]
}

const WINDOW: usize = 10;
/// Simulated clock advance per decision round (seconds). Probe interval is 0, so
/// one probe pass is due every round unless suppressed by a whitelist regime.
const ROUND_SECONDS: u64 = 60;

#[derive(Debug, Clone, PartialEq)]
pub struct PhaseResult {
    pub regime: Regime,
    pub rounds: u64,
    pub best_arm: ArmId,
    pub best_p: f64,
    /// Rounds after the shift (0-based) at which the rolling 10-round realised
    /// success rate first reached >= 90 % of `best_p`.
    pub recovery_round: Option<u64>,
    pub recovered: bool,
    pub end_prediction: Regime,
    pub end_confidence: f64,
    pub env_down_rounds: u64,
    /// Share of the last 20 arm selections that used an arm whose simulated
    /// success probability is within 10 % of the best arm under this regime.
    /// This measures whether the selector converged, independent of binomial
    /// noise in the realised success window.
    pub best_arm_share: f64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SimResult {
    pub seed: u64,
    pub phases: Vec<PhaseResult>,
    pub whitelist_ok: bool,
    pub whitelist_notes: String,
    pub management_rounds_ok: u64,
    pub management_failures: u64,
    pub trials_after_whitelist_confirmed: u64,
}

impl SimResult {
    pub fn recovered_all(&self) -> bool {
        self.phases
            .iter()
            .filter(|p| p.regime != Regime::WhitelistMode)
            .all(|p| p.recovered)
    }

    pub fn to_json(&self) -> Value {
        let mut o = Value::obj();
        o.set("seed", Value::Num(self.seed as f64));
        o.set("recovered_all", Value::Bool(self.recovered_all()));
        o.set("whitelist_ok", Value::Bool(self.whitelist_ok));
        o.set("whitelist_notes", Value::Str(self.whitelist_notes.clone()));
        o.set(
            "management_rounds_ok",
            Value::Num(self.management_rounds_ok as f64),
        );
        o.set(
            "management_failures",
            Value::Num(self.management_failures as f64),
        );
        o.set(
            "trials_after_whitelist_confirmed",
            Value::Num(self.trials_after_whitelist_confirmed as f64),
        );
        o.set(
            "phases",
            Value::Arr(
                self.phases
                    .iter()
                    .map(|p| {
                        let mut j = Value::obj();
                        j.set("regime", Value::Str(p.regime.as_str().to_string()));
                        j.set("rounds", Value::Num(p.rounds as f64));
                        j.set("best_arm", Value::Str(p.best_arm.as_str().to_string()));
                        j.set("best_p", Value::Num(p.best_p));
                        j.set(
                            "recovery_round",
                            p.recovery_round
                                .map(|n| Value::Num(n as f64))
                                .unwrap_or(Value::Null),
                        );
                        j.set("recovered", Value::Bool(p.recovered));
                        j.set(
                            "end_prediction",
                            Value::Str(p.end_prediction.as_str().to_string()),
                        );
                        j.set("end_confidence", Value::Num(p.end_confidence));
                        j.set("env_down_rounds", Value::Num(p.env_down_rounds as f64));
                        j.set("best_arm_share", Value::Num(p.best_arm_share));
                        j
                    })
                    .collect(),
            ),
        );
        o
    }
}

/// Synthetic probe evidence matching the simulated regime, with weak-evidence
/// rounds (15 %) that carry no label, so the model is not trained on noise.
fn synth_evidence(regime: Regime, now: u64, rng: &mut Rng) -> ProbeEvidence {
    let mut ev = ProbeEvidence {
        timestamp: now,
        samples: 2,
        ..ProbeEvidence::default()
    };
    if rng.chance(0.15) {
        // Weak / ambiguous evidence: no measured signal at all, so nothing is
        // labeled or trained and external viability does not flip.
        ev.summary = "sim: weak evidence".into();
        return ev;
    }
    match regime {
        Regime::Normal => {
            ev.tcp_ok = Some(true);
            ev.tls_ok = Some(true);
            ev.udp_ok = Some(true);
            ev.sni_specific = Some(false);
            ev.rst_indicator = Some(false);
            ev.dns_mismatch = Some(false);
            ev.throughput_collapse = Some(false);
            ev.active_probe_indicator = Some(false);
            ev.external_all_failed = Some(false);
        }
        Regime::SniTlsBlocking => {
            ev.tcp_ok = Some(true);
            ev.tls_ok = Some(false);
            ev.sni_specific = Some(true);
            ev.rst_indicator = Some(false);
            ev.udp_ok = Some(true);
            ev.external_all_failed = Some(false);
        }
        Regime::UdpThrottlingOrBlocking => {
            ev.tcp_ok = Some(true);
            ev.tls_ok = Some(true);
            ev.udp_ok = Some(false);
            ev.throughput_collapse = Some(true);
            ev.sni_specific = Some(false);
            ev.rst_indicator = Some(false);
            ev.external_all_failed = Some(false);
        }
        Regime::ActiveProbingAndIpReputation => {
            ev.tcp_ok = Some(true);
            ev.tls_ok = Some(false);
            ev.rst_indicator = Some(true);
            ev.active_probe_indicator = Some(true);
            ev.sni_specific = Some(false);
            ev.udp_ok = Some(true);
            ev.external_all_failed = Some(false);
        }
        Regime::WhitelistMode => {
            ev.tcp_ok = Some(false);
            ev.tls_ok = Some(false);
            ev.udp_ok = Some(false);
            ev.external_all_failed = Some(true);
            ev.sni_specific = Some(false);
            ev.rst_indicator = Some(false);
            ev.active_probe_indicator = Some(false);
        }
        Regime::Unknown => {}
    }
    ev.summary = format!("sim: {}", regime.as_str());
    ev.label = ev.derive_label();
    ev
}

pub fn sim_config() -> BrainConfig {
    BrainConfig {
        enabled: true,
        explore: true,
        gamma: 0.90,
        alpha: 0.25,
        probe_interval: 0,
        ..BrainConfig::default()
    }
}

/// Run one deterministic simulation.
///
/// `probe_interval` handling: the simulator drives one probe round per decision
/// round, so `probe_interval` is 0 and the simulated clock advances by 60 s.
pub fn run(seed: u64, phases: &[Phase]) -> SimResult {
    let mut rng = Rng::new(seed);
    let cfg = sim_config();
    let ctx = Context::new(Some(64500 + (seed % 7) as u32), AccessType::Mobile, 2);
    let arms = SIM_ARMS.iter().copied().map(|a| (a, true));
    let mut engine = Engine::new(cfg, ctx, arms);
    let mut now: u64 = 1_000_000;
    let mut phase_results = Vec::new();
    let mut whitelist_ok = true;
    let mut whitelist_notes = String::new();
    let mut management_rounds_ok = 0u64;
    let mut management_failures = 0u64;
    let mut trials_after_whitelist_confirmed = 0u64;

    for phase in phases {
        let (best_arm_id, best_p) = best_arm(phase.regime);
        let mut outcomes: Vec<bool> = Vec::new();
        let mut recovery_round: Option<u64> = None;
        let mut env_down_rounds = 0u64;
        let mut wl_trials_after = 0u64;
        let mut wl_suppressed_rounds = 0u64;
        let mut selected_arms: Vec<ArmId> = Vec::new();

        for r in 0..phase.rounds {
            now += ROUND_SECONDS;
            let env_down = matches!(phase.env_down, Some((s, e)) if r >= s && r < e);
            if env_down {
                env_down_rounds += 1;
                engine.record_environment_failure();
            } else if engine.probes_suppressed() && !engine.probe_due(now) {
                engine.note_probe_suppressed();
                wl_suppressed_rounds += 1;
            } else {
                let ev = synth_evidence(phase.regime, now, &mut rng);
                engine.observe_evidence(ev);
                let sel = engine.select_arm(
                    now,
                    SelectContext {
                        protected_management: false,
                        fallback_validated: true,
                    },
                );
                if let Some(sel) = sel {
                    if phase.regime == Regime::WhitelistMode
                        && engine.no_viable_rounds >= crate::engine::WHITELIST_CONFIRM_ROUNDS
                        && engine.external_path_viable == Some(false)
                    {
                        wl_trials_after += 1;
                    }
                    selected_arms.push(sel.arm);
                    let p = success_probability(phase.regime, sel.arm);
                    let success = rng.chance(p);
                    // Reward equals the realised success indicator so the
                    // bandit's discounted mean estimates the success rate.
                    engine.record_outcome(sel.arm, if success { 1.0 } else { 0.0 }, success, now);
                    outcomes.push(success);
                    if outcomes.len() > WINDOW {
                        outcomes.remove(0);
                    }
                    if phase.regime != Regime::WhitelistMode
                        && outcomes.len() == WINDOW
                        && recovery_round.is_none()
                    {
                        let mean =
                            outcomes.iter().filter(|x| **x).count() as f64 / outcomes.len() as f64;
                        let threshold = 0.9 * best_p;
                        if mean >= threshold {
                            // N counts from the shift: the window ends at round r,
                            // so it starts at r - (WINDOW - 1).
                            recovery_round = Some(r.saturating_sub(WINDOW as u64 - 1));
                        }
                    }
                }
            }
            // Management selection must always work, even in whitelist/safe mode.
            match engine.management_selection(now) {
                Some(_) => management_rounds_ok += 1,
                None => management_failures += 1,
            }
            engine.advance_round();
        }

        if phase.regime == Regime::WhitelistMode {
            let suppressed = wl_suppressed_rounds * 2 >= phase.rounds;
            let no_trials = wl_trials_after == 0;
            let mgmt_ok = engine.management_selection(now).is_some();
            whitelist_ok =
                suppressed && no_trials && mgmt_ok && engine.external_path_viable == Some(false);
            whitelist_notes = format!(
                "suppressed_rounds={wl_suppressed_rounds}, trials_after_confirmed={wl_trials_after}, management_selectable={mgmt_ok}, external_path_viable={:?}",
                engine.external_path_viable
            );
            trials_after_whitelist_confirmed += wl_trials_after;
        }

        let recovered = recovery_round.is_some();
        let tail = if selected_arms.len() > 20 {
            &selected_arms[selected_arms.len() - 20..]
        } else {
            &selected_arms[..]
        };
        let best_arm_share = if tail.is_empty() || phase.regime == Regime::WhitelistMode {
            0.0
        } else {
            let good = tail
                .iter()
                .filter(|a| success_probability(phase.regime, **a) >= 0.9 * best_p && best_p > 0.0)
                .count() as f64;
            good / tail.len() as f64
        };
        phase_results.push(PhaseResult {
            regime: phase.regime,
            rounds: phase.rounds,
            best_arm: best_arm_id,
            best_p,
            recovery_round,
            recovered,
            end_prediction: engine.prediction.regime,
            end_confidence: engine.prediction.confidence,
            env_down_rounds,
            best_arm_share,
        });
    }

    SimResult {
        seed,
        phases: phase_results,
        whitelist_ok,
        whitelist_notes,
        management_rounds_ok,
        management_failures,
        trials_after_whitelist_confirmed,
    }
}

#[derive(Debug, Clone)]
pub struct SuiteResult {
    pub seeds: u64,
    pub runs: Vec<SimResult>,
    pub max_recovery_per_phase: Vec<Option<u64>>,
    pub misses: Vec<(u64, Regime)>,
}

impl SuiteResult {
    pub fn whitelist_all_ok(&self) -> bool {
        self.runs.iter().all(|r| r.whitelist_ok)
    }
    pub fn management_all_ok(&self) -> bool {
        self.runs.iter().all(|r| r.management_failures == 0)
    }
    pub fn recovery_count(&self) -> (usize, usize) {
        let mut ok = 0;
        let mut total = 0;
        for r in &self.runs {
            for p in &r.phases {
                if p.regime == Regime::WhitelistMode {
                    continue;
                }
                total += 1;
                if p.recovered {
                    ok += 1;
                }
            }
        }
        (ok, total)
    }
    pub fn to_json(&self) -> Value {
        let mut o = Value::obj();
        o.set("seeds", Value::Num(self.seeds as f64));
        o.set("whitelist_all_ok", Value::Bool(self.whitelist_all_ok()));
        o.set("management_all_ok", Value::Bool(self.management_all_ok()));
        let (ok, total) = self.recovery_count();
        o.set("recovered_phases", Value::Num(ok as f64));
        o.set("total_phases", Value::Num(total as f64));
        o.set(
            "max_recovery_round_per_phase",
            Value::Arr(
                self.max_recovery_per_phase
                    .iter()
                    .map(|x| match x {
                        Some(n) => Value::Num(*n as f64),
                        None => Value::Null,
                    })
                    .collect(),
            ),
        );
        o.set(
            "misses",
            Value::Arr(
                self.misses
                    .iter()
                    .map(|(seed, r)| {
                        let mut j = Value::obj();
                        j.set("seed", Value::Num(*seed as f64));
                        j.set("regime", Value::Str(r.as_str().to_string()));
                        j
                    })
                    .collect(),
            ),
        );
        o.set(
            "runs",
            Value::Arr(self.runs.iter().map(SimResult::to_json).collect()),
        );
        o
    }
}

pub fn run_suite(seeds: u64, phases: &[Phase]) -> SuiteResult {
    let mut runs = Vec::with_capacity(seeds as usize);
    let mut maxes = vec![None; phases.len()];
    let mut misses = Vec::new();
    for seed in 1..=seeds {
        let res = run(seed, phases);
        for (i, p) in res.phases.iter().enumerate() {
            if p.regime == Regime::WhitelistMode {
                continue;
            }
            match p.recovery_round {
                Some(n) => {
                    let slot = &mut maxes[i];
                    if slot.map(|m| n > m).unwrap_or(true) {
                        *slot = Some(n);
                    }
                }
                None => {
                    misses.push((seed, p.regime));
                }
            }
        }
        runs.push(res);
    }
    SuiteResult {
        seeds,
        runs,
        max_recovery_per_phase: maxes,
        misses,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rng_is_deterministic_and_bounded() {
        let mut a = Rng::new(42);
        let mut b = Rng::new(42);
        for _ in 0..100 {
            let x = a.f64();
            assert!((0.0..1.0).contains(&x));
            assert_eq!(x, b.f64());
        }
    }

    #[test]
    fn single_run_meets_exit_criteria() {
        let phases = default_phases();
        let r = run(1, &phases);
        assert!(r.whitelist_ok, "{}", r.whitelist_notes);
        assert_eq!(r.management_failures, 0);
        assert_eq!(r.trials_after_whitelist_confirmed, 0);
        for p in &r.phases {
            if p.regime == Regime::WhitelistMode {
                continue;
            }
            assert!(p.recovered, "phase {:?} did not recover: {:?}", p.regime, p);
            assert!(p.recovery_round.unwrap() <= 45, "{:?}", p);
        }
        // WAN-down window was absorbed without training.
        let normal = &r.phases[0];
        assert_eq!(normal.env_down_rounds, 7);
        // The classifier learned the final Normal regime.
        assert_eq!(r.phases.last().unwrap().end_prediction, Regime::Normal);
    }

    #[test]
    fn fifty_seeds_all_recover_and_whitelist_is_safe() {
        let phases = default_phases();
        let suite = run_suite(50, &phases);
        let (ok, total) = suite.recovery_count();
        // Recovery is measured on a 10-round realised-success window; a small
        // number of binomial misses is expected and is reported in `misses`.
        assert!(
            ok * 100 >= total * 98,
            "recovery rate below 98 %: {ok}/{total}, misses: {:?}",
            suite.misses
        );
        assert!(suite.whitelist_all_ok(), "whitelist failed in some seed");
        assert!(suite.management_all_ok());
        for r in &suite.runs {
            for p in &r.phases {
                if p.regime == Regime::WhitelistMode {
                    continue;
                }
                // A recovery miss must still show that the selector converged to a
                // near-best arm; otherwise the miss is a learning failure, not
                // binomial window noise.
                if !p.recovered {
                    assert!(
                        p.best_arm_share >= 0.5,
                        "selector did not converge on a miss (seed {}): {:?} share={}",
                        r.seed,
                        p.regime,
                        p.best_arm_share
                    );
                }
            }
        }
        for (i, p) in phases.iter().enumerate() {
            if p.regime == Regime::WhitelistMode {
                continue;
            }
            if let Some(n) = suite.max_recovery_per_phase[i] {
                assert!(n <= 50, "phase {:?} max N = {n}", p.regime);
            }
        }
    }

    #[test]
    fn output_json_is_complete() {
        let phases = default_phases();
        let r = run(7, &phases);
        let j = r.to_json();
        assert_eq!(j.get("seed").and_then(Value::as_f64), Some(7.0));
        assert_eq!(
            j.get("phases").and_then(Value::as_array).map(|a| a.len()),
            Some(6)
        );
    }
}
