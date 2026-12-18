//! Human-readable explanation of the current state and the last action.
//! Secrets and private identifiers are never included.

use crate::engine::Engine;

pub fn explain(engine: &Engine) -> String {
    let mut out = String::new();
    out.push_str("zgz-brain explanation\n");
    out.push_str(&format!("  context: {}\n", engine.context.display_safe()));
    let p = &engine.prediction;
    out.push_str(&format!(
        "  regime: {} (confidence {:.2}{})\n",
        p.regime,
        p.confidence,
        if p.abstained { ", abstained" } else { "" }
    ));
    out.push_str(&format!("  regime_reason: {}\n", p.reason));
    out.push_str(&format!(
        "  safe_mode: {}  explore: {}  probes_suppressed: {}\n",
        engine.safe_mode(),
        engine.config.explore,
        engine.probes_suppressed()
    ));
    match engine.external_path_viable {
        Some(true) => out.push_str("  external_path: viable\n"),
        Some(false) => {
            out.push_str("  external_path: NOT viable (all tested external paths failed)\n")
        }
        None => out.push_str("  external_path: unknown (not measured)\n"),
    }
    if engine.bandit.working_arm_count() == 0 && engine.rounds > 0 {
        out.push_str("  viable_arms: none confirmed yet\n");
    }
    out.push_str("  candidate arms:\n");
    let mut arms: Vec<_> = engine.bandit.arms.iter().collect();
    arms.sort_by(|a, b| {
        b.mean()
            .partial_cmp(&a.mean())
            .unwrap_or(std::cmp::Ordering::Equal)
    });
    for a in arms {
        out.push_str(&format!(
            "    {:<22} mean={:.3} pulls={} health={} attempts={}+/{}− cooldown_until={} circuit={}\n",
            a.id.as_str(),
            a.mean(),
            a.pulls,
            if a.available { "available" } else { "unavailable" },
            a.successes,
            a.failures,
            a.cooldown_until,
            if a.circuit_open_until > engine.bandit.round { "open" } else { "closed" }
        ));
    }
    if let Some(sel) = &engine.last_selection {
        out.push_str(&format!(
            "  last_action: selected {} (score {:.3}, explore={}, reason={})\n",
            sel.arm.as_str(),
            sel.score,
            sel.explore,
            sel.reason.as_str()
        ));
    } else {
        out.push_str("  last_action: none yet\n");
    }
    if let Some(ev) = &engine.last_evidence {
        out.push_str(&format!(
            "  last_probe: t={} samples={} summary={}\n",
            ev.timestamp,
            ev.samples,
            crate::privacy::redact_line(&ev.summary)
        ));
    } else {
        out.push_str("  last_probe: none\n");
    }
    let s = &engine.safety;
    out.push_str(&format!(
        "  lkg: state={} pending={} rollbacks={} consecutive_failures={} circuit_until={} window={}s\n",
        s.state.as_str(),
        s.pending.is_some(),
        s.rollback_count,
        s.consecutive_failures,
        s.circuit_open_until,
        s.config.confirm_window_secs
    ));
    out.push_str(&format!(
        "  tuner: best=[{}] evaluations={}\n",
        engine.tuner.best.label(),
        engine.tuner.evaluations
    ));
    out.push_str(&format!(
        "  change_point: {}  rounds={}\n",
        if engine.change_detected {
            "detected"
        } else {
            "none"
        },
        engine.rounds
    ));
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::arm::ArmId;
    use crate::config::BrainConfig;
    use crate::context::Context;

    #[test]
    fn explain_contains_required_sections_and_no_secrets() {
        let e = Engine::new(
            BrainConfig::default(),
            Context::new(Some(12345), crate::context::AccessType::Fixed, 3),
            vec![(ArmId::RealityVision, true)],
        );
        let text = explain(&e);
        for needle in [
            "context:",
            "regime:",
            "candidate arms:",
            "last_action:",
            "last_probe:",
            "lkg:",
            "tuner:",
            "change_point:",
        ] {
            assert!(text.contains(needle), "missing {needle}\n{text}");
        }
        assert!(!text.contains("12345"));
    }
}
