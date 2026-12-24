//! Local, read-only library commands. Audio goes directly to the player.
use crate::{
    audio, clip,
    config::{Layout, lock, no_links},
    drafts, store,
    time::{Span, stamp},
};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{
    fs,
    io::{self, Read, Write},
    path::Path,
    time::UNIX_EPOCH,
};

#[derive(clap::Subcommand)]
pub enum Action {
    List,
    Note { file: String },
    Search,
    Play { id: String, start: i64, end: i64 },
    Speaker { id: String },
}

fn modified(path: &Path) -> Option<u64> {
    Some(
        path.metadata()
            .ok()?
            .modified()
            .ok()?
            .duration_since(UNIX_EPOCH)
            .ok()?
            .as_millis() as u64,
    )
}

fn field<'a>(body: &'a str, key: &str) -> Option<&'a str> {
    body.lines().find_map(|line| {
        let line = line.trim_start_matches([' ', '-', '*', '`', '"']);
        let rest = line
            .strip_prefix(key)?
            .trim_start_matches([' ', '*', '`', '"']);
        Some(
            rest.strip_prefix([':', '：', '='])?
                .trim_matches([' ', '*', '`', '"', ',', '\'']),
        )
    })
}

// An explicit field takes precedence over IDs mentioned elsewhere in a note.
// Ambiguous references cannot safely be used for timestamp playback.
fn snapshot_id(body: &str) -> Option<&str> {
    let mut found = None;
    for line in body.lines() {
        let Some(value) = line
            .trim_start_matches([' ', '\t', '-', '*', '`', '"', '|'])
            .strip_prefix("snapshot_id")
            .and_then(|rest| {
                rest.trim_start_matches([' ', '*', '`', '"'])
                    .strip_prefix([':', '：', '=', '|'])
            })
        else {
            continue;
        };
        for token in
            value.split(|c: char| !c.is_ascii_alphanumeric() && !matches!(c, '/' | '_' | '-'))
        {
            let Some((month, name)) = token.split_once('/') else {
                continue;
            };
            if drafts::valid_month(month) && name.starts_with("recording-") && store::valid_id(name)
            {
                if found.is_some_and(|id| id != token) {
                    return None;
                }
                found = Some(token);
            }
        }
    }
    found
}

fn note_time(body: &str) -> Option<i64> {
    ["archived_range", "requested_range"]
        .into_iter()
        .find_map(|key| {
            field(body, key)?
                .split([' ', '[', ']', ',', '"', '`', '/'])
                .filter(|v| v.contains('T') || v.len() == 13)
                .filter_map(|v| stamp(v).ok())
                .max()
        })
}

fn directories(root: &Path) -> Result<Vec<String>> {
    let mut names = vec![];
    for entry in fs::read_dir(root)? {
        let entry = entry?;
        if entry.file_type()?.is_dir()
            && let Ok(name) = entry.file_name().into_string()
        {
            names.push(name);
        }
    }
    Ok(names)
}

fn list(l: &Layout) -> Result<Value> {
    let mut snapshots = vec![];
    let mut skipped = 0;
    for month in directories(&l.snapshots)? {
        if !drafts::valid_month(&month) {
            continue;
        }
        for name in directories(&l.snapshots.join(&month))? {
            if !name.starts_with("recording-") {
                continue;
            }
            match store::snapshot(l, &format!("{month}/{name}")) {
                Ok((_, m))
                    if m.start_ms >= 0
                        && m.end_ms > m.start_ms
                        && m.end_ms < 253402214400000
                        && m.gaps.iter().all(|gap| {
                            gap.as_array().is_some_and(|fields| {
                                fields.len() == 3 && fields.iter().all(Value::is_string)
                            })
                        }) =>
                {
                    snapshots.push(m)
                }
                _ => skipped += 1,
            }
        }
    }
    let mut speakers = vec![];
    let names = clip::speakers(l).unwrap_or_else(|_| {
        skipped += 1;
        Default::default()
    });
    for (id, name) in names {
        let path = clip::reference_path(l, &id).ok().filter(|p| p.is_file());
        let updated = path.as_deref().and_then(modified);
        let seconds = path
            .and_then(|p| hound::WavReader::open(p).ok())
            .and_then(|r| {
                let rate = r.spec().sample_rate;
                (rate > 0).then(|| r.duration() as f64 / rate as f64)
            });
        speakers.push(json!({"id":id,"name":name,"updated":updated,"seconds":seconds}));
    }
    let mut notes = vec![];
    for path in drafts::note_paths(&l.notes)? {
        let Ok(body) = fs::read_to_string(&path) else {
            skipped += 1;
            continue;
        };
        let file = path.strip_prefix(&l.notes)?;
        let title = body
            .lines()
            .find_map(|s| s.strip_prefix("# "))
            .or_else(|| field(&body, "title"))
            .or_else(|| body.lines().find(|s| !s.trim().is_empty() && *s != "---"))
            .unwrap_or_default();
        let recorded = note_time(&body).or_else(|| {
            let name = path.file_name()?.to_str()?;
            let day = chrono::NaiveDate::parse_from_str(name.get(..10)?, "%Y-%m-%d").ok()?;
            Some(
                day.and_hms_opt(0, 0, 0)?
                    .and_local_timezone(chrono::Local)
                    .earliest()?
                    .timestamp_millis(),
            )
        });
        notes.push(
            json!({"id":file,"title":title.chars().take(150).collect::<String>(),
            "snapshot":snapshot_id(&body),"recorded":recorded,"modified":modified(&path)}),
        );
    }
    Ok(json!({"notes":notes,"snapshots":snapshots,"speakers":speakers,"skipped":skipped}))
}

pub fn run(l: &Layout, action: Action) -> Result<Value> {
    let guard = || lock(&l.run.join("data.lock"), false);
    let audio = match action {
        Action::List => {
            let _guard = guard()?;
            return list(l);
        }
        Action::Note { file } => {
            let (month, name) = file.split_once('/').context("Unknown note")?;
            ensure!(
                drafts::valid_month(month) && !name.contains('/') && name.ends_with(".md"),
                "Unknown note"
            );
            let _guard = guard()?;
            let path = l.notes.join(file);
            no_links(&path)?;
            ensure!(
                path.is_file() && path.metadata()?.len() < 8 * 1024 * 1024,
                "Unknown note"
            );
            return Ok(json!(fs::read_to_string(path)?));
        }
        Action::Search => {
            let term: String = serde_json::from_reader(io::stdin().lock().take(1024 * 1024))?;
            let terms: Vec<_> = term.split_whitespace().map(str::to_owned).collect();
            let _guard = guard()?;
            let mut hits = vec![];
            for path in drafts::note_paths(&l.notes)? {
                if fs::read_to_string(&path).is_ok_and(|s| drafts::matches(&s, &terms)) {
                    hits.push(path.strip_prefix(&l.notes)?.to_owned())
                }
            }
            return Ok(json!(hits));
        }
        Action::Speaker { id } => {
            let _guard = guard()?;
            audio::wav(&clip::reference(l, &id)?)?
        }
        Action::Play { id, start, end } => clip::preview(l, &id, Span::new(start, end, 120_000)?)?,
    };
    io::stdout().write_all(&audio)?;
    Ok(Value::Null)
}

#[test]
fn note_snapshot_requires_an_unambiguous_reference() {
    let id = "2026-12/recording-abc123";
    for body in [
        format!("| snapshot_id | `{id}` |"),
        format!("**snapshot_id**: {id} (reused)"),
    ] {
        assert_eq!(snapshot_id(&body), Some(id));
    }
    assert_eq!(
        snapshot_id(&format!(
            "snapshot_id: {id}\nsnapshot_id: 2026-12/recording-other"
        )),
        None
    );
    assert_eq!(snapshot_id(&format!("See {id} for comparison")), None);
}
