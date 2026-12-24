mod apps;
mod audio;
mod capture;
mod clip;
mod codec;
mod config;
mod control;
mod drafts;
mod listener;
mod skills;
mod speakers;
mod store;
mod tap;
mod time;
mod viewer;

use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use clap::{Args, Parser, Subcommand};
use config::{Config, Layout};
use control::Request;
use serde_json::{Value, json};

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct SettingsEdit {
    previous: Config,
    next: Config,
}
use std::{
    env,
    io::{self, Read, Write},
};
use time::{Span, duration, now, stamp};

#[derive(Parser)]
#[command(
    version,
    about = "Search local conversations and listen back to selected audio",
    after_help = "Use ISO 8601 timestamps with offsets or Unix milliseconds. All intervals are half-open. Commands return JSON unless an audio format is requested."
)]
struct Cli {
    #[command(subcommand)]
    command: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    #[command(hide = true)]
    Serve,
    #[command(hide = true)]
    Viewer {
        #[command(subcommand)]
        action: viewer::Action,
    },
    /// Manage the two bundled skill links. Existing unrelated files are preserved.
    Skill {
        #[arg(long, value_enum, global = true, default_value = "agents")]
        target: skills::Target,
        #[command(subcommand)]
        action: skills::Action,
    },
    /// Inspect the menu bar app, sources and local transcription queue.
    Status,
    /// Check paths, recording health, dependencies and skill links.
    Doctor,
    /// Pause recording until resumed or for a duration such as 30m.
    Pause {
        #[arg(long="for",value_parser=duration)]
        period: Option<i64>,
    },
    /// Request recording in the menu bar app.
    Resume,
    /// Change launch at login in the menu bar app.
    Autostart {
        #[arg(value_parser=["on","off"])]
        state: String,
    },
    /// Inspect or update configuration.
    Config {
        #[command(subcommand)]
        action: Settings,
    },
    /// Discover applications or manage the recording allowlist.
    Sources {
        #[command(subcommand)]
        action: Sources,
    },
    /// Display local recording usage and limits.
    Storage,
    /// Show recorded sources, activity hints and gaps, independently of drafts.
    Activity(Window),
    /// Search draft text and notes. Terms are alternatives.
    Find {
        terms: Vec<String>,
        #[arg(long,value_parser=stamp)]
        at: Option<i64>,
        #[arg(long,default_value_t=60,value_parser=clap::value_parser!(i64).range(1..=1440))]
        minutes: i64,
        #[arg(long = "source")]
        sources: Vec<String>,
    },
    /// Read timestamped draft segments and pending intervals.
    Draft(Window),
    /// Retry failed local transcription jobs.
    Retry,
    /// Delegate listening to a read-only Codex audio session.
    Listen(listener::Listen),
    /// Recheck a decision against the original audio.
    Verify {
        #[command(flatten)]
        options: listener::Listen,
        #[arg(long)]
        question: String,
    },
    /// Create a private Ogg Opus clip. Never marks it heard.
    Clip {
        #[command(flatten)]
        selection: Selection,
        #[arg(long, default_value_t = 1.)]
        speed: f64,
    },
    /// Output an issued clip (or an interval) as Ogg bytes or Base64.
    ClipSlice {
        clip_id: String,
        #[arg(long, default_value_t = 0)]
        offset_ms: i64,
        #[arg(long)]
        duration_ms: Option<i64>,
        #[arg(long)]
        base64: bool,
    },
    /// Ask the menu bar app to retain original audio for the selected sources.
    Archive(Window),
    /// Request removal of recent rolling audio, drafts and overlapping clips.
    Forget {
        #[arg(long,value_parser=duration)]
        last: i64,
    },
    /// Search saved observations or prepare a monthly notes directory.
    Notes {
        terms: Vec<String>,
        #[arg(long)]
        init_month: Option<String>,
    },
    /// Check, register, remove or listen to speaker references.
    Speakers {
        #[command(subcommand)]
        action: Speakers,
    },
}
#[derive(Subcommand)]
enum Speakers {
    /// Check an isolated 5–20 second sample without saving or playing it.
    Check {
        #[command(flatten)]
        window: Window,
        #[arg(long)]
        snapshot: Option<String>,
    },
    /// Preview and name a sample on this Mac before saving.
    Add {
        #[command(flatten)]
        window: Window,
        #[arg(long)]
        snapshot: Option<String>,
        #[arg(long)]
        name: Option<String>,
    },
    /// Delete a reference and its issued clips after confirmation.
    Remove {
        id: String,
    },
    List,
    Clip {
        id: String,
    },
}
#[derive(Subcommand)]
enum Sources {
    List,
    Discover,
    Add { source: String },
    Remove { source: String },
}
#[derive(Subcommand)]
enum Settings {
    Show,
    Set {
        key: String,
        value: String,
    },
    #[command(hide = true)]
    Apply,
}
#[derive(Clone, Debug, Args)]
struct Window {
    #[arg(value_parser=stamp)]
    start: i64,
    #[arg(value_parser=stamp)]
    end: i64,
    /// microphone or application:BUNDLE_ID. Repeat to combine sources.
    #[arg(long = "source")]
    sources: Vec<String>,
}
fn validate_sources(sources: &[String]) -> Result<()> {
    ensure!(
        sources.len() <= 32
            && sources.iter().enumerate().all(|(i, s)|
                (s == "file" || config::valid_source(s)) && !sources[..i].contains(s)),
        "Invalid or duplicate source. Use microphone, file or application:BUNDLE_ID"
    );
    Ok(())
}
impl Window {
    fn span(&self) -> Result<Span> {
        validate_sources(&self.sources)?;
        Span::new(self.start, self.end, 86_400_000)
    }
}
#[derive(Clone, Debug, Args)]
struct Selection {
    #[command(flatten)]
    window: Window,
    /// Use a saved archive in place of rolling recordings.
    #[arg(long, conflicts_with = "direct")]
    snapshot: Option<String>,
    /// Explicitly select finalized chunks without a draft.
    #[arg(long)]
    direct: bool,
}
impl Selection {
    fn render(&self, l: &Layout, speed: f64) -> Result<clip::Clip> {
        ensure!(
            !self.direct || !self.window.sources.is_empty(),
            "--direct requires --source"
        );
        clip::render(
            l,
            self.window.span()?,
            &self.window.sources,
            self.snapshot.as_deref(),
            speed,
        )
    }
}

fn set(cfg: &Config, key: &str, value: &str) -> Result<Config> {
    let mut v = json!(cfg);
    let target = if let Some(name) = key.strip_prefix("paths.") {
        v["paths"].get_mut(name)
    } else {
        v.get_mut(key)
    }
    .context("Unknown setting")?;
    *target = match target {
        Value::String(_) => json!(value),
        Value::Bool(_) => json!(value.parse::<bool>()?),
        Value::Number(_) => json!(value.parse::<u32>()?),
        _ => bail!("Use sources add or remove for the source list"),
    };
    let c: Config = serde_json::from_value(v)?;
    c.validate()?;
    Ok(c)
}

fn status(l: &Layout) -> Result<Value> {
    if !l.socket().exists() {
        return Ok(json!({"state":"stopped"}));
    }
    match control::send(l, &Request::Status) {
        Ok(v) => Ok(v),
        Err(e)
            if e.downcast_ref::<io::Error>()
                .is_some_and(|e| e.kind() == io::ErrorKind::ConnectionRefused) =>
        {
            Ok(json!({"state":"stopped"}))
        }
        Err(e) => Err(e),
    }
}

fn run(cmd: Cmd, cfg: Config, l: Layout) -> Result<Value> {
    let request = |r| control::send(&l, &r);
    match cmd {
        Cmd::Serve => {
            control::serve(cfg, l)?;
            return Ok(Value::Null);
        }
        Cmd::Skill { target, action } => return skills::apply(target, action),
        Cmd::Status => return status(&l),
        Cmd::Doctor => {
            let exe = env::current_exe()?.canonicalize()?;
            let codex = env::var_os("AGENT_LISTEN_CODEX_BIN")
                .map(std::path::PathBuf::from)
                .map_or_else(
                    || {
                        env::split_paths(&env::var_os("PATH").unwrap_or_default())
                            .any(|p| p.join("codex").is_file())
                    },
                    |p| p.is_file(),
                );
            return Ok(json!({
                "version":env!("CARGO_PKG_VERSION"),
                "paths":l,
                "status":status(&l).unwrap_or_else(|e|json!({"error":e.to_string()})),
                "storage":store::stats(&l).ok(),
                "speech_worker":exe.with_file_name("agent-listen-speech").is_file(),
                "drafts":drafts::stats(&l).ok(),
                "skills":skills::diagnostics()?,
                "model":cfg.model,
                "codex":codex
            }));
        }
        Cmd::Pause { period } => {
            return request(Request::Pause {
                until: period.map(|d| now() + d),
            });
        }
        Cmd::Resume => return request(Request::Resume),
        Cmd::Autostart { state } => {
            return request(Request::Autostart {
                enabled: state == "on",
            });
        }
        Cmd::Retry => return request(Request::Retry),
        Cmd::Config { action } => {
            let next = match action {
                Settings::Show => return Ok(json!({"config":cfg,"paths":l})),
                Settings::Set { key, value } => set(&cfg, &key, &value)?,
                Settings::Apply => {
                    let edit: SettingsEdit = serde_json::from_reader(io::stdin().take(65536))?;
                    ensure!(
                        edit.previous == cfg,
                        "Configuration changed. Reopen Settings before saving."
                    );
                    edit.next
                }
            };
            return request(Request::Config {
                config: Box::new(next),
                previous: Box::new(cfg),
            });
        }
        Cmd::Sources { action } => {
            let mut next = cfg.clone();
            let add = matches!(action, Sources::Add { .. });
            match action {
                Sources::List => return Ok(json!(cfg.sources)),
                Sources::Discover => {
                    let s = apps::application_audio_snapshot()?;
                    let items = s
                        .applications
                        .iter()
                        .map(|a| {
                            let contents = a.bundle_path.join("Contents");
                            let playing = s.processes.iter().any(|p| {
                                p.running_output && p.executable_path.starts_with(&contents)
                            });
                            json!({
                                "source":format!("application:{}",a.bundle_id),
                                "name":a.display_name,
                                "playing":playing
                            })
                        })
                        .collect::<Vec<_>>();
                    return Ok(json!(items));
                }
                Sources::Add { source } | Sources::Remove { source } => {
                    let key = if source == "microphone" || source.starts_with("application:") {
                        source
                    } else {
                        format!("application:{source}")
                    };
                    ensure!(config::valid_source(&key), "Invalid source");
                    if add && !next.sources.contains(&key) {
                        if let Some(id) = key.strip_prefix("application:") {
                            apps::inspect_audio_application(id)?;
                        }
                        next.sources.push(key);
                    } else if !add {
                        next.sources.retain(|s| *s != key)
                    }
                }
            }
            return request(Request::Config {
                config: Box::new(next),
                previous: Box::new(cfg),
            });
        }
        Cmd::Archive(w) => {
            return request(Request::Archive {
                span: w.span()?,
                sources: w.sources,
            });
        }
        Cmd::Forget { last } => {
            let end = now();
            return request(Request::Forget {
                span: Span {
                    start_ms: end - last,
                    end_ms: end,
                },
            });
        }
        _ => {}
    }
    if !matches!(cmd, Cmd::ClipSlice { .. }) {
        l.init()?;
    }
    match cmd {
        Cmd::Viewer { action } => viewer::run(&l, action),
        Cmd::Listen(options) => listener::run(&l, &cfg, options, None),
        Cmd::Verify { options, question } => listener::run(&l, &cfg, options, Some(question)),
        Cmd::Storage => Ok(
            json!({"usage":store::stats(&l)?,"retention_days":cfg.retention_days,"max_gb":cfg.max_gb}),
        ),
        Cmd::Activity(w) => store::activity(&l.recordings, w.span()?, &w.sources),
        Cmd::Draft(w) => drafts::search(&l, w.span()?, &w.sources, &[], false),
        Cmd::Find {
            terms,
            at,
            minutes,
            sources,
        } => {
            validate_sources(&sources)?;
            let end = at.unwrap_or_else(now);
            drafts::search(
                &l,
                Span::new(end - minutes * 60000, end, 86400000)?,
                &sources,
                &terms,
                true,
            )
        }
        Cmd::Clip { selection, speed } => Ok(json!(selection.render(&l, speed)?)),
        Cmd::ClipSlice {
            clip_id,
            offset_ms,
            duration_ms,
            base64,
        } => {
            let audio = clip::slice(&l, &clip_id, offset_ms, duration_ms)?;
            if base64 {
                println!("{}", STANDARD.encode(audio))
            } else {
                io::stdout().write_all(&audio)?
            }
            Ok(Value::Null)
        }
        Cmd::Notes { terms, init_month } => {
            if let Some(s) = init_month {
                drafts::month(&l, &s)
            } else {
                Ok(json!(drafts::notes(&l.notes, &terms)?))
            }
        }
        Cmd::Speakers { action } => match action {
            Speakers::Check { window, snapshot } => {
                let span = window.span()?;
                let (source, _) = clip::isolated(&l, span, &window.sources, snapshot.as_deref())?;
                Ok(
                    json!({"range":span.iso(),"source":source,"sources":window.sources,"snapshot_id":snapshot}),
                )
            }
            Speakers::Add {
                window,
                snapshot,
                name,
            } => request(Request::SpeakerAdd {
                span: window.span()?,
                sources: window.sources,
                snapshot,
                name,
            }),
            Speakers::Remove { id } => request(Request::SpeakerRemove { id }),
            Speakers::List => Ok(json!(clip::speakers(&l)?)),
            Speakers::Clip { id } => Ok(json!(clip::speaker(&l, &id)?)),
        },
        _ => unreachable!(),
    }
}
fn dispatch(cmd: Cmd) -> Result<Value> {
    if env::var_os("AGENT_LISTEN_WORKER").is_some() {
        let Cmd::ClipSlice { clip_id, .. } = &cmd else {
            bail!("Only clip-slice is available in listening workers");
        };
        ensure!(
            env::var("AGENT_LISTEN_WORKER_IDS")?
                .split(',')
                .any(|s| s == clip_id),
            "Clip not issued for this session"
        );
        // Do not read the user's config or initialize any directories in a worker.
        let cfg = Config::default();
        let layout = Layout::resolve(std::path::PathBuf::new(), &cfg)?;
        return run(cmd, cfg, layout);
    }
    let (cfg, l) = config::load()?;
    run(cmd, cfg, l)
}

fn main() {
    unsafe {
        libc::umask(0o077);
    }
    let args = Cli::parse();
    match dispatch(args.command) {
        Ok(Value::Null) => {}
        Ok(v) => println!("{v}"),
        Err(e) => {
            eprintln!("{}", json!({"error":format!("{e:#}")}));
            std::process::exit(1)
        }
    }
}

#[cfg(test)]
mod tests;
