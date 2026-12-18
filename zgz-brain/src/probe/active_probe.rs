//! Active-probing / IP-reputation indicators.
//!
//! Heuristic only: a successful TCP connect that is immediately reset after the
//! ClientHello, especially together with a reset indicator, is an indicator
//! that the path is being actively reset. It is not proof of active probing.
//! Never generates extra connections beyond the configured probe targets.

/// Combine measured signals into a conservative indicator.
pub fn indicator(rst_indicator: Option<bool>, tls_ok: Option<bool>) -> bool {
    matches!(
        (rst_indicator, tls_ok),
        (Some(true), Some(false)) | (Some(true), None)
    )
}

pub fn confidence(rst_indicator: Option<bool>, tls_ok: Option<bool>) -> f64 {
    match (rst_indicator, tls_ok) {
        (Some(true), Some(false)) => 0.65,
        (Some(true), _) => 0.5,
        _ => 0.0,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn indicator_requires_reset_signal() {
        assert!(!indicator(Some(false), Some(false)));
        assert!(!indicator(None, Some(false)));
        assert!(indicator(Some(true), Some(false)));
        assert!(indicator(Some(true), None));
        assert_eq!(confidence(Some(true), Some(false)), 0.65);
        assert_eq!(confidence(None, None), 0.0);
    }
}
