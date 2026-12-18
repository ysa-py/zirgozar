//! SNI-specific behaviour: compare the configured target SNI with a benign
//! decoy under the same conditions. A failure of the target with a successful
//! decoy is an indicator, not attribution.

use std::time::Duration;

use super::tls::{self, TlsOutcome};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SniComparison {
    pub target: TlsOutcome,
    pub decoy: TlsOutcome,
    pub target_failed_but_decoy_ok: bool,
}

/// Runs the target-SNI probe (if not already done) and a decoy probe.
pub fn probe_with_decoy(
    target: &str,
    sni: &str,
    decoy_sni: &str,
    timeout: Duration,
) -> SniComparison {
    let target_outcome = tls::probe(target, sni, timeout, 4096);
    let decoy_outcome = tls::probe(target, decoy_sni, timeout, 4096);
    SniComparison {
        target_failed_but_decoy_ok: !target_outcome.is_ok()
            && target_outcome.is_tcp_ok()
            && decoy_outcome.is_ok(),
        target: target_outcome,
        decoy: decoy_outcome,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::thread;

    #[test]
    fn detects_target_sni_failure_with_decoy_success() {
        // Server that answers only when the ClientHello contains the decoy SNI.
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        let handle = thread::spawn(move || {
            for _ in 0..2 {
                let (mut s, _) = l.accept().unwrap();
                let mut buf = [0u8; 512];
                let n = s.read(&mut buf).unwrap_or(0);
                if buf[..n].windows(11).any(|w| w == b"example.com") {
                    let _ = s.write_all(&[0x16, 0x03, 0x03, 0x00, 0x04, 0x02, 0x00, 0x00, 0x00]);
                } else {
                    let _ = s.write_all(&[0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28]);
                }
            }
        });
        let cmp = probe_with_decoy(
            &addr.to_string(),
            "blocked.example",
            "example.com",
            Duration::from_millis(1000),
        );
        assert_eq!(cmp.target, TlsOutcome::Alert);
        assert!(cmp.decoy.is_ok());
        assert!(cmp.target_failed_but_decoy_ok);
        handle.join().unwrap();
    }
}
