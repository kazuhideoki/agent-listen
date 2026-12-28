use crate::{
    audio,
    config::{Layout, lock, private_dir},
    store::{self, DRAFTS, db},
    time::{Span, clock, now},
};
use anyhow::{Context, Result, bail, ensure};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    env, fs,
    io::Write,
    path::Path,
    process::{Command, Stdio},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, Instant},
};
use unicode_normalization::UnicodeNormalization;

#[derive(Serialize, Deserialize)]
struct Segment {
    start_ms: i64,
    end_ms: i64,
    text: String,
}

pub fn stats(l: &Layout) -> Result<Value> {
    let c = db(&l.drafts, DRAFTS, false)?;
    let (pending,failed,latest):(i64,i64,Option<i64>)=c.query_row("SELECT count(*) FILTER(WHERE status='pending'),count(*) FILTER(WHERE status='failed'),max(end_ms) FILTER(WHERE status='ready') FROM drafts",[],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?)))?;
    Ok(json!({"pending":pending,"failed":failed,"last_ready":latest.map(clock)}))
}
pub fn retry(l: &Layout) -> Result<usize> {
    Ok(db(&l.drafts,DRAFTS,true)?.execute("UPDATE drafts SET status='pending',attempts=0,next_ms=0 WHERE status='failed' AND origin='native'",[])?)
}
fn transcribe(
    l: &Layout,
    locale: &str,
    samples: &[i16],
    stop: &AtomicBool,
) -> Result<Vec<Segment>> {
    // macOS may purge Caches while the recorder is running.
    private_dir(&l.cache)?;
    let mut wav = tempfile::Builder::new()
        .suffix(".wav")
        .tempfile_in(&l.cache)?;
    wav.write_all(&audio::wav(samples)?)?;
    let helper = env::current_exe()?
        .canonicalize()?
        .with_file_name("agent-listen-speech");
    let mut stdout = tempfile::tempfile_in(&l.cache)?;
    let mut child = Command::new(helper)
        .arg(locale)
        .arg(wav.path())
        .stdin(Stdio::null())
        .stdout(stdout.try_clone()?)
        .stderr(Stdio::null())
        .spawn()?;
    let start = Instant::now();
    loop {
        if let Some(exit) = child.try_wait()? {
            ensure!(exit.success(), "Speech recognition unavailable");
            break;
        }
        if stop.load(Ordering::Acquire) || start.elapsed() > Duration::from_secs(180) {
            let _ = child.kill();
            let _ = child.wait();
            bail!("Speech worker interrupted")
        }
        thread::sleep(Duration::from_millis(150));
    }
    use std::io::Seek;
    stdout.rewind()?;
    Ok(serde_json::from_reader(stdout)?)
}

fn next(l: &Layout, locale: &str, stop: &AtomicBool) -> Result<bool> {
    let c = db(&l.drafts, DRAFTS, true)?;
    let row=c.query_row("SELECT id,start_ms,end_ms,source,attempts FROM drafts WHERE status='pending' AND next_ms<=? AND origin='native' ORDER BY start_ms DESC LIMIT 1",[now()],|r|Ok((r.get::<_,String>(0)?,Span{start_ms:r.get(1)?,end_ms:r.get(2)?},r.get::<_,String>(3)?,r.get::<_,i32>(4)?))).optional()?;
    let Some((id, span, source, attempts)) = row else {
        return Ok(false);
    };
    let data = {
        let _guard = lock(&l.run.join("data.lock"), false)?;
        let rows = store::chunks(&l.recordings, span, &[source])?;
        rows.iter()
            .find(|x| x.id == id)
            .and_then(|x| x.samples(&l.recordings).ok())
    };
    let (status, mut segments) = match data {
        None => ("missing", vec![]),
        Some(audio) => match transcribe(l, locale, &audio, stop) {
            Ok(segments) if segments.is_empty() => ("empty", vec![]),
            Ok(segments) => ("ready", segments),
            Err(_) if stop.load(Ordering::Acquire) => return Ok(false),
            Err(_) => (if attempts >= 2 { "failed" } else { "pending" }, vec![]),
        },
    };
    for s in &mut segments {
        s.start_ms = (s.start_ms + span.start_ms).clamp(span.start_ms, span.end_ms - 1);
        s.end_ms = (s.end_ms + span.start_ms).clamp(s.start_ms + 1, span.end_ms);
    }
    c.execute("UPDATE drafts SET status=?,segments=?,attempts=attempts+1,next_ms=? WHERE id=? AND status='pending'",params![status,serde_json::to_string(&segments)?,now()+60_000,id])?;
    Ok(true)
}
pub struct Worker {
    stop: Arc<AtomicBool>,
    handle: Option<thread::JoinHandle<()>>,
}
impl Worker {
    pub fn start(layout: Layout, locale: String) -> Self {
        let stop = Arc::new(AtomicBool::new(false));
        let flag = stop.clone();
        let handle = thread::spawn(move || {
            while !flag.load(Ordering::Acquire) {
                if !next(&layout, &locale, &flag).unwrap_or(false) {
                    for _ in 0..10 {
                        if flag.load(Ordering::Acquire) {
                            return;
                        }
                        thread::sleep(Duration::from_millis(200))
                    }
                }
            }
        });
        Self {
            stop,
            handle: Some(handle),
        }
    }
}
impl Drop for Worker {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

fn norm(s: &str) -> String {
    s.nfkc()
        .flat_map(char::to_lowercase)
        .filter(|c| !c.is_whitespace())
        .collect()
}
pub fn matches(text: &str, terms: &[String]) -> bool {
    if terms.is_empty() {
        return true;
    }
    let t = norm(text);
    terms.iter().any(|term| t.contains(&norm(term)))
}
pub fn note_paths(root: &Path) -> Result<Vec<std::path::PathBuf>> {
    let mut paths = vec![];
    for month in fs::read_dir(root)? {
        let month = month?;
        if !month.file_type()?.is_dir() {
            continue;
        }
        let name = month.file_name().to_string_lossy().into_owned();
        if !valid_month(&name) {
            continue;
        }
        for f in fs::read_dir(month.path())? {
            let f = f?;
            if f.file_type()?.is_file()
                && f.path().extension().is_some_and(|e| e == "md")
                && f.metadata()?.len() < 8 * 1024 * 1024
            {
                paths.push(f.path())
            }
        }
    }
    paths.sort();
    Ok(paths)
}
pub fn notes(root: &Path, terms: &[String]) -> Result<Vec<Value>> {
    let paths = note_paths(root)?;
    let mut results = vec![];
    for p in paths.into_iter().rev() {
        if let Ok(text) = fs::read_to_string(&p)
            && (matches(&text, terms) || matches(&p.file_name().unwrap().to_string_lossy(), terms))
        {
            let hit = text.lines().find(|s| matches(s, terms)).unwrap_or_default();
            results.push(json!({"file":p,"title":text.lines().next().unwrap_or_default().chars().take(150).collect::<String>(),"match":hit.chars().take(280).collect::<String>()}));
            if results.len() == 20 {
                break;
            }
        }
    }
    Ok(results)
}
pub fn valid_month(s: &str) -> bool {
    s.len() == 7 && chrono::NaiveDate::parse_from_str(&format!("{s}-01"), "%Y-%m-%d").is_ok()
}
pub fn month(l: &Layout, s: &str) -> Result<Value> {
    ensure!(valid_month(s), "Use YYYY-MM");
    let p = l.notes.join(s);
    private_dir(&p)?;
    Ok(json!({"month_dir":p}))
}

type Coverage = std::collections::BTreeMap<String, Vec<Span>>;

fn native_coverage(conn: &rusqlite::Connection, span: Span) -> Result<Coverage> {
    // Resolve overlaps at the segment level. A pending native draft has no
    // usable text and should not suppress an imported observation.
    let mut native = std::collections::BTreeMap::<String, Vec<Span>>::new();
    let mut ready=conn.prepare("SELECT source,start_ms,end_ms FROM drafts WHERE origin='native' AND status='ready' AND start_ms<? AND end_ms>? ORDER BY start_ms")?;
    let mut spans = ready.query(params![span.end_ms, span.start_ms])?;
    while let Some(row) = spans.next()? {
        native.entry(row.get(0)?).or_default().push(Span {
            start_ms: row.get(1)?,
            end_ms: row.get(2)?,
        });
    }
    for ranges in native.values_mut() {
        *ranges = crate::time::merge(std::mem::take(ranges))
    }
    Ok(native)
}

fn covered(ranges: &Coverage, source: &str, span: Span) -> bool {
    ranges.get(source).is_some_and(|spans| {
        let i = spans.partition_point(|s| s.end_ms <= span.start_ms);
        spans.get(i).is_some_and(|s| s.contains(span))
    })
}

// Group only consecutive segments of a single draft. Retain the individual
// times and never bridge an audio gap or an omitted (e.g. imported) segment.
struct Paragraph {
    first: usize,
    span: Span,
    parts: Vec<Span>,
    text: String,
    available: bool,
}

impl Paragraph {
    fn continues(&self, index: usize, part: Span) -> bool {
        self.first + self.parts.len() == index
            && part.start_ms >= self.span.end_ms
            && part.start_ms - self.span.end_ms < 2_000
            && part.end_ms - self.span.start_ms <= 15_000
            && !self.text.is_empty()
            && !self
                .text
                .trim_end()
                .ends_with(['。', '！', '？', '.', '!', '?'])
    }

    fn append(&mut self, part: Span, text: &str) {
        // Apple Speech strips surrounding whitespace. Restore word boundaries
        // for Latin text without inserting spaces between Japanese fragments.
        if self
            .text
            .ends_with(|c: char| c.is_ascii_alphanumeric() || c == ',')
            && text.starts_with(|c: char| c.is_ascii_alphanumeric())
        {
            self.text.push(' ');
        }
        self.text.push_str(text);
        self.span.end_ms = part.end_ms;
        self.parts.push(part);
    }
}

// The viewer needs every segment in a rolling window, including rows which do
// not yet have text. The CLI search has a different result limit and ordering.
pub fn recent(l: &Layout, window: Span) -> Result<Value> {
    let mut audio = Coverage::new();
    for chunk in store::chunks(&l.recordings, window, &[])? {
        if chunk.path(&l.recordings).is_ok() {
            audio.entry(chunk.source).or_default().push(chunk.span);
        }
    }
    for spans in audio.values_mut() {
        *spans = crate::time::merge(std::mem::take(spans));
    }
    let db = db(&l.drafts, DRAFTS, false)?;
    let native = native_coverage(&db, window)?;
    let mut q = db.prepare(
        "SELECT id,source,start_ms,end_ms,status,segments,origin
        FROM drafts WHERE start_ms<? AND end_ms>? ORDER BY start_ms,id",
    )?;
    let mut rows = q.query(params![window.end_ms, window.start_ms])?;
    let mut items = vec![];
    while let Some(row) = rows.next()? {
        let id: String = row.get(0)?;
        let source: String = row.get(1)?;
        let range = Span {
            start_ms: row.get(2)?,
            end_ms: row.get(3)?,
        };
        let status: String = row.get(4)?;
        let origin: String = row.get(6)?;
        let mut segments: Vec<Segment> = serde_json::from_str(&row.get::<_, String>(5)?)?;
        if segments.is_empty() {
            segments.push(Segment {
                start_ms: range.start_ms,
                end_ms: range.end_ms,
                text: String::new(),
            });
        }
        let mut paragraphs: Vec<Paragraph> = vec![];
        for (index, segment) in segments.into_iter().enumerate() {
            let raw = Span {
                start_ms: segment.start_ms,
                end_ms: segment.end_ms,
            };
            if raw.start_ms >= raw.end_ms
                || !range.contains(raw)
                || (origin == "imported" && covered(&native, &source, raw))
            {
                continue;
            }
            let Some(part) = window.intersection(raw) else {
                continue;
            };
            let preview = Span {
                start_ms: part.start_ms,
                end_ms: part.end_ms.min(part.start_ms + 120_000),
            };
            let available = covered(&audio, &source, preview);
            if status == "ready"
                && !segment.text.is_empty()
                && let Some(last) = paragraphs.last_mut()
                && last.continues(index, part)
                && last.available == available
                && (!available
                    || covered(
                        &audio,
                        &source,
                        Span {
                            start_ms: last.span.start_ms,
                            end_ms: part.end_ms,
                        },
                    ))
            {
                last.append(part, &segment.text);
            } else {
                paragraphs.push(Paragraph {
                    first: index,
                    span: part,
                    parts: vec![part],
                    text: segment.text,
                    available,
                });
            }
        }
        for paragraph in paragraphs {
            let Span { start_ms, end_ms } = paragraph.span;
            items.push(json!({
                "id":format!("{id}:{}",paragraph.first),"draft":id,"source":source,
                "start_ms":start_ms,"end_ms":end_ms,"preview_end":end_ms.min(start_ms + 120_000),
                "available":paragraph.available,"status":status,"text":paragraph.text,
                "parts":paragraph.parts,
            }));
        }
    }
    items.sort_by_key(|s| s["start_ms"].as_i64());
    Ok(json!(items))
}

pub fn search(
    l: &Layout,
    span: Span,
    sources: &[String],
    terms: &[String],
    find: bool,
) -> Result<Value> {
    let conn = db(&l.drafts, DRAFTS, false)?;
    let mut q=conn.prepare("SELECT source,start_ms,end_ms,status,segments,origin FROM drafts WHERE start_ms<? AND end_ms>? ORDER BY start_ms DESC,origin='native' DESC")?;
    let mut r = q.query(params![span.end_ms, span.start_ms])?;
    let native = native_coverage(&conn, span)?;
    let mut out = vec![];
    let mut truncated = false;
    let mut statuses = std::collections::BTreeMap::<String, u32>::new();
    let mut buckets = std::collections::BTreeMap::<(i64, String), Vec<(i64, String)>>::new();
    while let Some(row) = r.next()? {
        let source: String = row.get(0)?;
        if !sources.is_empty() && !sources.contains(&source) {
            continue;
        }
        let status: String = row.get(3)?;
        *statuses.entry(status.clone()).or_default() += 1;
        let origin: String = row.get(5)?;
        let segments: Vec<Segment> =
            serde_json::from_str(&row.get::<_, String>(4)?).context("Bad draft segment")?;
        if !find && segments.is_empty() {
            out.push(json!({"source":source,"range":[clock(row.get(1)?),clock(row.get(2)?)],"status":status,"origin":origin}));
        }
        for s in segments.into_iter().rev() {
            let range = Span {
                start_ms: s.start_ms,
                end_ms: s.end_ms,
            };
            if !span.overlaps(range) || (origin == "imported" && covered(&native, &source, range)) {
                continue;
            }
            if find {
                let minute = s.start_ms / 60000 * 60000;
                buckets
                    .entry((minute, source.clone()))
                    .or_default()
                    .push((s.start_ms, s.text));
            } else {
                out.push(json!({"source":source,"range":range.iso(),"status":status,"text":s.text,"origin":origin}));
            }
        }
        if !find && out.len() > 2000 {
            truncated = true;
            out.truncate(2000);
            break;
        }
    }
    if find {
        for ((ms, src), mut parts) in buckets.into_iter().rev() {
            parts.sort();
            let t = parts
                .into_iter()
                .map(|(_, t)| t)
                .collect::<Vec<_>>()
                .join(" ");
            if matches(&t, terms) {
                if out.len() == 200 {
                    truncated = true;
                    break;
                }
                out.push(json!({"minute":clock(ms),"source":src,"text":t.chars().take(500).collect::<String>()}));
            }
        }
    }
    out.reverse();
    let mut result =
        json!({"requested_range":span.iso(),"items":out,"truncated":truncated,"statuses":statuses});
    if find {
        result["saved_notes"] = json!(notes(&l.notes, terms)?)
    }
    Ok(result)
}
