//! Backward-compatible commands used by the shell helpers in PR #22.
//!
//! * `analyze` scores the bounded route-sample input used by `zgz-probe`
//!   (`id latency_ms ok`). It is deterministic, offline and stores nothing.
//! * `lkg` maintains the route snapshot LKG timer used by `zgz-lkg`
//!   (`DIR/lkg.state`, `good|good_at|failed|failed_at|restored`). It keeps the
//!   same 180-second confirmation boundary and one-shot restore semantics.
//!
//! These commands do not replace the full Brain engine or its gated apply
//! transaction; they only preserve the interfaces the existing shell helpers
//! already call.

use std::collections::BTreeMap;
use std::path::Path;

use crate::state::{ensure_private_dir, write_atomic};

const MAX_ROWS: usize = 256;
const MAX_LINE: usize = 256;
const MAX_INPUT: usize = 65_536;
const LKG_SECONDS: u64 = 180;

#[derive(Debug, PartialEq, Eq)]
struct Sample {
    id: String,
    ms: u64,
    ok: bool,
}

#[derive(Debug, PartialEq, Eq)]
struct Score {
    id: String,
    count: usize,
    failures: usize,
    streak: usize,
    median: u64,
    p95: u64,
    ewma: u64,
    score: u64,
}

fn valid_id(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 64
        && s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"_.-".contains(&c))
}

fn number(s: &str) -> Result<u64, String> {
    if s.is_empty() || !s.bytes().all(|c| c.is_ascii_digit()) {
        return Err("expected a whole number".into());
    }
    s.parse::<u64>().map_err(|_| "number out of range".into())
}

fn parse_samples(input: &[u8]) -> Result<Vec<Sample>, String> {
    if input.len() > MAX_INPUT {
        return Err("input exceeds 64 KiB".into());
    }
    let text = std::str::from_utf8(input).map_err(|_| "input is not UTF-8")?;
    let mut out = Vec::new();
    for line in text.lines() {
        if line.len() > MAX_LINE {
            return Err("row exceeds 256 bytes".into());
        }
        if line.trim().is_empty() || line.starts_with('#') {
            continue;
        }
        let fields: Vec<_> = line.split_whitespace().collect();
        if fields.len() != 3 || !valid_id(fields[0]) {
            return Err("expected id latency_ms ok (0 or 1)".into());
        }
        let ms = number(fields[1])?;
        if ms > 60_000 || !matches!(fields[2], "0" | "1") || (fields[2] == "1" && ms == 0) {
            return Err("latency or status is invalid".into());
        }
        out.push(Sample {
            id: fields[0].into(),
            ms,
            ok: fields[2] == "1",
        });
        if out.len() > MAX_ROWS {
            return Err("more than 256 samples".into());
        }
    }
    Ok(out)
}

fn percentile(sorted: &[u64], pct: usize) -> u64 {
    if sorted.is_empty() {
        return 0;
    }
    let idx = sorted
        .len()
        .saturating_mul(pct)
        .div_ceil(100)
        .saturating_sub(1);
    sorted[idx]
}

fn score_samples(samples: &[Sample]) -> Vec<Score> {
    let mut groups: BTreeMap<&str, Vec<&Sample>> = BTreeMap::new();
    for sample in samples {
        groups.entry(&sample.id).or_default().push(sample);
    }
    let mut result = Vec::new();
    for (id, rows) in groups {
        let mut values: Vec<u64> = rows.iter().filter(|r| r.ok).map(|r| r.ms).collect();
        values.sort_unstable();
        let failures = rows.iter().filter(|r| !r.ok).count();
        let streak = rows.iter().rev().take_while(|r| !r.ok).count();
        let median = percentile(&values, 50);
        let p95 = percentile(&values, 95);
        let mut ewma = 0u64;
        for row in &rows {
            let value = if row.ok { row.ms } else { 60_000 };
            ewma = if ewma == 0 {
                value
            } else {
                (ewma * 3 + value) / 4
            };
        }
        let penalty = if values.is_empty() {
            60_000
        } else {
            (failures as u64 * 60_000) / rows.len() as u64
        };
        let base = if values.is_empty() {
            60_000
        } else {
            p95.saturating_add(ewma) / 2
        };
        let score = base
            .saturating_add(penalty)
            .saturating_add(streak as u64 * 1_000)
            .min(120_000);
        result.push(Score {
            id: id.into(),
            count: rows.len(),
            failures,
            streak,
            median,
            p95,
            ewma,
            score,
        });
    }
    result.sort_by(|a, b| a.score.cmp(&b.score).then_with(|| a.id.cmp(&b.id)));
    result
}

/// Score route samples from stdin and print the same JSON the shell probe
/// parser expects: `ok`, `samples`, `recommended`, `routes`.
pub fn analyze(input: &[u8]) -> Result<String, String> {
    let samples = parse_samples(input)?;
    let scores = score_samples(&samples);
    let recommended = scores
        .iter()
        .find(|s| s.streak < 3 && s.count > s.failures)
        .map(|s| s.id.as_str())
        .unwrap_or("");
    let rows = scores
        .iter()
        .map(|s| {
            format!(
                "{{\"id\":\"{}\",\"samples\":{},\"failures\":{},\"streak\":{},\"median_ms\":{},\"p95_ms\":{},\"ewma_ms\":{},\"score\":{}}}",
                s.id, s.count, s.failures, s.streak, s.median, s.p95, s.ewma, s.score
            )
        })
        .collect::<Vec<_>>()
        .join(",");
    Ok(format!(
        "{{\"ok\":true,\"samples\":{},\"recommended\":\"{}\",\"routes\":[{}]}}",
        samples.len(),
        recommended,
        rows
    ))
}

#[derive(Debug, Default, PartialEq, Eq)]
struct LkgState {
    good: String,
    good_at: u64,
    failed: String,
    failed_at: u64,
    restored: bool,
}

fn valid_key(key: &str) -> bool {
    key.len() == 64 && key.bytes().all(|c| c.is_ascii_hexdigit())
}

fn read_lkg(path: &Path) -> Result<LkgState, String> {
    let meta = match std::fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(LkgState::default()),
        Err(_) => return Err("cannot inspect LKG state".into()),
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if meta.permissions().mode() & 0o077 != 0 {
            return Err("unsafe LKG state".into());
        }
    }
    if !meta.is_file() || meta.file_type().is_symlink() || meta.len() > 512 {
        return Err("unsafe LKG state".into());
    }
    let data = std::fs::read(path).map_err(|_| "cannot read LKG state")?;
    let text = std::str::from_utf8(&data).map_err(|_| "invalid LKG state")?;
    let fields: Vec<_> = text.trim_end_matches('\n').split('|').collect();
    if fields.len() != 5
        || (fields[0] != "-" && !valid_key(fields[0]))
        || (fields[2] != "-" && !valid_key(fields[2]))
        || !matches!(fields[4], "0" | "1")
    {
        return Err("invalid LKG state".into());
    }
    Ok(LkgState {
        good: if fields[0] == "-" {
            String::new()
        } else {
            fields[0].into()
        },
        good_at: number(fields[1])?,
        failed: if fields[2] == "-" {
            String::new()
        } else {
            fields[2].into()
        },
        failed_at: number(fields[3])?,
        restored: fields[4] == "1",
    })
}

fn write_lkg(path: &Path, state: &LkgState) -> Result<(), String> {
    let parent = path.parent().ok_or("invalid LKG path")?;
    ensure_private_dir(parent).map_err(|_| "cannot prepare LKG state directory")?;
    let data = format!(
        "{}|{}|{}|{}|{}\n",
        if state.good.is_empty() {
            "-"
        } else {
            &state.good
        },
        state.good_at,
        if state.failed.is_empty() {
            "-"
        } else {
            &state.failed
        },
        state.failed_at,
        if state.restored { 1 } else { 0 }
    );
    write_atomic(path, data.as_bytes()).map_err(|_| "cannot save LKG state".into())
}

fn lkg_render(state: &LkgState, now: u64) -> String {
    let elapsed = if state.failed_at > 0 && now >= state.failed_at {
        now - state.failed_at
    } else {
        0
    };
    let restore = !state.good.is_empty()
        && !state.failed.is_empty()
        && state.failed != state.good
        && elapsed >= LKG_SECONDS
        && !state.restored;
    format!(
        "{{\"ok\":true,\"route\":\"{}\",\"good_at\":{},\"failed\":\"{}\",\"elapsed\":{},\"restore\":{},\"restored\":{}}}",
        state.good,
        state.good_at,
        state.failed,
        elapsed,
        restore,
        state.restored
    )
}

/// `lkg <status|mark KEY|observe KEY HEALTHY NOW> DIR [NOW]` compatibility
/// command for `zgz-lkg`.
pub fn lkg_command(args: &[String]) -> Result<String, String> {
    let (action, rest) = args
        .split_first()
        .ok_or("usage: lkg status|mark|observe DIR")?;
    let (dir, now) = match action.as_str() {
        "status" => {
            if rest.is_empty() {
                return Err("usage: lkg status DIR [NOW]".into());
            }
            (
                Path::new(&rest[0]),
                rest.get(1).and_then(|v| v.parse().ok()),
            )
        }
        "mark" => {
            if rest.len() < 4 || !valid_key(&rest[1]) || rest[2] != "1" {
                return Err("usage: lkg mark DIR KEY 1 NOW".into());
            }
            (
                Path::new(&rest[0]),
                rest.get(3).and_then(|v| v.parse().ok()),
            )
        }
        "observe" => {
            if rest.len() < 3 || !valid_key(&rest[1]) || !matches!(rest[2].as_str(), "0" | "1") {
                return Err("usage: lkg observe DIR KEY HEALTHY NOW".into());
            }
            (
                Path::new(&rest[0]),
                rest.get(3).and_then(|v| v.parse().ok()),
            )
        }
        _ => return Err("usage: lkg status|mark|observe".into()),
    };
    if !dir.is_absolute() {
        return Err("LKG state directory must be absolute".into());
    }
    ensure_private_dir(dir).map_err(|_| "unsafe LKG state directory")?;
    let path = dir.join("lkg.state");
    let now = now.unwrap_or(0);
    let mut state = read_lkg(&path)?;
    match action.as_str() {
        "status" => {}
        "mark" => {
            state.good = rest[1].clone();
            state.good_at = now;
            state.failed.clear();
            state.failed_at = 0;
            state.restored = false;
            write_lkg(&path, &state)?;
        }
        "observe" => {
            let key = &rest[1];
            if rest[2] == "1" {
                state.good = key.clone();
                state.good_at = now;
                state.failed.clear();
                state.failed_at = 0;
                state.restored = false;
            } else if state.good.is_empty() || key == &state.good {
                state.failed.clear();
                state.failed_at = 0;
                state.restored = false;
            } else if &state.failed != key {
                state.failed = key.clone();
                state.failed_at = now;
                state.restored = false;
            }
            write_lkg(&path, &state)?;
        }
        _ => unreachable!(),
    }
    let out = lkg_render(&state, now);
    if action == "observe" && out.contains("\"restore\":true") {
        state.restored = true;
        write_lkg(&path, &state)?;
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT: AtomicU64 = AtomicU64::new(0);

    fn temp_dir(name: &str) -> std::path::PathBuf {
        let n = NEXT.fetch_add(1, Ordering::SeqCst);
        let dir =
            std::env::temp_dir().join(format!("zgz-compat-{name}-{}-{n}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        dir
    }

    #[test]
    fn analyze_matches_shell_contract_and_prefers_reachable_route() {
        let out = analyze(b"a 100 1\na 120 1\nb 50 0\n").unwrap();
        assert!(out.contains("\"recommended\":\"a\""));
        assert!(out.contains("\"samples\":3"));
        assert!(out.contains("\"failures\":1"));
    }

    #[test]
    fn analyze_rejects_bad_rows() {
        assert!(analyze(b"bad id 10 1\n").is_err());
        assert!(analyze(b"a 0 1\n").is_err());
        assert!(analyze(b"a 10 2\n").is_err());
        assert!(analyze(b"a 60001 1\n").is_err());
    }

    #[test]
    fn lkg_restores_only_after_the_180_second_boundary_once() {
        let dir = temp_dir("lkg");
        let key_a = "a".repeat(64);
        let key_b = "b".repeat(64);
        let args = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let status = lkg_command(&args(&["status", dir.to_str().unwrap(), "100"])).unwrap();
        assert!(status.contains("\"restore\":false"));
        let mark =
            lkg_command(&args(&["mark", dir.to_str().unwrap(), &key_a, "1", "100"])).unwrap();
        assert!(mark.contains(&key_a));
        let first = lkg_command(&args(&[
            "observe",
            dir.to_str().unwrap(),
            &key_b,
            "0",
            "110",
        ]))
        .unwrap();
        assert!(first.contains("\"restore\":false"));
        let early = lkg_command(&args(&[
            "observe",
            dir.to_str().unwrap(),
            &key_b,
            "0",
            "289",
        ]))
        .unwrap();
        assert!(early.contains("\"restore\":false"));
        let due = lkg_command(&args(&[
            "observe",
            dir.to_str().unwrap(),
            &key_b,
            "0",
            "290",
        ]))
        .unwrap();
        assert!(due.contains("\"restore\":true"));
        let after = lkg_command(&args(&[
            "observe",
            dir.to_str().unwrap(),
            &key_b,
            "0",
            "291",
        ]))
        .unwrap();
        assert!(after.contains("\"restore\":false"));
        assert!(after.contains("\"restored\":true"));
    }

    #[test]
    fn lkg_rejects_symlinked_directory() {
        let dir = temp_dir("symlink");
        let target = dir.join("target");
        std::fs::create_dir(&target).unwrap();
        let link = dir.join("link");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        let args = vec![
            "status".to_string(),
            link.to_str().unwrap().to_string(),
            "1".to_string(),
        ];
        assert!(lkg_command(&args).is_err());
        assert!(!target.join("lkg.state").exists());
    }
}
