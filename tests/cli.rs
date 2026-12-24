//! Exercise both ends of the private control socket. The isolated recorder has
//! no capture devices and never uses the host's config or recordings.
use serde_json::{Value, json};
use std::{
    fs,
    io::{BufRead, BufReader, Write},
    os::unix::fs::PermissionsExt,
    path::Path,
    process::{Command, Stdio},
};
use tempfile::TempDir;

fn cli(root: &Path, args: &[&str]) -> Command {
    let mut c = Command::new(env!("CARGO_BIN_EXE_agent-listen"));
    for (key, _) in std::env::vars_os() {
        if key.to_string_lossy().starts_with("AGENT_LISTEN_") {
            c.env_remove(key);
        }
    }
    c.env("AGENT_LISTEN_HOME", root)
        .env("HOME", root)
        .args(args);
    c
}
fn ok(root: &Path, args: &[&str]) -> Value {
    let result = cli(root, args).output().unwrap();
    assert!(
        result.status.success(),
        "{args:?}: {}",
        String::from_utf8_lossy(&result.stderr)
    );
    serde_json::from_slice(&result.stdout).unwrap()
}
fn fails(root: &Path, args: &[&str]) {
    let out = cli(root, args).output().unwrap();
    assert!(!out.status.success());
    assert!(serde_json::from_slice::<Value>(&out.stderr).unwrap()["error"].is_string());
}

#[test]
fn independent_reads_and_private_control() {
    let dir = TempDir::new_in("/private/tmp").unwrap();
    let root = dir.path();
    fs::write(
        root.join("config.toml"),
        "locale='en-US'\nsources=[]\ntranscription=false\n",
    )
    .unwrap();
    assert_eq!(ok(root, &["status"])["state"], "stopped");
    let mut server = cli(root, &["serve"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut events = BufReader::new(server.stdout.take().unwrap())
        .lines()
        .map(|line| serde_json::from_str::<Value>(&line.unwrap()).unwrap());
    let first = events.next().unwrap();
    assert_eq!(first["status"]["state"], "paused");
    let path = root.join("run/control.sock");
    assert_eq!(
        fs::metadata(&path).unwrap().permissions().mode() & 0o777,
        0o600
    );
    // Accept can happen before a client's JSON request has fully arrived.
    let mut stream = std::os::unix::net::UnixStream::connect(&path).unwrap();
    stream
        .set_read_timeout(Some(std::time::Duration::from_secs(4)))
        .unwrap();
    stream.write_all(b"{\"com").unwrap();
    std::thread::sleep(std::time::Duration::from_millis(250));
    stream.write_all(b"mand\":\"status\"}\n").unwrap();
    let state: Value = serde_json::from_reader(stream).unwrap();
    assert_eq!(state["state"], "paused");
    fails(root, &["serve"]);
    fails(root, &["pause", "--for", "5s"]);
    assert_eq!(
        ok(root, &["config", "set", "language", "ja"])["config"]["language"],
        "ja"
    );
    // Simulate an obsolete native preferences window. It must not overwrite the latest change.
    let mut edit = cli(root, &["config", "apply"])
        .stdin(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let old = &first["status"]["config"];
    writeln!(
        edit.stdin.take().unwrap(),
        "{}",
        json!({"previous":old,"next":old})
    )
    .unwrap();
    assert!(!edit.wait().unwrap().success());
    // Neither a second CLI nor a socket payload can grant a native approval.
    let mut add = cli(root, &["sources", "add", "microphone"])
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let ask = events.find(|e| e["event"] == "approval").unwrap();
    assert_eq!(ask["operation"], "settings");
    assert_eq!(ok(root, &["status"])["state"], "paused");
    assert_eq!(ok(root, &["pause"])["state"], "paused");
    fails(root, &["config", "set", "language", "en"]);
    writeln!(
        server.stdin.as_mut().unwrap(),
        "{}",
        json!({"id":ask["id"],"allow":false})
    )
    .unwrap();
    assert!(!add.wait().unwrap().success());
    assert_eq!(ok(root, &["sources", "list"]), json!([]));
    // A fresh indefinite pause wins even if an earlier resume is acknowledged later.
    let mut resume = cli(root, &["resume"])
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let ask = events.find(|e| e["event"] == "approval").unwrap();
    assert_eq!(ask["operation"], "resume");
    assert_eq!(ok(root, &["pause"])["state"], "paused");
    writeln!(
        server.stdin.as_mut().unwrap(),
        "{}",
        json!({"id":ask["id"],"allow":true})
    )
    .unwrap();
    assert!(!resume.wait().unwrap().success());
    assert_eq!(ok(root, &["status"])["state"], "paused");
    drop(server.stdin.take());
    assert!(server.wait().unwrap().success());
    assert!(!path.exists());
    assert_eq!(ok(root, &["doctor"])["status"]["state"], "stopped");
    assert_eq!(ok(root, &["config", "show"])["config"]["language"], "ja");
    assert_eq!(ok(root, &["find", "unknown"])["items"], json!([]));
    fails(root, &["find", "unknown", "--source", "com.example.Call"]);
    fails(
        root,
        &["find", "--source", "microphone", "--source", "microphone"],
    );
    assert_eq!(
        ok(
            root,
            &[
                "find",
                "unknown",
                "--source",
                "application:com.example.Call"
            ]
        )["items"],
        json!([])
    );
    assert_eq!(
        ok(root, &["activity", "0", "1000", "--source", "microphone"])["gaps"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    fails(root, &["resume"]);
    fails(root, &["clip", "0", "1000", "--direct"]);
    fails(root, &["clip-slice", "../recordings"]);
}

#[test]
fn worker_rejects_non_audio_commands_and_other_ids() {
    let dir = TempDir::new_in("/private/tmp").unwrap();
    for args in [&["notes"][..], &["status"], &["clip-slice", "other"]] {
        let out = cli(dir.path(), args)
            .env("AGENT_LISTEN_WORKER", "1")
            .env("AGENT_LISTEN_WORKER_IDS", "issued")
            .output()
            .unwrap();
        assert!(!out.status.success());
        assert!(out.stdout.is_empty());
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 0);
    }
}

#[test]
fn a_path_symlink_resolves_resources_in_the_app() {
    use std::os::unix::fs::symlink;
    let dir = TempDir::new_in("/private/tmp").unwrap();
    let root = dir.path();
    let contents = root.join("Agent Listen.app/Contents");
    let bin = contents.join("MacOS");
    fs::create_dir_all(&bin).unwrap();
    fs::copy(env!("CARGO_BIN_EXE_agent-listen"), bin.join("agent-listen")).unwrap();
    fs::write(bin.join("agent-listen-speech"), []).unwrap();
    for name in ["agent-listen", "agent-listen-admin"] {
        let skill = contents.join("Resources/skills").join(name);
        fs::create_dir_all(&skill).unwrap();
        fs::write(skill.join("SKILL.md"), "stub").unwrap();
    }
    let link = root.join("agent-listen");
    symlink(bin.join("agent-listen"), &link).unwrap();
    let run = |args: &[&str]| {
        let out = Command::new(&link)
            .args(args)
            .env_clear()
            .env("HOME", root)
            .env("AGENT_LISTEN_HOME", root)
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        serde_json::from_slice::<Value>(&out.stdout).unwrap()
    };
    assert_eq!(run(&["doctor"])["speech_worker"], true);
    let skills = run(&["skill", "install"]);
    assert!(
        skills
            .as_array()
            .unwrap()
            .iter()
            .all(|s| s["state"] == "linked" && s["matches_build"] == false)
    );
    run(&["skill", "install", "--target", "antigravity"]);
    let shared = root.join(".gemini/config/skills/agent-listen-admin");
    assert_eq!(
        fs::read_link(shared).unwrap(),
        contents.join("Resources/skills/agent-listen-admin")
    );
    let original = contents.join("Resources/skills/agent-listen");
    assert_eq!(
        fs::read_link(root.join(".agents/skills/agent-listen")).unwrap(),
        original
    );
}

#[test]
fn viewer_search_and_sample_use_separate_json_and_wav_outputs() {
    let dir = TempDir::new_in("/private/tmp").unwrap();
    let root = dir.path();
    let paths = ok(root, &["config", "show"])["paths"].clone();
    let notes = Path::new(paths["notes"].as_str().unwrap()).join("2026-12");
    let speakers = Path::new(paths["speakers"].as_str().unwrap());
    ok(root, &["viewer", "list"]);
    fs::create_dir_all(&notes).unwrap();
    fs::write(notes.join("free.md"), "# 日本語\nTEST keyword").unwrap();
    let mut search = cli(root, &["viewer", "search"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    search
        .stdin
        .take()
        .unwrap()
        .write_all(r#""missing Ｋｅｙｗｏｒｄ""#.as_bytes())
        .unwrap();
    let result = search.wait_with_output().unwrap();
    assert!(result.status.success());
    assert_eq!(
        serde_json::from_slice::<Value>(&result.stdout).unwrap(),
        json!(["2026-12/free.md"])
    );
    fs::write(speakers.join("names.json"), r#"{"-id":"Test"}"#).unwrap();
    let mut wav = hound::WavWriter::create(
        speakers.join("-id.wav"),
        hound::WavSpec {
            channels: 1,
            sample_rate: 16000,
            bits_per_sample: 16,
            sample_format: hound::SampleFormat::Int,
        },
    )
    .unwrap();
    for _ in 0..1600 {
        wav.write_sample(0i16).unwrap();
    }
    wav.finalize().unwrap();
    let sample = cli(root, &["viewer", "speaker", "--", "-id"])
        .output()
        .unwrap();
    assert!(sample.status.success());
    assert_eq!(
        hound::WavReader::new(std::io::Cursor::new(sample.stdout))
            .unwrap()
            .duration(),
        1600
    );
    fails(root, &["viewer", "note", "../speakers/names.json"]);
}
