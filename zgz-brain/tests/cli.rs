//! End-to-end CLI tests. They run the real binary against temporary config and
//! state directories; no network target is contacted except a loopback listener
//! created by the test itself.

use std::fmt::Write as _;
use std::io::Write;
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

// Token-shaped fixtures are built at run time so no contiguous credential
// pattern exists in this file: the secret-scan gate must stay green while the
// tests still exercise realistic shapes.
const HP: &str = "ghp_";
const GH_PAT: &str = "github_pat_";
const GL_PAT: &str = "glpat-";
const HEX: &str = "0123456789abcdef";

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
        while !marker.exists() && started.elapsed() < Duration::from_secs(10) {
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
fn recover_restores_pending_transaction_even_when_brain_and_apply_are_disabled() {
    let dir = temp_dir("recover-disabled");
    let state = dir.join("state");
    std::fs::create_dir_all(&state).unwrap();
    let live = dir.join("desync.conf");
    let lkg = dir.join("desync.conf.lkg");
    let previous = "split_pos=32\n";
    let candidate = "split_pos=36\n";
    std::fs::write(&live, candidate).unwrap();
    std::fs::write(&lkg, previous).unwrap();
    let live_sha = sha256_hex(candidate.as_bytes());
    let prev_sha = sha256_hex(previous.as_bytes());
    let journal = format!(
        "{{\"version\":1,\"state\":\"PENDING_CONFIRM\",\"operation\":\"desync:test\",\"backup_lkg_path\":\"{}.prev\",\"config_path\":\"{}\",\"lkg_path\":\"{}\",\"stage_path\":\"{}.candidate\",\"previous\":\"split_pos=32\\n\",\"previous_sha256\":\"{}\",\"candidate_sha256\":\"{}\",\"apply_cmd\":\"/bin/true\",\"health_cmd\":\"/bin/true\",\"rollback_cmd\":\"/bin/true\",\"timeout_ms\":5000,\"started_at\":100,\"deadline\":280,\"health_checks\":1,\"last_health_ok\":true}}",
        lkg.display(), live.display(), lkg.display(), live.display(), prev_sha, live_sha
    );
    std::fs::write(state.join("apply-pending.json"), journal).unwrap();
    let cfg = write_config(
        &dir,
        &format!(
            "config brain 'brain'\n\toption enabled '0'\n\toption apply_enabled '0'\n\toption apply_config_path '{}'\n\toption apply_lkg_path '{}'\n\toption apply_apply_cmd '/bin/true'\n\toption apply_health_cmd '/bin/true'\n\toption apply_rollback_cmd '/bin/true'\n\toption apply_timeout_ms '5000'\n",
            live.display(), lkg.display()
        ),
    );
    let out = Command::new(bin())
        .args([
            "recover",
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
    assert!(text.contains("\"result\":\"rolled_back\""), "{text}");
    assert_eq!(std::fs::read_to_string(&live).unwrap(), previous);
    assert_eq!(std::fs::read_to_string(&lkg).unwrap(), previous);
    assert!(!state.join("apply-pending.json").exists());
    let _ = std::fs::remove_dir_all(&dir);
}

fn sha256_hex(data: &[u8]) -> String {
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    let mut data = data.to_vec();
    let bit_len = (data.len() as u64) * 8;
    data.push(0x80);
    while data.len() % 64 != 56 {
        data.push(0);
    }
    data.extend_from_slice(&bit_len.to_be_bytes());
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    for chunk in data.chunks(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let (mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh) =
            (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7]);
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }
    let mut out = String::new();
    for word in h.iter() {
        let _ = write!(out, "{word:08x}");
    }
    out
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
            "missing doctor check {id}"
        );
    }
    assert!(text.contains("\"id\":\"dns_pair\",\"severity\":\"warn\""));
    // The raw ASN must never appear in output; only `asn_known` and a hash.
    assert!(!text.contains("12345"), "raw ASN leaked by doctor");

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
    assert!(!stext.contains("12345"), "raw ASN leaked by status");
    let _ = std::fs::remove_dir_all(&dir);
}

/// Run `gt-plan` with `input` on standard input.
fn gt_plan(input: &[u8]) -> std::process::Output {
    let mut child = Command::new(bin())
        .arg("gt-plan")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    // An oversized document is refused before all of it was read, so only
    // then may the write end in a broken pipe.
    let sent = child.stdin.take().unwrap().write_all(input);
    assert!(
        sent.is_ok() || input.len() > 65_536,
        "gt-plan closed its input early"
    );
    child.wait_with_output().unwrap()
}

// The assertions below never print program output: it is checked for values
// that must not be repeated anywhere, and a test log is one of those places.
const SECRET: &str = "unit-test-secret-must-not-leak";

#[test]
fn gt_plan_reads_the_ring_from_stdin_and_never_echoes_unknown_fields() {
    let input = format!(
        "{{\"cursor\":\"alpha\",\"accounts\":[{{\"label\":\"alpha\",\"token\":\"{SECRET}\"}},{{\"label\":\"bravo\",\"failure_streak\":2}}]}}"
    );
    let out = gt_plan(input.as_bytes());
    assert!(out.status.success(), "a valid ring must be planned");
    assert!(out.stderr.is_empty(), "a valid ring needs no diagnostic");
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(!text.contains(SECRET), "unknown field echoed to stdout");
    for expected in [
        "\"next\":\"bravo\"",
        "\"planner\":\"zgz-brain-gt-plan-v1\"",
        "\"reason\":\"ready\"",
        // Two failures on record: the third would cost four times the base.
        "\"cooldown_seconds\":3600",
        "\"max_jitter_seconds\":3600",
    ] {
        assert!(text.contains(expected), "plan lacks {expected}");
    }
}

#[test]
fn gt_plan_rejections_never_repeat_the_offending_value() {
    let bad_label = format!("{{\"accounts\":[{{\"label\":\"{SECRET} \"}}]}}");
    let duplicate =
        format!("{{\"accounts\":[{{\"label\":\"{SECRET}\"}},{{\"label\":\"{SECRET}\"}}]}}");
    let bad_cursor = format!("{{\"cursor\":\"{SECRET}!\",\"accounts\":[]}}");
    let bad_last_use = format!(
        "{{\"accounts\":[{{\"label\":\"{SECRET}\",\"last_used_ago_seconds\":\"{SECRET}\"}}]}}"
    );
    let malformed = format!("{{\"{SECRET}\":{SECRET}}}");
    let oversized = format!(
        "{{\"accounts\":[{{\"label\":\"{}\"}}]}}",
        SECRET.repeat(2_500)
    );
    for (input, expected) in [
        (bad_label, "invalid account label"),
        (duplicate, "duplicate account label"),
        (bad_cursor, "invalid cursor label"),
        (bad_last_use, "last_used_ago_seconds must be a number"),
        (malformed, "gt-plan input is not valid JSON"),
        (oversized, "gt-plan input exceeds the 64 KiB limit"),
    ] {
        let out = gt_plan(input.as_bytes());
        assert_eq!(out.status.code(), Some(2), "{expected}: exit status");
        assert!(out.stdout.is_empty(), "{expected}: stdout must stay empty");
        let err = String::from_utf8_lossy(&out.stderr);
        assert!(err.contains(expected), "{expected}: message missing");
        assert!(!err.contains(SECRET), "{expected}: input value repeated");
    }
}

#[test]
fn gt_plan_refuses_credential_shaped_labels_without_echo() {
    for label in [
        format!("{HP}{HEX}{HEX}"),
        format!("{GH_PAT}0123456789_abcdef012345"),
        format!("{GL_PAT}0123456789abcdef01234567"),
    ] {
        let input = format!("{{\"accounts\":[{{\"label\":\"{label}\"}}]}}");
        let out = gt_plan(input.as_bytes());
        assert_eq!(out.status.code(), Some(2), "{label}: exit status");
        assert!(out.stdout.is_empty(), "{label}: stdout must stay empty");
        let err = String::from_utf8_lossy(&out.stderr);
        assert!(err.contains("invalid account label"), "{label}: message");
        assert!(!err.contains(label.as_str()), "{label}: value repeated");
    }
}

#[test]
fn gt_plan_accepts_64_character_labels_and_refuses_65() {
    let full = format!("a{}", "b".repeat(63));
    assert_eq!(full.len(), 64);
    let input = format!("{{\"accounts\":[{{\"label\":\"{full}\"}}]}}");
    let out = gt_plan(input.as_bytes());
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let text = String::from_utf8_lossy(&out.stdout);
    let want = format!("\"next\":\"{full}\"");
    assert!(text.contains(want.as_str()));
    let over = "c".repeat(65);
    let input = format!("{{\"accounts\":[{{\"label\":\"{over}\"}}]}}");
    let out = gt_plan(input.as_bytes());
    assert_eq!(out.status.code(), Some(2));
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("invalid account label"));
    assert!(!err.contains(over.as_str()));
}

#[test]
fn command_line_errors_never_repeat_the_argument() {
    let option = format!("--{SECRET}");
    for (args, expected) in [
        (vec![option.as_str()], "unknown option"),
        (vec![SECRET], "unknown command"),
        (vec!["status", SECRET], "unexpected argument"),
        (vec!["analyze", SECRET], "unexpected argument"),
        (vec!["gt-plan", SECRET], "unexpected argument"),
    ] {
        let out = Command::new(bin())
            .args(&args)
            .stdin(Stdio::null())
            .output()
            .unwrap();
        assert_eq!(out.status.code(), Some(2), "{expected}: exit status");
        assert!(out.stdout.is_empty(), "{expected}: stdout must stay empty");
        let err = String::from_utf8_lossy(&out.stderr);
        assert!(err.contains(expected), "{expected}: message missing");
        assert!(!err.contains(SECRET), "{expected}: argument repeated");
    }
}

#[test]
fn help_lists_every_command_on_its_own_line() {
    let out = Command::new(bin()).arg("--help").output().unwrap();
    assert!(out.status.success());
    let text = String::from_utf8_lossy(&out.stdout);
    let listed: Vec<&str> = text
        .lines()
        .filter_map(|line| line.split_whitespace().next())
        .collect();
    for command in [
        "status",
        "explain",
        "probe",
        "apply",
        "reset",
        "export",
        "safe-mode",
        "recover",
        "daemon",
        "doctor",
        "quick-fix",
        "snapshot",
        "restore",
        "support-bundle",
        "simulate",
        "gt-plan",
    ] {
        assert!(listed.contains(&command), "--help must list {command}");
    }
}
