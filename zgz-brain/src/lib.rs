//! `zgz-brain`: a small, local, auditable adaptive network-strategy engine.
//!
//! It is not a cloud service, not an LLM and not a neural network. It combines:
//! * bounded, low-impact network probes (only against explicitly configured targets),
//! * a bounded online logistic-regime classifier with abstain/unknown output,
//! * a deterministic discounted-UCB strategy selector with safety rails,
//! * a bounded parameter tuner with a Last-Known-Good (LKG) confirmation gate,
//! * compact, checksummed, atomically written persistent snapshots.
//!
//! Everything here is additive and disableable (`brain.enabled=0`). No existing
//! Zirgozar code depends on this crate.

pub mod apply;
pub mod arm;
pub mod bandit;
pub mod change_point;
pub mod classifier;
pub mod compat;
pub mod config;
pub mod context;
pub mod core_adapter;
pub mod daemon;
pub mod doctor;
pub mod engine;
pub mod explain;
pub mod gt_plan;
pub mod json;
pub mod privacy;
pub mod probe;
pub mod regime;
pub mod safety;
pub mod sha256;
pub mod simulator;
pub mod state;
pub mod tuner;

pub const VERSION: &str = env!("CARGO_PKG_VERSION");
