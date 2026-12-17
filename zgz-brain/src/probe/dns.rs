//! Plain DNS A-record query probe for DNS integrity comparison.
//!
//! The caller supplies the resolver to query (`ip:port`) and the expected
//! answers (from an independently trusted source). A mismatch is an indicator
//! of inconsistency; it is not proof of poisoning on its own because CDN
//! geolocation also changes answers.

use std::net::{IpAddr, SocketAddr, UdpSocket};
use std::time::{Duration, Instant};

use super::now_unix;

/// Build a recursive A query for `name` with a deterministic transaction id
/// derived from the current time (never used for security).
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

/// Parse DNS answers and return IPv4 A record strings. Tolerates truncated or
/// malformed packets by returning an error (never panics).
pub fn parse_answers(packet: &[u8]) -> Result<Vec<String>, String> {
    if packet.len() < 12 {
        return Err("short packet".into());
    }
    if packet[2] & 0x80 == 0 {
        return Err("not a response".into());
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

/// Query `server` (`ip:port`) for A records of `name`.
pub fn query_a(server: &str, name: &str, timeout: Duration) -> Result<Vec<String>, String> {
    if !crate::config::valid_target(server) {
        return Err("invalid server".into());
    }
    let addr: SocketAddr = server
        .parse()
        .map_err(|_| "server must be a literal ip:port for DNS probe".to_string())?;
    let bind_addr = if addr.is_ipv6() {
        "[::]:0"
    } else {
        "0.0.0.0:0"
    };
    let socket = UdpSocket::bind(bind_addr).map_err(|e| e.to_string())?;
    let _ = socket.set_read_timeout(Some(timeout));
    let id = (now_unix() & 0xffff) as u16;
    let query = build_query(name, id)?;
    socket.send_to(&query, addr).map_err(|e| e.to_string())?;
    let mut buf = [0u8; 4096];
    let start = Instant::now();
    loop {
        let (n, _) = socket.recv_from(&mut buf).map_err(|e| e.to_string())?;
        if n >= 2 && u16::from_be_bytes([buf[0], buf[1]]) == id {
            return parse_answers(&buf[..n]);
        }
        if start.elapsed() > timeout {
            return Err("timeout".into());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
        // Hand-built response for example.com A 93.184.216.34
        let mut p = Vec::new();
        p.extend_from_slice(&[0x12, 0x34, 0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0]);
        p.extend_from_slice(&[7]);
        p.extend_from_slice(b"example");
        p.extend_from_slice(&[3]);
        p.extend_from_slice(b"com");
        p.push(0);
        p.extend_from_slice(&[0, 1, 0, 1]);
        p.extend_from_slice(&[0xC0, 0x0C]);
        p.extend_from_slice(&[0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 93, 184, 216, 34]);
        assert_eq!(parse_answers(&p).unwrap(), vec!["93.184.216.34"]);
        assert!(parse_answers(&[0u8; 3]).is_err());
        assert!(parse_answers(&p[..20]).is_err());
        let mut not_response = p.clone();
        not_response[2] = 0;
        assert!(parse_answers(&not_response).is_err());
    }
}
