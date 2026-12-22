use crate::{
    audio,
    config::{self, Config, Layout, atomic, no_links, private_dir},
    time::{Span, clock, merge, now},
};
use anyhow::{Context, Result, ensure};
use rusqlite::{Connection, OpenFlags, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    fs,
    path::{Path, PathBuf},
    time::Duration,
};
use uuid::Uuid;

pub const INDEX: &str = "index.sqlite3";
pub const DRAFTS: &str = "drafts.sqlite3";
const RECORDING_SCHEMA: &str = include_str!("recordings.sql");
const DRAFT_SCHEMA: &str = include_str!("drafts.sql");

pub fn db(dir: &Path, name: &str, write: bool) -> Result<Connection> {
    let path = dir.join(name);
    no_links(&path)?;
    let conn = if write {
        Connection::open(&path)?
    } else {
        Connection::open_with_flags(
            &path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?
    };
    conn.busy_timeout(Duration::from_secs(5))?;
    let version: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if write && version == 0 {
        conn.execute_batch(if name == INDEX {
            RECORDING_SCHEMA
        } else {
            DRAFT_SCHEMA
        })?;
    } else {
        ensure!(version == 1, "Unsupported database version {version}")
    }
    Ok(conn)
}

pub fn init(l: &Layout) -> Result<()> {
    l.init()?;
    db(&l.recordings, INDEX, true)?
        .execute_batch("CREATE TABLE IF NOT EXISTS pending_delete(file TEXT PRIMARY KEY)")?;
    db(&l.drafts, DRAFTS, true)?;
    Ok(())
}
pub fn id() -> String {
    Uuid::new_v4().simple().to_string()
}
pub fn valid_id(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 128
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

#[derive(Debug, Clone)]
pub struct Chunk {
    pub id: String,
    pub source: String,
    pub span: Span,
    pub file: Option<String>,
    pub bytes: u64,
    pub origin: String,
    pub activity: Vec<(i64, i64)>,
}
impl Chunk {
    pub fn path(&self, root: &Path) -> Result<Option<PathBuf>> {
        let Some(name) = &self.file else {
            return Ok(None);
        };
        ensure!(
            valid_id(&self.id)
                && ["opus", "wav"]
                    .iter()
                    .any(|ext| *name == format!("{}.{ext}", self.id)),
            "Unsafe chunk path"
        );
        let p = root.join(name);
        let m = fs::symlink_metadata(&p)?;
        ensure!(
            m.is_file() && m.len() == self.bytes && m.len() > 0,
            "Missing or incomplete audio"
        );
        Ok(Some(p))
    }
    pub fn samples(&self, root: &Path) -> Result<Vec<i16>> {
        ensure!(
            (1..=600_000).contains(&self.span.duration()),
            "Invalid chunk duration"
        );
        let n = self.span.duration() as usize * audio::PER_MS;
        if let Some(path) = self.path(root)? {
            let mut samples = audio::load(&path)?;
            ensure!(
                samples.len().abs_diff(n) <= audio::PER_MS * 2
                    || (self.origin == "imported" && samples.len() > n),
                "Chunk duration mismatch"
            );
            samples.resize(n, 0);
            Ok(samples)
        } else {
            ensure!(self.bytes == 0, "Invalid compacted silence");
            Ok(vec![0; n])
        }
    }
    pub fn insert(&self, c: &Connection) -> Result<()> {
        c.execute("INSERT INTO chunks(id,source,start_ms,end_ms,file,bytes,origin,activity) VALUES(?,?,?,?,?,?,?,?)",
            params![self.id,self.source,self.span.start_ms,self.span.end_ms,self.file,self.bytes,self.origin,serde_json::to_string(&self.activity)?])?;
        Ok(())
    }
}

pub fn record(
    l: &Layout,
    source: &str,
    start: i64,
    samples: &[i16],
    transcribe: bool,
) -> Result<bool> {
    let n = samples.len() / audio::PER_MS;
    if n == 0 {
        return Ok(true);
    }
    let samples = &samples[..n * audio::PER_MS];
    let span = Span::new(start, start + n as i64, 600000)?;
    let mut row = Chunk {
        id: id(),
        source: source.to_owned(),
        span,
        file: None,
        bytes: 0,
        origin: "native".into(),
        activity: audio::activity(samples),
    };
    let data = if samples.iter().all(|x| *x == 0) {
        None
    } else {
        Some(audio::encode(samples)?)
    };
    let _guard = config::lock(&l.run.join("data.lock"), false)?;
    let conn = db(&l.recordings, INDEX, true)?;
    if let Some(data) = data {
        let name = format!("{}.opus", row.id);
        atomic(&l.recordings.join(&name), &data)?;
        row.bytes = data.len() as u64;
        row.file = Some(name);
    }
    if let Err(e) = row.insert(&conn) {
        if let Some(f) = row.file {
            let _ = fs::remove_file(l.recordings.join(f));
        }
        return Err(e);
    }
    if transcribe {
        let status = if row.file.is_none() {
            "silence"
        } else {
            "pending"
        };
        // A failed secondary index must not interrupt the capture device.
        let result = db(&l.drafts, DRAFTS, true).and_then(|d| {
            Ok(d.execute(
                "INSERT INTO drafts(id,source,start_ms,end_ms,status) VALUES(?,?,?,?,?)",
                params![row.id, source, start, span.end_ms, status],
            )?)
        });
        return Ok(result.is_ok());
    }
    Ok(true)
}

pub fn chunks(root: &Path, span: Span, sources: &[String]) -> Result<Vec<Chunk>> {
    let c = db(root, INDEX, false)?;
    let mut s=c.prepare("SELECT id,source,start_ms,end_ms,file,bytes,origin,activity FROM chunks WHERE start_ms<?1 AND end_ms>?2 ORDER BY origin='native' DESC, start_ms,id")?;
    let mut r = s.query(params![span.end_ms, span.start_ms])?;
    let mut out = vec![];
    while let Some(row) = r.next()? {
        let source: String = row.get(1)?;
        if !sources.is_empty() && !sources.contains(&source) {
            continue;
        }
        out.push(Chunk {
            id: row.get(0)?,
            source,
            span: Span::new(row.get(2)?, row.get(3)?, 600000)?,
            file: row.get(4)?,
            bytes: row.get(5)?,
            origin: row.get(6)?,
            activity: serde_json::from_str(&row.get::<_, String>(7)?)?,
        });
    }
    Ok(out)
}

pub fn source_list(rows: &[Chunk]) -> Vec<String> {
    rows.iter()
        .map(|c| c.source.clone())
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect()
}

pub fn activity(root: &Path, span: Span, selected: &[String]) -> Result<Value> {
    let rows = chunks(root, span, selected)?;
    let sources = if selected.is_empty() {
        source_list(&rows)
    } else {
        selected.to_vec()
    };
    let mut gaps = vec![];
    let mut recorded = vec![];
    let mut activity = vec![];
    for src in sources {
        let mut spans = vec![];
        let mut present = vec![];
        for row in rows
            .iter()
            .filter(|r| r.source == src && r.path(root).is_ok())
        {
            let Some(part) = row.span.intersection(span) else {
                continue;
            };
            present.push(part);
            for &(a, b) in &row.activity {
                if a < 0 || b <= a || b > row.span.duration() {
                    continue;
                }
                if let Some(s) = part.intersection(Span {
                    start_ms: row.span.start_ms + a,
                    end_ms: row.span.start_ms + b,
                }) {
                    spans.push(s)
                }
            }
        }
        if !present.is_empty() {
            recorded.push(src.clone())
        }
        for gap in span.minus(&present) {
            gaps.push(json!([src, clock(gap.start_ms), clock(gap.end_ms)]))
        }
        let mut groups: Vec<Span> = vec![];
        for s in merge(spans) {
            let threshold = if src == "microphone" {
                600_000
            } else {
                300_000
            };
            if let Some(g) = groups.last_mut()
                && s.start_ms - g.end_ms <= threshold
            {
                g.end_ms = s.end_ms
            } else {
                groups.push(s)
            }
        }
        for g in groups {
            activity.push(json!({"source":src,"range":g.iso()}))
        }
    }
    Ok(
        json!({"requested_range":span.iso(),"recorded_sources":recorded,"activity":activity,"gaps":gaps}),
    )
}

#[derive(Debug, Serialize, Deserialize)]
pub struct Manifest {
    pub schema_version: u32,
    pub snapshot_id: String,
    pub start_ms: i64,
    pub end_ms: i64,
    pub archived_range: [String; 2],
    pub sources: Vec<String>,
    pub complete: bool,
    pub gaps: Vec<Value>,
    pub origin: String,
}
impl Manifest {
    pub fn span(&self) -> Span {
        Span {
            start_ms: self.start_ms,
            end_ms: self.end_ms,
        }
    }
}
pub fn snapshot(l: &Layout, id: &str) -> Result<(PathBuf, Manifest)> {
    let (month, name) = id.split_once('/').context("Use YYYY-MM/recording-ID")?;
    ensure!(
        month.len() == 7
            && month.bytes().enumerate().all(|(i, c)| if i == 4 {
                c == b'-'
            } else {
                c.is_ascii_digit()
            })
            && name.starts_with("recording-")
            && valid_id(name),
        "Invalid snapshot id"
    );
    let dir = l.snapshots.join(id);
    let file = dir.join("manifest.json");
    no_links(&file)?;
    let m: Manifest = serde_json::from_slice(&fs::read(file)?)?;
    ensure!(
        m.snapshot_id == id && m.schema_version == 1 && !m.sources.is_empty(),
        "Invalid snapshot metadata"
    );
    Ok((dir, m))
}
// Use exactly the chunks shown before approval. Capture can finalize another
// chunk while the dialog is open, including audio beyond the displayed end.
pub fn archive(l: &Layout, span: Span, sources: &[String], rows: Vec<Chunk>) -> Result<Value> {
    ensure!(
        !sources.is_empty() && span.duration() <= 10800000,
        "Specify sources and at most three hours"
    );
    let _guard = config::lock(&l.run.join("data.lock"), false)?;
    let month = clock(span.start_ms)[..7].to_owned();
    let parent = l.snapshots.join(&month);
    let notes = l.notes.join(&month);
    private_dir(&parent)?;
    private_dir(&notes)?;
    let report = |m: &Manifest, reused: bool| {
        let mut v = json!(m);
        v["month_dir"] = json!(notes);
        v["reused"] = json!(reused);
        v["coverage"] = json!(if m.complete { "complete" } else { "incomplete" });
        v
    };
    for entry in fs::read_dir(&parent)? {
        let entry = entry?;
        if let Ok((root, m)) = snapshot(
            l,
            &format!("{month}/{}", entry.file_name().to_string_lossy()),
        ) && m.complete
            && m.span().contains(span)
            && sources.iter().all(|s| m.sources.contains(s))
            && let Ok(actual) = activity(&root, m.span(), &m.sources)
            && actual["gaps"] == json!([])
        {
            return Ok(report(&m, true));
        }
    }
    let temp = tempfile::Builder::new()
        .prefix(".pending-")
        .tempdir_in(&parent)?;
    let root = temp.path();
    let mut conn = db(root, INDEX, true)?;
    let tx = conn.transaction()?;
    let mut count = 0;
    for row in rows {
        let Ok(path) = row.path(&l.recordings) else {
            continue;
        };
        if let Some(path) = path {
            let dest = root.join(path.file_name().unwrap());
            ensure!(
                fs::copy(&path, &dest)? == row.bytes,
                "Incomplete snapshot copy"
            );
        }
        row.insert(&tx)?;
        count += 1;
    }
    ensure!(count > 0, "No finalized recording in this interval");
    tx.commit()?;
    drop(conn);
    let report_data = activity(root, span, sources)?;
    let gaps: Vec<Value> = serde_json::from_value(report_data["gaps"].clone())?;
    let snapshot_id = format!("{month}/recording-{}", id());
    let m = Manifest {
        schema_version: 1,
        snapshot_id,
        start_ms: span.start_ms,
        end_ms: span.end_ms,
        archived_range: span.iso(),
        sources: sources.to_vec(),
        complete: gaps.is_empty(),
        gaps,
        origin: "native".into(),
    };
    atomic(&root.join("manifest.json"), &serde_json::to_vec_pretty(&m)?)?;
    fs::rename(root, l.snapshots.join(&m.snapshot_id))?;
    Ok(report(&m, false))
}

pub fn stats(l: &Layout) -> Result<Value> {
    let c = db(&l.recordings, INDEX, false)?;
    let (n, bytes, first, last): (i64, i64, Option<i64>, Option<i64>) = c.query_row(
        "SELECT count(*),coalesce(sum(bytes),0),min(start_ms),max(end_ms) FROM chunks",
        [],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
    )?;
    Ok(json!({"chunks":n,"bytes":bytes,"oldest":first.map(clock),"latest":last.map(clock)}))
}

// A successful SQL commit makes old payloads unreachable. Keep their names in
// SQLite until unlink succeeds so a crash or a temporarily busy volume can be retried.
fn unlink_pending(l: &Layout) -> Result<()> {
    let c = db(&l.recordings, INDEX, true)?;
    let mut query = c.prepare("SELECT file FROM pending_delete")?;
    let names = query
        .query_map([], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    drop(query);
    let mut result = Ok(());
    for name in names {
        // Attempt every queued file, retaining the first error for diagnostics.
        result = result.and(unlink_one(l, &c, &name));
    }
    result
}

fn unlink_one(l: &Layout, c: &Connection, name: &str) -> Result<()> {
    let (id, ext) = name.rsplit_once('.').context("Invalid deletion record")?;
    ensure!(
        valid_id(id) && matches!(ext, "opus" | "wav"),
        "Invalid deletion record"
    );
    // An import may have restored the same ID since deletion was queued.
    // In that case retire the obsolete request without touching live audio.
    let live = c.query_row(
        "SELECT EXISTS(SELECT 1 FROM chunks WHERE file=?)",
        [name],
        |r| r.get::<_, bool>(0),
    )?;
    if !live
        && let Err(e) = fs::remove_file(l.recordings.join(name))
        && e.kind() != std::io::ErrorKind::NotFound
    {
        return Err(e.into());
    }
    c.execute("DELETE FROM pending_delete WHERE file=?", [name])?;
    Ok(())
}

// Keep both sides of a partial deletion. Rebuild activity for the surviving
// samples, and queue fresh drafts only if this source was already indexed.
fn preserve_edges(
    l: &Layout,
    row: &Chunk,
    cut: Span,
    tx: &Connection,
    created: &mut Vec<PathBuf>,
) -> Result<bool> {
    let parts = row.span.minus(&[cut]);
    if parts.is_empty() {
        return Ok(true);
    }
    // No authorization to destroy the adjacent audio. A bad boundary must
    // not prevent processing unrelated rows and overlapping drafts.
    let Ok(samples) = row.samples(&l.recordings) else {
        return Ok(false);
    };
    let indexed = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM speech.drafts WHERE id=?)",
        [&row.id],
        |r| r.get::<_, bool>(0),
    )?;
    for part in parts {
        let first = (part.start_ms - row.span.start_ms) as usize * audio::PER_MS;
        let n = part.duration() as usize * audio::PER_MS;
        let data = &samples[first..first + n];
        let mut keep = Chunk {
            id: id(),
            span: part,
            source: row.source.clone(),
            file: None,
            bytes: 0,
            activity: audio::activity(data),
            origin: row.origin.clone(),
        };
        if data.iter().any(|&s| s != 0) {
            let name = format!("{}.opus", keep.id);
            let path = l.recordings.join(&name);
            let payload = audio::encode(data)?;
            atomic(&path, &payload)?;
            created.push(path);
            keep.bytes = payload.len() as u64;
            keep.file = Some(name);
        }
        keep.insert(tx)?;
        if indexed && row.origin == "native" {
            let status = if keep.file.is_some() {
                "pending"
            } else {
                "silence"
            };
            tx.execute(
                "INSERT INTO speech.drafts(id,source,start_ms,end_ms,status) VALUES(?,?,?,?,?)",
                params![keep.id, keep.source, part.start_ms, part.end_ms, status],
            )?;
        }
    }
    Ok(true)
}

fn remove_rows(l: &Layout, rows: &[Chunk], forget: Option<Span>) -> Result<usize> {
    let mut c = db(&l.recordings, INDEX, true)?;
    let draft_path = l.drafts.join(DRAFTS);
    no_links(&draft_path)?;
    c.execute(
        "ATTACH DATABASE ? AS speech",
        [draft_path.to_str().context("Invalid drafts path")?],
    )?;
    let mut created = vec![];
    let mut skipped = 0;
    let result = (|| -> Result<()> {
        let tx = c.transaction()?;
        for row in rows {
            if let Some(cut) = forget
                && !preserve_edges(l, row, cut, &tx, &mut created)?
            {
                skipped += 1;
                continue;
            }
            tx.execute("DELETE FROM chunks WHERE id=?", [&row.id])?;
            tx.execute("DELETE FROM speech.drafts WHERE id=?", [&row.id])?;
            if let Some(name) = &row.file {
                ensure!(
                    valid_id(&row.id)
                        && [format!("{}.opus", row.id), format!("{}.wav", row.id)].contains(name),
                    "Invalid audio filename"
                );
                tx.execute(
                    "INSERT OR IGNORE INTO pending_delete(file) VALUES(?)",
                    [name],
                )?;
            }
        }
        if let Some(span) = forget {
            // Independently indexed drafts may span multiple source chunks.
            tx.execute(
                "DELETE FROM speech.drafts WHERE start_ms<? AND end_ms>?",
                params![span.end_ms, span.start_ms],
            )?;
        }
        tx.commit()?;
        Ok(())
    })();
    if let Err(err) = result {
        for p in created {
            let _ = fs::remove_file(p);
        }
        return Err(err);
    }
    Ok(skipped)
}

pub fn saved_overlaps(l: &Layout, span: Span) -> Result<usize> {
    let mut count = 0;
    for month in fs::read_dir(&l.snapshots)? {
        let month = month?;
        if !month.file_type()?.is_dir() {
            continue;
        }
        for item in fs::read_dir(month.path())? {
            let item = item?;
            let id = format!(
                "{}/{}",
                month.file_name().to_string_lossy(),
                item.file_name().to_string_lossy()
            );
            if let Ok((_, m)) = snapshot(l, &id)
                && m.span().overlaps(span)
            {
                count += 1
            }
        }
    }
    Ok(count)
}

pub fn forget(l: &Layout, span: Span) -> Result<Value> {
    let _guard = config::lock(&l.run.join("data.lock"), true)?;
    let rows = chunks(&l.recordings, span, &[])?;
    let kept = saved_overlaps(l, span)?;
    let skipped = remove_rows(l, &rows, Some(span))?;
    let pending = unlink_pending(l);
    let cached = crate::clip::prune(l, Some(span));
    let mut issues = Vec::new();
    if skipped > 0 {
        issues.push(format!(
            "Kept {skipped} unreadable boundary chunk(s) to protect adjacent audio."
        ));
    }
    if pending.is_err() {
        issues.push("Some audio files remain queued for removal.".to_owned());
    }
    if cached.is_err() {
        issues.push("Temporary clips or cached observations may remain.".to_owned());
    }
    ensure!(issues.is_empty(), "Partial deletion: {}", issues.join(" "));
    let cached = cached?;
    let removed = rows.iter().map(|c| c.bytes).sum::<u64>();
    Ok(json!({
        "affected_range":span.iso(), "deleted_chunks":rows.len(),
        "replaced_bytes":removed, "deleted_clips":cached,
        "requested_range":span.iso(), "snapshots_preserved":true,
        "overlapping_snapshots":kept, "notes_preserved":true
    }))
}

pub fn maintain(l: &Layout, cfg: &Config, preview: bool) -> Result<Value> {
    let _guard = config::lock(&l.run.join("data.lock"), true)?;
    let until = now() - cfg.retention_days as i64 * 86_400_000;
    let cap = cfg.max_gb as u64 * 1_000_000_000;
    let info = stats(l)?;
    let mut bytes = info["bytes"].as_u64().context("Invalid store size")?;
    let mut doomed = vec![];
    if bytes > cap
        || info["oldest"]
            .as_str()
            .is_some_and(|s| crate::time::stamp(s).unwrap_or(0) < until)
    {
        let mut rows = chunks(
            &l.recordings,
            Span {
                start_ms: 0,
                end_ms: if bytes > cap { i64::MAX } else { until },
            },
            &[],
        )?;
        rows.sort_by_key(|c| c.span.end_ms);
        for row in rows {
            if row.span.end_ms > until && bytes <= cap {
                break;
            }
            bytes = bytes.saturating_sub(row.bytes);
            doomed.push(row);
        }
    }
    if !preview {
        // Run independent cleanup tasks before reporting any failure. A busy
        // file must not suspend retention for the rest of the store.
        let removal = if doomed.is_empty() {
            Ok(0)
        } else {
            remove_rows(l, &doomed, None)
        };
        let pending = unlink_pending(l);
        let drafts = db(&l.drafts, DRAFTS, true)
            .and_then(|c| Ok(c.execute("DELETE FROM drafts WHERE end_ms<=?", [until])?));
        let clips = crate::clip::prune(l, None);
        removal?;
        pending?;
        drafts?;
        clips?;
    }
    Ok(
        json!({"chunks":doomed.len(),"bytes":doomed.iter().map(|r|r.bytes).sum::<u64>(),"before":clock(until),"preview":preview}),
    )
}
