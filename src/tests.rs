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

fn fixture() -> Result<(TempDir, Layout)> {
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
    let first = store::archive(&l, span, &mic())?;
    let id = first["snapshot_id"].as_str().unwrap();
    assert_eq!(first["complete"], true);
    assert_eq!(
        store::archive(&l, w(t + 1500, t + 2000), &mic())?["reused"],
        true
    );
    let before = clip::render(&l, span, &mic(), None, 1.)?;
    let bytes = clip::slice(&l, &before.clip_id, 0, None)?;
    let result = store::forget(&l, w(t + 3000, t + 4000))?;
    assert_eq!(result["deleted_chunks"], 1);
    assert!(!clip::files(&l, &before.clip_id)?.exists());
    assert_eq!(drafts::stats(&l)?["pending"], 0);
    let again = clip::render(&l, span, &mic(), Some(id), 1.)?;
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
    let first = store::archive(&l, w(2000, 3000), &mic())?;
    assert_eq!(first["complete"], false);
    assert_eq!(store::archive(&l, w(2000, 2400), &mic())?["reused"], false);
    let full = store::archive(&l, w(2000, 2500), &mic())?;
    let (dir, _) = store::snapshot(&l, full["snapshot_id"].as_str().unwrap())?;
    let file = store::chunks(&dir, w(2000, 2500), &mic())?[0]
        .path(&dir)?
        .unwrap();
    fs::write(file, b"short")?;
    assert_eq!(store::archive(&l, w(2000, 2500), &mic())?["reused"], false);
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
