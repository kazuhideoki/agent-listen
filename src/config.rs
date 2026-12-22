use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use std::{
    env,
    fs::{self, File},
    io::Write,
    os::unix::fs::{DirBuilderExt, MetadataExt},
    path::{Component, Path, PathBuf},
};
use tempfile::NamedTempFile;

#[derive(Default, Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(default, deny_unknown_fields)]
pub struct Paths {
    pub data_dir: String,
    pub recordings_dir: String,
    pub drafts_dir: String,
    pub snapshots_dir: String,
    pub notes_dir: String,
    pub speakers_dir: String,
    pub cache_dir: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(default, deny_unknown_fields)]
pub struct Config {
    pub schema_version: u32,
    pub language: String,
    #[serde(default = "system_locale")]
    pub locale: String,
    pub transcription: bool,
    pub sources: Vec<String>,
    pub retention_days: u32,
    pub max_gb: u32,
    pub model: String,
    pub paths: Paths,
}

fn system_locale() -> String {
    let lang = std::process::Command::new("/usr/bin/defaults")
        .args(["read", "-g", "AppleLocale"])
        .output()
        .ok()
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .unwrap_or_default();
    let locale = lang
        .trim()
        .split('@')
        .next()
        .unwrap_or("")
        .replace('_', "-");
    if locale.is_empty() {
        "en-US".into()
    } else {
        locale
    }
}
impl Default for Config {
    fn default() -> Self {
        Self {
            schema_version: 1,
            language: "system".into(),
            locale: "en-US".into(),
            transcription: true,
            sources: vec!["microphone".into()],
            retention_days: 7,
            max_gb: 10,
            model: "gpt-6.3-astra".into(),
            paths: Paths::default(),
        }
    }
}

pub fn valid_source(s: &str) -> bool {
    s == "microphone"
        || s.strip_prefix("application:").is_some_and(|id| {
            !id.is_empty()
                && id.len() <= 255
                && id
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b".-_".contains(&c))
        })
}

impl Config {
    pub fn validate(&self) -> Result<()> {
        ensure!(self.schema_version == 1, "Unsupported config version");
        ensure!(
            ["system", "en", "ja"].contains(&self.language.as_str()),
            "Expected system, en or ja"
        );
        ensure!(
            (1..=3650).contains(&self.retention_days) && (1..=10000).contains(&self.max_gb),
            "Invalid retention or capacity"
        );
        ensure!(
            self.sources.len() <= 32
                && self
                    .sources
                    .iter()
                    .enumerate()
                    .all(|(i, s)| valid_source(s) && !self.sources[..i].contains(s)),
            "Invalid or duplicate source"
        );
        ensure!(
            self.locale != "auto"
                && (2..=40).contains(&self.locale.len())
                && self
                    .locale
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || c == b'-'),
            "Use an explicit language such as en-US or ja-JP"
        );
        ensure!(
            !self.model.is_empty()
                && self.model.len() <= 128
                && self
                    .model
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b".-_/:".contains(&c)),
            "Invalid model name"
        );
        Ok(())
    }
}

#[derive(Clone, Debug, Serialize)]
pub struct Layout {
    pub config: PathBuf,
    pub run: PathBuf,
    pub state: PathBuf,
    pub recordings: PathBuf,
    pub drafts: PathBuf,
    pub snapshots: PathBuf,
    pub notes: PathBuf,
    pub speakers: PathBuf,
    pub cache: PathBuf,
}

pub fn home() -> Result<PathBuf> {
    Ok(PathBuf::from(env::var_os("HOME").context("Missing HOME")?))
}
fn base() -> Result<PathBuf> {
    Ok(env::var_os("AGENT_LISTEN_HOME")
        .map(PathBuf::from)
        .unwrap_or(home()?.join("Library/Application Support/agent-listen")))
}
fn expand(s: &str) -> Result<PathBuf> {
    let p = if let Some(t) = s.strip_prefix("~/") {
        home()?.join(t)
    } else {
        PathBuf::from(s)
    };
    ensure!(
        p.is_absolute()
            && !p.components().any(|x| matches!(x, Component::ParentDir))
            && !s.chars().any(char::is_control),
        "Use an absolute directory without '..'"
    );
    Ok(p)
}

pub fn load() -> Result<(Config, Layout)> {
    let fallback = home()?.join(".config/agent-listen/config.toml");
    let default = base()?.join("config.toml");
    let path = if let Ok(s) = env::var("AGENT_LISTEN_CONFIG") {
        expand(&s)?
    } else if !default.exists() && fallback.is_file() && env::var_os("AGENT_LISTEN_HOME").is_none()
    {
        fallback
    } else {
        default
    };
    let cfg: Config = match fs::read_to_string(&path) {
        Ok(s) => toml::from_str(&s).context("Invalid config.toml")?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Config {
            locale: system_locale(),
            ..Default::default()
        },
        Err(e) => return Err(e.into()),
    };
    let layout = Layout::resolve(path, &cfg)?;
    Ok((cfg, layout))
}

// The default macOS file system is case- and normalization-insensitive.
fn mac_path(p: &Path) -> PathBuf {
    use unicode_normalization::UnicodeNormalization;
    PathBuf::from(p.to_string_lossy().to_lowercase().nfd().collect::<String>())
}
impl Layout {
    pub fn resolve(config: PathBuf, cfg: &Config) -> Result<Self> {
        cfg.validate()?;
        let p = &cfg.paths;
        let root = base()?;
        let data_env = env::var("AGENT_LISTEN_DATA_DIR").ok();
        let data = match data_env.as_deref() {
            Some(v) => expand(v)?,
            None if !p.data_dir.is_empty() => expand(&p.data_dir)?,
            _ => root.clone(),
        };
        let dir = |name: &str, v: &str| -> Result<PathBuf> {
            if let Ok(s) = env::var(format!("AGENT_LISTEN_{}_DIR", name.to_uppercase())) {
                return expand(&s);
            }
            if !v.is_empty() && (name == "cache" || data_env.is_none()) {
                return expand(v);
            }
            if name == "cache" {
                return Ok(if env::var_os("AGENT_LISTEN_HOME").is_some() {
                    root.join("cache")
                } else {
                    home()?.join("Library/Caches/agent-listen")
                });
            }
            Ok(data.join(name))
        };
        let result = Self {
            config,
            run: root.join("run"),
            state: root.join("state"),
            recordings: dir("recordings", &p.recordings_dir)?,
            drafts: dir("drafts", &p.drafts_dir)?,
            snapshots: dir("snapshots", &p.snapshots_dir)?,
            notes: dir("notes", &p.notes_dir)?,
            speakers: dir("speakers", &p.speakers_dir)?,
            cache: dir("cache", &p.cache_dir)?,
        };
        let dirs = [
            &result.run,
            &result.state,
            &result.recordings,
            &result.drafts,
            &result.snapshots,
            &result.notes,
            &result.speakers,
            &result.cache,
        ];
        for (i, d) in dirs.iter().enumerate() {
            ensure!(
                d.is_absolute() && !d.components().any(|v| matches!(v, Component::ParentDir)),
                "Invalid data path"
            );
            ensure!(
                !dirs[..i]
                    .iter()
                    .any(|other| mac_path(d).starts_with(mac_path(other))
                        || mac_path(other).starts_with(mac_path(d))),
                "Storage directories must be separate"
            );
            if *d != &result.notes {
                ensure!(
                    !d.components().any(|c| matches!(
                        c.as_os_str().to_string_lossy().to_lowercase().as_str(),
                        "mobile documents" | "cloudstorage" | "icloud drive"
                    )),
                    "Audio and indexes must stay outside cloud sync folders"
                );
            }
        }
        Ok(result)
    }
    pub fn init(&self) -> Result<()> {
        for d in [
            &self.run,
            &self.state,
            &self.recordings,
            &self.drafts,
            &self.snapshots,
            &self.notes,
            &self.speakers,
            &self.cache,
        ] {
            private_dir(d)?;
        }
        private_dir(&self.clips())?;
        for d in [
            &self.recordings,
            &self.drafts,
            &self.snapshots,
            &self.speakers,
            &self.cache,
        ] {
            if d.ancestors().any(|p| p.join(".git").exists()) {
                let ignore = d.join(".gitignore");
                if !ignore.exists() {
                    atomic(&ignore, b"*\n")?;
                }
            }
        }
        Ok(())
    }
    pub fn socket(&self) -> PathBuf {
        self.run.join("control.sock")
    }
    pub fn clips(&self) -> PathBuf {
        self.cache.join("clips")
    }
    pub fn save(&self, cfg: &Config) -> Result<Self> {
        let next = Self::resolve(self.config.clone(), cfg)?;
        next.init()?;
        let target = if self.config.is_symlink() {
            self.config.canonicalize()?
        } else {
            self.config.clone()
        };
        if !target.parent().context("Invalid config path")?.exists() {
            private_dir(target.parent().unwrap())?
        }
        atomic(&target, toml::to_string_pretty(cfg)?.as_bytes())?;
        Ok(next)
    }
}

pub fn no_links(path: &Path) -> Result<()> {
    ensure!(path.is_absolute(), "Absolute path required");
    for p in path.ancestors() {
        if p.is_symlink() && !matches!(p.to_str(), Some("/tmp" | "/var" | "/etc")) {
            bail!("Symlink not allowed: {}", p.display());
        }
    }
    Ok(())
}
pub fn private_dir(path: &Path) -> Result<()> {
    no_links(path)?;
    if path.starts_with("/Volumes")
        && let Some(volume) = path
            .ancestors()
            .find(|p| p.parent() == Some(Path::new("/Volumes")))
    {
        ensure!(volume.is_dir(), "Storage volume is unavailable");
    }
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path)
        .with_context(|| format!("Cannot create {}", path.display()))?;
    let m = fs::symlink_metadata(path)?;
    ensure!(
        m.is_dir() && m.uid() == unsafe { libc::geteuid() } && m.mode() & 0o077 == 0,
        "Choose a dedicated private directory (0700): {}",
        path.display()
    );
    Ok(())
}
pub fn atomic(path: &Path, data: &[u8]) -> Result<()> {
    ensure!(!path.is_symlink(), "Refusing to overwrite a symlink");
    let mut f = NamedTempFile::new_in(path.parent().context("Missing parent")?)?;
    f.write_all(data)?;
    f.as_file().sync_all()?;
    f.persist(path)?;
    Ok(())
}
pub fn lock(path: &Path, exclusive: bool) -> Result<File> {
    use std::os::unix::fs::OpenOptionsExt;
    let f = File::options()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?;
    if exclusive {
        fs2::FileExt::lock_exclusive(&f)?
    } else {
        fs2::FileExt::lock_shared(&f)?
    }
    Ok(f)
}
