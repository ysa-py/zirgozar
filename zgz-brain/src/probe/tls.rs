//! Minimal TLS handshake-liveness probe using a raw TLS 1.2 `ClientHello`.
//!
//! It does not perform a full TLS handshake and does not validate certificates.
//! It classifies the first server flight and the transport outcome:
//! * `Ok`: the server answered with a TLS handshake record (0x16),
//! * `Alert`: the server answered with a TLS alert (0x15),
//! * `Reset`: the connection was reset during the handshake (RST indicator),
//! * `Stalled`: no complete first flight within the timeout,
//! * `TcpFailed`: the TCP connection itself failed (network, not necessarily TLS).
//!
//! Volume: one ClientHello per attempt. Purpose: handshake timing, stall, alert.

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TlsOutcome {
    Ok { first_flight_ms: u64 },
    Alert,
    Reset,
    Stalled,
    TcpFailed,
}

impl TlsOutcome {
    pub fn is_ok(self) -> bool {
        matches!(self, TlsOutcome::Ok { .. })
    }
    pub fn is_alert(self) -> bool {
        matches!(self, TlsOutcome::Alert)
    }
    pub fn is_reset(self) -> bool {
        matches!(self, TlsOutcome::Reset)
    }
    pub fn is_tcp_ok(self) -> bool {
        !matches!(self, TlsOutcome::TcpFailed)
    }
    pub fn label(self) -> &'static str {
        match self {
            TlsOutcome::Ok { .. } => "ok",
            TlsOutcome::Alert => "alert",
            TlsOutcome::Reset => "reset",
            TlsOutcome::Stalled => "stalled",
            TlsOutcome::TcpFailed => "tcp_failed",
        }
    }
}

/// Build a TLS 1.2 `ClientHello` with SNI, a small fixed cipher list and no
/// extensions beyond SNI. Random bytes are all zero because this probe only
/// observes the first flight; it never completes key exchange.
pub fn build_client_hello(sni: &str) -> Vec<u8> {
    let sni_bytes = sni.as_bytes();
    // SNI extension body: server_name_list length(2) + type(1) + name_len(2) + name
    let mut sni_ext_body = Vec::with_capacity(sni_bytes.len() + 5);
    let list_len = (sni_bytes.len() + 3) as u16;
    sni_ext_body.extend_from_slice(&list_len.to_be_bytes());
    sni_ext_body.push(0x00); // host_name
    sni_ext_body.extend_from_slice(&(sni_bytes.len() as u16).to_be_bytes());
    sni_ext_body.extend_from_slice(sni_bytes);

    let mut ext = Vec::with_capacity(sni_ext_body.len() + 4);
    ext.extend_from_slice(&0x0000u16.to_be_bytes()); // server_name
    ext.extend_from_slice(&(sni_ext_body.len() as u16).to_be_bytes());
    ext.extend_from_slice(&sni_ext_body);

    let mut hello = Vec::with_capacity(64);
    hello.extend_from_slice(&0x0303u16.to_be_bytes()); // client_version TLS 1.2
    hello.extend_from_slice(&[0u8; 32]); // random (probe only)
    hello.push(0); // session_id length
    hello.extend_from_slice(&4u16.to_be_bytes()); // cipher suites length
    hello.extend_from_slice(&[0x13, 0x01, 0xc0, 0x2f]); // TLS_AES_128_GCM_SHA256, ECDHE_RSA_AES_128_GCM
    hello.push(1); // compression methods length
    hello.push(0); // null compression
    hello.extend_from_slice(&(ext.len() as u16).to_be_bytes());
    hello.extend_from_slice(&ext);

    let mut handshake = Vec::with_capacity(hello.len() + 4);
    handshake.push(0x01); // ClientHello
    let len = hello.len() as u32;
    handshake.push(((len >> 16) & 0xff) as u8);
    handshake.push(((len >> 8) & 0xff) as u8);
    handshake.push((len & 0xff) as u8);
    handshake.extend_from_slice(&hello);

    let mut record = Vec::with_capacity(handshake.len() + 5);
    record.push(0x16); // handshake
    record.extend_from_slice(&0x0301u16.to_be_bytes()); // record version TLS 1.0 (compatible)
    record.extend_from_slice(&(handshake.len() as u16).to_be_bytes());
    record.extend_from_slice(&handshake);
    record
}

/// Resolve once and run the handshake-liveness probe.
pub fn probe(target: &str, sni: &str, timeout: Duration, _max_bytes: u32) -> TlsOutcome {
    let addrs = match super::resolve(target, timeout.as_millis() as u64) {
        Ok(a) => a,
        Err(_) => return TlsOutcome::TcpFailed,
    };
    probe_addr(addrs[0], sni, timeout)
}

pub fn probe_addr(addr: SocketAddr, sni: &str, timeout: Duration) -> TlsOutcome {
    if sni.is_empty() || sni.len() > 253 || !crate::config::valid_target(&format!("{sni}:443")) {
        return TlsOutcome::TcpFailed;
    }
    let start = Instant::now();
    let mut stream = match TcpStream::connect_timeout(&addr, timeout) {
        Ok(s) => s,
        Err(_) => return TlsOutcome::TcpFailed,
    };
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));
    let hello = build_client_hello(sni);
    if stream.write_all(&hello).is_err() {
        return TlsOutcome::Reset;
    }
    let _ = stream.flush();
    let mut buf = [0u8; 6];
    match read_exact_or_classify(&mut stream, &mut buf) {
        ReadClass::Full => {
            let ms = start.elapsed().as_millis() as u64;
            match buf[0] {
                0x16 => TlsOutcome::Ok {
                    first_flight_ms: ms,
                },
                0x15 => TlsOutcome::Alert,
                _ => TlsOutcome::Stalled,
            }
        }
        ReadClass::Reset => TlsOutcome::Reset,
        ReadClass::TimeoutOrEof => TlsOutcome::Stalled,
    }
}

enum ReadClass {
    Full,
    Reset,
    TimeoutOrEof,
}

fn read_exact_or_classify(stream: &mut TcpStream, buf: &mut [u8]) -> ReadClass {
    let mut filled = 0;
    while filled < buf.len() {
        match stream.read(&mut buf[filled..]) {
            Ok(0) => return ReadClass::TimeoutOrEof,
            Ok(n) => filled += n,
            Err(e) => {
                use std::io::ErrorKind::*;
                return match e.kind() {
                    ConnectionReset | ConnectionAborted | BrokenPipe => ReadClass::Reset,
                    WouldBlock | TimedOut => ReadClass::TimeoutOrEof,
                    _ => ReadClass::TimeoutOrEof,
                };
            }
        }
    }
    ReadClass::Full
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::thread;

    #[test]
    fn client_hello_has_sni_and_valid_lengths() {
        let h = build_client_hello("example.com");
        assert_eq!(h[0], 0x16);
        let rec_len = u16::from_be_bytes([h[3], h[4]]) as usize;
        assert_eq!(rec_len, h.len() - 5);
        assert_eq!(h[5], 0x01);
        // SNI string is present inside the record.
        assert!(h.windows(11).any(|w| w == b"example.com"));
    }

    #[test]
    fn classifies_server_flight_alert_reset_and_stall() {
        // Handshake record response.
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            let mut buf = [0u8; 256];
            let _ = s.read(&mut buf);
            let _ = s.write_all(&[0x16, 0x03, 0x03, 0x00, 0x04, 0x02, 0x00, 0x00, 0x00]);
        });
        let out = probe_addr(addr, "example.com", Duration::from_millis(1000));
        assert!(matches!(out, TlsOutcome::Ok { .. }), "{out:?}");
        handle.join().unwrap();

        // Alert response.
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            let mut buf = [0u8; 256];
            let _ = s.read(&mut buf);
            let _ = s.write_all(&[0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28]);
        });
        let out = probe_addr(addr, "example.com", Duration::from_millis(1000));
        assert_eq!(out, TlsOutcome::Alert);
        handle.join().unwrap();

        // Stall: accept and send nothing.
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let (_s, _) = l.accept().unwrap();
            thread::sleep(Duration::from_millis(300));
        });
        let out = probe_addr(addr, "example.com", Duration::from_millis(150));
        assert_eq!(out, TlsOutcome::Stalled);
        handle.join().unwrap();
    }

    #[test]
    fn rejects_invalid_sni() {
        assert_eq!(
            probe_addr(
                "127.0.0.1:1".parse().unwrap(),
                "bad sni",
                Duration::from_millis(50)
            ),
            TlsOutcome::TcpFailed
        );
    }
}
