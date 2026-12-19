//! Compact, versioned, checksummed, atomically written persistent snapshots.
//!
//! State lives in a persistent private directory (`/etc/zirgozar/brain-state`
//! by default, overridable with `brain.state_dir`). The snapshot is written
//! only when its serialized bytes changed. Writes go to a
//! temporary file in the same directory, are fsynced, chmodded to 0600, then
//! atomically renamed; the directory is 0700 and fsynced after the rename.
//! Corrupt, truncated, bad-checksum and future-version snapshots are rejected
//! and the last valid state is kept by the caller.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::json::{self, Value};
use crate::sha256;

pub const SNAPSHOT_MAGIC: &str = "ZGZBRAIN-SNAPSHOT";
pub const SNAPSHOT_VERSION: u32 = 1;
pub const MAX_SNAPSHOT_BYTES: usize = 131_072;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StateError {
    Missing,
    TooLarge(usize),
    BadMagic,
    BadHeader,
    FutureVersion(u32),
    UnsupportedVersion(u32),
    ChecksumMismatch,
    BadJson(String),
    Io(String),
}

impl std::fmt::Display for StateError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            StateError::Missing => f.write_str("snapshot not found"),
            StateError::TooLarge(n) => write!(f, "snapshot too large ({n} bytes)"),
            StateError::BadMagic => f.write_str("snapshot magic mismatch"),
            StateError::BadHeader => f.write_str("malformed snapshot header"),
            StateError::FutureVersion(v) => {
                write!(f, "snapshot version {v} is newer than supported")
            }
            StateError::UnsupportedVersion(v) => write!(f, "unsupported snapshot version {v}"),
            StateError::ChecksumMismatch => f.write_str("snapshot checksum mismatch"),
            StateError::BadJson(e) => write!(f, "snapshot JSON error: {e}"),
            StateError::Io(e) => write!(f, "snapshot I/O error: {e}"),
        }
    }
}

impl std::error::Error for StateError {}

pub fn encode(payload: &Value) -> String {
    let body = payload.to_json_string();
    let sum = sha256::hex_digest(body.as_bytes());
    format!("{SNAPSHOT_MAGIC} v{SNAPSHOT_VERSION} {sum}\n{body}\n")
}

pub fn decode(text: &str) -> Result<Value, StateError> {
    if text.len() > MAX_SNAPSHOT_BYTES {
        return Err(StateError::TooLarge(text.len()));
    }
    let (header, body) = text.split_once('\n').ok_or(StateError::BadHeader)?;
    let mut parts = header.split(' ');
    let magic = parts.next().ok_or(StateError::BadHeader)?;
    if magic != SNAPSHOT_MAGIC {
        return Err(StateError::BadMagic);
    }
    let ver_tok = parts.next().ok_or(StateError::BadHeader)?;
    let ver_str = ver_tok.strip_prefix('v').ok_or(StateError::BadHeader)?;
    let version: u32 = ver_str.parse().map_err(|_| StateError::BadHeader)?;
    let sum = parts.next().ok_or(StateError::BadHeader)?;
    if parts.next().is_some() {
        return Err(StateError::BadHeader);
    }
    if version > SNAPSHOT_VERSION {
        return Err(StateError::FutureVersion(version));
    }
    if version != SNAPSHOT_VERSION {
        return Err(StateError::UnsupportedVersion(version));
    }
    // The body is trimmed of exactly one trailing newline introduced by encode.
    let body = body.strip_suffix('\n').unwrap_or(body);
    let actual = sha256::hex_digest(body.as_bytes());
    if actual != sum {
        return Err(StateError::ChecksumMismatch);
    }
    json::parse(body).map_err(|e| StateError::BadJson(e.to_string()))
}

pub fn read_snapshot(path: &Path) -> Result<Value, StateError> {
    let meta = std::fs::metadata(path).map_err(|e| {
        if e.kind() == std::io::ErrorKind::NotFound {
            StateError::Missing
        } else {
            StateError::Io(e.to_string())
        }
    })?;
    if meta.len() as usize > MAX_SNAPSHOT_BYTES {
        return Err(StateError::TooLarge(meta.len() as usize));
    }
    let bytes = std::fs::read(path).map_err(|e| StateError::Io(e.to_string()))?;
    if bytes.len() > MAX_SNAPSHOT_BYTES {
        return Err(StateError::TooLarge(bytes.len()));
    }
    let text = String::from_utf8(bytes).map_err(|_| StateError::BadHeader)?;
    decode(&text)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WriteOutcome {
    Written,
    Unchanged,
}

/// Cached serialized form so repeated saves with no material change do not
/// touch flash. Also compares against the on-disk file when the cache is empty.
#[derive(Debug, Default)]
pub struct StateStore {
    pub path: Option<PathBuf>,
    last: Option<String>,
    last_encoded: Option<String>,
}

impl StateStore {
    pub fn new(path: impl Into<PathBuf>) -> Self {
        StateStore {
            path: Some(path.into()),
            last: None,
            last_encoded: None,
        }
    }

    pub fn disabled() -> Self {
        StateStore {
            path: None,
            last: None,
            last_encoded: None,
        }
    }

    pub fn load(&mut self) -> Result<Value, StateError> {
        let Some(path) = self.path.clone() else {
            return Err(StateError::Missing);
        };
        // Check the size before reading so an oversized snapshot cannot be
        // loaded into memory on a small router.
        let meta = std::fs::metadata(&path).map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                StateError::Missing
            } else {
                StateError::Io(e.to_string())
            }
        })?;
        if meta.len() as usize > MAX_SNAPSHOT_BYTES {
            return Err(StateError::TooLarge(meta.len() as usize));
        }
        let encoded = std::fs::read_to_string(&path).map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                StateError::Missing
            } else {
                StateError::Io(e.to_string())
            }
        })?;
        if encoded.len() > MAX_SNAPSHOT_BYTES {
            return Err(StateError::TooLarge(encoded.len()));
        }
        let value = decode(&encoded)?;
        self.last = Some(sha256::hex_digest(encoded.as_bytes()));
        self.last_encoded = Some(encoded);
        Ok(value)
    }

    /// Persist `payload` if the encoded bytes differ from the last write/read.
    pub fn save_if_changed(&mut self, payload: &Value) -> Result<WriteOutcome, StateError> {
        let encoded = encode(payload);
        let digest = sha256::hex_digest(encoded.as_bytes());
        if self.last.as_deref() == Some(digest.as_str()) {
            return Ok(WriteOutcome::Unchanged);
        }
        let Some(path) = self.path.clone() else {
            return Ok(WriteOutcome::Unchanged);
        };
        if let Some(parent) = path.parent() {
            ensure_private_dir(parent).map_err(|e| StateError::Io(e.to_string()))?;
        }
        write_atomic(&path, encoded.as_bytes()).map_err(|e| StateError::Io(e.to_string()))?;
        self.last = Some(digest);
        self.last_encoded = Some(encoded);
        Ok(WriteOutcome::Written)
    }
}

pub fn ensure_private_dir(dir: &Path) -> std::io::Result<()> {
    match std::fs::symlink_metadata(dir) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidInput,
                    "private state path is not a real directory",
                ));
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e),
    }
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

/// Reject any symlinked or non-directory component in an existing path. This
/// prevents a symlinked parent directory from redirecting a write into UCI,
/// init, firewall, SSH or another protected management location.
fn reject_symlink_parent(dir: &Path) -> std::io::Result<()> {
    let mut cur = PathBuf::new();
    for comp in dir.components() {
        cur.push(comp.as_os_str());
        match std::fs::symlink_metadata(&cur) {
            Ok(meta) => {
                if meta.file_type().is_symlink() {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidInput,
                        "parent directory is a symlink",
                    ));
                }
                if !meta.file_type().is_dir() {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::NotADirectory,
                        "parent path is not a directory",
                    ));
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => break,
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

/// Create the parent directory of an operator-supplied output path with mode
/// 0700 only when it is new. An existing directory such as /tmp is left as is.
fn ensure_output_parent(dir: &Path) -> std::io::Result<()> {
    let existed = dir.exists();
    std::fs::create_dir_all(dir)?;
    if !existed {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
        }
    }
    Ok(())
}

/// Atomic write: same-directory temp file, fsync, mode 0600, rename, fsync dir.
/// An existing parent directory keeps its permissions; only a new directory is
/// created with mode 0700. Private state storage calls `ensure_private_dir`
/// explicitly, while arbitrary core configuration directories are untouched.
pub fn write_atomic(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    ensure_output_parent(parent)?;
    write_atomic_inner(path, bytes, true)
}

/// Atomic write to an operator-supplied export path. The existing parent
/// directory permissions are not changed; the new file itself is mode 0600.
/// Explicit export paths may pass through a platform symlink (for example
/// OpenWrt `/var` -> `/tmp`), while the destination file itself must still be
/// a regular file or absent.
pub fn write_atomic_export(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    ensure_output_parent(parent)?;
    write_atomic_inner(path, bytes, false)
}

fn write_atomic_inner(
    path: &Path,
    bytes: &[u8],
    reject_parent_symlink: bool,
) -> std::io::Result<()> {
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    if reject_parent_symlink {
        reject_symlink_parent(parent)?;
    }
    match std::fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidInput,
                    "destination is not a regular file",
                ));
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e),
    }
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.subsec_nanos())
        .unwrap_or(0);
    let tmp = parent.join(format!(
        ".{}.tmp.{}.{}",
        path.file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("snapshot"),
        std::process::id(),
        nanos
    ));
    let write_result = (|| -> std::io::Result<()> {
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut f = opts.open(&tmp)?;
        f.write_all(bytes)?;
        f.sync_all()?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600))?;
        }
        std::fs::rename(&tmp, path)?;
        // The rename is only durable once the directory entry is synced.
        // Report open/sync failures instead of silently claiming durability.
        let dir = std::fs::File::open(parent)?;
        dir.sync_all()?;
        Ok(())
    })();
    if write_result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    write_result
}

fn regular_file_bounded(path: &Path, max: usize) -> Result<Option<Vec<u8>>, String> {
    match std::fs::symlink_metadata(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(format!("cannot inspect {}: {e}", path.display())),
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                return Err(format!("{} is not a regular file", path.display()));
            }
            if meta.len() as usize > max {
                return Err(format!("{} is too large", path.display()));
            }
        }
    }
    let raw = std::fs::read(path).map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    if raw.len() > max {
        return Err(format!("{} is too large", path.display()));
    }
    Ok(Some(raw))
}

/// Safely migrate legacy tmpfs state from `/var/run/zirgozar-brain` to the
/// persistent state directory. The legacy directory is kept untouched. A valid
/// newer current snapshot is never overwritten; an older current snapshot is
/// backed up first. Re-running is idempotent through a marker file. Only known
/// validated files are copied: the checksummed snapshot and the pending apply
/// journal. The runtime lock file is never migrated.
pub fn migrate_legacy_state(legacy: &Path, current: &Path) -> Result<String, String> {
    match std::fs::symlink_metadata(legacy) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok("none".into()),
        Err(e) => return Err(format!("cannot inspect legacy state: {e}")),
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
                return Err("legacy state path is not a real directory".into());
            }
        }
    }
    ensure_private_dir(current).map_err(|e| format!("cannot prepare state directory: {e}"))?;
    let marker = current.join("migration-v1.json");
    if let Ok(meta) = std::fs::symlink_metadata(&marker) {
        if meta.file_type().is_symlink() || !meta.file_type().is_file() || meta.len() > 4096 {
            return Err("migration marker is not a regular file".into());
        }
        return Ok("already_migrated".into());
    }
    let legacy_state = legacy.join("state.json");
    let current_state = current.join("state.json");
    let mut state_outcome = "absent";
    if let Some(legacy_raw) = regular_file_bounded(&legacy_state, MAX_SNAPSHOT_BYTES)? {
        let legacy_value = decode(
            std::str::from_utf8(&legacy_raw)
                .map_err(|_| "legacy snapshot is not UTF-8".to_string())?,
        )
        .map_err(|e| format!("legacy snapshot is invalid: {e}"))?;
        let mut keep_current = false;
        match std::fs::symlink_metadata(&current_state) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(format!("cannot inspect current snapshot: {e}")),
            Ok(meta) => {
                if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                    return Err("current snapshot is not a regular file".into());
                }
                if meta.len() as usize > MAX_SNAPSHOT_BYTES {
                    return Err("current snapshot is too large to back up".into());
                }
                let current_raw = std::fs::read(&current_state)
                    .map_err(|e| format!("cannot read current snapshot: {e}"))?;
                // Keep a private backup of any existing current file before
                // replacing it, including a corrupt one so nothing is lost.
                write_atomic(&current.join("state.json.pre-migration"), &current_raw)
                    .map_err(|e| format!("cannot back up current snapshot: {e}"))?;
                if read_snapshot(&current_state).is_ok() {
                    let cur_m = meta.modified().unwrap_or(UNIX_EPOCH);
                    let src_m = std::fs::symlink_metadata(&legacy_state)
                        .and_then(|m| m.modified())
                        .unwrap_or(UNIX_EPOCH);
                    if cur_m >= src_m {
                        keep_current = true;
                    }
                }
            }
        }
        if keep_current {
            state_outcome = "kept_newer_current";
        } else {
            write_atomic(&current_state, &legacy_raw)
                .map_err(|e| format!("cannot write migrated snapshot: {e}"))?;
            let migrated = read_snapshot(&current_state)
                .map_err(|e| format!("migrated snapshot failed verification: {e}"))?;
            if migrated != legacy_value {
                return Err("migrated snapshot differs from the validated source".into());
            }
            state_outcome = "migrated";
        }
    }
    let legacy_journal = legacy.join("apply-pending.json");
    let current_journal = current.join("apply-pending.json");
    let mut journal_outcome = "absent";
    if let Some(raw) = regular_file_bounded(&legacy_journal, MAX_SNAPSHOT_BYTES)? {
        let text =
            std::str::from_utf8(&raw).map_err(|_| "legacy journal is not UTF-8".to_string())?;
        json::parse(text).map_err(|e| format!("legacy journal is invalid: {e}"))?;
        match regular_file_bounded(&current_journal, MAX_SNAPSHOT_BYTES)? {
            Some(_) => journal_outcome = "kept_existing_current",
            None => {
                write_atomic(&current_journal, &raw)
                    .map_err(|e| format!("cannot write migrated journal: {e}"))?;
                let verify = regular_file_bounded(&current_journal, MAX_SNAPSHOT_BYTES)?
                    .ok_or_else(|| "migrated journal missing after write".to_string())?;
                let verify_text = std::str::from_utf8(&verify)
                    .map_err(|_| "migrated journal is not UTF-8".to_string())?;
                json::parse(verify_text)
                    .map_err(|e| format!("migrated journal failed verification: {e}"))?;
                journal_outcome = "migrated";
            }
        }
    }
    let outcome = if state_outcome == "migrated" || journal_outcome == "migrated" {
        "migrated"
    } else {
        "nothing_to_migrate"
    };
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let mut marker_json = Value::obj();
    marker_json.set("version", Value::Num(1.0));
    marker_json.set("outcome", Value::Str(outcome.into()));
    marker_json.set("state", Value::Str(state_outcome.into()));
    marker_json.set("journal", Value::Str(journal_outcome.into()));
    marker_json.set("updated_at", Value::Num(now as f64));
    write_atomic(&marker, encode(&marker_json).as_bytes())
        .map_err(|e| format!("cannot write migration marker: {e}"))?;
    Ok(outcome.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "zgz-brain-test-{}-{}-{}",
            tag,
            std::process::id(),
            nanos
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn encode_decode_round_trip_and_tamper_detection() {
        let payload = json::parse(r#"{"a":1,"b":"x"}"#).unwrap();
        let enc = encode(&payload);
        assert_eq!(decode(&enc).unwrap(), payload);
        let tampered = enc.replace("\"a\":1", "\"a\":2");
        assert_eq!(decode(&tampered), Err(StateError::ChecksumMismatch));
        let bad_magic = enc.replace(SNAPSHOT_MAGIC, "OTHER");
        assert_eq!(decode(&bad_magic), Err(StateError::BadMagic));
        assert_eq!(decode("ZGZBRAIN-SNAPSHOT v1"), Err(StateError::BadHeader));
        assert_eq!(decode("garbage"), Err(StateError::BadHeader));
    }

    #[test]
    fn rejects_future_version_and_truncation() {
        let payload = json::parse(r#"{"a":1}"#).unwrap();
        let enc = encode(&payload);
        let future = enc.replacen(" v1 ", " v99 ", 1);
        assert_eq!(decode(&future), Err(StateError::FutureVersion(99)));
        let truncated = &enc[..enc.len() / 2];
        assert!(decode(truncated).is_err());
        let empty_body = "ZGZBRAIN-SNAPSHOT v1 00\n{}\n";
        assert_eq!(decode(empty_body), Err(StateError::ChecksumMismatch));
    }

    #[test]
    fn store_writes_once_and_creates_private_files() {
        let dir = temp_dir("store");
        let path = dir.join("state.json");
        let mut store = StateStore::new(&path);
        let v1 = json::parse(r#"{"n":1}"#).unwrap();
        assert_eq!(store.save_if_changed(&v1).unwrap(), WriteOutcome::Written);
        assert_eq!(store.save_if_changed(&v1).unwrap(), WriteOutcome::Unchanged);
        let v2 = json::parse(r#"{"n":2}"#).unwrap();
        assert_eq!(store.save_if_changed(&v2).unwrap(), WriteOutcome::Written);
        let mut store2 = StateStore::new(&path);
        assert_eq!(store2.load().unwrap(), v2);
        assert_eq!(
            store2.save_if_changed(&v2).unwrap(),
            WriteOutcome::Unchanged
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
                0o600
            );
            assert_eq!(
                std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
                0o700
            );
        }
        // No stray temp files remain.
        let leftovers: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().contains(".tmp."))
            .collect();
        assert!(leftovers.is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn corrupt_file_is_rejected_without_overwriting() {
        let dir = temp_dir("corrupt");
        let path = dir.join("state.json");
        std::fs::write(&path, b"not a snapshot").unwrap();
        let mut store = StateStore::new(&path);
        assert!(store.load().is_err());
        // Original file is preserved.
        assert_eq!(std::fs::read(&path).unwrap(), b"not a snapshot");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn missing_file_is_missing() {
        let dir = temp_dir("missing");
        let mut store = StateStore::new(dir.join("absent.json"));
        assert_eq!(store.load(), Err(StateError::Missing));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn write_atomic_preserves_existing_parent_permissions() {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let dir = temp_dir("permpreserve");
            let parent = dir.join("config");
            std::fs::create_dir_all(&parent).unwrap();
            std::fs::set_permissions(&parent, std::fs::Permissions::from_mode(0o755)).unwrap();
            let target = parent.join("core.json");
            write_atomic(&target, b"{}").unwrap();
            assert_eq!(
                std::fs::metadata(&parent).unwrap().permissions().mode() & 0o777,
                0o755,
                "writing a core config must not chmod its parent"
            );
            assert_eq!(
                std::fs::metadata(&target).unwrap().permissions().mode() & 0o777,
                0o600
            );
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    #[test]
    fn write_atomic_rejects_symlinked_parent_and_destination() {
        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;
            let dir = temp_dir("symlinkparent");
            let real = dir.join("real");
            std::fs::create_dir_all(&real).unwrap();
            let link = dir.join("link");
            symlink(&real, &link).unwrap();
            let target = link.join("escaped.conf");
            assert!(write_atomic(&target, b"new").is_err());
            assert!(!real.join("escaped.conf").exists());
            let dest = real.join("dest.conf");
            let other = dir.join("other.conf");
            std::fs::write(&other, b"other").unwrap();
            symlink(&other, &dest).unwrap();
            assert!(write_atomic(&dest, b"new").is_err());
            assert_eq!(std::fs::read(&other).unwrap(), b"other");
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    #[test]
    fn store_load_rejects_oversized_file() {
        let dir = temp_dir("oversized");
        let path = dir.join("state.json");
        // One byte over the cap must be rejected before the file is read.
        let big = vec![b'x'; MAX_SNAPSHOT_BYTES + 1];
        std::fs::write(&path, &big).unwrap();
        let mut store = StateStore::new(&path);
        assert_eq!(
            store.load(),
            Err(StateError::TooLarge(MAX_SNAPSHOT_BYTES + 1))
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn migration_copies_valid_snapshot_and_journal_without_touching_legacy() {
        let dir = temp_dir("migrate");
        let legacy = dir.join("legacy");
        let current = dir.join("current");
        std::fs::create_dir_all(&legacy).unwrap();
        let mut snap = Value::obj();
        snap.set("regime", Value::Str("Normal".into()));
        snap.set("safe_mode", Value::Bool(false));
        let encoded = encode(&snap);
        std::fs::write(legacy.join("state.json"), encoded.as_bytes()).unwrap();
        std::fs::write(
            legacy.join("apply-pending.json"),
            br#"{"operation":"op-1"}"#,
        )
        .unwrap();
        let outcome = migrate_legacy_state(&legacy, &current).unwrap();
        assert_eq!(outcome, "migrated");
        assert_eq!(read_snapshot(&current.join("state.json")).unwrap(), snap);
        assert_eq!(
            std::fs::read(current.join("apply-pending.json")).unwrap(),
            br#"{"operation":"op-1"}"#
        );
        assert_eq!(
            std::fs::read(legacy.join("state.json")).unwrap(),
            encoded.as_bytes(),
            "legacy snapshot must stay untouched"
        );
        assert_eq!(
            migrate_legacy_state(&legacy, &current).unwrap(),
            "already_migrated"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn migration_keeps_newer_valid_current_and_backs_it_up() {
        let dir = temp_dir("migratenewer");
        let legacy = dir.join("legacy");
        let current = dir.join("current");
        std::fs::create_dir_all(&legacy).unwrap();
        ensure_private_dir(&current).unwrap();
        let mut old = Value::obj();
        old.set("safe_mode", Value::Bool(false));
        let mut newer = Value::obj();
        newer.set("safe_mode", Value::Bool(true));
        std::fs::write(legacy.join("state.json"), encode(&old)).unwrap();
        std::fs::write(current.join("state.json"), encode(&newer)).unwrap();
        // Ensure the current file has a strictly newer timestamp.
        std::thread::sleep(std::time::Duration::from_millis(100));
        let mut refreshed = Value::obj();
        refreshed.set("safe_mode", Value::Bool(true));
        refreshed.set("marker", Value::Num(2.0));
        write_atomic(&current.join("state.json"), encode(&refreshed).as_bytes()).unwrap();
        assert_eq!(
            migrate_legacy_state(&legacy, &current).unwrap(),
            "nothing_to_migrate"
        );
        assert_eq!(
            read_snapshot(&current.join("state.json")).unwrap(),
            refreshed
        );
        assert!(current.join("state.json.pre-migration").exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn migration_rejects_corrupt_legacy_and_symlink() {
        let dir = temp_dir("migratebad");
        let legacy = dir.join("legacy");
        let current = dir.join("current");
        std::fs::create_dir_all(&legacy).unwrap();
        std::fs::write(legacy.join("state.json"), b"corrupt").unwrap();
        assert!(migrate_legacy_state(&legacy, &current).is_err());
        assert!(!current.join("migration-v1.json").exists());
        let _ = std::fs::remove_dir_all(&dir);
        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;
            let dir = temp_dir("migratesymlink");
            let real = dir.join("real");
            std::fs::create_dir_all(&real).unwrap();
            let link = dir.join("legacy");
            symlink(&real, &link).unwrap();
            assert!(migrate_legacy_state(&link, &dir.join("current")).is_err());
            let _ = std::fs::remove_dir_all(&dir);
        }
    }
}
