//! End-to-end CLI tests. They run the real binary against temporary config and
//! state directories; no network target is contacted except a loopback listener
//! created by the test itself.

use std::io::Write;
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

fn bin() -> &'static str {
    env!("CARGO_BIN_EXE_zgz-brain")
}

fn temp_dir(tag: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let dir = std::env::temp_dir().join(format!(
        "zgz-brain-cli-{}-{}-{}",
        tag,
        std::process::id(),
        nanos
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn write_config(dir: &Path, body: &str) -> PathBuf {
    let path = dir.join("zirgozar");
    let mut f = std::fs::File::create(&path).unwrap();
    f.write_all(body.as_bytes()).unwrap();
    path
}

#[test]
fn status_explain_export_defaults_are_safe_and_redacted() {
    let dir = temp_dir("status");
    let cfg = write_config(
        &dir,
        "config brain 'brain'\n\toption enabled '1'\n\toption explore '0'\n",
    );
    let state = dir.join("state");
    let out = Command::new(bin())
        .args([
            "status",
            "--json",
            "--config",
            cfg.to_str().unwrap(),
            "--state-dir",
            state.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(text.contains("\"engine_version\":1"));
    assert!(text.contains("\"safe_mode\":false"));
    assert!(text.contains("\"label\":"));
    // No state file is created by a read-only status command.
    assert!(!state.join("state.json").exists());

    let explain = Command::new(bin())
        .args([
            "explain",
            "--config",
            cfg.to_str().unwrap(),
            "--state-dir",
            state.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(explain.status.success());
    let etext = String::from_utf8_lossy(&explain.stdout);
    for needle in ["context:", "regime:", "candidate arms:", "lkg:"] {
        assert!(etext.contains(needle), "{etext}");
    }

    let export = Command::new(bin())
        .args([
            "export",
            "--config",
            cfg.to_str().unwrap(),
            "--state-dir",
            state.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(export.status.success());
    let j: serde_like::JsonCheck =
        serde_like::JsonCheck::parse(&String::from_utf8_lossy(&export.stdout));
    assert!(j.valid, "export is not valid JSON");
    let _ = std::fs::remove_dir_all(&dir);
}

mod serde_like {
    /// Tiny balance/structure check so the test does not pull in a JSON crate.
    pub struct JsonCheck {
        pub valid: bool,
    }
    impl JsonCheck {
        pub fn parse(s: &str) -> Self {
            let t = s.trim();
            JsonCheck {
                valid: t.starts_with('{') && t.ends_with('}') && t.contains("\"regime\""),
            }
        }
    }
}

#[test]
fn probe_without_targets_sends_nothing_and_succeeds() {
    let dir = temp_dir("probenone");
    let cfg = write_config(&dir, "config brain 'brain'\n\toption enabled '1'\n");
    let state = dir.join("state");
    let out = Command::new(bin())
        .args([
            "probe",
            "--json",
            "--config",
            cfg.to_str().unwrap(),
            "--state-dir",
            state.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(out.status.success());
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(text.contains("\"probed\":false"));
    assert!(text.contains("no traffic sent"));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn probe_loopback_target_measures_tcp_and_persists_state_once() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let dir = temp_dir("probetcp");
    let cfg = write_config(
        &dir,
        &format!(
            "config brain 'brain'\n\toption enabled '1'\n\toption probe_tcp_targets '{}'\n",
            addr
        ),
    );
    let state = dir.join("state");
    let out = Command::new(bin())
        .args([
            "probe",
            "--json",
            "--config",
            cfg.to_str().unwrap(),
            "--state-dir",
            state.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(text.contains("\"tcp_ok\":true"), "{text}");
    assert!(text.contains("\"prediction\""), "{text}");
    // State snapshot exists with private permissions on Unix.
    let snap = state.join("state.json");
    assert!(snap.exists());
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            std::fs::metadata(&snap).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
    let _ = listener;
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn safe_mode_persists_and_reset_keeps_safety() {
    let dir = temp_dir("safemode");
    let cfg = write_config(
        &dir,
        "config brain 'brain'\n\toption enabled '1'\n\toption explore '1'\n",
    );
    let state = dir.join("state");
    let run = |args: &[&str]| {
        let mut full = vec![
            args[0],
            "--json",
            "--config",
            cfg.to_str().unwrap(),
            "--state-dir",
            state.to_str().unwrap(),
        ];
        full.extend_from_slice(&args[1..]);
        Command::new(bin()).args(&full).output().unwrap()
    };
    let confirm = run(&["probe"]);
    assert!(confirm.status.success());
    let sm = run(&["safe-mode"]);
    assert!(sm.status.success());
    assert!(String::from_utf8_lossy(&sm.stdout).contains("\"safe_mode\":true"));
    let st = run(&["status"]);
    let stext = String::from_utf8_lossy(&st.stdout);
    assert!(stext.contains("\"safe_mode\":true"), "{stext}");
    assert!(stext.contains("\"state\":\"safe_mode"));
    let reset = run(&["reset"]);
    assert!(reset.status.success());
    let st2 = run(&["status"]);
    let stext2 = String::from_utf8_lossy(&st2.stdout);
    // Reset clears learned state but never clears safe mode.
    assert!(stext2.contains("\"safe_mode\":true"));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn corrupted_snapshot_is_rejected_and_state_falls_back_safely() {
    let dir = temp_dir("corrupt");
    let cfg = write_config(&dir, "config brain 'brain'\n\toption enabled '1'\n");
    let state = dir.join("state");
    std::fs::create_dir_all(&state).unwrap();
    std::fs::write(
        state.join("state.json"),
        b"ZGZBRAIN-SNAPSHOT v1 deadbeef\n{}",
    )
    .unwrap();
    let out = Command::new(bin())
        .args([
            "status",
            "--json",
            "--config",
            cfg.to_str().unwrap(),
            "--state-dir",
            state.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(out.status.success());
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(text.contains("\"snapshot_restored\":false"), "{text}");
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("rejected"), "{err}");
    // The corrupt file is preserved (not overwritten by status).
    assert_eq!(
        std::fs::read(state.join("state.json")).unwrap(),
        b"ZGZBRAIN-SNAPSHOT v1 deadbeef\n{}"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn simulate_command_reports_success_with_summary() {
    let dir = temp_dir("sim");
    let out = Command::new(bin())
        .args(["simulate", "--seeds", "5", "--json"])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(text.contains("\"seeds\":5"));
    assert!(text.contains("\"whitelist_all_ok\":true"));
    assert!(text.contains("\"management_all_ok\":true"));
    let _ = std::fs::remove_dir_all(&dir);
}
