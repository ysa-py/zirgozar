//! Conservative TCP RST / spoofed-packet indicators.
//!
//! A reset during the TLS handshake after a successful TCP connect is recorded
//! as an indicator with low-to-medium confidence. It is never attributed to a
//! specific middlebox or censor.

use std::time::Duration;

use super::tcp;
use super::tls::{self, TlsOutcome};

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RstIndicator {
    pub tcp_ok: bool,
    pub rst_seen: bool,
    pub post_connect_immediate_reset: bool,
    /// Conservative confidence in `[0, 1]`.
    pub confidence: f64,
}

/// Run TCP connect + TLS ClientHello and derive a conservative RST indicator.
pub fn probe(target: &str, sni: &str, timeout: Duration) -> RstIndicator {
    let tcp_out = tcp::probe(target, timeout);
    if !tcp_out.ok {
        return RstIndicator {
            tcp_ok: false,
            rst_seen: false,
            post_connect_immediate_reset: false,
            confidence: 0.0,
        };
    }
    let tls_out = tls::probe(target, sni, timeout, 4096);
    let reset = tls_out == TlsOutcome::Reset;
    let fast_reset = reset && tcp_out.rtt_ms < 200;
    RstIndicator {
        tcp_ok: true,
        rst_seen: reset,
        post_connect_immediate_reset: fast_reset,
        confidence: if reset { 0.6 } else { 0.3 },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn failed_tcp_has_zero_confidence() {
        let r = probe("127.0.0.1:1", "example.com", Duration::from_millis(200));
        assert!(!r.tcp_ok);
        assert!(!r.rst_seen);
        assert_eq!(r.confidence, 0.0);
    }
}
