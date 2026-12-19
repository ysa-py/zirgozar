//! TCP connect timing probe.

use std::net::TcpStream;
use std::time::{Duration, Instant};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TcpOutcome {
    pub ok: bool,
    pub rtt_ms: u64,
    pub error: Option<String>,
}

impl TcpOutcome {
    pub fn label(&self) -> String {
        match &self.error {
            Some(e) => format!("failed ({})", e),
            None => format!("ok ({} ms)", self.rtt_ms),
        }
    }
}

/// Open a TCP connection to `target` (`host:port`) and close it immediately.
/// Purpose: reachability and connect-time signal. Volume: handshake only.
pub fn probe(target: &str, timeout: Duration) -> TcpOutcome {
    let addrs = match super::resolve(target, timeout.as_millis() as u64) {
        Ok(a) => a,
        Err(e) => {
            return TcpOutcome {
                ok: false,
                rtt_ms: 0,
                error: Some(e),
            }
        }
    };
    let addr = addrs[0];
    let start = Instant::now();
    match TcpStream::connect_timeout(&addr, timeout) {
        Ok(stream) => {
            let _ = stream.set_nodelay(true);
            TcpOutcome {
                ok: true,
                rtt_ms: start.elapsed().as_millis() as u64,
                error: None,
            }
        }
        Err(e) => TcpOutcome {
            ok: false,
            rtt_ms: start.elapsed().as_millis() as u64,
            error: Some(e.kind().to_string()),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    #[test]
    fn connects_to_local_listener_and_fails_fast_on_closed_port() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let out = probe(&addr.to_string(), Duration::from_millis(500));
        assert!(out.ok, "{:?}", out.error);
        // Port 1 on loopback is closed.
        let closed = probe("127.0.0.1:1", Duration::from_millis(500));
        assert!(!closed.ok);
        assert!(probe("../bad:443", Duration::from_millis(100))
            .error
            .is_some());
    }
}
