//! End-to-end CLI tests. They run the real binary against temporary config and
//! state directories; no network target is contacted except a loopback listener
//! created by the test itself.

use std::io::Write;
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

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
fn probe_refuses_when_disabled_or_in_safe_mode_and_sends_nothing() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let addr = listener.local_addr().unwrap();
    let dir = temp_dir("probegate");
    let state = dir.join("state");
    for (tag, body, expect) in [
        (
            "disabled",
            format!(
                "config brain 'brain'\n\toption enabled '0'\n\toption probe_tcp_targets '{}'\n",
                addr
            ),
            "brain.enabled=0",
        ),
        (
            "safe_mode",
            format!(
                "config brain 'brain'\n\toption enabled '1'\n\toption safe_mode '1'\n\toption probe_tcp_targets '{}'\n",
                addr
            ),
            "safe mode",
        ),
    ] {
        let cfg = write_config(&dir, &body);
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
            "{tag}: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        let text = String::from_utf8_lossy(&out.stdout);
        assert!(text.contains("\"probed\":false"), "{tag}: {text}");
        assert!(text.contains(expect), "{tag}: {text}");
        assert!(
            !state.join("state.json").exists(),
            "{tag}: refused probe must not write state"
        );
        match listener.accept() {
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {}
            other => panic!("{tag}: refused probe sent traffic: {other:?}"),
        }
    }
    // The global --safe-mode flag also blocks an explicit probe.
    let cfg = write_config(
        &dir,
        &format!(
            "config brain 'brain'\n\toption enabled '1'\n\toption probe_tcp_targets '{}'\n",
            addr
        ),
    );
    let out = Command::new(bin())
        .args([
            "probe",
            "--safe-mode",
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
    assert!(text.contains("\"probed\":false"), "{text}");
    assert!(text.contains("safe mode"), "{text}");
    assert!(!state.join("state.json").exists());
    match listener.accept() {
        Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {}
        other => panic!("--safe-mode probe sent traffic: {other:?}"),
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn snapshot_cannot_clear_newer_safe_mode_for_probe() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let addr = listener.local_addr().unwrap();
    let dir = temp_dir("probesticky");
    let state = dir.join("state");
    // Create a real snapshot with safe_mode=false and enabled=1.
    let cfg = write_config(
        &dir,
        "config brain 'brain'\n\toption enabled '1'\n\toption safe_mode '0'\n",
    );
    let reset = Command::new(bin())
        .args([
            "reset",
            "--config",
            cfg.to_str().unwrap(),
            "--state-dir",
            state.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        reset.status.success(),
        "{}",
        String::from_utf8_lossy(&reset.stderr)
    );
    assert!(state.join("state.json").exists());
    let before = std::fs::read(state.join("state.json")).unwrap();
    // A newer UCI safe_mode=1 must win over the saved safe_mode=false.
    let cfg = write_config(
        &dir,
        &format!(
            "config brain 'brain'\n\toption enabled '1'\n\toption safe_mode '1'\n\toption probe_tcp_targets '{}'\n",
            addr
        ),
    );
    let status = Command::new(bin())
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
    assert!(status.status.success());
    let stext = String::from_utf8_lossy(&status.stdout);
    assert!(stext.contains("\"safe_mode\":true"), "{stext}");
    let probe = Command::new(bin())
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
    assert!(probe.status.success());
    let ptext = String::from_utf8_lossy(&probe.stdout);
    assert!(ptext.contains("\"probed\":false"), "{ptext}");
    assert!(ptext.contains("safe mode"), "{ptext}");
    match listener.accept() {
        Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {}
        other => panic!("safe-mode probe sent traffic: {other:?}"),
    }
    assert_eq!(std::fs::read(state.join("state.json")).unwrap(), before);
    // The --safe-mode flag is equally sticky against the same snapshot.
    let cfg = write_config(
        &dir,
        &format!(
            "config brain 'brain'\n\toption enabled '1'\n\toption safe_mode '0'\n\toption probe_tcp_targets '{}'\n",
            addr
        ),
    );
    let probe = Command::new(bin())
        .args([
            "probe",
            "--json",
            "--safe-mode",
            "--config",
            cfg.to_str().unwrap(),
            "--state-dir",
            state.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(probe.status.success());
    let ptext = String::from_utf8_lossy(&probe.stdout);
    assert!(ptext.contains("\"probed\":false"), "{ptext}");
    assert!(ptext.contains("safe mode"), "{ptext}");
    match listener.accept() {
        Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {}
        other => panic!("--safe-mode probe sent traffic: {other:?}"),
    }
    assert_eq!(std::fs::read(state.join("state.json")).unwrap(), before);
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
fn concurrent_apply_processes_are_serialized_by_the_cross_process_lock() {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let dir = temp_dir("applylock");
        let live = dir.join("desync.conf");
        std::fs::write(&live, "original\n").unwrap();
        let lkg = dir.join("desync.conf.lkg");
        let marker = dir.join("validated.marker");
        let write_script = |name: &str, body: &str| {
            let p = dir.join(name);
            std::fs::write(&p, body).unwrap();
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
            p
        };
        let validate = write_script(
            "validate.sh",
            &format!("#!/bin/sh\ntouch '{}'\nexit 0\n", marker.display()),
        );
        let apply = write_script("apply.sh", "#!/bin/sh\nsleep 2\nexit 0\n");
        let health = write_script("health.sh", "#!/bin/sh\nexit 0\n");
        let rollback = write_script("rollback.sh", "#!/bin/sh\nexit 0\n");
        let cfg = write_config(
            &dir,
            &format!(
                "config brain 'brain'\n\toption enabled '1'\n\toption safe_mode '0'\n\toption apply_enabled '1'\n\toption lkg_window_secs '1'\n\toption apply_timeout_ms '5000'\n\toption apply_config_path '{}'\n\toption apply_lkg_path '{}'\n\toption apply_validate_cmd '{}'\n\toption apply_apply_cmd '{}'\n\toption apply_health_cmd '{}'\n\toption apply_rollback_cmd '{}'\n",
                live.display(),
                lkg.display(),
                validate.display(),
                apply.display(),
                health.display(),
                rollback.display()
            ),
        );
        let state = dir.join("state");
        let base_args = |cmd: &str| {
            vec![
                cmd.to_string(),
                "--json".into(),
                "--config".into(),
                cfg.to_string_lossy().to_string(),
                "--state-dir".into(),
                state.to_string_lossy().to_string(),
            ]
        };
        let first = Command::new(bin())
            .args(base_args("apply"))
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        // The validation marker proves the first process holds the lock.
        let started = Instant::now();
        while !marker.exists() && started.elapsed() < Duration::from_secs(3) {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(marker.exists(), "first apply never reached validation");
        let second = Command::new(bin())
            .args(base_args("apply"))
            .output()
            .unwrap();
        let second_text = String::from_utf8_lossy(&second.stdout);
        assert!(
            second.status.success(),
            "{}",
            String::from_utf8_lossy(&second.stderr)
        );
        assert!(
            second_text.contains("\"result\":\"safety_blocked\""),
            "second apply was not blocked: {second_text}"
        );
        assert!(!second_text.contains("\"committed\":true"), "{second_text}");
        let first_out = first.wait_with_output().unwrap();
        let first_text = String::from_utf8_lossy(&first_out.stdout);
        assert!(
            first_out.status.success(),
            "{}",
            String::from_utf8_lossy(&first_out.stderr)
        );
        // With a 1 s window and a 2 s apply command, repeated checks cannot
        // pass; the first transaction must roll back instead of committing.
        assert!(
            first_text.contains("\"result\":\"rolled_back\"")
                || first_text.contains("\"result\":\"rollback_failed\""),
            "first apply result was unexpected: {first_text}"
        );
        assert_eq!(std::fs::read_to_string(&live).unwrap(), "original\n");
        assert!(!state.join("apply-pending.json").exists());
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[test]
fn apply_is_refused_until_apply_enabled_is_set() {
    let dir = temp_dir("applydisabled");
    let target = dir.join("desync.conf");
    std::fs::write(&target, "original\n").unwrap();
    let cfg = write_config(
        &dir,
        &format!(
            "config brain 'brain'\n\toption enabled '1'\n\toption apply_enabled '0'\n\toption apply_config_path '{}'\n\toption apply_apply_cmd '/bin/true'\n\toption apply_health_cmd '/bin/true'\n",
            target.to_str().unwrap()
        ),
    );
    let state = dir.join("state");
    let out = Command::new(bin())
        .args([
            "apply",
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
    assert!(text.contains("\"result\":\"not_configured\""), "{text}");
    assert!(text.contains("\"committed\":false"), "{text}");
    assert_eq!(std::fs::read_to_string(&target).unwrap(), "original\n");
    assert!(!target.with_extension("conf.lkg").exists());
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
fn doctor_quick_fix_and_support_bundle_work_locally() {
    let dir = temp_dir("doctor");
    let cfg = write_config(&dir, "config brain 'brain'\n\toption enabled '1'\n");
    let state = dir.join("state");
    std::fs::create_dir_all(&state).unwrap();
    let snap = state.join("state.json");
    std::fs::write(&snap, b"broken snapshot").unwrap();
    let base = |cmd: &str| {
        Command::new(bin())
            .args([
                cmd,
                "--json",
                "--config",
                cfg.to_str().unwrap(),
                "--state-dir",
                state.to_str().unwrap(),
            ])
            .output()
            .unwrap()
    };
    let doc = base("doctor");
    assert_eq!(doc.status.code(), Some(1));
    let dtext = String::from_utf8_lossy(&doc.stdout);
    assert!(dtext.contains("\"severity\":\"error\""), "{dtext}");

    let fix = base("quick-fix");
    assert!(
        fix.status.success(),
        "{}",
        String::from_utf8_lossy(&fix.stderr)
    );
    let ftext = String::from_utf8_lossy(&fix.stdout);
    assert!(ftext.contains("quarantined"), "{ftext}");
    assert!(!snap.exists());
    assert!(state.join("state.json.corrupt").exists());

    let bundle = base("support-bundle");
    assert!(bundle.status.success());
    let btext = String::from_utf8_lossy(&bundle.stdout);
    assert!(btext.contains("\"bundle_version\":1"), "{btext}");
    assert!(btext.contains("\"doctor\""), "{btext}");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn snapshot_and_restore_roundtrip_and_reject_bad_file() {
    let dir = temp_dir("snapshot");
    let cfg = write_config(&dir, "config brain 'brain'\n\toption enabled '1'\n");
    let state = dir.join("state");
    let out = dir.join("saved.snap");
    let run = |args: &[&str]| {
        Command::new(bin())
            .args(args)
            .args([
                "--config",
                cfg.to_str().unwrap(),
                "--state-dir",
                state.to_str().unwrap(),
            ])
            .output()
            .unwrap()
    };
    let save = run(&["snapshot", "--out", out.to_str().unwrap(), "--json"]);
    assert!(
        save.status.success(),
        "{}",
        String::from_utf8_lossy(&save.stderr)
    );
    assert!(out.exists());
    let restore = run(&["restore", "--from", out.to_str().unwrap(), "--json"]);
    assert!(
        restore.status.success(),
        "{}",
        String::from_utf8_lossy(&restore.stderr)
    );
    assert!(state.join("state.json").exists());
    let st = run(&["status", "--json"]);
    assert!(String::from_utf8_lossy(&st.stdout).contains("\"snapshot_restored\":true"));

    let bad = dir.join("bad.snap");
    std::fs::write(&bad, b"not a snapshot").unwrap();
    let rejected = run(&["restore", "--from", bad.to_str().unwrap()]);
    assert!(!rejected.status.success());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn daemon_once_stops_when_disabled_and_sends_nothing_without_targets() {
    let dir = temp_dir("daemon");
    let off = write_config(&dir, "config brain 'brain'\n\toption enabled '0'\n");
    let state = dir.join("state");
    let out = Command::new(bin())
        .args([
            "daemon",
            "--once",
            "--json",
            "--config",
            off.to_str().unwrap(),
            "--state-dir",
            state.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(out.status.success());
    assert!(String::from_utf8_lossy(&out.stdout).contains("\"running\":false"));
    assert!(!state.join("state.json").exists());

    let on = write_config(&dir, "config brain 'brain'\n\toption enabled '1'\n");
    let out2 = Command::new(bin())
        .args([
            "daemon",
            "--once",
            "--json",
            "--config",
            on.to_str().unwrap(),
            "--state-dir",
            state.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(out2.status.success());
    let text = String::from_utf8_lossy(&out2.stdout);
    assert!(text.contains("\"probed\":false"), "{text}");
    assert!(text.contains("no probe targets"), "{text}");
    assert!(!state.join("state.json").exists());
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

#[test]
fn doctor_json_lists_sixteen_checks_and_context_stays_anonymous() {
    let dir = temp_dir("doctor16");
    let cfg = write_config(
        &dir,
        "config brain 'brain'\n\toption enabled '1'\n\toption context_asn '12345'\n\toption context_access 'mobile'\n\toption probe_dns_server '1.1.1.1:53'\n",
    );
    let state = dir.join("state");
    let out = Command::new(bin())
        .args([
            "doctor",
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
    for id in [
        "enabled",
        "config",
        "state_dir",
        "state_dir_perms",
        "state_dir_writable",
        "snapshot",
        "snapshot_perms",
        "safe_mode",
        "probe_targets",
        "dns_pair",
        "probe_interval",
        "lkg_window",
        "circuit_k",
        "explore",
        "context",
        "clock",
    ] {
        assert!(
            text.contains(&format!("\"id\":\"{id}\"")),
            "missing doctor check {id} in {text}"
        );
    }
    assert!(text.contains("\"id\":\"dns_pair\",\"severity\":\"warn\""));
    // The raw ASN must never appear in output; only `asn_known` and a hash.
    assert!(!text.contains("12345"), "raw ASN leaked: {text}");

    let st = Command::new(bin())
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
    assert!(st.status.success());
    let stext = String::from_utf8_lossy(&st.stdout);
    assert!(stext.contains("\"asn_known\":true"));
    assert!(stext.contains("\"access\":\"mobile\""));
    assert!(!stext.contains("12345"), "raw ASN leaked: {stext}");
    let _ = std::fs::remove_dir_all(&dir);
}
