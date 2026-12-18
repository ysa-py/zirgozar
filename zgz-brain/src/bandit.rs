//! Deterministic discounted-UCB strategy selector with explicit safety rails:
//! warm-up, hysteresis, cooldowns, circuit breakers, starvation protection,
//! management-route protection and last-working-arm protection.
//!
//! The selector contains no random source. Given the same input trace it makes
//! the same decisions.

use crate::arm::ArmId;
use crate::json::Value;

#[derive(Debug, Clone)]
pub struct BanditConfig {
    /// Discount factor in (0, 1]. Lower values forget old outcomes faster.
    pub gamma: f64,
    /// UCB exploration width.
    pub alpha: f64,
    /// Minimum pulls before a reward mean is trusted.
    pub min_pulls: u64,
    /// Rounds an arm is rested after a failure.
    pub cooldown_rounds: u64,
    /// Consecutive failures that open an arm's circuit.
    pub circuit_k: u32,
    /// Rounds an open circuit lasts before a half-open trial.
    pub circuit_cooldown_rounds: u64,
    /// Score margin required to switch away from the last selected arm.
    pub hysteresis: f64,
    /// Maximum rounds without a pull before the arm is forced for one round.
    pub max_starve_rounds: u64,
    /// Global exploration switch (UCI `brain.explore`). Default off.
    pub explore: bool,
    /// Minimum success-rate proxy for an arm to be considered "working".
    pub working_threshold: f64,
}

impl Default for BanditConfig {
    fn default() -> Self {
        BanditConfig {
            gamma: 0.95,
            alpha: 0.25,
            min_pulls: 2,
            cooldown_rounds: 2,
            circuit_k: 3,
            circuit_cooldown_rounds: 8,
            hysteresis: 0.05,
            max_starve_rounds: 40,
            explore: false,
            working_threshold: 0.5,
        }
    }
}

impl BanditConfig {
    pub fn sanitized(mut self) -> Self {
        if !self.gamma.is_finite() {
            self.gamma = 0.95;
        }
        self.gamma = self.gamma.clamp(0.5, 1.0);
        if !self.alpha.is_finite() {
            self.alpha = 0.5;
        }
        self.alpha = self.alpha.clamp(0.0, 2.0);
        self.min_pulls = self.min_pulls.max(1);
        self.circuit_k = self.circuit_k.max(1);
        self.hysteresis = if self.hysteresis.is_finite() {
            self.hysteresis.clamp(0.0, 0.5)
        } else {
            0.05
        };
        self.max_starve_rounds = self.max_starve_rounds.max(1);
        self.working_threshold = if self.working_threshold.is_finite() {
            self.working_threshold.clamp(0.0, 1.0)
        } else {
            0.5
        };
        self
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct ArmState {
    pub id: ArmId,
    pub available: bool,
    pub pulls: u64,
    pub rewards: f64,
    pub weight: f64,
    pub consecutive_failures: u32,
    pub cooldown_until: u64,
    pub circuit_open_until: u64,
    pub last_pull_round: u64,
    pub successes: u64,
    pub failures: u64,
}

impl ArmState {
    pub fn new(id: ArmId, available: bool) -> Self {
        ArmState {
            id,
            available,
            pulls: 0,
            rewards: 0.0,
            weight: 0.0,
            consecutive_failures: 0,
            cooldown_until: 0,
            circuit_open_until: 0,
            last_pull_round: 0,
            successes: 0,
            failures: 0,
        }
    }

    /// Discounted mean reward. `0.0` before any pull.
    pub fn mean(&self) -> f64 {
        if self.weight <= 1e-9 {
            0.0
        } else {
            (self.rewards / self.weight).clamp(0.0, 1.0)
        }
    }

    pub fn empirical_success(&self) -> f64 {
        let total = self.successes + self.failures;
        if total == 0 {
            0.0
        } else {
            self.successes as f64 / total as f64
        }
    }

    pub fn circuit_open(&self, now: u64) -> bool {
        self.circuit_open_until > now
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SelectionReason {
    Warmup,
    ExploreUcb,
    ExploitBest,
    HysteresisKeep,
    StarvationGuard,
    ProtectedManagement,
    OnlyWorkingArm,
    CooldownBest,
    NoAvailableArm,
}

impl SelectionReason {
    pub fn as_str(self) -> &'static str {
        match self {
            SelectionReason::Warmup => "warmup",
            SelectionReason::ExploreUcb => "explore_ucb",
            SelectionReason::ExploitBest => "exploit_best",
            SelectionReason::HysteresisKeep => "hysteresis_keep",
            SelectionReason::StarvationGuard => "starvation_guard",
            SelectionReason::ProtectedManagement => "protected_management",
            SelectionReason::OnlyWorkingArm => "only_working_arm",
            SelectionReason::CooldownBest => "cooldown_best",
            SelectionReason::NoAvailableArm => "no_available_arm",
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Selection {
    pub arm: ArmId,
    pub score: f64,
    pub explore: bool,
    pub reason: SelectionReason,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct SelectContext {
    /// True while the router's management path (LAN/LuCI/SSH) depends on the
    /// current strategy. Exploration is completely disabled in this state.
    pub protected_management: bool,
    /// True only when the operator has validated an independent fallback path.
    pub fallback_validated: bool,
}

#[derive(Debug, Clone)]
pub struct Bandit {
    pub config: BanditConfig,
    pub arms: Vec<ArmState>,
    pub round: u64,
    pub last_selected: Option<ArmId>,
    pub last_working: Option<ArmId>,
    /// Set when a change point was detected. Clears after one exploration round.
    pub regime_changed: bool,
}

impl Bandit {
    pub fn new(config: BanditConfig, arms: impl IntoIterator<Item = (ArmId, bool)>) -> Self {
        let config = config.sanitized();
        let mut states: Vec<ArmState> = arms
            .into_iter()
            .map(|(id, available)| ArmState::new(id, available))
            .collect();
        states.sort_by_key(|a| a.id);
        Bandit {
            config,
            arms: states,
            round: 0,
            last_selected: None,
            last_working: None,
            regime_changed: false,
        }
    }

    pub fn with_default_arms(config: BanditConfig) -> Self {
        Bandit::new(
            config,
            ArmId::ALL.iter().copied().map(|a| (a, !a.needs_core())),
        )
    }

    pub fn arm(&self, id: ArmId) -> Option<&ArmState> {
        self.arms.iter().find(|a| a.id == id)
    }

    pub fn arm_mut(&mut self, id: ArmId) -> Option<&mut ArmState> {
        self.arms.iter_mut().find(|a| a.id == id)
    }

    pub fn set_available(&mut self, id: ArmId, available: bool) {
        if let Some(a) = self.arm_mut(id) {
            a.available = available;
        }
    }

    pub fn notify_regime_change(&mut self) {
        self.regime_changed = true;
    }

    /// Number of arms that currently count as a known working path. An arm needs
    /// the configured minimum sample count before it counts.
    pub fn working_arm_count(&self) -> usize {
        let min_pulls = self.config.min_pulls;
        self.arms
            .iter()
            .filter(|a| {
                a.available
                    && a.pulls >= min_pulls
                    && a.empirical_success() >= self.config.working_threshold
            })
            .count()
    }

    fn eligible(&self, a: &ArmState, now: u64) -> bool {
        a.available && !a.circuit_open(now)
    }

    fn ucb_score(&self, a: &ArmState, total_weight: f64) -> f64 {
        if a.pulls == 0 || a.weight <= 1e-9 {
            return f64::INFINITY;
        }
        let bonus = self.config.alpha * (total_weight.max(1.0).ln() / a.weight).sqrt();
        a.mean() + bonus
    }

    /// Select an arm for the next round. Deterministic.
    pub fn select(&mut self, now: u64, ctx: SelectContext) -> Option<Selection> {
        let _ = &mut self.round;
        // Drop circuits whose cooldown elapsed; half-open trial is allowed once.
        let circuit_k = self.config.circuit_k;
        for a in &mut self.arms {
            if a.circuit_open_until != 0 && a.circuit_open_until <= now {
                a.circuit_open_until = 0;
                a.consecutive_failures = circuit_k.saturating_sub(1);
            }
        }
        let eligible: Vec<ArmId> = self
            .arms
            .iter()
            .filter(|a| self.eligible(a, now))
            .map(|a| a.id)
            .collect();
        if eligible.is_empty() {
            return None;
        }

        // 1. Never explore while the management path is protected.
        if ctx.protected_management {
            let arm = self
                .last_working
                .filter(|id| eligible.contains(id))
                .or_else(|| self.last_selected.filter(|id| eligible.contains(id)))
                .unwrap_or(eligible[0]);
            return Some(Selection {
                arm,
                score: self.arm(arm).map(ArmState::mean).unwrap_or(0.0),
                explore: false,
                reason: SelectionReason::ProtectedManagement,
            });
        }

        // 2. Deterministic warm-up: least-pulled available arm in fixed order.
        // It runs before the only-working-arm protection so a single lucky
        // first probe can never lock all other arms out forever.
        let min_pulls = self.config.min_pulls;
        let untried: Vec<&ArmState> = eligible
            .iter()
            .filter_map(|id| self.arm(*id))
            .filter(|a| a.pulls < min_pulls)
            .collect();
        if !untried.is_empty() {
            let min = untried.iter().map(|a| a.pulls).min().unwrap_or(0);
            let pick = untried
                .iter()
                .filter(|a| a.pulls == min)
                .min_by_key(|a| a.id)
                .map(|a| a.id)
                .unwrap_or(eligible[0]);
            return Some(Selection {
                arm: pick,
                score: self.arm(pick).map(ArmState::mean).unwrap_or(0.0),
                explore: false,
                reason: SelectionReason::Warmup,
            });
        }

        // 3. Do not leave the only known working arm without a validated fallback.
        let working_count = self.working_arm_count();
        if let Some(last) = self.last_working {
            if working_count == 1
                && eligible.contains(&last)
                && !ctx.fallback_validated
                && self.arm(last).map(|a| a.pulls).unwrap_or(0) > 0
            {
                return Some(Selection {
                    arm: last,
                    score: self.arm(last).map(ArmState::mean).unwrap_or(0.0),
                    explore: false,
                    reason: SelectionReason::OnlyWorkingArm,
                });
            }
        }

        let total_weight: f64 = eligible
            .iter()
            .filter_map(|id| self.arm(*id))
            .map(|a| a.weight)
            .sum();

        // 4. Arms in cooldown are rested unless every candidate is resting.
        let ready: Vec<ArmId> = eligible
            .iter()
            .copied()
            .filter(|id| {
                self.arm(*id)
                    .map(|a| now >= a.cooldown_until)
                    .unwrap_or(false)
            })
            .collect();
        let all_resting = ready.is_empty();
        let pool: Vec<ArmId> = if all_resting { eligible.clone() } else { ready };

        // 5. Panel scores.
        let explore = self.config.explore;
        let score_of = |id: ArmId| -> f64 {
            let a = self.arm(id).expect("eligible arm exists");
            if explore {
                self.ucb_score(a, total_weight)
            } else {
                a.mean()
            }
        };

        // 6. Starvation guard (only while exploration is enabled).
        if explore {
            let starving = pool
                .iter()
                .copied()
                .filter(|id| {
                    self.arm(*id)
                        .map(|a| self.round.saturating_sub(a.last_pull_round))
                        .unwrap_or(0)
                        > self.config.max_starve_rounds
                })
                .min_by_key(|id| self.arm(*id).map(|a| a.last_pull_round).unwrap_or(0));
            if let Some(id) = starving {
                return Some(Selection {
                    arm: id,
                    score: score_of(id),
                    explore: true,
                    reason: SelectionReason::StarvationGuard,
                });
            }
        }

        // 7. Pick the best-scoring candidate (ties broken by fixed arm order).
        let mut best: Option<(ArmId, f64)> = None;
        for id in &pool {
            let s = score_of(*id);
            let s = if s.is_finite() { s } else { 0.0 };
            match best {
                None => best = Some((*id, s)),
                Some((bid, bs)) => {
                    if s > bs + 1e-12 || ((s - bs).abs() <= 1e-12 && *id < bid) {
                        best = Some((*id, s));
                    }
                }
            }
        }
        let (best_id, best_score) = best?;

        // 8. Hysteresis: keep the last selected arm unless clearly worse.
        if let Some(last) = self.last_selected {
            if pool.contains(&last) && last != best_id {
                let last_score = score_of(last);
                let last_score = if last_score.is_finite() {
                    last_score
                } else {
                    0.0
                };
                if best_score - last_score < self.config.hysteresis {
                    return Some(Selection {
                        arm: last,
                        score: last_score,
                        explore: false,
                        reason: SelectionReason::HysteresisKeep,
                    });
                }
            }
        }

        let reason = if all_resting {
            SelectionReason::CooldownBest
        } else if explore && !self.arms.iter().any(|a| a.circuit_open_until != 0) {
            SelectionReason::ExploreUcb
        } else {
            SelectionReason::ExploitBest
        };
        Some(Selection {
            arm: best_id,
            score: best_score,
            explore,
            reason,
        })
    }

    /// Record the measured outcome of an arm. `reward` must be in `[0, 1]`;
    /// non-finite values are rejected (the call is a no-op) to keep state clean.
    /// `success` drives failure counters and `last_working`.
    pub fn update(&mut self, arm: ArmId, reward: f64, success: bool, _now: u64) -> bool {
        if !reward.is_finite() {
            return false;
        }
        let r = reward.clamp(0.0, 1.0);
        let cfg_gamma = self.config.gamma;
        let cooldown = self.config.cooldown_rounds;
        let circuit_k = self.config.circuit_k;
        let circuit_cd = self.config.circuit_cooldown_rounds;
        let working_threshold = self.config.working_threshold;
        let round = self.round;
        let Some(a) = self.arm_mut(arm) else {
            return false;
        };
        a.pulls += 1;
        a.rewards = cfg_gamma * a.rewards + r;
        a.weight = cfg_gamma * a.weight + 1.0;
        a.last_pull_round = round;
        if success {
            a.successes += 1;
            a.consecutive_failures = 0;
        } else {
            a.failures += 1;
            a.consecutive_failures = a.consecutive_failures.saturating_add(1);
            a.cooldown_until = round.saturating_add(cooldown);
            if a.consecutive_failures >= circuit_k {
                a.circuit_open_until = round.saturating_add(circuit_cd);
                a.consecutive_failures = 0;
            }
        }
        let empirical = a.empirical_success();
        self.last_selected = Some(arm);
        if success {
            self.last_working = Some(arm);
        } else if self.last_working == Some(arm) && empirical < working_threshold {
            self.last_working = None;
        }
        true
    }

    /// Advance the decision clock. Call once per selection/evaluation round.
    pub fn advance_round(&mut self) {
        self.round = self.round.saturating_add(1);
    }

    pub fn reset(&mut self) {
        for a in &mut self.arms {
            *a = ArmState::new(a.id, a.available);
        }
        self.round = 0;
        self.last_selected = None;
        self.last_working = None;
        self.regime_changed = false;
    }

    pub fn to_json(&self) -> Value {
        let mut o = Value::obj();
        o.set("round", Value::Num(self.round as f64));
        o.set(
            "last_selected",
            self.last_selected
                .map(|a| Value::Str(a.as_str().to_string()))
                .unwrap_or(Value::Null),
        );
        o.set(
            "last_working",
            self.last_working
                .map(|a| Value::Str(a.as_str().to_string()))
                .unwrap_or(Value::Null),
        );
        o.set(
            "arms",
            Value::Arr(
                self.arms
                    .iter()
                    .map(|a| {
                        let mut j = Value::obj();
                        j.set("arm", Value::Str(a.id.as_str().to_string()));
                        j.set("available", Value::Bool(a.available));
                        j.set("pulls", Value::Num(a.pulls as f64));
                        j.set("mean", Value::Num(a.mean()));
                        j.set("successes", Value::Num(a.successes as f64));
                        j.set("failures", Value::Num(a.failures as f64));
                        j.set("cooldown_until", Value::Num(a.cooldown_until as f64));
                        j.set(
                            "consecutive_failures",
                            Value::Num(a.consecutive_failures as f64),
                        );
                        j.set(
                            "circuit_open_until",
                            Value::Num(a.circuit_open_until as f64),
                        );
                        j.set("last_pull_round", Value::Num(a.last_pull_round as f64));
                        j
                    })
                    .collect(),
            ),
        );
        o
    }

    pub fn from_json(config: BanditConfig, v: &Value) -> Option<Self> {
        let arms_json = v.get("arms")?.as_array()?;
        let mut arms = Vec::new();
        for a in arms_json {
            let id = ArmId::from_str(a.get("arm")?.as_str()?)?;
            let pulls = a.get("pulls")?.as_f64()?;
            let mean = a.get("mean")?.as_f64()?;
            let available = a.get("available")?.as_bool()?;
            let successes = a.get("successes").and_then(Value::as_f64).unwrap_or(0.0);
            let failures = a.get("failures").and_then(Value::as_f64).unwrap_or(0.0);
            let cooldown_until = a
                .get("cooldown_until")
                .and_then(Value::as_f64)
                .unwrap_or(0.0);
            let circuit_open_until = a
                .get("circuit_open_until")
                .and_then(Value::as_f64)
                .unwrap_or(0.0);
            let last_pull_round = a
                .get("last_pull_round")
                .and_then(Value::as_f64)
                .unwrap_or(0.0);
            // Added later; an older snapshot without it starts at zero.
            let consecutive_failures = a
                .get("consecutive_failures")
                .and_then(Value::as_f64)
                .unwrap_or(0.0);
            if !pulls.is_finite()
                || pulls < 0.0
                || !mean.is_finite()
                || !(0.0..=1.0).contains(&mean)
                || cooldown_until < 0.0
                || circuit_open_until < 0.0
                || last_pull_round < 0.0
                || !consecutive_failures.is_finite()
                || consecutive_failures < 0.0
            {
                return None;
            }
            let mut st = ArmState::new(id, available);
            st.pulls = pulls as u64;
            // Approximate the discounted state from the persisted mean.
            st.weight = pulls;
            st.rewards = mean * st.weight;
            st.successes = successes.max(0.0) as u64;
            st.failures = failures.max(0.0) as u64;
            st.cooldown_until = cooldown_until as u64;
            st.consecutive_failures = consecutive_failures as u32;
            st.circuit_open_until = circuit_open_until as u64;
            st.last_pull_round = last_pull_round as u64;
            arms.push(st);
        }
        if arms.is_empty() {
            return None;
        }
        let round = v.get("round").and_then(Value::as_f64).unwrap_or(0.0);
        if !round.is_finite() || round < 0.0 {
            return None;
        }
        let mut b = Bandit {
            config: config.sanitized(),
            arms,
            round: round as u64,
            last_selected: v
                .get("last_selected")
                .and_then(Value::as_str)
                .and_then(ArmId::from_str),
            last_working: v
                .get("last_working")
                .and_then(Value::as_str)
                .and_then(ArmId::from_str),
            regime_changed: false,
        };
        b.arms.sort_by_key(|a| a.id);
        Some(b)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg(explore: bool) -> BanditConfig {
        BanditConfig {
            explore,
            alpha: 0.3,
            min_pulls: 2,
            ..BanditConfig::default()
        }
    }

    fn arms() -> Vec<(ArmId, bool)> {
        vec![
            (ArmId::RealityVision, true),
            (ArmId::Xhttp, true),
            (ArmId::Hysteria2Salamander, true),
        ]
    }

    #[test]
    fn warmup_is_deterministic_round_robin() {
        let mut b = Bandit::new(cfg(true), arms());
        let order: Vec<ArmId> = (0..6)
            .map(|_| {
                let s = b.select(0, SelectContext::default()).unwrap();
                b.advance_round();
                b.update(s.arm, 0.5, true, 0);
                s.arm
            })
            .collect();
        assert_eq!(
            order,
            vec![
                ArmId::RealityVision,
                ArmId::Xhttp,
                ArmId::Hysteria2Salamander,
                ArmId::RealityVision,
                ArmId::Xhttp,
                ArmId::Hysteria2Salamander
            ]
        );
        // Same input trace gives the same decisions.
        let mut b2 = Bandit::new(cfg(true), arms());
        let order2: Vec<ArmId> = (0..6)
            .map(|_| {
                let s = b2.select(0, SelectContext::default()).unwrap();
                b2.advance_round();
                b2.update(s.arm, 0.5, true, 0);
                s.arm
            })
            .collect();
        assert_eq!(order, order2);
    }

    #[test]
    fn exploitation_does_not_explore_when_disabled() {
        let mut b = Bandit::new(cfg(false), arms());
        for i in 0..6 {
            let _ = b.select(0, SelectContext::default());
            b.advance_round();
            let arm = ArmId::ALL[i % 3];
            b.update(arm, if i % 3 == 1 { 0.9 } else { 0.1 }, i % 3 == 1, 0);
        }
        let s = b.select(100, SelectContext::default()).unwrap();
        assert!(!s.explore);
        assert_eq!(s.arm, ArmId::Xhttp);
    }

    #[test]
    fn protected_management_never_explores_or_switches() {
        let mut b = Bandit::new(cfg(true), arms());
        for _ in 0..6 {
            let s = b.select(0, SelectContext::default()).unwrap();
            let arm = s.arm;
            b.update(
                arm,
                if arm == ArmId::RealityVision {
                    0.1
                } else {
                    0.9
                },
                arm != ArmId::RealityVision,
                0,
            );
            b.advance_round();
        }
        // Make RealityVision the last working arm.
        b.last_working = Some(ArmId::RealityVision);
        let s = b
            .select(
                10,
                SelectContext {
                    protected_management: true,
                    fallback_validated: true,
                },
            )
            .unwrap();
        assert_eq!(s.arm, ArmId::RealityVision);
        assert!(!s.explore);
        assert_eq!(s.reason, SelectionReason::ProtectedManagement);
    }

    #[test]
    fn only_working_arm_is_kept_without_validated_fallback() {
        let mut b = Bandit::new(cfg(true), arms());
        // Warm all arms with failures so only Hysteria is a working path.
        for id in [ArmId::RealityVision, ArmId::Xhttp] {
            for _ in 0..2 {
                b.update(id, 0.0, false, 0);
            }
        }
        for _ in 0..5 {
            b.update(ArmId::Hysteria2Salamander, 1.0, true, 0);
        }
        b.advance_round();
        b.last_working = Some(ArmId::Hysteria2Salamander);
        assert_eq!(b.working_arm_count(), 1);
        let s = b.select(100, SelectContext::default()).unwrap();
        assert_eq!(s.arm, ArmId::Hysteria2Salamander);
        assert_eq!(s.reason, SelectionReason::OnlyWorkingArm);
        // With a validated fallback the selector may try other arms again.
        let s2 = b
            .select(
                100,
                SelectContext {
                    protected_management: false,
                    fallback_validated: true,
                },
            )
            .unwrap();
        assert_ne!(s2.reason, SelectionReason::OnlyWorkingArm);
    }

    #[test]
    fn discount_forgets_old_failures() {
        let mut b = Bandit::new(cfg(false), arms());
        for i in 0..20 {
            b.update(ArmId::RealityVision, 0.0, false, i);
        }
        let bad = b.arm(ArmId::RealityVision).unwrap().mean();
        for i in 20..40 {
            b.update(ArmId::RealityVision, 1.0, true, i);
        }
        let good = b.arm(ArmId::RealityVision).unwrap().mean();
        // With gamma=0.95 the discounted mean after 20 successes approaches 1
        // from below: 1 - 0.95^20 ~= 0.642.
        assert!(bad < 0.05);
        assert!(
            good > 0.6 && good > bad + 0.5,
            "discount should forget old failures: bad={bad}, good={good}"
        );
    }

    #[test]
    fn non_finite_reward_is_ignored() {
        let mut b = Bandit::new(cfg(true), arms());
        assert!(!b.update(ArmId::RealityVision, f64::NAN, true, 0));
        assert_eq!(b.arm(ArmId::RealityVision).unwrap().pulls, 0);
        assert_eq!(b.arm(ArmId::RealityVision).unwrap().mean(), 0.0);
    }

    #[test]
    fn circuit_breaker_opens_and_recovers() {
        let mut b = Bandit::new(cfg(false), arms());
        for i in 0..3 {
            b.update(ArmId::RealityVision, 0.0, false, i);
        }
        let a = b.arm(ArmId::RealityVision).unwrap();
        assert!(a.circuit_open(2));
        b.advance_round();
        b.advance_round();
        let s = b.select(3, SelectContext::default()).unwrap();
        assert_ne!(s.arm, ArmId::RealityVision);
        // After cooldown the arm becomes eligible again (half-open).
        b.advance_round();
        b.advance_round();
        b.advance_round();
        let s2 = b.select(100, SelectContext::default()).unwrap();
        // Other arms are still untried, so deterministic warm-up picks the next
        // available arm instead of the freshly recovered one.
        assert_eq!(s2.arm, ArmId::Xhttp);
        assert_eq!(s2.reason, SelectionReason::Warmup);
        // Once all arms are warm, the recovered arm is eligible again.
        b.update(ArmId::Xhttp, 0.5, true, 0);
        b.update(ArmId::Hysteria2Salamander, 0.5, true, 0);
        assert!(!b.arm(ArmId::RealityVision).unwrap().circuit_open(101));
        assert!(b.select(101, SelectContext::default()).is_some());
    }

    #[test]
    fn starvation_guard_pulls_neglected_arm() {
        let mut b = Bandit::new(
            BanditConfig {
                explore: true,
                min_pulls: 1,
                max_starve_rounds: 5,
                ..BanditConfig::default()
            },
            arms(),
        );
        // Warm everything once.
        for i in 0..3 {
            let _ = b.select(0, SelectContext::default());
            b.advance_round();
            b.update(ArmId::ALL[i], 0.5, true, 0);
        }
        // Reward RealityVision heavily, leave others untouched.
        for _ in 0..12 {
            b.advance_round();
            b.update(ArmId::RealityVision, 1.0, true, 0);
        }
        let starved = b.arm(ArmId::Xhttp).unwrap().last_pull_round;
        assert!(b.round - starved > 5);
        let s = b.select(0, SelectContext::default()).unwrap();
        assert_eq!(s.reason, SelectionReason::StarvationGuard);
        assert_eq!(s.arm, ArmId::Xhttp);
    }

    #[test]
    fn json_round_trip() {
        let mut b = Bandit::new(cfg(true), arms());
        for _ in 0..4 {
            let s = b.select(0, SelectContext::default()).unwrap();
            b.advance_round();
            b.update(s.arm, 0.4, true, 0);
        }
        // A failed outcome must keep its circuit-breaker streak across restore.
        b.update(ArmId::Xhttp, 0.0, false, 0);
        let streak = b.arm(ArmId::Xhttp).unwrap().consecutive_failures;
        assert!(streak >= 1);
        let v = b.to_json();
        let b2 = Bandit::from_json(cfg(true), &v).unwrap();
        assert_eq!(b2.round, b.round);
        assert_eq!(b2.arms.len(), b.arms.len());
        assert_eq!(b2.arms[0].pulls, b.arms[0].pulls);
        assert_eq!(b2.arm(ArmId::Xhttp).unwrap().consecutive_failures, streak);
        // An older snapshot without the field still loads with a zero streak.
        let mut old = Value::obj();
        let mut old_arms = Vec::new();
        for arm in v.get("arms").unwrap().as_array().unwrap() {
            let mut clean = Value::obj();
            for (k, val) in arm.as_object().unwrap() {
                if k != "consecutive_failures" {
                    clean.set(k, val.clone());
                }
            }
            old_arms.push(clean);
        }
        old.set("arms", Value::Arr(old_arms));
        assert!(Bandit::from_json(cfg(true), &old).is_some());
        let bad = crate::json::parse(r#"{"arms":[{"arm":"reality_vision","pulls":-1,"mean":0.5,"available":true}],"round":0}"#).unwrap();
        assert!(Bandit::from_json(cfg(true), &bad).is_none());
    }
}
