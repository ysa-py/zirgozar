//! Last-Known-Good (LKG) confirmation gate, circuit breaker and global safe mode.
//!
//! Flow for any adaptive change:
//! 1. `begin_change(candidate, now)` records the pending change with a deadline
//!    of `now + confirm_window_secs` (180 s by default).
//! 2. The caller applies the change atomically and verifies health.
//! 3. If health is confirmed before the deadline: `confirm(now)`.
//! 4. If the deadline passes without confirmation: `due_rollback(now)` is true.
//!    The caller rolls back, then reports `record_rollback(verified, now)`.
//! 5. `K` consecutive failed confirmations open the circuit breaker for a
//!    cooldown. A failed rollback verification enters safe mode.

use crate::json::Value;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LkgState {
    Idle,
    PendingConfirm,
    Committed,
    RolledBack,
    RollbackFailed,
    SafeMode,
}

impl LkgState {
    pub fn as_str(self) -> &'static str {
        match self {
            LkgState::Idle => "idle",
            LkgState::PendingConfirm => "pending_confirm",
            LkgState::Committed => "committed",
            LkgState::RolledBack => "rolled_back",
            LkgState::RollbackFailed => "rollback_failed",
            LkgState::SafeMode => "safe_mode",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SafetyError {
    SafeMode,
    CircuitOpen,
    ChangePending,
    NoPendingChange,
    AlreadyExpired,
    InvalidConfig,
}

impl std::fmt::Display for SafetyError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            SafetyError::SafeMode => f.write_str("safe mode is active"),
            SafetyError::CircuitOpen => f.write_str("circuit breaker is open"),
            SafetyError::ChangePending => f.write_str("another change is awaiting confirmation"),
            SafetyError::NoPendingChange => f.write_str("no pending change"),
            SafetyError::AlreadyExpired => {
                f.write_str("confirmation window expired before confirmation")
            }
            SafetyError::InvalidConfig => f.write_str("invalid safety configuration"),
        }
    }
}

impl std::error::Error for SafetyError {}

#[derive(Debug, Clone)]
pub struct SafetyConfig {
    /// Health-confirmation window. Default 180 s.
    pub confirm_window_secs: u64,
    /// Consecutive failed confirmations before the circuit opens.
    pub circuit_k: u32,
    /// How long the circuit stays open.
    pub circuit_cooldown_secs: u64,
    /// Minimum time between successive change attempts.
    pub min_change_interval_secs: u64,
}

impl Default for SafetyConfig {
    fn default() -> Self {
        SafetyConfig {
            confirm_window_secs: 180,
            circuit_k: 3,
            circuit_cooldown_secs: 900,
            min_change_interval_secs: 300,
        }
    }
}

impl SafetyConfig {
    pub fn sanitized(mut self) -> Self {
        self.confirm_window_secs = self.confirm_window_secs.clamp(1, 3600);
        self.circuit_k = self.circuit_k.clamp(1, 100);
        self.circuit_cooldown_secs = self.circuit_cooldown_secs.clamp(1, 86_400);
        self.min_change_interval_secs = self.min_change_interval_secs.min(86_400);
        self
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PendingChange {
    pub candidate_id: String,
    pub applied_at: u64,
    pub deadline: u64,
}

#[derive(Debug, Clone)]
pub struct Safety {
    pub config: SafetyConfig,
    pub state: LkgState,
    pub pending: Option<PendingChange>,
    pub consecutive_failures: u32,
    pub circuit_open_until: u64,
    pub safe_mode: bool,
    pub rollback_count: u32,
    pub last_rollback_verified: Option<bool>,
    pub last_commit_id: Option<String>,
    pub last_change_at: Option<u64>,
}

impl Default for Safety {
    fn default() -> Self {
        Self::new(SafetyConfig::default())
    }
}

impl Safety {
    pub fn new(config: SafetyConfig) -> Self {
        Safety {
            config: config.sanitized(),
            state: LkgState::Idle,
            pending: None,
            consecutive_failures: 0,
            circuit_open_until: 0,
            safe_mode: false,
            rollback_count: 0,
            last_rollback_verified: None,
            last_commit_id: None,
            last_change_at: None,
        }
    }

    pub fn circuit_open(&self, now: u64) -> bool {
        self.circuit_open_until > now
    }

    /// Start a change. Fails while safe mode or the circuit breaker is active,
    /// while another change is pending, or inside the minimum change interval.
    pub fn begin_change(&mut self, candidate_id: &str, now: u64) -> Result<(), SafetyError> {
        if self.safe_mode {
            return Err(SafetyError::SafeMode);
        }
        if self.circuit_open(now) {
            return Err(SafetyError::CircuitOpen);
        }
        if self.circuit_open_until != 0 && self.circuit_open_until <= now {
            self.circuit_open_until = 0;
        }
        if self.pending.is_some() {
            return Err(SafetyError::ChangePending);
        }
        if let Some(last) = self.last_change_at {
            if now >= last && now - last < self.config.min_change_interval_secs {
                return Err(SafetyError::ChangePending);
            }
        }
        self.pending = Some(PendingChange {
            candidate_id: candidate_id.to_string(),
            applied_at: now,
            deadline: now.saturating_add(self.config.confirm_window_secs),
        });
        self.state = LkgState::PendingConfirm;
        self.last_change_at = Some(now);
        Ok(())
    }

    /// Confirm that the pending change is healthy. Only valid inside the window.
    pub fn confirm(&mut self, now: u64) -> Result<(), SafetyError> {
        let pending = self.pending.as_ref().ok_or(SafetyError::NoPendingChange)?;
        if now > pending.deadline {
            return Err(SafetyError::AlreadyExpired);
        }
        let id = pending.candidate_id.clone();
        self.pending = None;
        self.consecutive_failures = 0;
        self.state = LkgState::Committed;
        self.last_commit_id = Some(id);
        Ok(())
    }

    /// True once the confirmation window elapsed without confirmation.
    pub fn due_rollback(&self, now: u64) -> bool {
        match &self.pending {
            Some(p) => now >= p.deadline,
            None => false,
        }
    }

    /// Report the result of the rollback and verify it. `verified=true` means a
    /// post-rollback health check passed. An unverified rollback enters safe mode.
    pub fn record_rollback(&mut self, verified: bool, now: u64) {
        self.pending = None;
        self.rollback_count = self.rollback_count.saturating_add(1);
        self.last_rollback_verified = Some(verified);
        self.consecutive_failures = self.consecutive_failures.saturating_add(1);
        if !verified {
            self.state = LkgState::RollbackFailed;
            self.enter_safe_mode();
            return;
        }
        self.state = LkgState::RolledBack;
        if self.consecutive_failures >= self.config.circuit_k {
            self.circuit_open_until = now.saturating_add(self.config.circuit_cooldown_secs);
            self.consecutive_failures = 0;
        }
    }

    /// Enter global safe mode. Stops adaptive experimentation and returns to a
    /// known safe configuration; persistent configuration and local management
    /// are never destroyed.
    pub fn enter_safe_mode(&mut self) {
        self.safe_mode = true;
        self.pending = None;
        // Keep the distinct `RollbackFailed` state visible after an unverified
        // rollback, so status/explain does not hide the failure behind SafeMode.
        if self.state != LkgState::RollbackFailed {
            self.state = LkgState::SafeMode;
        }
    }

    pub fn exit_safe_mode(&mut self) {
        self.safe_mode = false;
        if self.state == LkgState::SafeMode || self.state == LkgState::RollbackFailed {
            self.state = LkgState::Idle;
        }
        self.pending = None;
        self.consecutive_failures = 0;
        self.circuit_open_until = 0;
    }

    pub fn to_json(&self) -> Value {
        let mut o = Value::obj();
        o.set("state", Value::Str(self.state.as_str().to_string()));
        o.set("safe_mode", Value::Bool(self.safe_mode));
        o.set(
            "confirm_window_secs",
            Value::Num(self.config.confirm_window_secs as f64),
        );
        o.set(
            "consecutive_failures",
            Value::Num(self.consecutive_failures as f64),
        );
        o.set(
            "circuit_open_until",
            Value::Num(self.circuit_open_until as f64),
        );
        o.set("rollback_count", Value::Num(self.rollback_count as f64));
        o.set(
            "last_rollback_verified",
            match self.last_rollback_verified {
                Some(b) => Value::Bool(b),
                None => Value::Null,
            },
        );
        o.set(
            "last_commit_id",
            self.last_commit_id
                .as_ref()
                .map(|s| Value::Str(s.clone()))
                .unwrap_or(Value::Null),
        );
        o.set(
            "last_change_at",
            match self.last_change_at {
                Some(t) => Value::Num(t as f64),
                None => Value::Null,
            },
        );
        o.set(
            "pending",
            match &self.pending {
                Some(p) => {
                    let mut pj = Value::obj();
                    pj.set("candidate_id", Value::Str(p.candidate_id.clone()));
                    pj.set("applied_at", Value::Num(p.applied_at as f64));
                    pj.set("deadline", Value::Num(p.deadline as f64));
                    pj
                }
                None => Value::Null,
            },
        );
        o
    }

    pub fn from_json(v: &Value) -> Option<Self> {
        let state = match v.get("state")?.as_str()? {
            "idle" => LkgState::Idle,
            "pending_confirm" => LkgState::PendingConfirm,
            "committed" => LkgState::Committed,
            "rolled_back" => LkgState::RolledBack,
            "rollback_failed" => LkgState::RollbackFailed,
            "safe_mode" => LkgState::SafeMode,
            _ => return None,
        };
        let safe_mode = v.get("safe_mode")?.as_bool()?;
        let window = v.get("confirm_window_secs")?.as_f64()?;
        if !window.is_finite() || !(1.0..=3600.0).contains(&window) {
            return None;
        }
        let consecutive = v.get("consecutive_failures")?.as_f64()?;
        let circuit_until = v.get("circuit_open_until")?.as_f64()?;
        let rollbacks = v.get("rollback_count")?.as_f64()?;
        if !consecutive.is_finite()
            || consecutive < 0.0
            || !circuit_until.is_finite()
            || circuit_until < 0.0
            || !rollbacks.is_finite()
            || rollbacks < 0.0
        {
            return None;
        }
        let cfg = SafetyConfig {
            confirm_window_secs: window as u64,
            ..SafetyConfig::default()
        };
        let mut s = Safety::new(cfg);
        s.state = state;
        // A failed rollback must never load without safe mode active.
        s.safe_mode = safe_mode || matches!(state, LkgState::SafeMode | LkgState::RollbackFailed);
        s.consecutive_failures = consecutive as u32;
        s.circuit_open_until = circuit_until as u64;
        s.rollback_count = rollbacks as u32;
        s.last_rollback_verified = v.get("last_rollback_verified").and_then(Value::as_bool);
        s.last_commit_id = v
            .get("last_commit_id")
            .and_then(Value::as_str)
            .map(str::to_string);
        // `last_change_at` was added later; an older snapshot without it
        // stays valid and simply has no rate-limit timestamp.
        s.last_change_at = match v.get("last_change_at") {
            None | Some(Value::Null) => None,
            Some(x) => {
                let t = x.as_f64()?;
                if !t.is_finite() || t < 0.0 {
                    return None;
                }
                Some(t as u64)
            }
        };
        if let Some(p) = v.get("pending") {
            if let Some(obj) = p.as_object() {
                let candidate_id = obj.get("candidate_id")?.as_str()?.to_string();
                let applied_at = obj.get("applied_at")?.as_f64()?;
                let deadline = obj.get("deadline")?.as_f64()?;
                if applied_at < 0.0 || deadline < applied_at {
                    return None;
                }
                s.pending = Some(PendingChange {
                    candidate_id,
                    applied_at: applied_at as u64,
                    deadline: deadline as u64,
                });
            }
        }
        Some(s)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn confirm_within_window_commits() {
        let mut s = Safety::default();
        s.begin_change("tune-1", 1000).unwrap();
        assert_eq!(s.state, LkgState::PendingConfirm);
        assert!(!s.due_rollback(1179));
        s.confirm(1100).unwrap();
        assert_eq!(s.state, LkgState::Committed);
        assert_eq!(s.last_commit_id.as_deref(), Some("tune-1"));
        assert!(!s.due_rollback(5000));
    }

    #[test]
    fn default_window_is_180_seconds() {
        let mut s = Safety::default();
        assert_eq!(s.config.confirm_window_secs, 180);
        s.begin_change("c", 100).unwrap();
        assert!(!s.due_rollback(279));
        assert!(s.due_rollback(280));
        assert_eq!(s.confirm(281), Err(SafetyError::AlreadyExpired));
    }

    #[test]
    fn rollback_verification_and_circuit_breaker() {
        let mut s = Safety::new(SafetyConfig {
            confirm_window_secs: 180,
            circuit_k: 3,
            circuit_cooldown_secs: 600,
            min_change_interval_secs: 0,
        });
        for i in 0..3 {
            let t = i * 1000;
            s.begin_change("bad", t).unwrap();
            assert!(s.due_rollback(t + 180));
            s.record_rollback(true, t + 181);
            assert_eq!(s.state, LkgState::RolledBack);
            assert_eq!(s.last_rollback_verified, Some(true));
        }
        assert_eq!(s.rollback_count, 3);
        // Third rollback happened at 2181; cooldown is 600 s.
        assert!(s.circuit_open(2200));
        assert_eq!(s.begin_change("x", 2200), Err(SafetyError::CircuitOpen));
        // After cooldown the circuit closes.
        assert!(!s.circuit_open(2782));
        assert!(s.begin_change("x", 2800).is_ok());
    }

    #[test]
    fn failed_rollback_verification_enters_safe_mode() {
        let mut s = Safety::default();
        s.begin_change("bad", 0).unwrap();
        s.record_rollback(false, 200);
        assert!(s.safe_mode);
        assert_eq!(s.state, LkgState::RollbackFailed);
        assert_eq!(s.begin_change("next", 1000), Err(SafetyError::SafeMode));
        s.exit_safe_mode();
        assert!(!s.safe_mode);
        assert!(s.begin_change("next", 1000).is_ok());
    }

    #[test]
    fn safe_mode_stops_changes_but_keeps_state_serializable() {
        let mut s = Safety::default();
        s.enter_safe_mode();
        assert_eq!(s.begin_change("c", 0), Err(SafetyError::SafeMode));
        let v = s.to_json();
        let s2 = Safety::from_json(&v).unwrap();
        assert!(s2.safe_mode);
        assert_eq!(s2.state, LkgState::SafeMode);
        assert!(Safety::from_json(&crate::json::parse(r#"{"state":"bogus"}"#).unwrap()).is_none());
    }

    #[test]
    fn rollback_failed_snapshot_always_implies_safe_mode() {
        let v = crate::json::parse(
            r#"{"state":"rollback_failed","safe_mode":false,"confirm_window_secs":180,"consecutive_failures":1,"circuit_open_until":0,"rollback_count":1,"last_rollback_verified":false,"last_commit_id":null,"pending":null}"#,
        )
        .unwrap();
        let mut s = Safety::from_json(&v).unwrap();
        assert_eq!(s.state, LkgState::RollbackFailed);
        assert!(s.safe_mode);
        assert_eq!(s.begin_change("next", 1000), Err(SafetyError::SafeMode));
    }

    #[test]
    fn rate_limit_between_changes() {
        let mut s = Safety::new(SafetyConfig {
            min_change_interval_secs: 300,
            ..SafetyConfig::default()
        });
        s.begin_change("a", 100).unwrap();
        s.confirm(110).unwrap();
        assert_eq!(s.begin_change("b", 200), Err(SafetyError::ChangePending));
        assert!(s.begin_change("b", 400).is_ok());
    }

    #[test]
    fn change_rate_limit_and_failure_state_survive_snapshot_round_trip() {
        let mut s = Safety::new(SafetyConfig {
            min_change_interval_secs: 300,
            ..SafetyConfig::default()
        });
        s.begin_change("a", 1000).unwrap();
        s.confirm(1010).unwrap();
        let v = s.to_json();
        let mut s2 = Safety::from_json(&v).unwrap();
        assert_eq!(s2.last_change_at, Some(1000));
        // Restored state must still rate-limit a new change after a restart.
        assert_eq!(s2.begin_change("b", 1100), Err(SafetyError::ChangePending));
        assert!(s2.begin_change("b", 1300).is_ok());
        // A negative persisted timestamp rejects the snapshot.
        let mut bad = v.clone();
        bad.set("last_change_at", Value::Num(-5.0));
        assert!(Safety::from_json(&bad).is_none());
        // An older snapshot without the field still loads.
        let mut old = Value::obj();
        if let Some(map) = v.as_object() {
            for (k, val) in map {
                if k != "last_change_at" {
                    old.set(k, val.clone());
                }
            }
        }
        assert!(old.get("last_change_at").is_none());
        assert!(Safety::from_json(&old).is_some());
    }
}
