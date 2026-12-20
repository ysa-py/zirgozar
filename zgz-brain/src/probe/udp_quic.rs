//! Bounded UDP path probe and QUIC version-negotiation probe.
//!
//! `probe` sends a single small datagram to a configured target and records
//! whether the path delivered a response, returned a network error, or timed
//! out. A timeout is ambiguous and is reported as "not measured" by the caller.
//!
//! `probe_quic` sends one 1200-byte QUIC long-header packet with a reserved
//! (unsupported) version to the configured UDP endpoint. RFC 9000 requires a
//! QUIC server to answer with a Version Negotiation packet that lists the
//! versions it supports. That response proves the UDP path reaches a QUIC
//! endpoint without doing a full TLS/QUIC handshake and without any crypto.

use std::net::{SocketAddr, UdpSocket};
use std::time::{Duration, Instant};

use super::now_unix;

/// A reserved/greased QUIC version that no current server implements, which
/// makes Version Negotiation the expected answer.
pub const QUIC_GREASE_VERSION: u32 = 0x0a0a_0a0a;
/// Minimum QUIC long-header Initial/VN datagram size (RFC 9000 anti-amplification).
pub const QUIC_MIN_DATAGRAM: usize = 1200;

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

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QuicOutcome {
    /// A valid QUIC Version Negotiation response arrived.
    pub vn_responded: bool,
    /// Versions advertised by the server (bounded to 16 entries).
    pub versions: Vec<u32>,
    pub error: bool,
    pub rtt_ms: u64,
}

impl QuicOutcome {
    pub fn label(&self) -> &'static str {
        if self.vn_responded {
            "version-negotiation"
        } else if self.error {
            "error"
        } else {
            "no-response"
        }
    }
}

/// Build a QUIC long-header packet with an arbitrary version, an 8-byte DCID
/// and no SCID, zero-padded to 1200 bytes.
pub fn build_vn_probe(version: u32, dcid: &[u8]) -> Vec<u8> {
    let dcid = &dcid[..dcid.len().min(20)];
    let mut p = Vec::with_capacity(QUIC_MIN_DATAGRAM);
    p.push(0xC0); // long header form + fixed bit
    p.extend_from_slice(&version.to_be_bytes());
    p.push(dcid.len() as u8);
    p.extend_from_slice(dcid);
    p.push(0); // SCID length 0
    p.resize(QUIC_MIN_DATAGRAM, 0);
    p
}

/// Parse a QUIC Version Negotiation packet. Returns `None` when the packet is
/// not a well-formed VN response with at least one version.
// Portable across the CI-pinned Rust 1.85 and newer local clippy versions.
#[allow(clippy::all)]
pub fn parse_vn_response(packet: &[u8]) -> Option<Vec<u32>> {
    if packet.len() < 7 {
        return None;
    }
    if packet[0] & 0x80 == 0 {
        return None;
    }
    // Version 0 identifies Version Negotiation.
    if u32::from_be_bytes([packet[1], packet[2], packet[3], packet[4]]) != 0 {
        return None;
    }
    let dcid_len = packet[5] as usize;
    let mut pos = 6 + dcid_len;
    if pos >= packet.len() {
        return None;
    }
    let scid_len = packet[pos] as usize;
    pos += 1 + scid_len;
    if pos > packet.len() {
        return None;
    }
    let rest = &packet[pos..];
    if rest.is_empty() || rest.len() % 4 != 0 {
        return None;
    }
    let mut versions = Vec::new();
    for chunk in rest.chunks_exact(4).take(16) {
        versions.push(u32::from_be_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
    }
    if versions.is_empty() {
        return None;
    }
    Some(versions)
}

fn deterministic_dcid() -> [u8; 8] {
    let t = now_unix().rotate_left(17) ^ ((std::process::id() as u64) << 32);
    t.to_be_bytes()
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
    loop {
        let remaining = timeout.saturating_sub(start.elapsed());
        if remaining.is_zero() {
            return UdpOutcome {
                reachable: false,
                responded: false,
                error: false,
                rtt_ms: start.elapsed().as_millis() as u64,
            };
        }
        let _ = socket.set_read_timeout(Some(remaining));
        match socket.recv_from(&mut buf) {
            Ok((_n, from)) => {
                // Ignore a reply from any other source: a spoofed datagram
                // must never be recorded as the target answering.
                if from != addrs[0] {
                    continue;
                }
                return UdpOutcome {
                    reachable: true,
                    responded: true,
                    error: false,
                    rtt_ms: start.elapsed().as_millis() as u64,
                };
            }
            Err(e) => {
                use std::io::ErrorKind::*;
                let error = matches!(
                    e.kind(),
                    ConnectionRefused | ConnectionReset | HostUnreachable
                );
                // Timeout is ambiguous: it is neither reachable nor a hard error.
                return UdpOutcome {
                    reachable: false,
                    responded: false,
                    error,
                    rtt_ms: start.elapsed().as_millis() as u64,
                };
            }
        }
    }
}

/// Send one 1200-byte QUIC long-header packet with a greased version and
/// parse a Version Negotiation response from the same target address.
pub fn probe_quic(target: &str, timeout: Duration) -> QuicOutcome {
    let addrs = match super::resolve(target, timeout.as_millis() as u64) {
        Ok(a) => a,
        Err(_) => {
            return QuicOutcome {
                vn_responded: false,
                versions: Vec::new(),
                error: true,
                rtt_ms: 0,
            }
        }
    };
    let addr: SocketAddr = addrs[0];
    let bind_addr = if addr.is_ipv6() {
        "[::]:0"
    } else {
        "0.0.0.0:0"
    };
    let socket = match UdpSocket::bind(bind_addr) {
        Ok(s) => s,
        Err(_) => {
            return QuicOutcome {
                vn_responded: false,
                versions: Vec::new(),
                error: true,
                rtt_ms: 0,
            }
        }
    };
    let _ = socket.set_read_timeout(Some(timeout));
    let _ = socket.set_write_timeout(Some(timeout));
    let packet = build_vn_probe(QUIC_GREASE_VERSION, &deterministic_dcid());
    let start = Instant::now();
    if socket.send_to(&packet, addr).is_err() {
        return QuicOutcome {
            vn_responded: false,
            versions: Vec::new(),
            error: true,
            rtt_ms: start.elapsed().as_millis() as u64,
        };
    }
    let mut buf = [0u8; 2048];
    loop {
        let remaining = timeout.saturating_sub(start.elapsed());
        if remaining.is_zero() {
            return QuicOutcome {
                vn_responded: false,
                versions: Vec::new(),
                error: false,
                rtt_ms: start.elapsed().as_millis() as u64,
            };
        }
        let _ = socket.set_read_timeout(Some(remaining));
        match socket.recv_from(&mut buf) {
            Ok((n, from)) => {
                let rtt = start.elapsed().as_millis() as u64;
                // Ignore packets from another source or that are not a valid
                // Version Negotiation response; keep waiting until the
                // deadline for the real answer.
                if from != addr {
                    continue;
                }
                if let Some(versions) = parse_vn_response(&buf[..n]) {
                    return QuicOutcome {
                        vn_responded: true,
                        versions,
                        error: false,
                        rtt_ms: rtt,
                    };
                }
            }
            Err(e) => {
                use std::io::ErrorKind::*;
                let error = matches!(
                    e.kind(),
                    ConnectionRefused | ConnectionReset | HostUnreachable
                );
                return QuicOutcome {
                    vn_responded: false,
                    versions: Vec::new(),
                    error,
                    rtt_ms: start.elapsed().as_millis() as u64,
                };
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

    #[test]
    fn silent_target_timeout_is_not_reachable() {
        let server = UdpSocket::bind("127.0.0.1:0").unwrap();
        let addr = server.local_addr().unwrap();
        let out = probe(&addr.to_string(), Duration::from_millis(150));
        assert!(!out.responded);
        assert!(!out.error);
        assert!(!out.reachable);
        assert_eq!(out.label(), "timeout");
        let _ = server;
    }

    #[test]
    fn builds_and_parses_quic_version_negotiation() {
        let p = build_vn_probe(QUIC_GREASE_VERSION, &[1, 2, 3, 4, 5, 6, 7, 8]);
        assert_eq!(p.len(), QUIC_MIN_DATAGRAM);
        assert_eq!(p[0], 0xC0);
        assert_eq!(&p[1..5], &QUIC_GREASE_VERSION.to_be_bytes());
        assert_eq!(p[5], 8);
        // Crafted VN response: version 0, DCID len 2, SCID len 0, two versions.
        let mut vn = vec![0x80, 0, 0, 0, 0, 2, 0xAA, 0xBB, 0];
        vn.extend_from_slice(&1u32.to_be_bytes());
        vn.extend_from_slice(&0x6b33_43cfu32.to_be_bytes());
        assert_eq!(parse_vn_response(&vn), Some(vec![1, 0x6b33_43cf]));
        assert_eq!(parse_vn_response(&p), None);
        assert_eq!(parse_vn_response(&[0x80, 0, 0, 0, 0]), None);
        // A response with no versions is rejected.
        let mut empty = vec![0x80, 0, 0, 0, 0, 0, 0];
        assert_eq!(parse_vn_response(&empty), None);
        empty.extend_from_slice(&[0, 0, 0, 0]);
        assert_eq!(parse_vn_response(&empty), Some(vec![0]));
    }

    #[test]
    fn udp_probe_ignores_spoofed_source() {
        // A datagram from a different source must not count as reachable.
        let server = UdpSocket::bind("127.0.0.1:0").unwrap();
        let addr = server.local_addr().unwrap();
        let spoof = UdpSocket::bind("127.0.0.1:0").unwrap();
        let handle = thread::spawn(move || {
            let mut buf = [0u8; 64];
            let (_n, from) = server.recv_from(&mut buf).unwrap();
            let _ = spoof.send_to(b"spoof", from);
            thread::sleep(Duration::from_millis(250));
        });
        let out = probe(&addr.to_string(), Duration::from_millis(120));
        assert!(!out.responded);
        assert!(!out.reachable);
        assert!(!out.error);
        handle.join().unwrap();

        // The real answer after the spoofed one is still accepted.
        let server = UdpSocket::bind("127.0.0.1:0").unwrap();
        let addr = server.local_addr().unwrap();
        let spoof = UdpSocket::bind("127.0.0.1:0").unwrap();
        let handle = thread::spawn(move || {
            let mut buf = [0u8; 64];
            let (_n, from) = server.recv_from(&mut buf).unwrap();
            let _ = spoof.send_to(b"spoof", from);
            thread::sleep(Duration::from_millis(30));
            let _ = server.send_to(b"real", from);
        });
        let out = probe(&addr.to_string(), Duration::from_millis(500));
        assert!(out.responded, "{out:?}");
        assert!(out.reachable, "{out:?}");
        handle.join().unwrap();
    }

    #[test]
    fn quic_probe_skips_spoofed_and_non_vn_packets() {
        let server = UdpSocket::bind("127.0.0.1:0").unwrap();
        let addr = server.local_addr().unwrap();
        let spoof = UdpSocket::bind("127.0.0.1:0").unwrap();
        let handle = thread::spawn(move || {
            let mut buf = [0u8; 2048];
            let (_n, from) = server.recv_from(&mut buf).unwrap();
            // Spoofed VN-shaped packet from the wrong source.
            let mut spoofed = vec![0x80, 0, 0, 0, 0, 0, 0];
            spoofed.extend_from_slice(&1u32.to_be_bytes());
            let _ = spoof.send_to(&spoofed, from);
            // Garbage from the real server.
            let _ = server.send_to(b"not-quic", from);
            thread::sleep(Duration::from_millis(20));
            let mut vn = vec![0x80, 0, 0, 0, 0, 2, 0xAA, 0xBB, 0];
            vn.extend_from_slice(&1u32.to_be_bytes());
            let _ = server.send_to(&vn, from);
        });
        let out = probe_quic(&addr.to_string(), Duration::from_millis(500));
        assert!(out.vn_responded, "{out:?}");
        assert_eq!(out.versions, vec![1]);
        handle.join().unwrap();
    }

    #[test]
    fn quic_probe_reads_version_negotiation_from_local_server() {
        let server = UdpSocket::bind("127.0.0.1:0").unwrap();
        let addr = server.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let mut buf = [0u8; 2048];
            let (n, from) = server.recv_from(&mut buf).unwrap();
            assert_eq!(n, QUIC_MIN_DATAGRAM);
            assert_eq!(
                u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]),
                QUIC_GREASE_VERSION
            );
            let mut vn = vec![0x80, 0, 0, 0, 0, 2, 0xAA, 0xBB, 0];
            vn.extend_from_slice(&1u32.to_be_bytes());
            let _ = server.send_to(&vn, from);
        });
        let out = probe_quic(&addr.to_string(), Duration::from_millis(500));
        assert!(out.vn_responded, "{out:?}");
        assert_eq!(out.versions, vec![1]);
        assert!(!out.error);
        handle.join().unwrap();
    }
}
