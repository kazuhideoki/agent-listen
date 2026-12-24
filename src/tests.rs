use crate::{
    audio, clip,
    config::{Config, Layout},
    drafts,
    store::{self, DRAFTS, INDEX, db},
    time::{Span, merge, now},
};
use anyhow::Result;
use serde_json::json;
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
};
use tempfile::TempDir;

pub(crate) fn fixture() -> Result<(TempDir, Layout)> {
    let tmp = tempfile::tempdir()?;
    let root = tmp.path();
    let l = Layout {
        config: root.join("config.toml"),
        run: root.join("run"),
        state: root.join("state"),
        recordings: root.join("recordings"),
        drafts: root.join("drafts"),
        snapshots: root.join("snapshots"),
        notes: root.join("notes"),
        speakers: root.join("speakers"),
        cache: root.join("cache"),
    };
    store::init(&l)?;
    Ok((tmp, l))
}

fn tone(ms: usize) -> Vec<i16> {
    (0..ms * 16)
        .map(|n| ((n as f64 * 0.2).sin() * 8000.) as i16)
        .collect()
}
fn w(a: i64, b: i64) -> Span {
    Span {
        start_ms: a,
        end_ms: b,
    }
}
fn mic() -> Vec<String> {
    vec!["microphone".into()]
}

fn archive_current(l: &Layout, span: Span, sources: &[String]) -> Result<serde_json::Value> {
    let rows = store::chunks(&l.recordings, span, sources)?;
    store::archive(l, span, sources, rows)
}

#[test]
fn silent_chunks_and_unrecorded_gaps_are_distinct() -> Result<()> {
    let (_dir, l) = fixture()?;
    store::record(&l, "microphone", 1000, &[0; 16000], true)?;
    store::record(&l, "microphone", 3000, &tone(1000), true)?;
    let r = clip::render(&l, w(1000, 4000), &mic(), None, 1.)?;
    assert_eq!(r.available, vec![w(1000, 2000), w(3000, 4000)]);
    assert_eq!(r.gaps.len(), 1);
    assert_eq!(
        store::chunks(&l.recordings, w(1000, 2000), &mic())?[0].bytes,
        0
    );
    assert!(clip::render(&l, w(2000, 3000), &mic(), None, 1.).is_err());
    assert_eq!(
        audio::pcm(&crate::codec::decode(&clip::slice(
            &l,
            &r.clip_id,
            250,
            Some(500)
        )?)?)?
        .len(),
        8000
    );
    assert!(clip::slice(&l, &r.clip_id, 2500, Some(501)).is_err());
    assert!(clip::slice(&l, "../recordings", 0, None).is_err());
    assert_eq!(drafts::stats(&l)?["pending"], 1);
    Ok(())
}

#[test]
fn snapshots_replay_after_forget_and_reject_boundary_expansion() -> Result<()> {
    let (_dir, l) = fixture()?;
    let t = now() - 20000;
    store::record(&l, "microphone", t, &tone(10000), true)?;
    let span = w(t + 500, t + 9500);
    let first = archive_current(&l, span, &mic())?;
    let id = first["snapshot_id"].as_str().unwrap();
    assert_eq!(first["complete"], true);
    assert_eq!(
        archive_current(&l, w(t + 1500, t + 2000), &mic())?["reused"],
        true
    );
    let before = clip::render(&l, span, &mic(), None, 1.)?;
    let bytes = clip::slice(&l, &before.clip_id, 0, None)?;
    let result = store::forget(&l, w(t + 3000, t + 4000))?;
    assert_eq!(result["deleted_chunks"], 1);
    assert!(!clip::files(&l, &before.clip_id)?.exists());
    assert_eq!(drafts::stats(&l)?["pending"], 2);
    assert_eq!(result["overlapping_snapshots"], 1);
    let remainder = clip::render(&l, w(t, t + 10000), &mic(), None, 1.)?;
    assert_eq!(
        remainder.available,
        vec![w(t, t + 3000), w(t + 4000, t + 10000)]
    );
    assert!(clip::render(&l, w(t + 3000, t + 4000), &mic(), None, 1.).is_err());
    let again = clip::render(&l, span, &mic(), Some(id), 1.)?;
    assert_eq!(again.archived_range, Some(span.iso()));
    assert_eq!(again.coverage.as_deref(), Some("complete"));
    assert_eq!(bytes, clip::slice(&l, &again.clip_id, 0, None)?);
    assert!(clip::render(&l, w(t, t + 1000), &mic(), Some(id), 1.).is_err());
    assert!(clip::render(&l, span, &["application:other".into()], Some(id), 1.).is_err());
    assert!(store::snapshot(&l, "2026-12/recording-a/../more").is_err());
    Ok(())
}

#[test]
fn incomplete_or_corrupt_archive_is_never_reused() -> Result<()> {
    let (_dir, l) = fixture()?;
    store::record(&l, "microphone", 2000, &tone(500), false)?;
    let first = archive_current(&l, w(2000, 3000), &mic())?;
    assert_eq!(first["complete"], false);
    assert_eq!(archive_current(&l, w(2000, 2400), &mic())?["reused"], false);
    let full = archive_current(&l, w(2000, 2500), &mic())?;
    let (dir, _) = store::snapshot(&l, full["snapshot_id"].as_str().unwrap())?;
    let file = store::chunks(&dir, w(2000, 2500), &mic())?[0]
        .path(&dir)?
        .unwrap();
    fs::write(file, b"short")?;
    assert_eq!(archive_current(&l, w(2000, 2500), &mic())?["reused"], false);
    Ok(())
}

#[test]
fn native_audio_overrides_imported_audio_for_the_same_source() -> Result<()> {
    let (_dir, l) = fixture()?;
    store::record(&l, "microphone", 0, &tone(3000), false)?;
    db(&l.recordings, INDEX, true)?.execute("UPDATE chunks SET origin='imported'", [])?;
    store::record(&l, "microphone", 1000, &[0; 16000], false)?;
    let mixed = clip::render(&l, w(0, 3000), &mic(), None, 1.)?;
    assert!(mixed.gaps.is_empty());
    let samples = audio::pcm(&crate::codec::decode(&clip::slice(
        &l,
        &mixed.clip_id,
        0,
        None,
    )?)?)?;
    assert!(samples[18000..30000].iter().all(|v| v.unsigned_abs() < 100));
    assert!(!audio::activity(&samples[..15000]).is_empty());
    assert!(!audio::activity(&samples[33000..]).is_empty());
    Ok(())
}

#[test]
fn drafts_notes_and_mixed_width_search() -> Result<()> {
    let (_dir, l) = fixture()?;
    let c = db(&l.drafts, DRAFTS, true)?;
    c.execute("INSERT INTO drafts(id,source,start_ms,end_ms,status,segments) VALUES ('test','microphone',100,500,'ready',?)",[json!([{"start_ms":100,"end_ms":500,"text":"Ａｕｄｉｔ ログ"}]).to_string()])?;
    let month = drafts::month(&l, "2026-04")?;
    fs::write(
        std::path::Path::new(month["month_dir"].as_str().unwrap()).join("work.md"),
        "# Audit ログ\n",
    )?;
    let terms = vec!["auditログ".into()];
    let v = drafts::search(&l, w(0, 501), &mic(), &terms, true)?;
    assert_eq!(v["items"].as_array().unwrap().len(), 1);
    assert_eq!(v["saved_notes"].as_array().unwrap().len(), 1);
    assert!(drafts::month(&l, "../..").is_err());
    Ok(())
}

#[test]
fn strict_storage_paths_and_symlinks() -> Result<()> {
    let (tmp, l) = fixture()?;
    let other = tmp.path().join("other");
    fs::create_dir(&other)?;
    fs::set_permissions(&other, fs::Permissions::from_mode(0o755))?;
    assert!(crate::config::private_dir(&other).is_err());
    assert_eq!(fs::metadata(&other)?.permissions().mode() & 0o777, 0o755);
    symlink(&other, l.clips().join("a".repeat(32)))?;
    assert!(clip::files(&l, &"a".repeat(32)).is_err());
    let mut cfg = Config::default();
    cfg.paths.recordings_dir = "/Users/example/Library/CloudStorage/example/recordings".into();
    assert!(Layout::resolve(l.config.clone(), &cfg).is_err());
    cfg.paths.recordings_dir = "/tmp/path/../other".into();
    assert!(Layout::resolve(l.config.clone(), &cfg).is_err());
    Ok(())
}

#[test]
fn interval_math_matches_discrete_union() {
    for a in 0..5 {
        for b in 1..6 {
            for c in 0..5 {
                for d in 1..6 {
                    if b <= a || d <= c {
                        continue;
                    }
                    let original = vec![w(a, b), w(c, d)];
                    let union = merge(original.clone());
                    let gaps = w(1, 5).minus(&original);
                    for t in 0..7 {
                        let covered = original.iter().any(|s| s.contains(w(t, t + 1)));
                        assert_eq!(covered, union.iter().any(|s| s.contains(w(t, t + 1))));
                        assert_eq!(
                            (1..5).contains(&t) && !covered,
                            gaps.iter().any(|s| s.contains(w(t, t + 1)))
                        );
                    }
                }
            }
        }
    }
}

#[test]
fn retention_preview_does_not_modify_the_store() -> Result<()> {
    let (_dir, l) = fixture()?;
    let t = now();
    let old = t - 10 * 86_400_000;
    store::record(&l, "microphone", old, &tone(400), true)?;
    store::record(&l, "microphone", t - 500, &tone(400), true)?;
    let preview = store::maintain(&l, &Config::default(), true)?;
    assert_eq!(preview["chunks"], 1);
    assert_eq!(store::stats(&l)?["chunks"], 2);
    assert_eq!(drafts::stats(&l)?["pending"], 2);
    store::maintain(&l, &Config::default(), false)?;
    assert_eq!(store::stats(&l)?["chunks"], 1);
    assert_eq!(drafts::stats(&l)?["pending"], 1);
    assert!(store::chunks(&l.recordings, w(old, old + 400), &[])?.is_empty());
    Ok(())
}

#[test]
fn forgetting_only_removes_intersecting_cached_clips() -> Result<()> {
    let (_dir, l) = fixture()?;
    store::record(&l, "microphone", 1000, &[0; 32000], true)?;
    let kept = clip::render(&l, w(1000, 1500), &mic(), None, 1.)?;
    let removed = clip::render(&l, w(1499, 2000), &mic(), None, 1.)?;
    let report = store::forget(&l, w(1500, 1600))?;
    assert_eq!(report["deleted_clips"], 1);
    assert!(clip::slice(&l, &kept.clip_id, 0, None)?.starts_with(b"OggS"));
    assert!(clip::slice(&l, &removed.clip_id, 0, None).is_err());
    let rows = store::chunks(&l.recordings, w(1000, 3000), &[])?;
    assert!(rows.iter().all(|c| c.file.is_none()));
    assert_eq!(rows.len(), 2);
    assert_eq!(drafts::stats(&l)?["pending"], 0);
    Ok(())
}

#[test]
fn references_must_be_listed_and_local() -> Result<()> {
    let (_dir, l) = fixture()?;
    fs::write(
        l.speakers.join("names.json"),
        br#"{"example":"Sample","other":"Another","../bad":"No"}"#,
    )?;
    fs::write(l.speakers.join("example.wav"), audio::wav(&tone(250))?)?;
    symlink(l.speakers.join("example.wav"), l.speakers.join("other.wav"))?;
    let r = clip::speaker(&l, "example")?;
    assert_eq!(r.duration_ms, 250);
    assert!(r.span.is_none());
    assert!(clip::speaker(&l, "other").is_err());
    assert!(clip::speaker(&l, "../bad").is_err());
    assert!(clip::speaker(&l, "not-listed").is_err());
    Ok(())
}

#[test]
fn native_draft_wins_only_when_ready() -> Result<()> {
    let (_dir, l) = fixture()?;
    let c = db(&l.drafts, DRAFTS, true)?;
    for (id, origin, status, text) in [
        ("a", "imported", "ready", "older"),
        ("b", "native", "pending", "newer"),
    ] {
        let segments = json!([{"start_ms":100,"end_ms":500,"text":text}]);
        c.execute("INSERT INTO drafts(id,source,start_ms,end_ms,status,segments,origin) VALUES (?,'microphone',100,500,?,?,?)",rusqlite::params![id,status,if status=="pending"{"[]".to_owned()}else{segments.to_string()},origin])?;
    }
    let get = || drafts::search(&l, w(100, 501), &mic(), &[], true);
    assert_eq!(get()?["items"][0]["text"], "older");
    c.execute(
        "UPDATE drafts SET status='ready', segments=? WHERE id='b'",
        [json!([{"start_ms":100,"end_ms":500,"text":"newer"}]).to_string()],
    )?;
    assert_eq!(get()?["items"][0]["text"], "newer");
    Ok(())
}

#[test]
fn broken_draft_index_does_not_lose_the_recording() -> Result<()> {
    let (_dir, l) = fixture()?;
    db(&l.drafts, DRAFTS, true)?.execute_batch("PRAGMA user_version=999")?;
    assert!(!store::record(&l, "microphone", 1000, &tone(500), true)?);
    assert!(
        clip::render(&l, w(1000, 1500), &mic(), None, 1.)?
            .gaps
            .is_empty()
    );
    Ok(())
}

#[test]
fn archive_excludes_chunks_finalized_while_confirmation_is_open() -> Result<()> {
    let (_dir, l) = fixture()?;
    let span = w(1000, 2500);
    store::record(&l, "microphone", 1000, &tone(1000), false)?;
    let presented = store::chunks(&l.recordings, span, &mic())?;
    store::record(&l, "microphone", 2000, &tone(1000), false)?;
    let saved = store::archive(&l, span, &mic(), presented)?;
    assert_eq!(saved["complete"], false);
    let (root, _) = store::snapshot(&l, saved["snapshot_id"].as_str().unwrap())?;
    assert_eq!(store::chunks(&root, w(0, 3000), &[])?.len(), 1);
    assert!(store::chunks(&root, w(2000, 3000), &[])?.is_empty());
    assert_eq!(archive_current(&l, span, &mic())?["complete"], true);
    Ok(())
}

#[test]
fn a_blocked_unlink_does_not_block_other_retention_work() -> Result<()> {
    let (_dir, l) = fixture()?;
    let t = now();
    let old = t - 9 * 86_400_000;
    store::record(&l, "microphone", old, &tone(400), true)?;
    store::record(&l, "microphone", t - 500, &tone(400), true)?;
    let recent = store::chunks(&l.recordings, w(t - 500, t), &mic())?;
    let live = recent[0].file.as_deref().unwrap();
    let clip = clip::render(&l, w(old, old + 400), &mic(), None, 1.)?;
    let dir = clip::files(&l, &clip.clip_id)?;
    let mut expired = clip;
    expired.created_ms = old;
    fs::write(dir.join("clip.json"), serde_json::to_vec(&expired)?)?;
    let c = db(&l.recordings, INDEX, true)?;
    // A directory at a former payload path cannot be removed as a file.
    fs::create_dir(l.recordings.join("blocked.opus"))?;
    fs::write(l.recordings.join("obsolete.opus"), b"obsolete")?;
    for name in ["blocked.opus", "obsolete.opus", live] {
        c.execute("INSERT INTO pending_delete(file) VALUES(?)", [name])?;
    }
    let pending = || {
        c.query_row("SELECT count(*) FROM pending_delete", [], |r| {
            r.get::<_, i64>(0)
        })
    };
    assert!(store::maintain(&l, &Config::default(), false).is_err());
    assert_eq!(pending()?, 1);
    assert!(!l.recordings.join("obsolete.opus").exists());
    assert!(l.recordings.join(live).is_file());
    assert_eq!(store::stats(&l)?["chunks"], 1);
    assert_eq!(drafts::stats(&l)?["pending"], 1);
    assert!(!dir.exists());
    fs::remove_dir(l.recordings.join("blocked.opus"))?;
    store::maintain(&l, &Config::default(), false)?;
    assert_eq!(pending()?, 0);
    Ok(())
}

#[test]
fn forget_retains_bad_edges_and_reports_partial_deletion() -> Result<()> {
    let (_dir, l) = fixture()?;
    for start in [1000, 2000, 3000] {
        store::record(&l, "microphone", start, &tone(1000), true)?;
    }
    let requested = w(1500, 3500);
    let clip = clip::render(&l, requested, &mic(), None, 1.)?;
    let rows = store::chunks(&l.recordings, requested, &mic())?;
    let broken = rows[0].path(&l.recordings)?.unwrap();
    let whole = rows[1].path(&l.recordings)?.unwrap();
    fs::write(&broken, b"bad payload")?;
    let error = store::forget(&l, requested).unwrap_err();
    assert!(error.to_string().contains("Partial deletion"));
    assert_eq!(fs::read(&broken)?, b"bad payload");
    assert!(!whole.exists());
    assert!(!clip::files(&l, &clip.clip_id)?.exists());
    let remaining = store::chunks(&l.recordings, w(0, 5000), &mic())?;
    assert_eq!(remaining.len(), 2);
    assert_eq!(remaining[0].span, w(1000, 2000));
    assert_eq!(remaining[1].span, w(3500, 4000));
    assert_eq!(drafts::stats(&l)?["pending"], 1);
    // A later explicit request covering the whole bad chunk can remove it.
    store::forget(&l, w(1000, 2000))?;
    assert!(!broken.exists());
    Ok(())
}

#[test]
fn forget_reports_all_simultaneous_cleanup_failures() -> Result<()> {
    let (_dir, l) = fixture()?;
    let span = w(0, 1000);
    store::record(&l, "microphone", 0, &tone(1000), true)?;
    let issued = clip::render(&l, span, &mic(), None, 1.)?;
    let dir = clip::files(&l, &issued.clip_id)?;
    fs::create_dir(dir.join("observations.md"))?;
    let row = &store::chunks(&l.recordings, span, &mic())?[0];
    fs::write(row.path(&l.recordings)?.unwrap(), b"bad boundary")?;
    fs::create_dir(l.recordings.join("blocked.opus"))?;
    db(&l.recordings, INDEX, true)?
        .execute("INSERT INTO pending_delete VALUES('blocked.opus')", [])?;
    let report = store::forget(&l, w(100, 900)).unwrap_err().to_string();
    assert!(report.contains("unreadable boundary"));
    assert!(report.contains("queued for removal"));
    assert!(report.contains("Temporary clips or cached observations"));
    Ok(())
}

#[test]
fn clip_cleanup_recovers_after_an_interrupted_delete_or_missing_cache() -> Result<()> {
    let (_dir, l) = fixture()?;
    let span = w(0, 300);
    store::record(&l, "microphone", 0, &tone(300), true)?;
    let example = || -> Result<_> {
        let clip = clip::render(&l, span, &mic(), None, 1.)?;
        clip::files(&l, &clip.clip_id)
    };
    let damaged = example()?;
    fs::create_dir(damaged.join("observations.md"))?;
    let other = example()?;
    assert!(clip::prune(&l, Some(span)).is_err());
    assert!(damaged.join("clip.json").exists());
    assert!(!other.exists());
    fs::remove_dir(damaged.join("observations.md"))?;
    assert_eq!(clip::prune(&l, Some(span))?, 1);
    assert!(!damaged.exists());

    let playing = clip::render(&l, span, &mic(), None, 1.)?;
    let path = clip::observation_path(&l, &playing)?;
    let unrelated = path.with_file_name(".DS_Store");
    fs::write(&unrelated, b"keep")?;
    assert_eq!(clip::prune(&l, Some(span))?, 1);
    assert_eq!(fs::read(&unrelated)?, b"keep");
    assert!(clip::observation_path(&l, &playing).is_err());
    fs::remove_file(unrelated)?;
    fs::remove_dir(path.parent().unwrap())?;

    let orphan = example()?;
    fs::remove_file(orphan.join("clip.json"))?;
    assert_eq!(clip::prune(&l, Some(span))?, 0);
    fs::File::open(&orphan)?.set_modified(std::time::SystemTime::UNIX_EPOCH)?;
    assert_eq!(clip::prune(&l, None)?, 1);
    assert!(!orphan.exists());
    fs::remove_dir(l.clips())?;
    fs::remove_dir(&l.cache)?;
    assert_eq!(store::forget(&l, span)?["deleted_chunks"], 1);
    assert_eq!(store::stats(&l)?["chunks"], 0);
    Ok(())
}

#[test]
fn viewer_reads_only_library_files_and_streams_bounded_windows() -> Result<()> {
    use crate::viewer::{Action, run};
    let (_dir, l) = fixture()?;
    let t = now() - 2_000_000;
    store::record(&l, "microphone", t, &tone(1000), true)?;
    let span = w(t, t + 1_500_000);
    let saved = archive_current(&l, span, &mic())?;
    let id = saved["snapshot_id"].as_str().unwrap();
    let month = l.notes.join("2026-12");
    fs::create_dir_all(&month)?;
    let body = format!("# Test\n- **snapshot_id**: `{id}`\n09:01:00 Test");
    fs::write(month.join("linked.md"), &body)?;
    for i in 0..21 {
        fs::write(month.join(format!("{i}.md")), "plain")?;
    }
    symlink(l.speakers.join("names.json"), month.join("link.md"))?;
    fs::write(l.speakers.join("names.json"), r#"{"a":"A","b":"B"}"#)?;
    fs::write(l.speakers.join("a.wav"), audio::wav(&tone(1000))?)?;
    // One malformed gap must not prevent Swift from decoding the other entries.
    let mut broken = saved.clone();
    let broken_id = format!("{}/recording-broken", &id[..7]);
    broken["snapshot_id"] = json!(broken_id);
    broken["gaps"] = json!([["microphone", 0, 1000]]);
    let dir = l.snapshots.join(broken_id);
    fs::create_dir(&dir)?;
    fs::write(dir.join("manifest.json"), serde_json::to_vec(&broken)?)?;
    let result = run(&l, Action::List)?;
    assert_eq!(result["skipped"], 1);
    assert_eq!(result["snapshots"].as_array().unwrap().len(), 1);
    assert_eq!(result["notes"].as_array().unwrap().len(), 22);
    assert!(
        result["notes"]
            .as_array()
            .unwrap()
            .iter()
            .any(|n| n["snapshot"] == id)
    );
    assert_eq!(result["snapshots"][0]["snapshot_id"], id);
    assert_eq!(result["speakers"][0]["seconds"], 1.0);
    assert!(result["speakers"][1]["updated"].is_null());
    assert_eq!(
        run(
            &l,
            Action::Note {
                file: "2026-12/linked.md".into()
            }
        )?,
        body
    );
    for file in ["2026-12/link.md", "../speakers/names.json"] {
        assert!(run(&l, Action::Note { file: file.into() }).is_err());
    }
    assert_eq!(
        audio::pcm(&clip::preview(&l, id, w(t, t + 500))?)?.len(),
        8000
    );
    assert_eq!(
        audio::pcm(&clip::preview(&l, id, w(t + 1_400_000, t + 1_401_000))?)?,
        vec![0; 16000]
    );
    assert!(clip::preview(&l, id, span).is_err());
    assert!(clip::preview(&l, id, w(t - 1, t + 1)).is_err());
    assert_eq!(fs::read_dir(l.clips())?.count(), 0);
    Ok(())
}

#[test]
fn speaker_candidate_requires_one_active_complete_track() -> Result<()> {
    let (_dir, l) = fixture()?;
    let span = w(1000, 7000);
    let sources: Vec<String> = vec!["microphone".into(), "application:com.example.Call".into()];
    store::record(&l, &sources[0], 1000, &tone(6000), false)?;
    assert!(clip::isolated(&l, span, &sources, None).is_err());
    store::record(&l, &sources[1], 1000, &vec![0; 96000], false)?;
    let (source, wav) = clip::isolated(&l, span, &sources, None)?;
    assert_eq!(source, "microphone");
    assert_eq!(audio::pcm(&wav)?.len(), 96000);
    assert!(clip::isolated(&l, span, &sources[1..], None).is_err());
    assert!(clip::isolated(&l, span, &[], None).is_err());
    assert!(clip::isolated(&l, w(1000, 5999), &sources, None).is_err());
    let saved = archive_current(&l, span, &mic())?;
    let id = saved["snapshot_id"].as_str();
    assert!(clip::isolated(&l, span, &sources, id).is_err());
    assert_eq!(clip::isolated(&l, span, &mic(), id)?.1, wav);
    for src in &sources {
        store::record(&l, src, 7000, &tone(6000), false)?;
    }
    assert!(clip::isolated(&l, w(7000, 13000), &sources, None).is_err());
    Ok(())
}

#[test]
fn speaker_storage_preserves_existing_files_and_purges_only_matching_clips() -> Result<()> {
    use crate::speakers;
    let (_dir, l) = fixture()?;
    let wav = audio::wav(&tone(5000))?;
    fs::write(l.speakers.join("speaker-001.wav"), b"unlisted")?;
    assert!(speakers::add(&l, "  ", &wav).is_err());
    let first = speakers::add(&l, " 田中 ", &wav)?;
    let id = first["id"].as_str().unwrap();
    assert_eq!(id, "speaker-002");
    assert_eq!(fs::read(l.speakers.join("speaker-002.wav"))?, wav);
    speakers::add(&l, "Other", &wav)?;
    let a = clip::speaker(&l, id)?;
    let b = clip::speaker(&l, "speaker-003")?;
    assert!(speakers::remove(&l, id, "Wrong").is_err());
    assert_eq!(speakers::remove(&l, id, "田中")?["clips"], 1);
    assert!(clip::slice(&l, &a.clip_id, 0, None).is_err());
    assert!(clip::slice(&l, &b.clip_id, 0, None).is_ok());
    assert!(!l.speakers.join("speaker-002.wav").exists());
    assert_eq!(fs::read(l.speakers.join("speaker-001.wav"))?, b"unlisted");
    speakers::remove(&l, "speaker-003", "Other")?;
    assert_eq!(speakers::add(&l, "Next", &wav)?["id"], "speaker-004");
    Ok(())
}

#[test]
fn interrupted_speaker_removal_can_be_retried() -> Result<()> {
    let (_dir, l) = fixture()?;
    let path = l.speakers.join("old.wav");
    fs::write(&path, b"pending")?;
    crate::speakers::pending(&l, "old", "name", &path.metadata()?)?;
    assert_eq!(
        crate::speakers::remove(&l, "old", "name")?["recovered"],
        true
    );
    assert!(!path.exists());
    Ok(())
}

#[test]
fn unrelated_cleanup_failures_do_not_block_speakers() -> Result<()> {
    use crate::speakers;
    let (_dir, l) = fixture()?;
    let path = l.speakers.join("old.wav");
    fs::write(&path, b"pending")?;
    speakers::pending(&l, "old", "old name", &path.metadata()?)?;
    fs::rename(&path, l.speakers.join("moved.wav"))?;
    fs::write(&path, b"replacement")?;
    assert!(speakers::remove(&l, "old", "old name").is_err());
    let added = speakers::add(&l, "new", &audio::wav(&tone(5000))?)?;
    assert_eq!(added["pending_cleanup"], json!(["old"]));
    let id = added["id"].as_str().unwrap();
    let clip = clip::speaker(&l, id)?;
    let dir = clip::files(&l, &clip.clip_id)?;
    fs::write(dir.join("clip.json"), "invalid")?;
    let known = clip::speaker(&l, id)?;
    let result = speakers::remove(&l, id, "new")?;
    assert_eq!(result["pending_cleanup"], json!(["old"]));
    assert_eq!(result["unidentified_clips"], 1);
    assert_eq!(result["clips"], 1);
    assert!(clip::slice(&l, &known.clip_id, 0, None).is_err());
    assert!(dir.join("audio.ogg").exists());
    assert_eq!(fs::read(path)?, b"replacement");
    Ok(())
}

#[test]
fn reference_transient_thresholds_and_single_track_output() -> Result<()> {
    use audio::{Signal, reference_signal};
    assert_eq!(reference_signal(&[90; 1600]), Signal::Quiet);
    assert_eq!(reference_signal(&[180; 1600]), Signal::FaintTransient);
    assert_eq!(reference_signal(&[181; 1600]), Signal::Active);
    assert_eq!(reference_signal(&[100; 3200]), Signal::Active);
    assert_eq!(reference_signal(&[1800; 16000]), Signal::Active);
    assert_eq!(reference_signal(&[1801; 15999]), Signal::Active);
    assert_eq!(reference_signal(&[1801; 16000]), Signal::Sustained);
    let (_dir, l) = fixture()?;
    let span = w(1000, 6000);
    let app = "application:com.example.Call";
    let mut noise = vec![0; 80000];
    for (out, sample) in noise[320..1280].iter_mut().zip(tone(60)) {
        *out = sample / 32;
    }
    store::record(&l, "microphone", 1000, &noise, false)?;
    store::record(&l, app, 1000, &tone(5000), false)?;
    let rows = store::chunks(&l.recordings, span, &mic())?;
    assert_eq!(
        reference_signal(&rows[0].samples(&l.recordings)?),
        Signal::FaintTransient
    );
    let expected = clip::isolated(&l, span, &[app.into()], None)?;
    let mut both = vec!["microphone".to_string(), app.into()];
    assert_eq!(clip::isolated(&l, span, &both, None)?, expected);
    both.reverse();
    assert_eq!(clip::isolated(&l, span, &both, None)?, expected);
    store::record(
        &l,
        "application:quiet",
        1000,
        &tone(5000).iter().map(|x| x / 10).collect::<Vec<_>>(),
        false,
    )?;
    both[0] = "application:quiet".into();
    assert!(clip::isolated(&l, span, &both, None).is_err());
    Ok(())
}
