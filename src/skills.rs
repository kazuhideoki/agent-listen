use crate::config::home;
use anyhow::{Context, Result, bail, ensure};
use clap::{Subcommand, ValueEnum};
use serde_json::{Value, json};
use std::{
    env, fs,
    os::unix::fs::symlink,
    path::{Path, PathBuf},
};

#[derive(Clone, Copy, Debug, Subcommand)]
pub enum Action {
    Status,
    Install,
    Update,
    Uninstall,
}
#[derive(Clone, Copy, Debug, ValueEnum)]
pub enum Target {
    Agents,
    Claude,
    Antigravity,
}
impl Target {
    pub fn dir(self) -> Result<PathBuf> {
        Ok(home()?.join(match self {
            Self::Agents => ".agents/skills",
            Self::Claude => ".claude/skills",
            Self::Antigravity => ".gemini/antigravity/skills",
        }))
    }
}
fn resources() -> Result<PathBuf> {
    let exe = env::current_exe()?;
    let app = exe
        .parent()
        .and_then(Path::parent)
        .context("Cannot resolve installed application")?
        .join("Resources/skills");
    Ok(app)
}
const NAMES: [&str; 2] = ["agent-listen", "agent-listen-admin"];

pub fn apply(target: Target, action: Action) -> Result<Value> {
    let root = target.dir()?;
    let src = resources()?;
    let mut result = vec![];
    for name in NAMES {
        let dst = root.join(name);
        let source = src.join(name);
        let linked = fs::read_link(&dst).is_ok_and(|path| path == source);
        let occupied = dst.exists() || dst.is_symlink();
        if !matches!(action, Action::Status) {
            ensure!(
                !occupied || linked,
                "Refusing to overwrite another skill at {}",
                dst.display()
            );
            if !matches!(action, Action::Uninstall) && !source.join("SKILL.md").is_file() {
                bail!("Use the CLI inside AgentListen.app to install bundled skills")
            }
        }
    }
    for name in NAMES {
        let dst = root.join(name);
        let source = src.join(name);
        match action {
            Action::Status => {}
            Action::Install | Action::Update if !dst.is_symlink() => {
                fs::create_dir_all(&root)?;
                symlink(&source, &dst)?;
            }
            Action::Uninstall if dst.is_symlink() => fs::remove_file(&dst)?,
            _ => {}
        }
        let state =
            if fs::read_link(&dst).is_ok_and(|p| p == source) && dst.join("SKILL.md").is_file() {
                "linked"
            } else if dst.exists() || dst.is_symlink() {
                "other"
            } else {
                "absent"
            };
        result.push(json!({"name":name,"path":dst,"state":state}));
    }
    Ok(json!(result))
}
