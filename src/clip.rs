use crate::{
    audio,
    config::{Layout, atomic, lock, no_links, private_dir},
    store,
    time::{Span, clock, merge, now},
};
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
};

#[derive(Debug, Serialize, Deserialize)]
pub struct Clip {
    pub clip_id: String,
    pub created_ms: i64,
    pub duration_ms: i64,
    pub requested_range: Option<[String; 2]>,
    pub span: Option<Span>,
    pub sources: Vec<String>,
    pub speed: f64,
    pub gaps: Vec<Value>,
    pub silence_skipped: Vec<Value>,
    pub available: Vec<Span>,
    pub snapshot_id: Option<String>,
    pub archived_range: Option<[String; 2]>,
    pub coverage: Option<String>,
    pub speaker: Option<String>,
    pub bytes: usize,
}

pub fn files(l: &Layout, id: &str) -> Result<PathBuf> {
    ensure!(
        id.len() == 32 && id.bytes().all(|c| c.is_ascii_hexdigit()),
        "Invalid clip ID"
    );
    let p = l.clips().join(id);
    no_links(&p)?;
    Ok(p)
}

fn issue(l: &Layout, mut meta: Clip, data: Vec<i16>) -> Result<Clip> {
    let dir = files(l, &meta.clip_id)?;
    let bytes = audio::encode(&data)?;
    meta.bytes = bytes.len();
    meta.duration_ms = (data.len() / audio::PER_MS) as i64;
    private_dir(&dir)?;
    // Publish the deletion range before writing any sensitive payload.
    atomic(&dir.join("clip.json"), &serde_json::to_vec(&meta)?)?;
    atomic(&dir.join("audio.ogg"), &bytes)?;
    Ok(meta)
}

pub fn render(
    l: &Layout,
    span: Span,
    sources: &[String],
    snapshot: Option<&str>,
    speed: f64,
) -> Result<Clip> {
    ensure!(
        span.duration() <= 1_200_000,
        "Split audio into at most 20-minute intervals"
    );
    let _guard = lock(&l.run.join("data.lock"), false)?;
    let mut archived_range = None;
    let mut coverage = None;
    let (root, selected) = if let Some(s) = snapshot {
        let (root, m) = store::snapshot(l, s)?;
        ensure!(
            m.span().contains(span) && sources.iter().all(|k| m.sources.contains(k)),
            "Outside snapshot range or sources"
        );
        archived_range = Some(m.archived_range);
        coverage = Some(if m.complete { "complete" } else { "incomplete" }.to_string());
        (
            root,
            if sources.is_empty() {
                m.sources
            } else {
                sources.to_vec()
            },
        )
    } else {
        (l.recordings.clone(), sources.to_vec())
    };
    let Mix {
        samples,
        sources,
        gaps,
        available,
    } = mix(&root, span, selected)?;
    ensure!(
        !available.is_empty(),
        "No readable audio in the requested range"
    );
    issue(
        l,
        Clip {
            clip_id: store::id(),
            created_ms: now(),
            duration_ms: 0,
            requested_range: Some(span.iso()),
            span: Some(span),
            sources,
            speed,
            gaps,
            silence_skipped: vec![],
            available: merge(available),
            snapshot_id: snapshot.map(String::from),
            archived_range,
            coverage,
            speaker: None,
            bytes: 0,
        },
        audio::speed(samples, speed)?,
    )
}

struct Mix {
    samples: Vec<i16>,
    sources: Vec<String>,
    gaps: Vec<Value>,
    available: Vec<Span>,
}

// A viewer window can fall entirely inside a gap. Preserve the source timeline.
pub fn preview(l: &Layout, id: &str, span: Span) -> Result<Vec<u8>> {
    let _guard = lock(&l.run.join("data.lock"), false)?;
    let (root, m) = store::snapshot(l, id)?;
    Span::new(span.start_ms, span.end_ms, 120_000)?;
    ensure!(m.span().contains(span), "Outside snapshot");
    audio::wav(&mix(&root, span, m.sources)?.samples)
}

// Called under the viewer's shared data lock after checking the draft and its source.
// Never issue a cached clip or pass missing audio off as silence.
pub fn rolling_preview(l: &Layout, span: Span, source: String) -> Result<Vec<u8>> {
    Span::new(span.start_ms, span.end_ms, 120_000)?;
    let track = mix(&l.recordings, span, vec![source])?;
    ensure!(track.gaps.is_empty(), "Draft audio unavailable");
    audio::wav(&track.samples)
}

fn mix(root: &Path, span: Span, selected: Vec<String>) -> Result<Mix> {
    let rows = store::chunks(root, span, &selected)?;
    let sources = if selected.is_empty() {
        store::source_list(&rows)
    } else {
        selected
    };
    ensure!(
        !sources.is_empty() && sources.len() <= 32,
        "No finalized sources in range"
    );
    let mut mix = vec![0i32; span.duration() as usize * audio::PER_MS];
    let mut gaps = vec![];
    let mut available = vec![];
    for src in &sources {
        let mut used = vec![];
        for row in rows.iter().filter(|r| &r.source == src) {
            let Some(part) = row.span.intersection(span) else {
                continue;
            };
            let parts = part.minus(&used);
            if parts.is_empty() {
                continue;
            }
            let Ok(samples) = row.samples(root) else {
                continue;
            };
            for s in parts {
                let src_i = (s.start_ms - row.span.start_ms) as usize * audio::PER_MS;
                let dest_i = (s.start_ms - span.start_ms) as usize * audio::PER_MS;
                let n = s.duration() as usize * audio::PER_MS;
                for (out, x) in mix[dest_i..dest_i + n]
                    .iter_mut()
                    .zip(&samples[src_i..src_i + n])
                {
                    *out += i32::from(*x)
                }
                used.push(s);
            }
        }
        for g in span.minus(&used) {
            gaps.push(json!([src, clock(g.start_ms), clock(g.end_ms)]))
        }
        available.extend(used);
    }
    let peak = mix
        .iter()
        .map(|x| x.unsigned_abs())
        .max()
        .unwrap_or(0)
        .max(32767);
    let samples = mix
        .into_iter()
        .map(|v| v as f64 * 32767.0 / peak as f64)
        .map(|s| s as i16)
        .collect();
    Ok(Mix {
        samples,
        sources,
        gaps,
        available,
    })
}

pub fn speakers(l: &Layout) -> Result<BTreeMap<String, String>> {
    let path = l.speakers.join("names.json");
    no_links(&path)?;
    if !path.exists() {
        return Ok(BTreeMap::new());
    }
    let names: BTreeMap<String, String> = serde_json::from_slice(&fs::read(path)?)?;
    Ok(names)
}
pub fn speaker(l: &Layout, id: &str) -> Result<Clip> {
    let _guard = lock(&l.run.join("data.lock"), false)?;
    let data = reference(l, id)?;
    issue(
        l,
        Clip {
            clip_id: store::id(),
            created_ms: now(),
            duration_ms: 0,
            requested_range: None,
            span: None,
            sources: vec![],
            speed: 1.,
            gaps: vec![],
            silence_skipped: vec![],
            available: vec![],
            snapshot_id: None,
            archived_range: None,
            coverage: None,
            speaker: Some(id.into()),
            bytes: 0,
        },
        data,
    )
}

fn read_meta(dir: &Path) -> Result<Clip> {
    let path = dir.join("clip.json");
    no_links(&path)?;
    Ok(serde_json::from_slice(&fs::read(path)?)?)
}

// The worker runs without the store lock. A deleted clip's directory can
// survive cleanup if it also contains unrelated files such as .DS_Store.
pub fn observation_path(l: &Layout, clip: &Clip) -> Result<PathBuf> {
    let dir = files(l, &clip.clip_id)?;
    let meta = read_meta(&dir).context("The source clip was removed while listening")?;
    ensure!(
        meta.clip_id == clip.clip_id
            && meta.created_ms == clip.created_ms
            && fs::symlink_metadata(dir.join("audio.ogg")).is_ok_and(|f| f.is_file()),
        "The source clip was removed while listening"
    );
    Ok(dir.join("observations.md"))
}

pub fn slice(l: &Layout, id: &str, offset: i64, duration: Option<i64>) -> Result<Vec<u8>> {
    let fd = fs::File::open(l.run.join("data.lock"))?;
    fs2::FileExt::lock_shared(&fd)?;
    let dir = files(l, id)?;
    let m = read_meta(&dir)?;
    ensure!(
        m.clip_id == id && now() - m.created_ms <= 604800000,
        "Invalid or expired clip"
    );
    let path = dir.join("audio.ogg");
    no_links(&path)?;
    let info = fs::symlink_metadata(&path)?;
    ensure!(
        info.is_file()
            && info.len() == m.bytes as u64
            && m.bytes <= 64 * 1024 * 1024
            && (1..=1_200_000).contains(&m.duration_ms),
        "Invalid clip payload"
    );
    ensure!(offset >= 0 && offset < m.duration_ms, "Invalid offset");
    let n = duration.unwrap_or(m.duration_ms - offset);
    ensure!(n > 0 && n <= m.duration_ms - offset, "Slice outside clip");
    if offset == 0 && n == m.duration_ms {
        return Ok(fs::read(path)?);
    }
    let audio = audio::load(&path)?;
    let range = offset as usize * audio::PER_MS..(offset + n) as usize * audio::PER_MS;
    audio::encode(audio.get(range).context("Truncated clip")?)
}

pub fn prune(l: &Layout, span: Option<Span>) -> Result<usize> {
    prune_matching(l, span, None).map(|(removed, _)| removed)
}
pub fn purge_speaker(l: &Layout, id: &str) -> Result<(usize, usize)> {
    prune_matching(l, None, Some(id))
}
fn prune_matching(l: &Layout, span: Option<Span>, speaker: Option<&str>) -> Result<(usize, usize)> {
    let mut unknown = 0;
    let mut count = 0;
    no_links(&l.clips())?;
    let entries = match fs::read_dir(l.clips()) {
        Ok(entries) => entries,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok((0, 0)),
        Err(e) => return Err(e.into()),
    };
    let mut result = Ok(());
    for entry in entries {
        result = result.and(
            prune_one(entry?, span, speaker, &mut unknown)
                .map(|removed| count += usize::from(removed)),
        );
    }
    result?;
    Ok((count, unknown))
}

fn prune_one(
    f: fs::DirEntry,
    span: Option<Span>,
    speaker: Option<&str>,
    unknown: &mut usize,
) -> Result<bool> {
    let name = f.file_name().to_string_lossy().into_owned();
    if !f.file_type()?.is_dir() || name.len() != 32 || !name.bytes().all(|c| c.is_ascii_hexdigit())
    {
        return Ok(false);
    }
    let path = f.path();
    let should = match read_meta(&path) {
        Ok(meta) if speaker.is_some() && meta.clip_id == name => meta.speaker.as_deref() == speaker,
        _ if speaker.is_some() => {
            // An unrelated corrupt entry cannot establish speaker ownership.
            // Leave it untouched and report potential residual audio.
            if path.join("audio.ogg").try_exists().unwrap_or(true) {
                *unknown += 1;
            }
            false
        }
        Ok(meta) if meta.clip_id == name => {
            now() - meta.created_ms >= 604800000
                || span.is_some_and(|s| meta.span.is_some_and(|other| s.overlaps(other)))
        }
        // An interrupted cleanup in an older build could leave only the payloads.
        // Never infer overlap for an unknown range or touch an unrelated folder.
        Err(e)
            if e.downcast_ref::<std::io::Error>()
                .is_some_and(|e| e.kind() == std::io::ErrorKind::NotFound) =>
        {
            f.metadata()?
                .modified()?
                .elapsed()
                .is_ok_and(|age| age.as_secs() >= 604800)
                && (path.join("audio.ogg").is_file() || path.join("observations.md").is_file())
        }
        _ => false,
    };
    if !should {
        return Ok(false);
    }
    // Keep metadata until the last payload is gone so failed removals retry.
    for entry in ["audio.ogg", "observations.md", "clip.json"] {
        if let Err(e) = fs::remove_file(path.join(entry))
            && e.kind() != std::io::ErrorKind::NotFound
        {
            return Err(e.into());
        }
    }
    if fs::read_dir(&path)?.next().is_none() {
        fs::remove_dir(&path)?;
    }
    Ok(true)
}

pub fn reference_path(l: &Layout, id: &str) -> Result<PathBuf> {
    ensure!(
        !id.is_empty() && !id.contains('/') && !id.chars().any(char::is_control),
        "Invalid speaker ID"
    );
    let path = l.speakers.join(format!("{id}.wav"));
    no_links(&path)?;
    Ok(path)
}

pub fn reference(l: &Layout, id: &str) -> Result<Vec<i16>> {
    ensure!(speakers(l)?.contains_key(id), "Unknown speaker ID");
    let path = reference_path(l, id)?;
    let data = audio::load(&path)?;
    ensure!(
        data.len() <= audio::RATE as usize * 60,
        "Reference must be at most 60 seconds"
    );
    Ok(data)
}

// Analyze only explicitly authorized tracks. Activity groups used for search
// bridge minutes of silence and cannot establish isolation on this timescale.
pub fn isolated(
    l: &Layout,
    span: Span,
    sources: &[String],
    snapshot: Option<&str>,
) -> Result<(String, Vec<u8>)> {
    Span::new(span.start_ms, span.end_ms, 20_000)?;
    ensure!(
        span.duration() >= 5000 && !sources.is_empty(),
        "Specify 5–20 seconds and at least one --source"
    );
    crate::validate_sources(sources)?;
    let _guard = lock(&l.run.join("data.lock"), false)?;
    let root = if let Some(id) = snapshot {
        let (root, m) = store::snapshot(l, id)?;
        ensure!(
            m.span().contains(span) && sources.iter().all(|s| m.sources.contains(s)),
            "Outside snapshot range or sources"
        );
        root
    } else {
        l.recordings.clone()
    };
    use audio::Signal;
    let mut selected = None;
    let mut transient = false;
    for source in sources {
        let track = mix(&root, span, vec![source.clone()])?;
        ensure!(track.gaps.is_empty(), "Missing or unreadable audio");
        match audio::reference_signal(&track.samples) {
            Signal::Quiet => (),
            Signal::FaintTransient => {
                ensure!(!transient, "Multiple faint sources");
                transient = true;
            }
            signal => {
                ensure!(selected.is_none(), "Multiple active sources");
                selected = Some((source, signal, track.samples));
            }
        }
    }
    let (source, signal, samples) = selected.context("No clear active source")?;
    ensure!(
        !transient || signal == Signal::Sustained,
        "Ambiguous secondary source"
    );
    Ok((source.clone(), audio::wav(&samples)?))
}
