//! Local, read-only library commands. Audio goes directly to the player.
use crate::{
    audio, clip,
    config::{Layout, lock, no_links},
    drafts, store,
    time::{Span, now, stamp},
};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{
    fs,
    io::{self, Read, Write},
    path::Path,
    time::UNIX_EPOCH,
};
use unicode_normalization::UnicodeNormalization;

#[derive(clap::Subcommand)]
pub enum Action {
    List,
    Note {
        file: String,
    },
    Search {
        /// Also return per-term hits to combine with localized metadata in the GUI.
        #[arg(long)]
        include_partial: bool,
    },
    Drafts,
    DraftAudio {
        id: String,
        start: i64,
        end: i64,
    },
    Play {
        id: String,
        start: i64,
        end: i64,
    },
    Speaker {
        id: String,
    },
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
            json!({"id":file,"path":path,"title":title.chars().take(150).collect::<String>(),
            "snapshot":snapshot_id(&body),"recorded":recorded,"modified":modified(&path)}),
        );
    }
    Ok(json!({"notes":notes,"snapshots":snapshots,"speakers":speakers,"skipped":skipped}))
}

fn recent_window() -> Span {
    let end_ms = now();
    Span {
        start_ms: end_ms - 12 * 3_600_000,
        end_ms,
    }
}

fn fold(value: &str) -> String {
    value.nfkc().flat_map(char::to_lowercase).collect()
}

// Map a byte offset in the lowercased line back to display characters. A
// compatibility character or lowercase expansion (e.g. İ) can change its size.
fn excerpt(display: &str, at: usize) -> String {
    let mut bytes = 0;
    let count = display
        .chars()
        .take_while(|c| {
            bytes += c.to_lowercase().map(char::len_utf8).sum::<usize>();
            bytes <= at
        })
        .count();
    let start = count.saturating_sub(18);
    let mut chars = display.chars().skip(start);
    let mut text = String::new();
    if start > 0 {
        text.push('…');
    }
    text.extend(chars.by_ref().take(84));
    if chars.next().is_some() {
        text.push('…');
    }
    text
}

// Count disjoint matches in the Markdown, including its title. Prefer body
// lines for the three previews and never count a repeated query term twice.
fn search_context(body: &str, terms: &[String]) -> (usize, Vec<String>) {
    let unique: std::collections::BTreeSet<_> = terms.iter().filter(|t| !t.is_empty()).collect();
    let mut excerpts = vec![];
    let mut heading = None;
    let mut count = 0;
    let mut ranges = vec![];
    for line in body.lines().map(str::trim).filter(|s| !s.is_empty()) {
        let display: String = line.nfkc().collect();
        let lower: String = display.chars().flat_map(char::to_lowercase).collect();
        ranges.clear();
        for term in &unique {
            ranges.extend(
                lower
                    .match_indices(term.as_str())
                    .map(|(i, m)| (i, i + m.len())),
            );
        }
        ranges.sort_unstable();
        let mut last_end = 0;
        let mut next_preview = 0;
        for &(start, end) in &ranges {
            if start >= last_end {
                count += 1;
                if excerpts.len() < 3 && start >= next_preview {
                    if line.starts_with("# ") {
                        heading.get_or_insert_with(|| excerpt(&display, start));
                    } else {
                        excerpts.push(excerpt(&display, start));
                    }
                    // Distant hits in a long unwrapped paragraph need their own context.
                    next_preview = lower[start..]
                        .char_indices()
                        .nth(66)
                        .map_or(usize::MAX, |(n, _)| start + n);
                }
            }
            last_end = last_end.max(end);
        }
    }
    if excerpts.is_empty() {
        excerpts.extend(heading);
    }
    (count, excerpts)
}

fn search(l: &Layout, query: &str, include_partial: bool) -> Result<Value> {
    let words: Vec<_> = query.split_whitespace().map(fold).collect();
    let mut hits = vec![];
    for path in drafts::note_paths(&l.notes)? {
        let Ok(body) = fs::read_to_string(&path) else {
            continue;
        };
        let id = path.strip_prefix(&l.notes)?;
        let contents = fold(&body);
        let name = fold(&id.to_string_lossy());
        let matched: Vec<_> = words
            .iter()
            .enumerate()
            .filter(|(_, word)| contents.contains(word.as_str()) || name.contains(word.as_str()))
            .map(|(index, _)| index)
            .collect();
        if matched.len() == words.len() || (include_partial && !matched.is_empty()) {
            let (count, excerpts) = search_context(&body, &words);
            let mut hit = json!({"id":id, "matched":matched, "excerpt":excerpts.first().map_or("", String::as_str)});
            if include_partial {
                hit["count"] = json!(count);
                hit["additional"] = json!(excerpts.get(1..).unwrap_or_default());
            }
            hits.push(hit);
        }
    }
    Ok(json!(hits))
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
        Action::Search { include_partial } => {
            let term: String = serde_json::from_reader(io::stdin().lock().take(1024 * 1024))?;
            let _guard = guard()?;
            return search(l, &term, include_partial);
        }
        Action::Drafts => {
            let _guard = guard()?;
            return drafts::recent(l, recent_window());
        }
        Action::DraftAudio { id, start, end } => {
            let _guard = guard()?;
            let span = Span::new(start, end, 120_000)?;
            let window = recent_window();
            let span = window.intersection(span).context("Draft expired")?;
            let source: String = store::db(&l.drafts, store::DRAFTS, false)?.query_row(
                "SELECT source FROM drafts WHERE id=? AND start_ms<=? AND end_ms>=?",
                rusqlite::params![id, start, end],
                |row| row.get(0),
            )?;
            clip::rolling_preview(l, span, source)?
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
fn excerpts_count_distinct_hits_and_limit_preview_lines() {
    let terms = ["ガイド", "ガイド", "ガイ", "abc"].map(String::from);
    let (count, excerpts) = search_context("# ガイド\nｶﾞｲﾄﾞのＡＢＣ\nabc\nABC\nガイド", &terms);
    assert_eq!(count, 6);
    assert_eq!(excerpts, ["ガイドのABC", "abc", "ABC"]);
    let long = format!("abc{}ｶﾞｲﾄﾞ", "İ".repeat(100));
    let (count, excerpts) = search_context(&long, &terms);
    assert_eq!(count, 2);
    assert_eq!(excerpts.len(), 2);
    assert!(excerpts[1].starts_with('…') && excerpts[1].ends_with("ガイド"));
    assert_eq!(
        search_context("# ABC", &terms),
        (1, vec!["# ABC".to_string()])
    );
    assert_eq!(search_context("unrelated", &terms), (0, vec![]));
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

#[test]
fn all_words_in_heading_body_and_filename() -> Result<()> {
    let (_tmp, l) = crate::tests::fixture()?;
    let month = l.notes.join("2026-12");
    fs::create_dir_all(&month)?;
    fs::write(
        month.join("sample.md"),
        format!("# ＡＢＣ\n{}ｶﾞｲﾄﾞ更新", "🦀".repeat(180)),
    )?;
    let query = "ガイド　abc  Sample";
    let hits = search(&l, query, false)?;
    let text = hits[0]["excerpt"].as_str().unwrap();
    assert!(text.ends_with("ガイド更新") && text.starts_with('…'));
    assert_eq!(hits[0]["matched"], json!([0, 1, 2]));
    assert_eq!(search(&l, "abc missing", false)?, json!([]));
    let partial = search(&l, "missing abc", true)?;
    assert_eq!(partial[0]["matched"], json!([1]));
    assert_eq!(partial[0]["count"], 1);
    assert_eq!(partial[0]["additional"], json!([]));
    Ok(())
}

#[test]
fn recent_drafts_preserve_text_after_audio_expires() -> Result<()> {
    let (_tmp, l) = crate::tests::fixture()?;
    let start = now() - 3000;
    let span = Span::new(start, start + 1000, 120_000)?;
    store::record(&l, "microphone", start, &[1; 16000], true)?;
    let db = store::db(&l.drafts, store::DRAFTS, true)?;
    let rows = run(&l, Action::Drafts)?;
    assert_eq!(rows[0]["status"], "pending");
    assert_eq!(rows[0]["available"], true);
    let segment = json!([{"start_ms":start+50,"end_ms":start+850,"text":"check"}]);
    db.execute(
        "UPDATE drafts SET status='ready',segments=?",
        [segment.to_string()],
    )?;
    let wav = clip::rolling_preview(&l, span, "microphone".into())?;
    assert_eq!(
        hound::WavReader::new(io::Cursor::new(wav))?.duration(),
        16000
    );
    assert!(clip::rolling_preview(&l, span, "application:other".into()).is_err());
    assert!(
        run(
            &l,
            Action::DraftAudio {
                id: "unknown".into(),
                start,
                end: start + 1000
            }
        )
        .is_err()
    );
    store::db(&l.recordings, store::INDEX, true)?.execute("DELETE FROM chunks", [])?;
    let rows = run(&l, Action::Drafts)?;
    assert_eq!(rows[0]["available"], false);
    assert_eq!(rows[0]["text"], "check");
    assert_eq!(rows[0]["start_ms"], start + 50);
    assert!(clip::rolling_preview(&l, span, "microphone".into()).is_err());
    assert_eq!(
        drafts::recent(&l, Span::new(start + 900, start + 5000, 120_000)?)?,
        json!([])
    );
    Ok(())
}
