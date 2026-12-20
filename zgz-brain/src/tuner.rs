//! Bounded online parameter tuner for desync/fragmentation presets.
//!
//! Search spaces are fixed, protocol-aware and small. Every step is bounded.
//! A candidate is compared against the best known score for a context, only
//! replaces it when stability improves by `min_improvement`, and is cached as
//! known-good per anonymized context key. Applying a candidate goes through the
//! safety gate: atomic apply, verification, rollback on failure, and a verified
//! rollback.

use std::collections::BTreeMap;

use crate::json::Value;
use crate::safety::{Safety, SafetyError};

pub const DIMENSIONS: usize = 6;
pub const PARAM_NAMES: [&str; DIMENSIONS] = [
    "split_pos",
    "ttl",
    "fake_count",
    "burst_delay_ms",
    "inter_delay_ms",
    "tcp_seg",
];

// Inclusive bounds per dimension (protocol-aware, no arbitrary packet crafting).
pub const LOWER: [i64; DIMENSIONS] = [1, 1, 0, 0, 0, 0];
pub const UPPER: [i64; DIMENSIONS] = [256, 64, 8, 200, 500, 1460];
pub const STEP: [i64; DIMENSIONS] = [4, 2, 1, 10, 25, 32];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DesyncParams(pub [i64; DIMENSIONS]);

impl Default for DesyncParams {
    fn default() -> Self {
        // Conservative starting point: moderate split, low TTL, one fake packet,
        // small delays, TCP segmentation off.
        DesyncParams([32, 8, 1, 10, 25, 0])
    }
}

impl DesyncParams {
    pub fn clamped(mut self) -> Self {
        for i in 0..DIMENSIONS {
            self.0[i] = self.0[i].clamp(LOWER[i], UPPER[i]);
        }
        self
    }

    pub fn in_bounds(&self) -> bool {
        (0..DIMENSIONS).all(|i| self.0[i] >= LOWER[i] && self.0[i] <= UPPER[i])
    }

    pub fn label(&self) -> String {
        let mut s = String::new();
        for (i, (name, value)) in PARAM_NAMES
            .iter()
            .zip(self.0.iter())
            .take(DIMENSIONS)
            .enumerate()
        {
            if i > 0 {
                s.push(',');
            }
            s.push_str(&format!("{name}={value}"));
        }
        s
    }

    pub fn to_json(&self) -> Value {
        let mut o = Value::obj();
        for (name, value) in PARAM_NAMES.iter().zip(self.0.iter()).take(DIMENSIONS) {
            o.set(name, Value::Num(*value as f64));
        }
        o
    }

    pub fn from_json(v: &Value) -> Option<Self> {
        let mut p = [0i64; DIMENSIONS];
        for (i, (name, bounds)) in PARAM_NAMES
            .iter()
            .zip(LOWER.iter().zip(UPPER.iter()))
            .take(DIMENSIONS)
            .enumerate()
        {
            let (lower, upper) = bounds;
            let n = v.get(name)?.as_f64()?;
            if !n.is_finite() || n.fract() != 0.0 {
                return None;
            }
            let val = n as i64;
            if val < *lower || val > *upper {
                return None;
            }
            p[i] = val;
        }
        Some(DesyncParams(p))
    }
}

/// Stability score: mean reward minus a variance penalty. Requires at least
/// `MIN_SAMPLES` finite samples, otherwise `None`.
pub const MIN_SAMPLES: usize = 3;

pub fn stability_score(samples: &[f64]) -> Option<f64> {
    if samples.len() < MIN_SAMPLES {
        return None;
    }
    if samples.iter().any(|x| !x.is_finite()) {
        return None;
    }
    let n = samples.len() as f64;
    let mean = samples.iter().sum::<f64>() / n;
    let var = samples.iter().map(|x| (x - mean).powi(2)).sum::<f64>() / n;
    let score = mean.clamp(0.0, 1.0) - 0.5 * var.sqrt();
    if score.is_finite() {
        Some(score)
    } else {
        None
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct KnownGood {
    pub params: DesyncParams,
    pub score: f64,
    pub updated_at_round: u64,
}

#[derive(Debug, Clone)]
pub struct Tuner {
    pub best: DesyncParams,
    pub best_score: Option<f64>,
    pub evaluations: u64,
    pub min_improvement: f64,
    pub min_rounds_between_changes: u64,
    last_change_round: u64,
    has_changed: bool,
    cursor: usize,
    direction: [i64; DIMENSIONS],
    tried: Vec<DesyncParams>,
    pub known_good: BTreeMap<String, KnownGood>,
}

impl Default for Tuner {
    fn default() -> Self {
        Tuner {
            best: DesyncParams::default(),
            best_score: None,
            evaluations: 0,
            min_improvement: 0.02,
            min_rounds_between_changes: 5,
            last_change_round: 0,
            has_changed: false,
            cursor: 0,
            direction: [1; DIMENSIONS],
            tried: Vec::new(),
            known_good: BTreeMap::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum ApplyOutcome {
    Improved {
        candidate: DesyncParams,
        score: f64,
    },
    Rejected {
        candidate: DesyncParams,
        score: Option<f64>,
    },
    ApplyFailed {
        candidate: DesyncParams,
    },
    RollbackFailed {
        candidate: DesyncParams,
    },
    NotDue,
    SafetyBlocked(SafetyError),
}

impl Tuner {
    pub fn new() -> Self {
        Self::default()
    }

    /// Deterministic bounded hill-climbing step. Returns `None` when rate-limited
    /// or when the bounded search space is exhausted.
    pub fn propose(&mut self, round: u64) -> Option<DesyncParams> {
        if self.has_changed
            && round
                < self
                    .last_change_round
                    .saturating_add(self.min_rounds_between_changes)
        {
            return None;
        }
        let space = (UPPER[0] - LOWER[0]) as usize * DIMENSIONS;
        if self.tried.len() >= space {
            return None;
        }
        for _ in 0..(DIMENSIONS * 4) {
            let dim = self.cursor % DIMENSIONS;
            let mut cand = self.best;
            // Try the current direction first; flip if out of bounds.
            let mut next = cand.0[dim] + self.direction[dim] * STEP[dim];
            if next < LOWER[dim] || next > UPPER[dim] {
                self.direction[dim] = -self.direction[dim];
                next = cand.0[dim] + self.direction[dim] * STEP[dim];
            }
            self.cursor = self.cursor.saturating_add(1);
            cand.0[dim] = next.clamp(LOWER[dim], UPPER[dim]);
            if cand != self.best && !self.tried.contains(&cand) {
                self.tried.push(cand);
                return Some(cand);
            }
        }
        None
    }

    /// Record a measured stability score for a candidate in a context. Replaces
    /// the best only when it improves by at least `min_improvement`.
    pub fn record(
        &mut self,
        candidate: DesyncParams,
        score: f64,
        ctx_key: &str,
        round: u64,
    ) -> bool {
        self.evaluations = self.evaluations.saturating_add(1);
        if !score.is_finite() || !candidate.in_bounds() {
            return false;
        }
        let score = score.clamp(0.0, 1.0);
        // Compare against the best known score for this context. A new context
        // has its own baseline, so a context with a lower best score than
        // another context can still learn its own known-good.
        let baseline = self.known_good.get(ctx_key).map(|kg| kg.score);
        let improved = match baseline {
            None => true,
            Some(b) => score > b + self.min_improvement,
        };
        if improved {
            self.known_good.insert(
                ctx_key.to_string(),
                KnownGood {
                    params: candidate,
                    score,
                    updated_at_round: round,
                },
            );
            let global_improved = match self.best_score {
                None => true,
                Some(b) => score > b + self.min_improvement,
            };
            if global_improved {
                self.best = candidate;
                self.best_score = Some(score);
            }
            self.last_change_round = round;
            self.has_changed = true;
        }
        improved
    }

    pub fn known_good(&self, ctx_key: &str) -> Option<&KnownGood> {
        self.known_good.get(ctx_key)
    }

    /// Gate a candidate through the LKG safety flow:
    /// begin change -> atomic apply -> verify -> confirm (or rollback + verify).
    /// `apply` and `rollback` perform the actual configuration change and return
    /// true when it was applied/rolled back atomically. `verify` returns a
    /// stability score when health confirmed, or `None` to roll back.
    #[allow(clippy::too_many_arguments)]
    pub fn apply_gated<A, V, R>(
        &mut self,
        safety: &mut Safety,
        round: u64,
        now: u64,
        ctx_key: &str,
        mut apply: A,
        mut verify: V,
        mut rollback: R,
    ) -> ApplyOutcome
    where
        A: FnMut(&DesyncParams) -> bool,
        V: FnMut(&DesyncParams) -> Option<f64>,
        R: FnMut(&DesyncParams) -> bool,
    {
        let Some(candidate) = self.propose(round) else {
            return ApplyOutcome::NotDue;
        };
        let id = format!("desync:{}", candidate.label());
        if let Err(e) = safety.begin_change(&id, now) {
            return ApplyOutcome::SafetyBlocked(e);
        }
        if !apply(&candidate) {
            let verified = rollback(&candidate);
            safety.record_rollback(verified, now);
            return ApplyOutcome::ApplyFailed { candidate };
        }
        match verify(&candidate) {
            Some(score) if score.is_finite() && score >= 0.0 => {
                if safety.confirm(now.saturating_add(1)).is_err() {
                    let verified = rollback(&candidate);
                    safety.record_rollback(verified, now);
                    return ApplyOutcome::RollbackFailed { candidate };
                }
                let improved = self.record(candidate, score, ctx_key, round);
                if improved {
                    ApplyOutcome::Improved { candidate, score }
                } else {
                    // Health was fine but the score did not improve: keep the
                    // previous best configuration rather than flapping.
                    let verified = rollback(&candidate);
                    safety.record_rollback(verified, now);
                    ApplyOutcome::Rejected {
                        candidate,
                        score: Some(score),
                    }
                }
            }
            _ => {
                let verified = rollback(&candidate);
                safety.record_rollback(verified, now);
                ApplyOutcome::Rejected {
                    candidate,
                    score: None,
                }
            }
        }
    }

    pub fn to_json(&self) -> Value {
        let mut o = Value::obj();
        o.set("best", self.best.to_json());
        o.set(
            "best_score",
            self.best_score.map(Value::Num).unwrap_or(Value::Null),
        );
        o.set("evaluations", Value::Num(self.evaluations as f64));
        o.set(
            "known_good",
            Value::Obj(
                self.known_good
                    .iter()
                    .map(|(k, kg)| {
                        let mut j = Value::obj();
                        j.set("params", kg.params.to_json());
                        j.set("score", Value::Num(kg.score));
                        j.set("updated_at_round", Value::Num(kg.updated_at_round as f64));
                        (k.clone(), j)
                    })
                    .collect(),
            ),
        );
        o
    }

    pub fn from_json(v: &Value) -> Option<Self> {
        let best = DesyncParams::from_json(v.get("best")?)?;
        let best_score = match v.get("best_score") {
            Some(Value::Null) | None => None,
            Some(x) => {
                let s = x.as_f64()?;
                if !(0.0..=1.0).contains(&s) {
                    return None;
                }
                Some(s)
            }
        };
        let evaluations = v.get("evaluations")?.as_f64()?;
        if !evaluations.is_finite() || evaluations < 0.0 || evaluations.fract() != 0.0 {
            return None;
        }
        let evaluations = evaluations as u64;
        let mut t = Tuner {
            best,
            best_score,
            evaluations,
            ..Tuner::default()
        };
        if let Some(kg) = v.get("known_good").and_then(Value::as_object) {
            for (k, val) in kg {
                let params = DesyncParams::from_json(val.get("params")?)?;
                let score = val.get("score")?.as_f64()?;
                if !(0.0..=1.0).contains(&score) {
                    return None;
                }
                let updated = val
                    .get("updated_at_round")
                    .and_then(Value::as_f64)
                    .unwrap_or(0.0);
                t.known_good.insert(
                    k.clone(),
                    KnownGood {
                        params,
                        score,
                        updated_at_round: updated.max(0.0) as u64,
                    },
                );
            }
        }
        Some(t)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proposals_stay_in_bounds_and_are_unique() {
        let mut t = Tuner::new();
        let mut seen = Vec::new();
        for r in 0..200 {
            if let Some(c) = t.propose(r * 10) {
                assert!(c.in_bounds());
                assert!(!seen.contains(&c));
                seen.push(c);
            }
        }
        assert!(!seen.is_empty());
        assert!(seen.len() <= 64);
    }

    #[test]
    fn rate_limit_and_determinism() {
        let mut a = Tuner::new();
        let mut b = Tuner::new();
        let x = a.propose(0).unwrap();
        let y = b.propose(0).unwrap();
        assert_eq!(x, y);
        let mut s = Safety::new(crate::safety::SafetyConfig {
            min_change_interval_secs: 0,
            ..crate::safety::SafetyConfig::default()
        });
        let mut applied = 0;
        let mut rolled = 0;
        for i in 0..5 {
            let out = a.apply_gated(
                &mut s,
                i * 10,
                i * 1000,
                "ctx",
                |_| {
                    applied += 1;
                    true
                },
                |c| stability_score(&[0.8, 0.8, 0.8, 0.8]).map(|_| 0.8 - c.0[0] as f64 * 0.001),
                |_| {
                    rolled += 1;
                    true
                },
            );
            if let ApplyOutcome::NotDue = out {
                break;
            }
        }
        assert!(applied >= 1);
        let _ = rolled;
    }

    #[test]
    fn improves_only_by_margin_and_caches_known_good() {
        let mut t = Tuner::new();
        let c1 = DesyncParams([8, 8, 1, 10, 25, 0]);
        assert!(t.record(c1, 0.6, "ctx-a", 1));
        let c2 = DesyncParams([12, 8, 1, 10, 25, 0]);
        // Small improvement below margin is ignored.
        assert!(!t.record(c2, 0.61, "ctx-a", 2));
        let c3 = DesyncParams([16, 8, 1, 10, 25, 0]);
        assert!(t.record(c3, 0.75, "ctx-b", 3));
        assert_eq!(t.best, c3);
        assert_eq!(t.known_good("ctx-a").unwrap().params, c1);
        assert_eq!(t.known_good("ctx-b").unwrap().params, c3);
        assert!(t.known_good("missing").is_none());
        assert!(!t.record(DesyncParams([0, 0, 0, 0, 0, 0]), 0.99, "ctx", 4));
    }

    #[test]
    fn known_good_is_tracked_per_context() {
        let mut t = Tuner::new();
        let a = DesyncParams([8, 8, 1, 10, 25, 0]);
        let b = DesyncParams([16, 8, 1, 10, 25, 0]);
        assert!(t.record(a, 0.9, "ctx-a", 1));
        // A lower score in a different context is still that context's best.
        assert!(t.record(b, 0.7, "ctx-b", 2));
        assert_eq!(t.known_good("ctx-b").unwrap().params, b);
        assert_eq!(t.best, a);
        assert_eq!(t.best_score, Some(0.9));
        // Within ctx-b, a change below the margin is still rejected.
        let c = DesyncParams([20, 8, 1, 10, 25, 0]);
        assert!(!t.record(c, 0.71, "ctx-b", 3));
    }

    #[test]
    fn stability_score_requires_samples_and_rejects_nan() {
        assert!(stability_score(&[]).is_none());
        assert!(stability_score(&[0.5, 0.5]).is_none());
        assert!(stability_score(&[0.5, 0.5, f64::NAN]).is_none());
        let stable = stability_score(&[0.8, 0.8, 0.8]).unwrap();
        let noisy = stability_score(&[0.1, 0.9, 0.5]).unwrap();
        assert!(stable > noisy);
    }

    #[test]
    fn failed_apply_rolls_back_and_verifies() {
        let mut t = Tuner::new();
        let mut s = Safety::new(crate::safety::SafetyConfig {
            min_change_interval_secs: 0,
            ..crate::safety::SafetyConfig::default()
        });
        let mut rollback_called = false;
        let out = t.apply_gated(
            &mut s,
            0,
            0,
            "ctx",
            |_| false,
            |_| Some(0.9),
            |_| {
                rollback_called = true;
                true
            },
        );
        assert!(matches!(out, ApplyOutcome::ApplyFailed { .. }));
        assert!(rollback_called);
        assert_eq!(s.rollback_count, 1);
        assert_eq!(s.last_rollback_verified, Some(true));
        assert!(!s.safe_mode);
    }

    #[test]
    fn unverified_rollback_enters_safe_mode_and_blocks_tuning() {
        let mut t = Tuner::new();
        let mut s = Safety::new(crate::safety::SafetyConfig {
            min_change_interval_secs: 0,
            ..crate::safety::SafetyConfig::default()
        });
        let out = t.apply_gated(&mut s, 0, 0, "ctx", |_| true, |_| None, |_| false);
        assert!(matches!(out, ApplyOutcome::Rejected { .. }));
        assert!(s.safe_mode);
        let out2 = t.apply_gated(&mut s, 100, 1000, "ctx", |_| true, |_| Some(0.9), |_| true);
        assert!(matches!(
            out2,
            ApplyOutcome::SafetyBlocked(SafetyError::SafeMode)
        ));
    }

    #[test]
    fn json_round_trip() {
        let mut t = Tuner::new();
        t.record(DesyncParams([20, 10, 2, 20, 30, 64]), 0.7, "ctx", 4);
        let v = t.to_json();
        let t2 = Tuner::from_json(&v).unwrap();
        assert_eq!(t2.best, t.best);
        assert_eq!(t2.best_score, t.best_score);
        assert!(t2.known_good("ctx").is_some());
        let bad = crate::json::parse(r#"{"best":{"split_pos":9999,"ttl":1,"fake_count":0,"burst_delay_ms":0,"inter_delay_ms":0,"tcp_seg":0},"evaluations":0}"#).unwrap();
        assert!(Tuner::from_json(&bad).is_none());
        let bad_eval = crate::json::parse(r#"{"best":{"split_pos":8,"ttl":8,"fake_count":1,"burst_delay_ms":10,"inter_delay_ms":25,"tcp_seg":0},"best_score":null,"evaluations":-1}"#).unwrap();
        assert!(Tuner::from_json(&bad_eval).is_none());
    }
}
