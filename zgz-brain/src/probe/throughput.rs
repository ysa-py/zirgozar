//! Post-initial-byte throughput collapse probe.
//!
//! Sends one bounded HTTP/1.1 GET to a configured test endpoint and compares
//! the transfer rate of the first half of the received bytes with the second
//! half. A collapse is reported only when at least `MIN_BYTES_FOR_COLLAPSE` were
//! received, the first half was fast, and the second half is much slower or
//! stalled. Volume: at most `max_bytes`, bounded by timeouts.

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::{Duration, Instant};

pub const MIN_BYTES_FOR_COLLAPSE: usize = 65_536;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ThroughputOutcome {
    pub bytes: usize,
    pub collapse: Option<bool>,
    pub note: &'static str,
}

impl ThroughputOutcome {
    pub fn label(&self) -> String {
        format!("{} bytes ({})", self.bytes, self.note)
    }
}

pub fn probe_http(
    target: &str,
    host: &str,
    timeout: Duration,
    max_bytes: u32,
) -> ThroughputOutcome {
    let addrs = match super::resolve(target, timeout.as_millis() as u64) {
        Ok(a) => a,
        Err(_) => {
            return ThroughputOutcome {
                bytes: 0,
                collapse: None,
                note: "resolve_failed",
            }
        }
    };
    probe_addr(addrs[0], host, timeout, max_bytes as usize)
}

pub fn probe_addr(
    addr: SocketAddr,
    host: &str,
    timeout: Duration,
    max_bytes: usize,
) -> ThroughputOutcome {
    if host.is_empty() || !crate::config::valid_target(&format!("{host}:443")) {
        return ThroughputOutcome {
            bytes: 0,
            collapse: None,
            note: "invalid_host",
        };
    }
    let max_bytes = max_bytes.clamp(1024, 262_144);
    let start = Instant::now();
    let mut stream = match TcpStream::connect_timeout(&addr, timeout) {
        Ok(s) => s,
        Err(_) => {
            return ThroughputOutcome {
                bytes: 0,
                collapse: None,
                note: "tcp_failed",
            }
        }
    };
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));
    let req = format!(
        "GET / HTTP/1.1\r\nHost: {host}\r\nUser-Agent: zgz-brain-probe/1\r\nConnection: close\r\nAccept: */*\r\n\r\n"
    );
    if stream.write_all(req.as_bytes()).is_err() {
        return ThroughputOutcome {
            bytes: 0,
            collapse: None,
            note: "write_failed",
        };
    }
    let mut buf = vec![0u8; 8192];
    let mut first_half_bytes = 0usize;
    let mut first_half_ms = 0u64;
    let mut total = 0usize;
    let half_mark = max_bytes / 2;
    let mut second_half_start: Option<Instant> = None;
    let mut last_note = "ok";
    loop {
        if total >= max_bytes || start.elapsed() > timeout.max(Duration::from_millis(500)) * 4 {
            break;
        }
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                if first_half_bytes < half_mark {
                    let take = n.min(half_mark - first_half_bytes);
                    first_half_bytes += take;
                    if first_half_bytes == half_mark {
                        first_half_ms = start.elapsed().as_millis() as u64;
                        // The second half starts now, not when its first read
                        // happens to return: a pause before that read is part
                        // of the second half and must count.
                        second_half_start = Some(Instant::now());
                    }
                }
                total += n;
            }
            Err(e) => {
                use std::io::ErrorKind::*;
                last_note = match e.kind() {
                    WouldBlock | TimedOut => "stalled",
                    ConnectionReset => "reset",
                    _ => "read_error",
                };
                break;
            }
        }
    }
    let collapse = if total >= MIN_BYTES_FOR_COLLAPSE && first_half_bytes >= half_mark {
        // Compare time per byte: second half slower than 4x first half, or stalled.
        let first_rate = first_half_bytes as f64 / first_half_ms.max(1) as f64;
        let second_bytes = total.saturating_sub(half_mark) as f64;
        let elapsed_second = second_half_start
            .map(|t| t.elapsed().as_millis() as u64)
            .unwrap_or_else(|| start.elapsed().as_millis() as u64)
            as f64;
        if last_note == "stalled" && second_bytes > 0.0 {
            Some(true)
        } else if elapsed_second > 0.0 {
            let second_rate = second_bytes / elapsed_second;
            Some(second_rate * 4.0 < first_rate)
        } else {
            Some(false)
        }
    } else {
        None
    };
    if last_note == "ok" && total < MIN_BYTES_FOR_COLLAPSE {
        last_note = "too_few_bytes";
    }
    ThroughputOutcome {
        bytes: total,
        collapse,
        note: last_note,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::thread;

    #[test]
    fn detects_fast_then_stalled_transfer() {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = std::sync::Arc::clone(&stop);
        let handle = thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            let mut buf = [0u8; 1024];
            let _ = s.read(&mut buf);
            // Send a large first burst, then go quiet past the read timeout.
            let chunk = vec![b'a'; 40_000];
            let _ = s.write_all(&chunk);
            let _ = s.flush();
            let _ = s.write_all(&chunk);
            // Hold the socket open until the probe finishes so a busy test
            // process cannot miss the stall window.
            let start = std::time::Instant::now();
            while !flag.load(std::sync::atomic::Ordering::Relaxed)
                && start.elapsed() < Duration::from_secs(10)
            {
                thread::sleep(Duration::from_millis(10));
            }
        });
        let out = probe_addr(addr, "example.com", Duration::from_millis(300), 131_072);
        assert!(out.bytes >= MIN_BYTES_FOR_COLLAPSE, "{out:?}");
        assert_eq!(out.collapse, Some(true), "{out:?}");
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        handle.join().unwrap();
    }

    #[test]
    fn detects_slow_second_half_without_full_stall() {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            let mut buf = [0u8; 1024];
            let _ = s.read(&mut buf);
            // First half well above half_mark arrives at once, then the second
            // half is delayed but still arrives before the read timeout.
            let chunk = vec![b'a'; 70_000];
            let _ = s.write_all(&chunk);
            let _ = s.flush();
            thread::sleep(Duration::from_millis(500));
            let _ = s.write_all(&chunk);
        });
        let out = probe_addr(addr, "example.com", Duration::from_millis(2000), 131_072);
        assert!(out.bytes >= MIN_BYTES_FOR_COLLAPSE, "{out:?}");
        assert_eq!(out.collapse, Some(true), "{out:?}");
        handle.join().unwrap();
    }

    #[test]
    fn too_few_bytes_is_not_collapse() {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            let mut buf = [0u8; 512];
            let _ = s.read(&mut buf);
            let _ = s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
        });
        let out = probe_addr(addr, "example.com", Duration::from_millis(500), 8192);
        assert_eq!(out.collapse, None);
        assert_eq!(out.note, "too_few_bytes");
        handle.join().unwrap();
    }
}
