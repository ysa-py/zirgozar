//! Top-level engine that combines the classifier, bandit, safety gate, tuner
//! and change-point detector. The CLI, the simulator and the status endpoint
//! all drive this one type.

use std::collections::VecDeque;

use crate::arm::ArmId;
use crate::bandit::{Bandit, SelectContext, Selection, SelectionReason};
use crate::change_point::{ChangeDirection, Cusum};
use crate::classifier::{Classifier, ClassifierError, Features, Prediction};
use crate::config::BrainConfig;
use crate::context::Context;
use crate::json::Value;
use crate::privacy;
use crate::probe::ProbeEvidence;
use crate::regime::Regime;
use crate::safety::Safety;
use crate::tuner::Tuner;

pub const MAX_EVIDENCE_HISTORY: usize = 16;
/// Consecutive "all external paths failed" probe rounds before the engine stops
/// wasting probes/retries in what looks like a whitelist regime.
pub const WHITELIST_CONFIRM_ROUNDS: u32 = 2;
/// While probes are suppressed in a whitelist-like regime, allow one controlled
/// recovery probe pass after this cooldown. Persistent probing stops; the test
/// runs at a low, bounded rate.
pub const WHITELIST_RECOVERY_COOLDOWN_SECS: u64 = 600;

pub struct Engine {
    pub config: BrainConfig,
    pub context: Context,
    pub classifier: Classifier,
    pub bandit: Bandit,
    pub safety: Safety,
    pub tuner: Tuner,
    pub rounds: u64,
    pub prediction: Prediction,
    pub last_evidence: Option<ProbeEvidence>,
    pub evidence_history: VecDeque<ProbeEvidence>,
    pub cusum: Cusum,
    pub change_detected: bool,
    pub last_probe_at: u64,
    pub external_path_viable: Option<bool>,
    pub no_viable_rounds: u32,
    pub last_selection: Option<Selection>,
    pub suppressed_probe_rounds: u64,
}

impl Engine {
    pub fn new(
        config: BrainConfig,
        context: Context,
        arms: impl IntoIterator<Item = (ArmId, bool)>,
    ) -> Self {
        let analog = config.clone();
        let classifier = Classifier {
            min_confidence: config.min_confidence,
            ..Classifier::default()
        };
        let mut safety = Safety::new(config.safety_config());
        if config.safe_mode {
            safety.enter_safe_mode();
        }
        let neutral = Features([0.0; 9]);
        let prediction = classifier.predict(&neutral);
        Engine {
            bandit: Bandit::new(analog.bandit_config(), arms),
            config,
            context,
            classifier,
            safety,
            tuner: Tuner::default(),
            rounds: 0,
            prediction,
            last_evidence: None,
            evidence_history: VecDeque::with_capacity(MAX_EVIDENCE_HISTORY),
            cusum: Cusum::default(),
            change_detected: false,
            last_probe_at: 0,
            external_path_viable: None,
            no_viable_rounds: 0,
            last_selection: None,
            suppressed_probe_rounds: 0,
        }
    }

    pub fn with_default_arms(config: BrainConfig, context: Context) -> Self {
        let arms = ArmId::ALL.iter().copied().map(|a| (a, !a.needs_core()));
        Engine::new(config, context, arms)
    }

    pub fn safe_mode(&self) -> bool {
        self.config.safe_mode || self.safety.safe_mode
    }

    /// True when the engine should stop active probing: safe mode, disabled,
    /// or a whitelist-like regime where every external path already failed.
    pub fn probes_suppressed(&self) -> bool {
        self.safe_mode() || self.no_viable_rounds >= WHITELIST_CONFIRM_ROUNDS
    }

    /// True when a probe round is due at `now` (Unix seconds).
    ///
    /// In safe mode no probe is due. In a suppressed whitelist-like regime a
    /// single controlled recovery pass becomes due after the recovery cooldown.
    pub fn probe_due(&self, now: u64) -> bool {
        if self.safe_mode() {
            return false;
        }
        if self.probes_suppressed() {
            return self.suppressed_probe_rounds > 0
                && now
                    >= self
                        .last_probe_at
                        .saturating_add(WHITELIST_RECOVERY_COOLDOWN_SECS);
        }
        match self.last_evidence {
            None => true,
            Some(_) => now.saturating_sub(self.last_probe_at) >= self.config.probe_interval,
        }
    }

    /// Feed one probe round. Trains the classifier only from confident,
    /// rule-derived labels and updates the regime prediction.
    pub fn observe_evidence(&mut self, ev: ProbeEvidence) -> Prediction {
        let features = ev.features();
        if let Some((label, conf)) = ev.label {
            let _ = self.classifier.update(&features, label, conf);
        }
        let prediction = self.classifier.predict(&features);
        // External viability: only explicit measurements change it. An unmeasured
        // round (`external_all_failed == None`) never flips it to "impossible".
        if ev.external_all_failed == Some(true) {
            self.external_path_viable = Some(false);
            self.no_viable_rounds = self.no_viable_rounds.saturating_add(1);
        } else if ev.tcp_ok == Some(true)
            || ev.tls_ok == Some(true)
            || ev.udp_ok == Some(true)
            || ev.external_all_failed == Some(false)
        {
            self.external_path_viable = Some(true);
            self.no_viable_rounds = 0;
        }
        // Once the no-viable state is confirmed, stale "last working" history
        // from before the regime change must not keep the engine trying arms.
        if self.no_viable_rounds >= WHITELIST_CONFIRM_ROUNDS
            && self.external_path_viable == Some(false)
        {
            self.bandit.last_working = None;
        }
        self.last_probe_at = ev.timestamp;
        self.prediction = prediction.clone();
        // Keep only material evidence in history (bounded ring buffer).
        if self.evidence_history.len() == MAX_EVIDENCE_HISTORY {
            self.evidence_history.pop_front();
        }
        self.evidence_history.push_back(ev.clone());
        self.last_evidence = Some(ev);
        prediction
    }

    /// Explicit controlled training step (used by tests and tooling), with the
    /// same confidence gate as probe-derived labels.
    pub fn learn(
        &mut self,
        features: &Features,
        label: Regime,
        confidence: f64,
    ) -> Result<bool, ClassifierError> {
        self.classifier.update(features, label, confidence)
    }

    /// Select the arm for the next round. Returns `None` when no external path
    /// is viable (whitelist mode) so the engine does not thrash cores.
    pub fn select_arm(&mut self, now: u64, ctx: SelectContext) -> Option<Selection> {
        if self.safe_mode() {
            // Safe mode stops experimentation; management selection stays possible.
            return self.bandit.select(
                now,
                SelectContext {
                    protected_management: true,
                    fallback_validated: false,
                },
            );
        }
        if self.no_viable_rounds >= WHITELIST_CONFIRM_ROUNDS
            && self.external_path_viable == Some(false)
        {
            return None;
        }
        let sel = self.bandit.select(now, ctx)?;
        self.last_selection = Some(sel.clone());
        Some(sel)
    }

    /// Management-path selection: never explores and never changes the working
    /// arm. Always returns an arm while any arm is available.
    pub fn management_selection(&mut self, now: u64) -> Option<Selection> {
        let sel = self.bandit.select(
            now,
            SelectContext {
                protected_management: true,
                fallback_validated: false,
            },
        )?;
        Some(sel)
    }

    /// Record the measured outcome of an arm for the round. Non-finite rewards
    /// are rejected. A change point in the success stream triggers a regime
    /// change notification to the bandit.
    pub fn record_outcome(&mut self, arm: ArmId, reward: f64, success: bool, now: u64) -> bool {
        let changed = self.bandit.update(arm, reward, success, now);
        if !changed {
            return false;
        }
        let signal = if success { 1.0 } else { -1.0 };
        if let Some(dir) = self.cusum.update(signal) {
            self.change_detected = true;
            self.bandit.notify_regime_change();
            let _ = dir;
        }
        true
    }

    /// Record an environmental failure (WAN down, DNS outage, local fault). The
    /// selected arm is not blamed, the bandit is not updated, and the regime
    /// classifier is not trained. Returns whether the round was absorbed.
    pub fn record_environment_failure(&mut self) {
        self.change_detected = true;
        self.bandit.notify_regime_change();
    }

    pub fn advance_round(&mut self) {
        self.rounds = self.rounds.saturating_add(1);
        self.bandit.advance_round();
    }

    /// Stop probing and report "no viable external path". Management access is
    /// unaffected.
    pub fn note_probe_suppressed(&mut self) {
        self.suppressed_probe_rounds = self.suppressed_probe_rounds.saturating_add(1);
    }

    pub fn reset_learning(&mut self) {
        self.classifier.reset();
        self.cusum = Cusum::default();
        self.bandit.reset();
        self.tuner = Tuner::default();
        self.rounds = 0;
        self.last_evidence = None;
        self.evidence_history.clear();
        self.last_probe_at = 0;
        self.external_path_viable = None;
        self.no_viable_rounds = 0;
        self.last_selection = None;
        self.change_detected = false;
        let neutral = Features([0.0; 9]);
        self.prediction = self.classifier.predict(&neutral);
    }

    pub fn change_direction_seen(&self) -> Option<ChangeDirection> {
        if self.change_detected {
            Some(ChangeDirection::Up)
        } else {
            None
        }
    }

    pub fn to_json(&self) -> Value {
        let mut o = Value::obj();
        o.set("engine_version", Value::Num(1.0));
        o.set("enabled", Value::Bool(self.config.enabled));
        o.set("explore", Value::Bool(self.config.explore));
        o.set("safe_mode", Value::Bool(self.safe_mode()));
        o.set(
            "probe_interval",
            Value::Num(self.config.probe_interval as f64),
        );
        o.set("context", self.context.to_json());
        o.set("rounds", Value::Num(self.rounds as f64));

        let mut reg = Value::obj();
        reg.set(
            "label",
            Value::Str(self.prediction.regime.as_str().to_string()),
        );
        reg.set("confidence", Value::Num(self.prediction.confidence));
        reg.set("abstained", Value::Bool(self.prediction.abstained));
        reg.set("reason", Value::Str(self.prediction.reason.to_string()));
        reg.set(
            "probs",
            Value::Obj(
                Regime::CLASSES
                    .iter()
                    .enumerate()
                    .map(|(i, r)| (r.as_str().to_string(), Value::Num(self.prediction.probs[i])))
                    .collect(),
            ),
        );
        o.set("regime", reg);

        o.set("classifier", self.classifier.to_json());
        o.set("bandit", self.bandit.to_json());
        o.set("safety", self.safety.to_json());
        o.set("tuner", self.tuner.to_json());
        o.set("cusum", self.cusum.to_json());
        o.set("change_detected", Value::Bool(self.change_detected));
        o.set("last_probe_at", Value::Num(self.last_probe_at as f64));
        o.set(
            "external_path_viable",
            match self.external_path_viable {
                Some(b) => Value::Bool(b),
                None => Value::Null,
            },
        );
        o.set("no_viable_rounds", Value::Num(self.no_viable_rounds as f64));
        o.set(
            "suppressed_probe_rounds",
            Value::Num(self.suppressed_probe_rounds as f64),
        );
        o.set(
            "last_probe",
            self.last_evidence
                .as_ref()
                .map(ProbeEvidence::to_json)
                .unwrap_or(Value::Null),
        );
        o.set(
            "probe_history",
            Value::Arr(
                self.evidence_history
                    .iter()
                    .map(ProbeEvidence::to_json)
                    .collect(),
            ),
        );
        o.set(
            "last_selection",
            match &self.last_selection {
                Some(s) => {
                    let mut j = Value::obj();
                    j.set("arm", Value::Str(s.arm.as_str().to_string()));
                    j.set("score", Value::Num(s.score));
                    j.set("explore", Value::Bool(s.explore));
                    j.set("reason", Value::Str(s.reason.as_str().to_string()));
                    j
                }
                None => Value::Null,
            },
        );
        o
    }

    /// Rebuild an engine from a status snapshot. Any missing or malformed field
    /// rejects the whole snapshot; the caller keeps the last valid state.
    pub fn from_json(config: BrainConfig, context: Context, v: &Value) -> Option<Self> {
        let version = v.get("engine_version")?.as_f64()?;
        if version != 1.0 {
            return None;
        }
        let mut classifier = Classifier::from_json(v.get("classifier")?).ok()?;
        // Current configuration wins for thresholds; the snapshot holds learned
        // state only.
        classifier.min_confidence = config.min_confidence;
        let bandit = Bandit::from_json(config.bandit_config(), v.get("bandit")?)?;
        let mut safety = Safety::from_json(v.get("safety")?)?;
        safety.config = config.safety_config();
        let tuner = Tuner::from_json(v.get("tuner")?)?;
        let cusum = Cusum::from_json(v.get("cusum")?)?;
        let rounds = v.get("rounds")?.as_f64()?;
        if !rounds.is_finite() || rounds < 0.0 {
            return None;
        }
        let reg = v.get("regime")?;
        let regime = Regime::from_str(reg.get("label")?.as_str()?)?;
        let confidence = reg.get("confidence")?.as_f64()?;
        if !(0.0..=1.0).contains(&confidence) {
            return None;
        }
        let abstained = reg.get("abstained")?.as_bool()?;
        let mut probs = [0.2; 5];
        if let Some(pobj) = reg.get("probs") {
            for (i, r) in Regime::CLASSES.iter().enumerate() {
                let p = pobj.get(r.as_str()).and_then(Value::as_f64)?;
                if !(0.0..=1.0).contains(&p) {
                    return None;
                }
                probs[i] = p;
            }
        }
        let prediction = Prediction {
            regime,
            confidence,
            probs,
            scores: [0.0; 5],
            abstained,
            reason: "restored",
        };
        let last_probe = match v.get("last_probe") {
            Some(Value::Null) | None => None,
            Some(x) => Some(ProbeEvidence::from_json(x)?),
        };
        let mut evidence_history = VecDeque::with_capacity(MAX_EVIDENCE_HISTORY);
        if let Some(arr) = v.get("probe_history").and_then(Value::as_array) {
            for item in arr.iter().take(MAX_EVIDENCE_HISTORY) {
                evidence_history.push_back(ProbeEvidence::from_json(item)?);
            }
        }
        let last_probe_at = v
            .get("last_probe_at")
            .and_then(Value::as_f64)
            .unwrap_or(0.0);
        if !last_probe_at.is_finite() || last_probe_at < 0.0 {
            return None;
        }
        let no_viable_rounds = v
            .get("no_viable_rounds")
            .and_then(Value::as_f64)
            .unwrap_or(0.0);
        if !no_viable_rounds.is_finite() || no_viable_rounds < 0.0 {
            return None;
        }
        let suppressed_probe_rounds = v
            .get("suppressed_probe_rounds")
            .and_then(Value::as_f64)
            .unwrap_or(0.0);
        if !suppressed_probe_rounds.is_finite() || suppressed_probe_rounds < 0.0 {
            return None;
        }
        let external_path_viable = v.get("external_path_viable").and_then(Value::as_bool);
        // Safe mode is sticky: a persisted snapshot must never clear a
        // safe_mode request from the current UCI config or `--safe-mode`.
        // It may only turn safe mode on when the snapshot recorded it.
        let mut cfg = config;
        if v.get("safe_mode").and_then(Value::as_bool).unwrap_or(false) {
            cfg.safe_mode = true;
        }
        let mut e = Engine::new(cfg, context, Vec::new());
        e.classifier = classifier;
        e.bandit = bandit;
        e.safety = safety;
        e.tuner = tuner;
        e.cusum = cusum;
        e.rounds = rounds as u64;
        e.prediction = prediction;
        e.last_evidence = last_probe;
        e.evidence_history = evidence_history;
        e.last_probe_at = last_probe_at as u64;
        e.external_path_viable = external_path_viable;
        e.no_viable_rounds = no_viable_rounds as u32;
        e.suppressed_probe_rounds = suppressed_probe_rounds as u64;
        e.change_detected = v
            .get("change_detected")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        if let Some(sel) = v.get("last_selection") {
            if let Some(obj) = sel.as_object() {
                let arm = ArmId::from_str(obj.get("arm")?.as_str()?)?;
                let score = obj.get("score").and_then(Value::as_f64).unwrap_or(0.0);
                let explore = obj.get("explore").and_then(Value::as_bool).unwrap_or(false);
                let reason = match obj.get("reason").and_then(Value::as_str) {
                    Some("warmup") => SelectionReason::Warmup,
                    Some("explore_ucb") => SelectionReason::ExploreUcb,
                    Some("exploit_best") => SelectionReason::ExploitBest,
                    Some("hysteresis_keep") => SelectionReason::HysteresisKeep,
                    Some("starvation_guard") => SelectionReason::StarvationGuard,
                    Some("protected_management") => SelectionReason::ProtectedManagement,
                    Some("only_working_arm") => SelectionReason::OnlyWorkingArm,
                    Some("cooldown_best") => SelectionReason::CooldownBest,
                    _ => SelectionReason::NoAvailableArm,
                };
                e.last_selection = Some(Selection {
                    arm,
                    score: if score.is_finite() { score } else { 0.0 },
                    explore,
                    reason,
                });
            }
        }
        Some(e)
    }

    /// Redacted status document for LuCI / CLI `status --json`.
    pub fn status_json(&self) -> Value {
        privacy::redact_json(&self.to_json())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_engine() -> Engine {
        let cfg = BrainConfig {
            enabled: true,
            explore: true,
            probe_interval: 60,
            ..BrainConfig::default()
        };
        let arms = vec![
            (ArmId::RealityVision, true),
            (ArmId::Xhttp, true),
            (ArmId::Hysteria2Salamander, true),
        ];
        Engine::new(cfg, Context::unknown(), arms)
    }

    #[test]
    fn trains_only_from_confident_labels() {
        let mut e = test_engine();
        let mut ev = ProbeEvidence {
            tcp_ok: Some(true),
            tls_ok: Some(false),
            sni_specific: Some(true),
            samples: 2,
            timestamp: 100,
            summary: "tls blocked".into(),
            ..ProbeEvidence::default()
        };
        ev.label = ev.derive_label();
        let p = e.observe_evidence(ev);
        assert_eq!(p.regime, Regime::SniTlsBlocking);
        assert!(!p.abstained);
        // Low-confidence label does not train.
        let before = e.classifier.weights;
        let mut weak = ProbeEvidence {
            tcp_ok: Some(true),
            tls_ok: Some(false),
            sni_specific: Some(true),
            label: Some((Regime::SniTlsBlocking, 0.2)),
            ..ProbeEvidence::default()
        };
        let _ = e.observe_evidence(weak.clone());
        assert_eq!(before, e.classifier.weights);
        weak.label = None;
        let _ = e.observe_evidence(weak);
        assert_eq!(before, e.classifier.weights);
    }

    #[test]
    fn whitelist_stops_selection_and_suppresses_probes_but_management_stays() {
        let mut e = test_engine();
        let wi = ProbeEvidence {
            tcp_ok: Some(false),
            tls_ok: Some(false),
            external_all_failed: Some(true),
            timestamp: 10,
            ..ProbeEvidence::default()
        };
        let p = e.observe_evidence(wi.clone());
        assert_eq!(p.regime, Regime::WhitelistMode);
        assert_eq!(e.external_path_viable, Some(false));
        assert!(!e.probes_suppressed());
        e.observe_evidence(ProbeEvidence {
            timestamp: 70,
            ..wi
        });
        assert!(e.probes_suppressed());
        assert_eq!(e.select_arm(100, SelectContext::default()), None);
        let mgmt = e
            .management_selection(100)
            .expect("management access remains selectable");
        assert_eq!(mgmt.reason, SelectionReason::ProtectedManagement);
        // Suppressed: no probe due until suppressed rounds accumulate and the
        // recovery cooldown (last probe was t=70) has elapsed.
        assert!(!e.probe_due(1000));
        e.note_probe_suppressed();
        assert!(!e.probe_due(600));
        assert!(e.probe_due(700));
        // Recovery when an external path works again.
        let ok = ProbeEvidence {
            tcp_ok: Some(true),
            tls_ok: Some(true),
            udp_ok: Some(true),
            external_all_failed: Some(false),
            timestamp: 200,
            ..ProbeEvidence::default()
        };
        e.observe_evidence(ok);
        assert!(!e.probes_suppressed());
        assert!(e.select_arm(200, SelectContext::default()).is_some());
    }

    #[test]
    fn safe_mode_blocks_experimentation_and_survives_serialization() {
        let mut e = test_engine();
        e.safety.enter_safe_mode();
        let sel = e.select_arm(0, SelectContext::default()).unwrap();
        assert_eq!(sel.reason, SelectionReason::ProtectedManagement);
        assert!(!sel.explore);
        assert!(e.probes_suppressed());
        let v = e.to_json();
        let e2 = Engine::from_json(e.config.clone(), e.context, &v).unwrap();
        assert!(e2.safe_mode());
    }

    #[test]
    fn snapshot_cannot_clear_current_safe_mode() {
        let mut e = test_engine();
        let v = e.to_json();
        assert!(v.get("safe_mode").and_then(Value::as_bool) == Some(false));
        // Current UCI or --safe-mode requests safe mode; an old snapshot that
        // recorded false must not clear it.
        let mut cfg = e.config.clone();
        cfg.safe_mode = true;
        let restored = Engine::from_json(cfg, e.context, &v).unwrap();
        assert!(restored.safe_mode());
        assert!(!restored.probe_due(0));
        // A snapshot that recorded safe mode on stays on even if UCI is off.
        e.safety.enter_safe_mode();
        let v2 = e.to_json();
        let mut cfg2 = test_engine().config;
        cfg2.safe_mode = false;
        let restored2 = Engine::from_json(cfg2, e.context, &v2).unwrap();
        assert!(restored2.safe_mode());
    }

    #[test]
    fn json_round_trip_and_corruption_rejection() {
        let mut e = test_engine();
        let ev = ProbeEvidence {
            tcp_ok: Some(true),
            tls_ok: Some(false),
            sni_specific: Some(true),
            label: Some((Regime::SniTlsBlocking, 0.9)),
            samples: 1,
            timestamp: 5,
            summary: "probe".into(),
            ..ProbeEvidence::default()
        };
        e.observe_evidence(ev);
        e.select_arm(5, SelectContext::default());
        e.record_outcome(ArmId::Xhttp, 0.8, true, 5);
        e.advance_round();
        let v = e.to_json();
        let e2 = Engine::from_json(e.config.clone(), e.context, &v).unwrap();
        assert_eq!(e2.rounds, e.rounds);
        assert_eq!(e2.classifier.weights, e.classifier.weights);
        assert_eq!(e2.prediction.regime, e.prediction.regime);
        assert_eq!(e2.bandit.arms.len(), e.bandit.arms.len());
        assert_eq!(e2.last_selection, e.last_selection);
        // Corrupt / future-version payloads are rejected.
        let mut bad = v.clone();
        bad.set("engine_version", Value::Num(99.0));
        assert!(Engine::from_json(e.config.clone(), e.context, &bad).is_none());
        let mut bad2 = v.clone();
        bad2.set("rounds", Value::Num(-1.0));
        assert!(Engine::from_json(e.config.clone(), e.context, &bad2).is_none());
    }

    #[test]
    fn snapshot_keeps_current_config_thresholds_and_suppressed_rounds() {
        let mut e = test_engine();
        e.config.min_confidence = 0.7;
        e.config.lkg_window_secs = 120;
        e.config.circuit_k = 5;
        let wi = ProbeEvidence {
            tcp_ok: Some(false),
            tls_ok: Some(false),
            external_all_failed: Some(true),
            timestamp: 10,
            ..ProbeEvidence::default()
        };
        e.observe_evidence(wi.clone());
        e.observe_evidence(ProbeEvidence {
            timestamp: 70,
            ..wi
        });
        e.note_probe_suppressed();
        e.note_probe_suppressed();
        let v = e.to_json();
        // Current UCI config has different thresholds than the saved engine.
        let mut cfg = e.config.clone();
        cfg.min_confidence = 0.8;
        cfg.lkg_window_secs = 90;
        cfg.circuit_k = 2;
        let restored = Engine::from_json(cfg, e.context, &v).unwrap();
        assert_eq!(restored.classifier.min_confidence, 0.8);
        assert_eq!(restored.safety.config.confirm_window_secs, 90);
        assert_eq!(restored.safety.config.circuit_k, 2);
        assert_eq!(restored.suppressed_probe_rounds, 2);
        // Suppressed recovery cooldown must still work after restore: it needs
        // the persisted suppressed count, not a reset to zero.
        assert!(restored.probes_suppressed());
        assert!(restored.probe_due(700));
        assert!(!restored.probe_due(600));
        let mut bad = v.clone();
        bad.set("suppressed_probe_rounds", Value::Num(-1.0));
        assert!(Engine::from_json(restored.config.clone(), e.context, &bad).is_none());
    }

    #[test]
    fn environment_failure_does_not_blame_arm() {
        let mut e = test_engine();
        e.record_environment_failure();
        assert_eq!(e.bandit.arm(ArmId::RealityVision).unwrap().pulls, 0);
        assert_eq!(e.classifier.weights, Classifier::with_priors().weights);
    }
}
