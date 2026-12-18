// SPDX-License-Identifier: AGPL-3.0-or-later
use std::collections::BTreeMap;
use std::env;
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

const MAX_ROWS: usize = 256;
const MAX_LINE: usize = 256;
const MAX_INPUT: usize = 65536;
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

fn parse(input: &[u8]) -> Result<Vec<Sample>, String> {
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
    let idx = ((sorted.len() * pct + 99) / 100).saturating_sub(1);
    sorted[idx]
}

fn score(samples: &[Sample]) -> Vec<Score> {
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

fn analyze(input: &[u8]) -> Result<String, String> {
    let samples = parse(input)?;
    let scores = score(&samples);
    let recommended = scores
        .iter()
        .find(|s| s.streak < 3 && s.count > s.failures)
        .map(|s| s.id.as_str())
        .unwrap_or("");
    let rows = scores.iter().map(|s| format!("{{\"id\":\"{}\",\"samples\":{},\"failures\":{},\"streak\":{},\"median_ms\":{},\"p95_ms\":{},\"ewma_ms\":{},\"score\":{}}}", s.id, s.count, s.failures, s.streak, s.median, s.p95, s.ewma, s.score)).collect::<Vec<_>>().join(",");
    Ok(format!(
        "{{\"ok\":true,\"samples\":{},\"recommended\":\"{}\",\"routes\":[{}]}}",
        samples.len(),
        recommended,
        rows
    ))
}

#[derive(Debug, Default, PartialEq, Eq)]
struct Lkg {
    good: String,
    good_at: u64,
    failed: String,
    failed_at: u64,
    restored: bool,
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn private_dir(path: &Path) -> Result<(), String> {
    if !path.is_absolute()
        || path
            .components()
            .any(|c| matches!(c, std::path::Component::ParentDir))
    {
        return Err("state path must be absolute without dot-dot components".into());
    }
    let mut ancestors: Vec<_> = path.ancestors().collect();
    ancestors.reverse();
    for current in ancestors {
        let meta = match fs::symlink_metadata(current) {
            Ok(m) => m,
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                DirBuilder::new()
                    .mode(0o700)
                    .create(current)
                    .map_err(|_| "cannot create state directory")?;
                fs::symlink_metadata(current).map_err(|_| "state metadata unavailable")?
            }
            Err(_) => return Err("state metadata unavailable".into()),
        };
        if !meta.is_dir() || meta.file_type().is_symlink() {
            return Err("state path is not a real directory".into());
        }
        if current == path {
            if meta.uid() != unsafe { libc_uid() } || meta.permissions().mode() & 0o022 != 0 {
                return Err("state directory is unsafe".into());
            }
            if meta.permissions().mode() & 0o077 != 0 {
                fs::set_permissions(current, fs::Permissions::from_mode(0o700))
                    .map_err(|_| "cannot secure state directory")?;
            }
        } else if meta.permissions().mode() & 0o022 != 0 && meta.permissions().mode() & 0o1000 == 0
        {
            return Err("state ancestor is writable without sticky protection".into());
        }
    }
    Ok(())
}

// Rust std does not expose geteuid; the process is always run as the router
// administrator. This libc call is only used for ownership checks, not network.
extern "C" {
    fn geteuid() -> u32;
}
unsafe fn libc_uid() -> u32 {
    geteuid()
}

fn read_lkg(path: &Path) -> Result<Lkg, String> {
    let meta = match fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Lkg::default()),
        Err(_) => return Err("cannot inspect LKG state".into()),
    };
    if !meta.is_file()
        || meta.file_type().is_symlink()
        || meta.permissions().mode() & 0o077 != 0
        || meta.uid() != unsafe { libc_uid() }
        || meta.len() > 512
    {
        return Err("unsafe LKG state".into());
    }
    let data = fs::read(path).map_err(|_| "cannot read LKG state")?;
    let text = std::str::from_utf8(&data).map_err(|_| "invalid LKG state")?;
    let fields: Vec<_> = text.trim_end_matches('\n').split('|').collect();
    if fields.len() != 5
        || (fields[0] != "-" && !valid_id(fields[0]))
        || (fields[2] != "-" && !valid_id(fields[2]))
        || !matches!(fields[4], "0" | "1")
    {
        return Err("invalid LKG state".into());
    }
    Ok(Lkg {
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

fn write_lkg(path: &Path, state: &Lkg) -> Result<(), String> {
    let parent = path.parent().ok_or("invalid LKG path")?;
    private_dir(parent)?;
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let temp = parent.join(format!(".lkg-{}-{}.tmp", std::process::id(), nonce));
    let mut options = OpenOptions::new();
    options.write(true).create_new(true).mode(0o600);
    let mut file = options.open(&temp).map_err(|_| "cannot create LKG state")?;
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
    if file
        .write_all(data.as_bytes())
        .and_then(|_| file.sync_all())
        .is_err()
    {
        let _ = fs::remove_file(&temp);
        return Err("cannot persist LKG state".into());
    }
    drop(file);
    if fs::rename(&temp, path).is_err() {
        let _ = fs::remove_file(&temp);
        return Err("cannot replace LKG state".into());
    }
    if let Ok(dir) = File::open(parent) {
        let _ = dir.sync_all();
    }
    Ok(())
}

fn lkg(action: &str, dir: &str, key: &str, healthy: bool, epoch: u64) -> Result<String, String> {
    let path = Path::new(dir).join("lkg.state");
    private_dir(Path::new(dir))?;
    let mut state = read_lkg(&path)?;
    if action == "mark" {
        if !valid_id(key) {
            return Err("invalid route key".into());
        }
        state.good = key.into();
        state.good_at = epoch;
        state.failed.clear();
        state.failed_at = 0;
        state.restored = false;
        write_lkg(&path, &state)?;
    } else if action == "observe" {
        if !valid_id(key) {
            return Err("invalid route key".into());
        }
        if healthy {
            state.good = key.into();
            state.good_at = epoch;
            state.failed.clear();
            state.failed_at = 0;
            state.restored = false;
        } else if state.good.is_empty() || key == state.good {
            state.failed.clear();
            state.failed_at = 0;
            state.restored = false;
        } else if state.failed != key {
            state.failed = key.into();
            state.failed_at = epoch;
            state.restored = false;
        }
        write_lkg(&path, &state)?;
    } else if action != "status" {
        return Err("unknown LKG action".into());
    }
    let elapsed = if state.failed_at > 0 && epoch >= state.failed_at {
        epoch - state.failed_at
    } else {
        0
    };
    let restore = !state.good.is_empty()
        && !state.failed.is_empty()
        && state.failed != state.good
        && elapsed >= LKG_SECONDS
        && !state.restored;
    if restore && action == "observe" {
        state.restored = true;
        write_lkg(&path, &state)?;
    }
    Ok(format!("{{\"ok\":true,\"route\":\"{}\",\"good_at\":{},\"failed\":\"{}\",\"elapsed\":{},\"restore\":{},\"restored\":{}}}", state.good, state.good_at, state.failed, elapsed, restore, state.restored))
}

fn doctor(paths: &[String]) -> String {
    let mut result = Vec::new();
    for raw in paths.iter().take(32) {
        let path = Path::new(raw);
        let safe = path.is_absolute()
            && !path
                .components()
                .any(|c| matches!(c, std::path::Component::ParentDir));
        let meta = if safe {
            fs::symlink_metadata(path).ok()
        } else {
            None
        };
        let (exists, readable, executable) = meta
            .map(|m| {
                (
                    true,
                    m.permissions().mode() & 0o400 != 0,
                    m.permissions().mode() & 0o111 != 0,
                )
            })
            .unwrap_or((false, false, false));
        let escaped = raw
            .chars()
            .map(|c| {
                if c == '\\' {
                    "\\\\".into()
                } else if c == '"' {
                    "\\\"".into()
                } else if c.is_control() {
                    format!("\\u{:04x}", c as u32)
                } else {
                    c.to_string()
                }
            })
            .collect::<String>();
        result.push(format!(
            "{{\"path\":\"{}\",\"exists\":{},\"readable\":{},\"executable\":{}}}",
            escaped, exists, readable, executable
        ));
    }
    format!("{{\"ok\":true,\"checks\":[{}]}}", result.join(","))
}

fn usage() -> String {
    "usage: zgz-brain analyze | doctor PATH... | lkg mark|observe|status DIR [KEY] [0|1] [EPOCH]"
        .into()
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let result = match args.first().map(String::as_str) {
        Some("analyze") => {
            let mut bytes = Vec::new();
            io::stdin()
                .lock()
                .take((MAX_INPUT + 1) as u64)
                .read_to_end(&mut bytes)
                .map_err(|_| "cannot read stdin".to_string())
                .and_then(|_| analyze(&bytes))
        }
        Some("doctor") => Ok(doctor(&args[1..])),
        Some("lkg") if args.len() >= 3 => {
            let epoch = if args.len() >= 6 {
                number(&args[5])
            } else {
                Ok(now())
            };
            epoch.and_then(|e| {
                lkg(
                    &args[1],
                    &args[2],
                    args.get(3).map(String::as_str).unwrap_or(""),
                    args.get(4).map(String::as_str) == Some("1"),
                    e,
                )
            })
        }
        _ => Err(usage()),
    };
    match result {
        Ok(text) => println!("{}", text),
        Err(e) => {
            eprintln!("zgz-brain: {}", e);
            std::process::exit(2);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn deterministic_scores_and_quarantine() {
        let a = analyze(b"a 100 1\na 120 1\na 0 0\nb 80 1\nb 90 1\n").unwrap();
        assert!(a.contains("\"recommended\":\"b\""));
        assert!(a.contains("\"p95_ms\":120"));
        assert!(analyze(b"a 0 0\na 0 0\na 0 0\n")
            .unwrap()
            .contains("\"recommended\":\"\""));
    }
    #[test]
    fn bounded_and_rejects_malformed() {
        assert!(parse(b"a 0 1").is_err());
        assert!(parse(b"a 1 2").is_err());
        assert!(parse(b"a 60001 1").is_err());
        assert!(parse(b"a 1 1\na 1 1\n").is_ok());
        assert!(parse(&vec![b'a'; MAX_INPUT + 1]).is_err());
    }
    #[test]
    fn private_dir_rejects_symlink_ancestors() {
        use std::os::unix::fs::symlink;
        let dir = env::temp_dir().join(format!("zgz-brain-symlink-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir(&dir).unwrap();
        fs::create_dir(dir.join("target")).unwrap();
        symlink(dir.join("target"), dir.join("link")).unwrap();
        assert!(private_dir(&dir.join("link/state")).is_err());
        assert!(!dir.join("target/state").exists());
        fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn lkg_waits_for_exact_180_seconds() {
        let dir = env::temp_dir().join(format!("zgz-brain-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir(&dir).unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();
        let p = dir.to_str().unwrap();
        assert!(lkg("mark", p, "old", true, 100)
            .unwrap()
            .contains("\"restore\":false"));
        assert!(lkg("observe", p, "new", false, 110)
            .unwrap()
            .contains("\"restore\":false"));
        assert!(lkg("observe", p, "new", false, 289)
            .unwrap()
            .contains("\"restore\":false"));
        assert!(lkg("observe", p, "new", false, 290)
            .unwrap()
            .contains("\"restore\":true"));
        assert!(lkg("observe", p, "new", false, 291)
            .unwrap()
            .contains("\"restore\":false"));
        assert!(lkg("observe", p, "new", true, 292)
            .unwrap()
            .contains("\"route\":\"new\""));
        fs::remove_dir_all(dir).unwrap();
    }
}
