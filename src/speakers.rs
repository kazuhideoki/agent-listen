use crate::{
    clip,
    config::{Layout, atomic, lock, no_links, private_dir},
};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap, fs, io::Write, os::unix::fs::MetadataExt, path::PathBuf,
    time::SystemTime,
};
use tempfile::NamedTempFile;

pub fn valid_name(name: &str) -> bool {
    !name.trim().is_empty() && name.chars().count() <= 100 && !name.chars().any(char::is_control)
}

fn reserve(l: &Layout, names: &BTreeMap<String, String>) -> Result<String> {
    let counter = l.speakers.join(".sequence");
    no_links(&counter)?;
    let mut n: u64 = if counter.try_exists()? {
        fs::read_to_string(&counter)?.parse()?
    } else {
        0
    };
    for id in names.keys() {
        if let Some(v) = id.strip_prefix("speaker-").and_then(|s| s.parse().ok()) {
            n = n.max(v)
        }
    }
    loop {
        n = n.checked_add(1).context("Speaker IDs exhausted")?;
        let id = format!("speaker-{n:03}");
        if !clip::reference_path(l, &id)?.try_exists()? && !marker(l, &id)?.try_exists()? {
            atomic(&counter, n.to_string().as_bytes())?;
            return Ok(id);
        }
    }
}

// The registry is the commit point. Each reference has an independent
// cleanup record so a replaced or locked file cannot block other speakers.
#[derive(serde::Serialize, serde::Deserialize)]
struct Pending {
    id: String,
    name: String,
    inode: u64,
    created: SystemTime,
}
fn marker(l: &Layout, id: &str) -> Result<PathBuf> {
    clip::reference_path(l, id)?;
    let path = l.speakers.join(".pending").join(format!("{id}.ref"));
    no_links(&path)?;
    Ok(path)
}
pub(crate) fn pending(l: &Layout, id: &str, name: &str, meta: &fs::Metadata) -> Result<()> {
    let path = marker(l, id)?;
    private_dir(&l.speakers.join(".pending"))?;
    let record = Pending {
        id: id.to_owned(),
        name: name.to_owned(),
        inode: meta.ino(),
        created: meta.created()?,
    };
    atomic(&path, &serde_json::to_vec(&record)?)
}
fn read_pending(l: &Layout, id: &str) -> Result<Pending> {
    let record: Pending = serde_json::from_slice(&fs::read(marker(l, id)?)?)?;
    ensure!(record.id == id, "Speaker cleanup ID mismatch");
    Ok(record)
}
pub fn removal_name(l: &Layout, id: &str) -> Result<String> {
    if let Some(name) = clip::speakers(l)?.remove(id) {
        return Ok(name);
    }
    Ok(read_pending(l, id).context("Unknown speaker ID")?.name)
}
fn recover(l: &Layout, id: &str, listed: bool) -> Result<()> {
    let record = read_pending(l, id)?;
    let path = clip::reference_path(l, id)?;
    if !listed && path.try_exists()? {
        let m = fs::symlink_metadata(&path)?;
        ensure!(
            m.is_file() && m.ino() == record.inode && m.created()? == record.created,
            "Speaker file changed during recovery; inspect {id} manually"
        );
        fs::remove_file(path).context("Speaker WAV cleanup failed; retry the operation")?;
    }
    fs::remove_file(marker(l, id)?)?;
    Ok(())
}
fn retry_others(
    l: &Layout,
    names: &BTreeMap<String, String>,
    except: Option<&str>,
) -> Result<Vec<String>> {
    let dir = l.speakers.join(".pending");
    no_links(&dir)?;
    let mut blocked = vec![];
    if dir.try_exists()? {
        for entry in fs::read_dir(dir)? {
            let entry = entry?;
            let file = entry.file_name();
            if let Some(id) = file.to_str().and_then(|s| s.strip_suffix(".ref"))
                && Some(id) != except
                && recover(l, id, names.contains_key(id)).is_err()
            {
                blocked.push(id.to_owned());
            }
        }
    }
    Ok(blocked)
}

pub fn add(l: &Layout, name: &str, wav: &[u8]) -> Result<Value> {
    ensure!(valid_name(name), "Invalid display name");
    let name = name.trim();
    let _guard = lock(&l.run.join("data.lock"), true)?;
    let mut names = clip::speakers(l)?;
    let blocked = retry_others(l, &names, None)?;
    let id = reserve(l, &names)?;
    let path = clip::reference_path(l, &id)?;
    let mut file = NamedTempFile::new_in(&l.speakers)?;
    file.write_all(wav)?;
    file.as_file().sync_all()?;
    pending(l, &id, name, &file.as_file().metadata()?)?;
    file.persist_noclobber(path)?;
    names.insert(id.clone(), name.to_owned());
    let result = atomic(
        &l.speakers.join("names.json"),
        &serde_json::to_vec_pretty(&names)?,
    );
    if let Err(error) = result {
        recover(l, &id, false)?;
        return Err(error);
    }
    Ok(registered(l, &id, name, blocked))
}

// The name is already visible. Never turn a cleanup warning into an
// invitation to register the same sample twice.
fn registered(l: &Layout, id: &str, name: &str, mut blocked: Vec<String>) -> Value {
    if recover(l, id, true).is_err() {
        blocked.push(id.to_owned());
    }
    json!({"id":id,"name":name,"pending_cleanup":blocked})
}

pub fn remove(l: &Layout, id: &str, name: &str) -> Result<Value> {
    let _guard = lock(&l.run.join("data.lock"), true)?;
    ensure!(removal_name(l, id)? == name, "Speaker changed; try again");
    let mut names = clip::speakers(l)?;
    let blocked = retry_others(l, &names, Some(id))?;
    if names.remove(id).is_none() {
        recover(l, id, false)?;
        return Ok(json!({"removed":id,"recovered":true,"pending_cleanup":blocked}));
    }
    let path = clip::reference_path(l, id)?;
    let (removed, unidentified) = clip::purge_speaker(l, id)?;
    if path.try_exists()? {
        let meta = fs::symlink_metadata(&path)?;
        ensure!(meta.is_file(), "Invalid speaker file");
        pending(l, id, name, &meta)?;
    }
    atomic(
        &l.speakers.join("names.json"),
        &serde_json::to_vec_pretty(&names)?,
    )?;
    if marker(l, id)?.try_exists()? {
        recover(l, id, false)?;
    }
    Ok(
        json!({"removed":id,"clips":removed,"unidentified_clips":unidentified,"pending_cleanup":blocked}),
    )
}

#[test]
fn committed_registration_reports_cleanup_failure_without_losing_id() -> Result<()> {
    let (_dir, l) = crate::tests::fixture()?;
    let id = "speaker-001";
    // A directory in place of the marker makes cleanup fail even as root.
    fs::create_dir_all(marker(&l, id)?)?;
    let result = registered(&l, id, "Test", vec![]);
    assert_eq!(
        result,
        json!({"id":id,"name":"Test","pending_cleanup":[id]})
    );
    Ok(())
}
