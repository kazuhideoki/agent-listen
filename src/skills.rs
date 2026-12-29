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
            Self::Antigravity => ".gemini/config/skills",
        }))
    }
}
fn resources() -> Result<PathBuf> {
    let exe = env::current_exe()?.canonicalize()?;
    let app = exe
        .parent()
        .and_then(Path::parent)
        .context("Cannot resolve installed application")?
        .join("Resources/skills");
    Ok(app)
}
const NAMES: [&str; 2] = ["agent-listen", "agent-listen-admin"];

pub fn diagnostics() -> Result<Value> {
    Ok(json!({
        "agents": apply(Target::Agents, Action::Status)?,
        "claude": apply(Target::Claude, Action::Status)?,
        "antigravity": apply(Target::Antigravity, Action::Status)?,
    }))
}

fn matches_build(name: &str, dir: &Path) -> bool {
    let files: &[(&str, &str)] = if name == "agent-listen" {
        &[
            ("SKILL.md", include_str!("../skills/agent-listen/SKILL.md")),
            (
                "references/observation.md",
                include_str!("../skills/agent-listen/references/observation.md"),
            ),
            (
                "references/direct.md",
                include_str!("../skills/agent-listen/references/direct.md"),
            ),
            (
                "references/direct-codex.md",
                include_str!("../skills/agent-listen/references/direct-codex.md"),
            ),
        ]
    } else {
        &[(
            "SKILL.md",
            include_str!("../skills/agent-listen-admin/SKILL.md"),
        )]
    };
    files.iter().all(|(file, body)| {
        let path = dir.join(file);
        path.is_file()
            && path.metadata().is_ok_and(|m| m.len() == body.len() as u64)
            && fs::read_to_string(path).is_ok_and(|s| s == *body)
    })
}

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
        result.push(
            json!({"name":name,"path":dst,"state":state,"matches_build":matches_build(name,&dst)}),
        );
    }
    Ok(json!(result))
}
