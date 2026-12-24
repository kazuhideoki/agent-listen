use crate::{
    capture::Capture,
    clip,
    config::{self, Config, Layout},
    drafts, speakers, store,
    time::{Span, clock, now},
};
use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    fs,
    io::{self, BufRead, BufReader, Read, Write},
    os::unix::{
        fs::{OpenOptionsExt, PermissionsExt},
        net::{UnixListener, UnixStream},
    },
    sync::mpsc::{self, Receiver},
    thread,
    time::{Duration, Instant},
};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "command", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    Status,
    Pause {
        until: Option<i64>,
    },
    Resume,
    Config {
        config: Box<Config>,
        previous: Box<Config>,
    },
    Forget {
        span: Span,
    },
    Archive {
        span: Span,
        sources: Vec<String>,
    },
    SpeakerAdd {
        span: Span,
        sources: Vec<String>,
        snapshot: Option<String>,
        name: Option<String>,
    },
    SpeakerRemove {
        id: String,
    },
    Retry,
    Autostart {
        enabled: bool,
    },
}

pub fn send(l: &Layout, r: &Request) -> Result<Value> {
    let mut socket = UnixStream::connect(l.socket())
        .context("Start AgentListen.app to change recording or storage")?;
    let timeout = if matches!(r, Request::SpeakerAdd { .. }) {
        210
    } else {
        130
    };
    socket.set_read_timeout(Some(Duration::from_secs(timeout)))?;
    socket.set_write_timeout(Some(Duration::from_secs(5)))?;
    let mut buf = serde_json::to_vec(r)?;
    buf.push(b'\n');
    socket.write_all(&buf)?;
    let v: Value = serde_json::from_reader(BufReader::new(socket).take(1024 * 1024))?;
    if let Some(error) = v["error"].as_str() {
        bail!("{error}")
    }
    Ok(v)
}

#[derive(Clone, Copy, Serialize, Deserialize)]
struct Intent {
    paused: bool,
    until: Option<i64>,
}
impl Default for Intent {
    fn default() -> Self {
        Self {
            paused: true,
            until: None,
        }
    }
}

fn emit(v: &Value) -> Result<()> {
    let mut out = io::stdout().lock();
    serde_json::to_writer(&mut out, v)?;
    out.write_all(b"\n")?;
    out.flush()?;
    Ok(())
}

struct Server {
    cfg: Config,
    layout: Layout,
    intent: Intent,
    capture: Capture,
    worker: Option<drafts::Worker>,
    decisions: Receiver<Value>,
    listener: UnixListener,
    pause_sequence: u64,
    maintenance_error: Option<String>,
}

impl Server {
    fn status(&self) -> Value {
        let sources = self.capture.states();
        let state = if self.intent.paused {
            "paused"
        } else if sources.is_empty() {
            "idle"
        } else if sources.values().all(|v| v == "recording") {
            "recording"
        } else if sources.values().all(|v| v == "starting") {
            "starting"
        } else {
            "degraded"
        };
        json!({
            "state":state,
            "sources":sources,
            "paused_until":self.intent.until.map(clock),
            "config":self.cfg,
            "paths":self.layout,
            "storage":store::stats(&self.layout).ok(),
            "drafts":drafts::stats(&self.layout).ok(),
            "maintenance_error":self.maintenance_error,
            "version":env!("CARGO_PKG_VERSION")
        })
    }
    fn set(&mut self, intent: Intent) -> Result<()> {
        if intent.paused {
            self.capture.stop()
        }
        self.intent = intent;
        config::atomic(
            &self.layout.state.join("recorder-state.json"),
            &serde_json::to_vec(&intent)?,
        )?;
        if !intent.paused {
            self.capture.start(&self.layout, &self.cfg)
        }
        Ok(())
    }
    fn confirm(&mut self, operation: &str, details: Value) -> Result<()> {
        self.decision(operation, details).map(|_| ())
    }
    fn decision(&mut self, operation: &str, details: Value) -> Result<Value> {
        let id = store::id();
        emit(&json!({"event":"approval","id":id,"operation":operation,"details":details}))?;
        let start = Instant::now();
        let sequence = self.pause_sequence;
        let limit = if operation == "speaker_add" { 190 } else { 110 };
        while let Some(timeout) = Duration::from_secs(limit).checked_sub(start.elapsed()) {
            // A dialog must never hold up a privacy pause or a status check.
            if let Ok((stream, _)) = self.listener.accept() {
                let _ = self.respond(stream, true);
            }
            match self
                .decisions
                .recv_timeout(timeout.min(Duration::from_millis(60)))
            {
                Ok(v) if v["id"] == id => {
                    ensure!(v["allow"] == true, "Operation cancelled");
                    ensure!(
                        operation != "resume" || sequence == self.pause_sequence,
                        "A newer pause superseded this request"
                    );
                    return Ok(v);
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
                _ => continue,
            }
        }
        bail!("Approval expired")
    }
    fn update(&mut self, next: Config, previous: Config) -> Result<()> {
        ensure!(
            previous == self.cfg,
            "Configuration changed. Reload before saving."
        );
        next.validate()?;
        let layout = Layout::resolve(self.layout.config.clone(), &next)?;
        let added = next
            .sources
            .iter()
            .filter(|s| !previous.sources.contains(*s))
            .collect::<Vec<_>>();
        let shrink = next.max_gb < previous.max_gb || next.retention_days < previous.retention_days;
        let changed = next.paths != previous.paths;
        if !added.is_empty() || shrink || changed || (next.transcription && !previous.transcription)
        {
            let impact = if shrink && !changed {
                store::maintain(&self.layout, &next, true)?
            } else {
                Value::Null
            };
            self.confirm(
                "settings",
                json!({
                    "add_sources":added,
                    "paths":if changed{Some(&layout)}else{None},
                    "transcription":next.transcription,
                    "capacity_gb":next.max_gb,
                    "retention_days":next.retention_days,
                    "removal":impact
                }),
            )?;
        }
        store::init(&layout)?;
        let restart = previous.sources != next.sources
            || changed
            || previous.transcription != next.transcription;
        let asr_restart = changed
            || previous.locale != next.locale
            || previous.transcription != next.transcription;
        let layout = self.layout.save(&next)?;
        if restart {
            self.capture.stop()
        }
        if asr_restart {
            self.worker.take();
        }
        self.layout = layout;
        self.cfg = next;
        if asr_restart {
            self.start_asr()
        }
        if restart && !self.intent.paused {
            self.capture.start(&self.layout, &self.cfg)
        }
        if shrink {
            store::maintain(&self.layout, &self.cfg, false)?;
        }
        Ok(())
    }
    fn start_asr(&mut self) {
        if self.cfg.transcription {
            self.worker = Some(drafts::Worker::start(
                self.layout.clone(),
                self.cfg.locale.clone(),
            ));
        }
    }
    fn handle(&mut self, request: Request) -> Result<Value> {
        match request {
            Request::Status => {}
            Request::Pause { until } => {
                ensure!(
                    until.is_none_or(|t| t > now() && t <= now() + 31 * 86400000),
                    "Invalid pause deadline"
                );
                ensure!(
                    !self.intent.paused
                        || until.is_none()
                        || self
                            .intent
                            .until
                            .zip(until)
                            .is_some_and(|(old, new)| new >= old),
                    "Resume explicitly before scheduling an earlier restart"
                );
                self.pause_sequence += 1;
                self.set(Intent {
                    paused: true,
                    until,
                })?;
            }
            Request::Resume => {
                if self.intent.paused {
                    self.confirm("resume", json!({"sources":self.cfg.sources}))?;
                    self.set(Intent {
                        paused: false,
                        until: None,
                    })?;
                }
            }
            Request::Config { config, previous } => self.update(*config, *previous)?,
            Request::Autostart { enabled } => {
                self.confirm("autostart", json!({"enabled":enabled}))?
            }
            Request::Retry => return Ok(json!({"queued":drafts::retry(&self.layout)?})),
            Request::Forget { span } => {
                Span::new(span.start_ms, span.end_ms, 31 * 86400000)?;
                let saved = store::saved_overlaps(&self.layout, span)?;
                self.confirm(
                    "forget",
                    json!({"requested":span.iso(),"overlapping_snapshots":saved}),
                )?;
                self.capture.stop();
                self.worker.take();
                let result = store::forget(&self.layout, span);
                if !self.intent.paused {
                    self.capture.start(&self.layout, &self.cfg)
                }
                self.start_asr();
                return result;
            }
            Request::SpeakerAdd {
                span,
                sources,
                snapshot,
                name,
            } => {
                use base64::{Engine, engine::general_purpose::STANDARD};
                ensure!(
                    name.as_deref().is_none_or(speakers::valid_name),
                    "Invalid suggested name"
                );
                let (source, wav) =
                    clip::isolated(&self.layout, span, &sources, snapshot.as_deref())?;
                let names = clip::speakers(&self.layout)?;
                // The private child pipe carries the preview. Never send it to the CLI.
                let details = json!({
                    "source": source,
                    "range": span.iso(),
                    "name": name,
                    "names": names.values().collect::<Vec<_>>(),
                    "wav": STANDARD.encode(&wav)
                });
                let decision = self.decision("speaker_add", details)?;
                let result = speakers::add(
                    &self.layout,
                    decision["name"].as_str().context("Missing name")?,
                    &wav,
                );
                let _ = emit(&json!({"event":"speakers_changed"}));
                return result;
            }
            Request::SpeakerRemove { id } => {
                let name = speakers::removal_name(&self.layout, &id)?;
                self.confirm("speaker_remove", json!({"speaker":id,"name":name}))?;
                let result = speakers::remove(&self.layout, &id, &name);
                // The registry may already have changed even if unlink failed.
                let _ = emit(&json!({"event":"speakers_changed"}));
                return result;
            }
            Request::Archive { span, sources } => {
                Span::new(span.start_ms, span.end_ms, 10800000)?;
                ensure!(
                    !sources.is_empty() && sources.iter().all(|s| config::valid_source(s)),
                    "Explicit sources required"
                );
                let rows = store::chunks(&self.layout.recordings, span, &sources)?;
                ensure!(!rows.is_empty(), "No finalized chunks in selection");
                let a = rows.iter().map(|r| r.span.start_ms).min().unwrap();
                let b = rows.iter().map(|r| r.span.end_ms).max().unwrap();
                self.confirm("archive",json!({"requested":span.iso(),"stored_chunks":Span{start_ms:a,end_ms:b}.iso(),"sources":sources}))?;
                return store::archive(&self.layout, span, &sources, rows);
            }
        }
        Ok(self.status())
    }
    fn respond(&mut self, mut s: UnixStream, awaiting_approval: bool) -> Result<()> {
        // macOS can inherit the listener's nonblocking mode on accept.
        s.set_nonblocking(false)?;
        s.set_read_timeout(Some(Duration::from_secs(2)))?;
        s.set_write_timeout(Some(Duration::from_secs(2)))?;
        let mut buf = String::new();
        BufReader::new(&s).take(65536).read_line(&mut buf)?;
        let reply = match serde_json::from_str(&buf)
            .map_err(anyhow::Error::from)
            .and_then(|r| {
                ensure!(
                    !awaiting_approval || matches!(r, Request::Status | Request::Pause { .. }),
                    "Another request is awaiting approval"
                );
                self.handle(r)
            }) {
            Ok(v) => v,
            Err(e) => json!({"error":e.to_string()}),
        };
        serde_json::to_writer(&mut s, &reply)?;
        Ok(())
    }
}

pub fn serve(cfg: Config, l: Layout) -> Result<()> {
    l.init()?;
    let owner = fs::OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(false)
        .custom_flags(libc::O_NOFOLLOW)
        .open(l.run.join("instance.lock"))?;
    fs2::FileExt::try_lock_exclusive(&owner).context("Another recorder is running")?;
    store::init(&l)?;
    let socket = l.socket();
    if socket.exists() {
        fs::remove_file(&socket)?
    }
    let listener = UnixListener::bind(&socket)?;
    fs::set_permissions(&socket, fs::Permissions::from_mode(0o600))?;
    listener.set_nonblocking(true)?;
    let (tx, decisions) = mpsc::channel();
    let (close, closed) = mpsc::channel();
    thread::spawn(move || {
        for line in io::stdin().lock().lines().map_while(Result::ok) {
            if let Ok(v) = serde_json::from_str::<Value>(&line) {
                if v["event"] == "quit" {
                    break;
                }
                if tx.send(v).is_err() {
                    break;
                }
            }
        }
        let _ = close.send(());
    });
    let state = l.state.join("recorder-state.json");
    config::no_links(&state)?;
    let intent: Intent = if state.exists() {
        serde_json::from_slice(&fs::read(state)?)?
    } else {
        Intent::default()
    };
    if !l.config.exists() {
        l.save(&cfg)?;
    }
    let mut server = Server {
        cfg,
        layout: l,
        intent,
        capture: Capture::default(),
        worker: None,
        decisions,
        listener,
        pause_sequence: 0,
        maintenance_error: None,
    };
    if !intent.paused {
        server.capture.start(&server.layout, &server.cfg)
    }
    server.start_asr();
    let mut notify = None;
    let mut maintenance = None;
    while closed.try_recv().is_err() {
        if server.intent.until.is_some_and(|t| now() >= t) {
            server.set(Intent {
                paused: false,
                until: None,
            })?;
            notify = None;
        }
        match server.listener.accept() {
            Ok((s, _)) => {
                let _ = server.respond(s, false);
                notify = None;
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {}
            Err(e) => return Err(e.into()),
        }
        if maintenance.is_none_or(|t: Instant| t.elapsed() > Duration::from_secs(60)) {
            server.maintenance_error = store::maintain(&server.layout, &server.cfg, false)
                .err()
                .map(|e| e.to_string());
            maintenance = Some(Instant::now());
        }
        if notify.is_none_or(|t: Instant| t.elapsed() > Duration::from_secs(2)) {
            emit(&json!({"event":"status","status":server.status()}))?;
            notify = Some(Instant::now());
        }
        thread::sleep(Duration::from_millis(80));
    }
    server.capture.stop();
    drop(server);
    fs::remove_file(socket)?;
    Ok(())
}
