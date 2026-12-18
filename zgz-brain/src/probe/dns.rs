//! Plain DNS A-record query probe for DNS integrity comparison.
//!
//! The caller supplies the resolver to query (`ip:port`) and the expected
//! answers (from an independently trusted source). A mismatch is an indicator
//! of inconsistency; it is not proof of poisoning on its own because CDN
//! geolocation also changes answers.
//!
//! Responses are validated before use: transaction id, response bit, question
//! echo (name, QTYPE A, QCLASS IN) and the source address must match. UDP and
//! TCP (RFC 1035 length-prefixed) queries are both supported so a truncated or
//! inconsistent UDP answer can be compared with the TCP answer.

use std::io::{Read, Write};
use std::net::{IpAddr, SocketAddr, TcpStream, UdpSocket};
use std::time::{Duration, Instant};

use super::now_unix;

/// Build a recursive A query for `name`.
pub fn build_query(name: &str, id: u16) -> Result<Vec<u8>, String> {
    let labels: Vec<&str> = name.trim_end_matches('.').split('.').collect();
    if labels.is_empty()
        || labels.len() > 127
        || labels.iter().any(|l| l.is_empty() || l.len() > 63)
    {
        return Err("invalid name".into());
    }
    let mut q = Vec::with_capacity(64);
    q.extend_from_slice(&id.to_be_bytes());
    q.extend_from_slice(&0x0100u16.to_be_bytes()); // standard query, recursion desired
    q.extend_from_slice(&1u16.to_be_bytes()); // QDCOUNT
    q.extend_from_slice(&[0, 0, 0, 0, 0, 0]); // AN/NS/AR counts
    for l in labels {
        q.push(l.len() as u8);
        q.extend_from_slice(l.as_bytes());
    }
    q.push(0);
    q.extend_from_slice(&1u16.to_be_bytes()); // QTYPE A
    q.extend_from_slice(&1u16.to_be_bytes()); // QCLASS IN
    Ok(q)
}

/// A transaction id that is not simply the low bits of the clock.
fn query_id() -> u16 {
    use std::hash::{BuildHasher, Hasher};
    let state = std::collections::hash_map::RandomState::new();
    let mut h = state.build_hasher();
    h.write_u64(now_unix());
    h.write_u32(std::process::id());
    (h.finish() & 0xffff) as u16
}

/// Normalize a DNS name for comparison: ASCII lowercase, no trailing dot.
fn normalize_name(name: &str) -> String {
    name.trim().trim_end_matches('.').to_ascii_lowercase()
}

/// Read a (possibly compressed) DNS name. Returns the name and the position
/// just after the name in the original stream.
fn read_name(packet: &[u8], start: usize) -> Result<(String, usize), String> {
    let mut labels: Vec<String> = Vec::new();
    let mut pos = start;
    let mut end: Option<usize> = None;
    let mut jumps = 0;
    loop {
        if pos >= packet.len() {
            return Err("truncated name".into());
        }
        let len = packet[pos];
        if len == 0 {
            return Ok((labels.join("."), end.unwrap_or(pos + 1)));
        }
        if len & 0xC0 == 0xC0 {
            if pos + 1 >= packet.len() {
                return Err("truncated pointer".into());
            }
            let ptr = (((len & 0x3F) as usize) << 8) | packet[pos + 1] as usize;
            if end.is_none() {
                end = Some(pos + 2);
            }
            if ptr >= packet.len() {
                return Err("bad pointer".into());
            }
            pos = ptr;
            jumps += 1;
            if jumps > 32 {
                return Err("pointer loop".into());
            }
            continue;
        }
        if len & 0xC0 != 0 {
            return Err("invalid label".into());
        }
        let l = len as usize;
        if pos + 1 + l > packet.len() {
            return Err("truncated label".into());
        }
        let part = std::str::from_utf8(&packet[pos + 1..pos + 1 + l])
            .map_err(|_| "non-utf8 label".to_string())?;
        labels.push(part.to_ascii_lowercase());
        if labels.len() > 127 {
            return Err("name too long".into());
        }
        pos += 1 + l;
    }
}

/// Validate that `packet` is a response to the query `(id, name)`: matching
/// transaction id, QR bit set, one question echoing the requested A/IN name.
pub fn validate_response(packet: &[u8], id: u16, name: &str) -> Result<(), String> {
    if packet.len() < 12 {
        return Err("short packet".into());
    }
    if u16::from_be_bytes([packet[0], packet[1]]) != id {
        return Err("id mismatch".into());
    }
    if packet[2] & 0x80 == 0 {
        return Err("not a response".into());
    }
    let qd = u16::from_be_bytes([packet[4], packet[5]]) as usize;
    if qd != 1 {
        return Err("unexpected question count".into());
    }
    let (qname, mut pos) = read_name(packet, 12)?;
    if qname != normalize_name(name) {
        return Err("question mismatch".into());
    }
    if pos + 4 > packet.len() {
        return Err("truncated question".into());
    }
    let qtype = u16::from_be_bytes([packet[pos], packet[pos + 1]]);
    let qclass = u16::from_be_bytes([packet[pos + 2], packet[pos + 3]]);
    pos += 4;
    let _ = pos;
    if qtype != 1 || qclass != 1 {
        return Err("unexpected question type".into());
    }
    Ok(())
}

/// Parse DNS answers and return IPv4 A record strings. Tolerates truncated or
/// malformed packets by returning an error (never panics).
pub fn parse_answers(packet: &[u8]) -> Result<Vec<String>, String> {
    if packet.len() < 12 {
        return Err("short packet".into());
    }
    if packet[2] & 0x80 == 0 {
        return Err("not a response".into());
    }
    // A truncated response is incomplete; it must not be used as the full
    // answer set (the TCP query is compared against it instead).
    if packet[2] & 0x02 != 0 {
        return Err("truncated response".into());
    }
    let rcode = packet[3] & 0x0f;
    if rcode != 0 {
        return Err(format!("rcode {rcode}"));
    }
    let qd = u16::from_be_bytes([packet[4], packet[5]]) as usize;
    let an = u16::from_be_bytes([packet[6], packet[7]]) as usize;
    let mut pos = 12;
    for _ in 0..qd {
        pos = skip_name(packet, pos)?;
        if pos + 4 > packet.len() {
            return Err("truncated question".into());
        }
        pos += 4;
    }
    let mut out = Vec::new();
    for _ in 0..an.min(64) {
        pos = skip_name(packet, pos)?;
        if pos + 10 > packet.len() {
            return Err("truncated answer".into());
        }
        let rtype = u16::from_be_bytes([packet[pos], packet[pos + 1]]);
        let rdlen = u16::from_be_bytes([packet[pos + 8], packet[pos + 9]]) as usize;
        pos += 10;
        if pos + rdlen > packet.len() {
            return Err("truncated rdata".into());
        }
        if rtype == 1 && rdlen == 4 {
            let ip = IpAddr::V4(std::net::Ipv4Addr::new(
                packet[pos],
                packet[pos + 1],
                packet[pos + 2],
                packet[pos + 3],
            ));
            out.push(ip.to_string());
        }
        pos += rdlen;
    }
    Ok(out)
}

fn skip_name(packet: &[u8], mut pos: usize) -> Result<usize, String> {
    let mut jumps = 0;
    loop {
        if pos >= packet.len() {
            return Err("truncated name".into());
        }
        let len = packet[pos];
        if len == 0 {
            return Ok(pos + 1);
        }
        if len & 0xC0 == 0xC0 {
            if pos + 1 >= packet.len() {
                return Err("truncated pointer".into());
            }
            return Ok(pos + 2);
        }
        if len & 0xC0 != 0 {
            return Err("invalid label".into());
        }
        pos += 1 + len as usize;
        jumps += 1;
        if jumps > 128 {
            return Err("name too long".into());
        }
    }
}

fn server_addr(server: &str) -> Result<SocketAddr, String> {
    if !crate::config::valid_target(server) {
        return Err("invalid server".into());
    }
    server
        .parse()
        .map_err(|_| "server must be a literal ip:port for DNS probe".to_string())
}

/// Query `server` (`ip:port`) for A records of `name` over UDP.
pub fn query_a(server: &str, name: &str, timeout: Duration) -> Result<Vec<String>, String> {
    let addr = server_addr(server)?;
    let bind_addr = if addr.is_ipv6() {
        "[::]:0"
    } else {
        "0.0.0.0:0"
    };
    let socket = UdpSocket::bind(bind_addr).map_err(|e| e.to_string())?;
    let _ = socket.set_read_timeout(Some(timeout));
    let id = query_id();
    let query = build_query(name, id)?;
    socket.send_to(&query, addr).map_err(|e| e.to_string())?;
    let mut buf = [0u8; 4096];
    let start = Instant::now();
    loop {
        let remaining = timeout.saturating_sub(start.elapsed());
        if remaining.is_zero() {
            return Err("timeout".into());
        }
        let _ = socket.set_read_timeout(Some(remaining));
        let (n, from) = match socket.recv_from(&mut buf) {
            Ok(v) => v,
            Err(_) => return Err("timeout".into()),
        };
        // Ignore packets from any other host/port: a spoofed answer from a
        // different source must never be accepted.
        if from != addr {
            continue;
        }
        if validate_response(&buf[..n], id, name).is_err() {
            continue;
        }
        return parse_answers(&buf[..n]);
    }
}

/// Query `server` (`ip:port`) for A records of `name` over TCP (RFC 1035
/// two-byte length prefix). Bound to one connection and one response.
pub fn query_a_tcp(server: &str, name: &str, timeout: Duration) -> Result<Vec<String>, String> {
    let addr = server_addr(server)?;
    let mut stream = TcpStream::connect_timeout(&addr, timeout).map_err(|e| e.to_string())?;
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));
    let id = query_id();
    let query = build_query(name, id)?;
    if query.len() > 0xfffd {
        return Err("query too large".into());
    }
    let mut frame = Vec::with_capacity(2 + query.len());
    frame.extend_from_slice(&(query.len() as u16).to_be_bytes());
    frame.extend_from_slice(&query);
    stream.write_all(&frame).map_err(|e| e.to_string())?;
    let _ = stream.flush();
    let mut len_buf = [0u8; 2];
    stream.read_exact(&mut len_buf).map_err(|e| e.to_string())?;
    let len = u16::from_be_bytes(len_buf) as usize;
    let mut buf = vec![0u8; len];
    stream.read_exact(&mut buf).map_err(|e| e.to_string())?;
    validate_response(&buf, id, name)?;
    parse_answers(&buf)
}

/// Compare two answer sets. Returns `true` when both are non-empty and have no
/// answer in common. A failed query (`None`) never counts as a mismatch.
pub fn answers_disagree(a: Option<&[String]>, b: Option<&[String]>) -> bool {
    match (a, b) {
        (Some(x), Some(y)) if !x.is_empty() && !y.is_empty() => !x.iter().any(|ip| y.contains(ip)),
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::UdpSocket;
    use std::thread;

    fn response_for(id: u16, name: &str, ip: [u8; 4]) -> Vec<u8> {
        let mut p = Vec::new();
        p.extend_from_slice(&id.to_be_bytes());
        p.extend_from_slice(&[0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0]);
        for l in name.trim_end_matches('.').split('.') {
            p.push(l.len() as u8);
            p.extend_from_slice(l.as_bytes());
        }
        p.push(0);
        p.extend_from_slice(&[0, 1, 0, 1]);
        p.extend_from_slice(&[0xC0, 0x0C]);
        p.extend_from_slice(&[0, 1, 0, 1, 0, 0, 0, 60, 0, 4]);
        p.extend_from_slice(&ip);
        p
    }

    #[test]
    fn builds_valid_query() {
        let q = build_query("example.com", 0x1234).unwrap();
        assert_eq!(&q[..2], &[0x12, 0x34]);
        assert!(q.windows(7).any(|w| w == b"example"));
        assert!(q.windows(3).any(|w| w == b"com"));
        assert!(build_query("", 1).is_err());
        assert!(build_query("a..b", 1).is_err());
    }

    #[test]
    fn parses_a_records_and_rejects_garbage() {
        let p = response_for(0x1234, "example.com", [93, 184, 216, 34]);
        assert_eq!(parse_answers(&p).unwrap(), vec!["93.184.216.34"]);
        assert!(parse_answers(&[0u8; 3]).is_err());
        assert!(parse_answers(&p[..20]).is_err());
        let mut not_response = p.clone();
        not_response[2] = 0;
        assert!(parse_answers(&not_response).is_err());
        // A truncated (TC=1) answer is incomplete and must be rejected.
        let mut truncated = p.clone();
        truncated[2] |= 0x02;
        assert_eq!(
            parse_answers(&truncated),
            Err("truncated response".to_string())
        );
    }

    #[test]
    fn validates_id_and_question_echo() {
        let p = response_for(0x1234, "example.com", [93, 184, 216, 34]);
        assert!(validate_response(&p, 0x1234, "example.com").is_ok());
        assert!(validate_response(&p, 0x1234, "EXAMPLE.COM.").is_ok());
        assert!(validate_response(&p, 0x1235, "example.com").is_err());
        assert!(validate_response(&p, 0x1234, "other.example").is_err());
        let mut bad_qtype = p.clone();
        // Corrupt the QTYPE in the question rather than the answer.
        let qtype_pos = 12 + 1 + 7 + 1 + 3 + 1;
        assert_eq!(bad_qtype[qtype_pos], 0);
        assert_eq!(bad_qtype[qtype_pos + 1], 1);
        bad_qtype[qtype_pos + 1] = 28; // AAAA
        assert!(validate_response(&bad_qtype, 0x1234, "example.com").is_err());
    }

    #[test]
    fn udp_query_ignores_wrong_question_and_accepts_real_answer() {
        let server = UdpSocket::bind("127.0.0.1:0").unwrap();
        let addr = server.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let mut buf = [0u8; 512];
            let (n, from) = server.recv_from(&mut buf).unwrap();
            assert!(n >= 12);
            let id = u16::from_be_bytes([buf[0], buf[1]]);
            // First: a response to a different name with the same id.
            let wrong = response_for(id, "evil.example", [6, 6, 6, 6]);
            let _ = server.send_to(&wrong, from);
            // Then: the real answer.
            let right = response_for(id, "example.com", [93, 184, 216, 34]);
            let _ = server.send_to(&right, from);
        });
        let answers = query_a(
            &addr.to_string(),
            "example.com",
            Duration::from_millis(1000),
        )
        .unwrap();
        assert_eq!(answers, vec!["93.184.216.34"]);
        handle.join().unwrap();
    }

    #[test]
    fn tcp_query_roundtrip() {
        use std::net::TcpListener;
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut len = [0u8; 2];
            stream.read_exact(&mut len).unwrap();
            let mut q = vec![0u8; u16::from_be_bytes(len) as usize];
            stream.read_exact(&mut q).unwrap();
            let id = u16::from_be_bytes([q[0], q[1]]);
            let body = response_for(id, "example.com", [1, 2, 3, 4]);
            let mut out = Vec::new();
            out.extend_from_slice(&(body.len() as u16).to_be_bytes());
            out.extend_from_slice(&body);
            stream.write_all(&out).unwrap();
        });
        let answers = query_a_tcp(
            &addr.to_string(),
            "example.com",
            Duration::from_millis(1000),
        )
        .unwrap();
        assert_eq!(answers, vec!["1.2.3.4"]);
        handle.join().unwrap();
    }

    #[test]
    fn answers_disagree_needs_two_non_empty_sets() {
        let a = vec!["1.1.1.1".to_string()];
        let b = vec!["2.2.2.2".to_string()];
        let c = vec!["1.1.1.1".to_string(), "2.2.2.2".to_string()];
        assert!(answers_disagree(Some(&a), Some(&b)));
        assert!(!answers_disagree(Some(&a), Some(&c)));
        assert!(!answers_disagree(Some(&a), None));
        assert!(!answers_disagree(None, Some(&b)));
    }
}
