//! Bounded UDP path probe.
//!
//! It sends a single small datagram to a configured target and records whether
//! the path delivered a response, returned a network error, or timed out.
//! This is a limited signal about UDP reachability, not a full QUIC handshake
//! and not proof of QUIC blocking.

use std::net::UdpSocket;
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct UdpOutcome {
    pub reachable: bool,
    pub responded: bool,
    pub error: bool,
    pub rtt_ms: u64,
}

impl UdpOutcome {
    pub fn label(&self) -> &'static str {
        if self.responded {
            "responded"
        } else if self.error {
            "error"
        } else {
            "timeout"
        }
    }
}

/// Send one bounded datagram (13 bytes) and wait up to `timeout` for a reply.
pub fn probe(target: &str, timeout: Duration) -> UdpOutcome {
    let addrs = match super::resolve(target, timeout.as_millis() as u64) {
        Ok(a) => a,
        Err(_) => {
            return UdpOutcome {
                reachable: false,
                responded: false,
                error: true,
                rtt_ms: 0,
            }
        }
    };
    let bind_addr = if addrs[0].is_ipv6() {
        "[::]:0"
    } else {
        "0.0.0.0:0"
    };
    let socket = match UdpSocket::bind(bind_addr) {
        Ok(s) => s,
        Err(_) => {
            return UdpOutcome {
                reachable: false,
                responded: false,
                error: true,
                rtt_ms: 0,
            }
        }
    };
    let _ = socket.set_read_timeout(Some(timeout));
    let _ = socket.set_write_timeout(Some(timeout));
    let probe_payload = b"zgz-brain-udp";
    let start = Instant::now();
    if socket.send_to(probe_payload, addrs[0]).is_err() {
        return UdpOutcome {
            reachable: false,
            responded: false,
            error: true,
            rtt_ms: start.elapsed().as_millis() as u64,
        };
    }
    let mut buf = [0u8; 1500];
    match socket.recv_from(&mut buf) {
        Ok((_n, _from)) => UdpOutcome {
            reachable: true,
            responded: true,
            error: false,
            rtt_ms: start.elapsed().as_millis() as u64,
        },
        Err(e) => {
            use std::io::ErrorKind::*;
            let error = matches!(
                e.kind(),
                ConnectionRefused | ConnectionReset | HostUnreachable
            );
            // Timeout is ambiguous and must not be treated as an error signal.
            UdpOutcome {
                reachable: !error,
                responded: false,
                error,
                rtt_ms: start.elapsed().as_millis() as u64,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::UdpSocket;
    use std::thread;

    #[test]
    fn responds_when_echo_server_replies() {
        let server = UdpSocket::bind("127.0.0.1:0").unwrap();
        let addr = server.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let mut buf = [0u8; 64];
            let (n, from) = server.recv_from(&mut buf).unwrap();
            let _ = server.send_to(&buf[..n], from);
        });
        let out = probe(&addr.to_string(), Duration::from_millis(500));
        assert!(out.responded);
        assert!(out.reachable);
        handle.join().unwrap();
    }

    #[test]
    fn invalid_target_is_error_not_timeout() {
        let out = probe("bad target", Duration::from_millis(100));
        assert!(out.error);
        assert!(!out.reachable);
    }
}
