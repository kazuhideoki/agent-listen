use crate::{
    clip,
    config::{Layout, atomic, lock, no_links},
};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{collections::BTreeMap, fs, io::Write, os::unix::fs::MetadataExt};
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
        if !clip::reference_path(l, &id)?.try_exists()? {
            atomic(&counter, n.to_string().as_bytes())?;
            return Ok(id);
        }
    }
}

// Under data.lock, names.json is the commit point. An interrupted mutation
// may leave an unlisted WAV. Only unlink the exact inode we recorded.
fn pending(l: &Layout, id: &str, name: &str, meta: &fs::Metadata) -> Result<()> {
    atomic(
        &l.speakers.join(".pending.json"),
        &serde_json::to_vec(&(id, name, meta.dev(), meta.ino()))?,
    )
}
type Pending = (String, String, u64, u64);
fn read_pending(l: &Layout) -> Result<Option<Pending>> {
    let marker = l.speakers.join(".pending.json");
    no_links(&marker)?;
    if !marker.try_exists()? {
        return Ok(None);
    }
    Ok(Some(serde_json::from_slice(&fs::read(marker)?)?))
}
pub fn removal_name(l: &Layout, id: &str) -> Result<String> {
    if let Some(name) = clip::speakers(l)?.remove(id) {
        return Ok(name);
    }
    read_pending(l)?
        .filter(|p| p.0 == id)
        .map(|p| p.1)
        .context("Unknown speaker ID")
}
fn recover(l: &Layout) -> Result<()> {
    let Some((id, _, dev, ino)) = read_pending(l)? else {
        return Ok(());
    };
    let path = clip::reference_path(l, &id)?;
    if !clip::speakers(l)?.contains_key(&id) && path.try_exists()? {
        let m = fs::symlink_metadata(&path)?;
        ensure!(
            (m.dev(), m.ino()) == (dev, ino),
            "Speaker file changed during recovery"
        );
        fs::remove_file(path).context("Speaker WAV cleanup failed; retry the operation")?;
    }
    fs::remove_file(l.speakers.join(".pending.json"))?;
    Ok(())
}

pub fn add(l: &Layout, name: &str, wav: &[u8]) -> Result<Value> {
    ensure!(valid_name(name), "Invalid display name");
    let name = name.trim();
    let _guard = lock(&l.run.join("data.lock"), true)?;
    recover(l)?;
    let mut names = clip::speakers(l)?;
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
    recover(l)?;
    result?;
    Ok(json!({"id":id,"name":name}))
}

pub fn remove(l: &Layout, id: &str, name: &str) -> Result<Value> {
    let _guard = lock(&l.run.join("data.lock"), true)?;
    ensure!(removal_name(l, id)? == name, "Speaker changed; try again");
    recover(l)?;
    let mut names = clip::speakers(l)?;
    if names.remove(id).is_none() {
        return Ok(json!({"removed":id,"recovered":true}));
    }
    let path = clip::reference_path(l, id)?;
    let removed = clip::purge_speaker(l, id)?;
    if path.try_exists()? {
        let meta = fs::symlink_metadata(&path)?;
        ensure!(meta.is_file(), "Invalid speaker file");
        pending(l, id, name, &meta)?;
    }
    atomic(
        &l.speakers.join("names.json"),
        &serde_json::to_vec_pretty(&names)?,
    )?;
    recover(l)?;
    Ok(json!({"removed":id,"clips":removed}))
}
