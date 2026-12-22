use serde::{Deserialize, Serialize};
use std::ffi::{CStr, CString, c_char};
use std::fmt;
use std::path::PathBuf;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioApplication {
    pub bundle_id: String,
    pub display_name: String,
    pub bundle_path: PathBuf,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioProcess {
    pub object_id: u32,
    pub pid: i32,
    pub bundle_id: String,
    pub executable_path: PathBuf,
    pub running_output: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ApplicationAudioSnapshot {
    pub applications: Vec<AudioApplication>,
    pub processes: Vec<AudioProcess>,
}

pub fn resolve_application_processes(
    applications: &[AudioApplication],
    processes: &[AudioProcess],
) -> Result<Vec<Vec<AudioProcess>>, ApplicationAudioError> {
    let mut result = vec![Vec::new(); applications.len()];
    for process in processes {
        let owners = applications
            .iter()
            .enumerate()
            .filter(|(_, app)| {
                app.bundle_path.is_absolute()
                    && process.executable_path.is_absolute()
                    && process
                        .executable_path
                        .starts_with(app.bundle_path.join("Contents"))
            })
            .map(|(index, _)| index)
            .collect::<Vec<_>>();
        match owners.as_slice() {
            [] => {}
            [index] => result[*index].push(process.clone()),
            _ => return Err(ApplicationAudioError::AmbiguousProcess(process.pid)),
        }
    }
    for group in &mut result {
        group.sort_by_key(|p| p.object_id);
    }
    Ok(result)
}

#[derive(Debug)]
pub enum ApplicationAudioError {
    InvalidSelection(String),
    Native(String),
    Json(serde_json::Error),
    AmbiguousProcess(i32),
}
impl fmt::Display for ApplicationAudioError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidSelection(value) => write!(f, "cannot resolve application: {value}"),
            Self::Native(message) => write!(f, "application discovery failed: {message}"),
            Self::Json(error) => write!(f, "invalid application snapshot: {error}"),
            Self::AmbiguousProcess(pid) => write!(
                f,
                "audio process belongs to multiple selected applications: pid={pid}"
            ),
        }
    }
}
impl std::error::Error for ApplicationAudioError {}
unsafe extern "C" {
    fn agent_listen_audio_application(selection: *const c_char) -> *mut c_char;
    fn agent_listen_application_audio_snapshot() -> *mut c_char;
    fn agent_listen_application_audio_free(json: *mut c_char);
}

// The C bridge returns malloc-owned JSON; free it even if parsing fails.
fn read_native_json<T: serde::de::DeserializeOwned>(
    raw: *mut c_char,
) -> Result<T, ApplicationAudioError> {
    if raw.is_null() {
        return Err(ApplicationAudioError::Native(
            "no application information returned".into(),
        ));
    }
    // SAFETY: both bridge functions return an owned NUL-terminated string.
    let result =
        unsafe { serde_json::from_slice::<serde_json::Value>(CStr::from_ptr(raw).to_bytes()) };
    // SAFETY: the allocation is released exactly once after parsing copied data.
    unsafe {
        agent_listen_application_audio_free(raw);
    }
    let value = result.map_err(ApplicationAudioError::Json)?;
    if let Some(message) = value.get("error").and_then(|v| v.as_str()) {
        return Err(ApplicationAudioError::Native(message.into()));
    }
    serde_json::from_value(value).map_err(ApplicationAudioError::Json)
}

pub fn application_audio_snapshot() -> Result<ApplicationAudioSnapshot, ApplicationAudioError> {
    // SAFETY: the bridge has no arguments and returns an owned string.
    read_native_json(unsafe { agent_listen_application_audio_snapshot() })
}

pub fn inspect_audio_application(
    selection: &str,
) -> Result<AudioApplication, ApplicationAudioError> {
    let value = CString::new(selection)
        .map_err(|_| ApplicationAudioError::InvalidSelection(selection.into()))?;
    // SAFETY: value remains alive during the synchronous bridge call.
    read_native_json(unsafe { agent_listen_audio_application(value.as_ptr()) })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn app(id: &str, path: &str) -> AudioApplication {
        AudioApplication {
            bundle_id: id.into(),
            display_name: id.into(),
            bundle_path: path.into(),
        }
    }
    fn process(id: u32, path: &str) -> AudioProcess {
        AudioProcess {
            object_id: id,
            pid: id as i32,
            bundle_id: "unrelated.helper.name".into(),
            executable_path: path.into(),
            running_output: true,
        }
    }

    #[test]
    fn resolves_nested_helper_without_product_naming_rules() {
        let apps = vec![
            app("a", "/Applications/A.app"),
            app("b", "/Applications/B.app"),
        ];
        let processes = vec![
            process(
                1,
                "/Applications/A.app/Contents/Frameworks/Audio.app/Contents/MacOS/Audio",
            ),
            process(2, "/Applications/B.app/Contents/MacOS/B"),
            process(3, "/Applications/A.app.other/Contents/MacOS/A"),
        ];
        let result = resolve_application_processes(&apps, &processes).unwrap();
        assert_eq!(
            result[0].iter().map(|p| p.object_id).collect::<Vec<_>>(),
            vec![1]
        );
        assert_eq!(
            result[1].iter().map(|p| p.object_id).collect::<Vec<_>>(),
            vec![2]
        );
    }

    #[test]
    fn discovers_late_processes_and_replaces_exited_processes() {
        let apps = vec![app("a", "/Applications/A.app")];
        assert!(resolve_application_processes(&apps, &[]).unwrap()[0].is_empty());
        for id in [10, 20] {
            let result = resolve_application_processes(
                &apps,
                &[process(id, "/Applications/A.app/Contents/MacOS/audio")],
            )
            .unwrap();
            assert_eq!(result[0].len(), 1);
            assert_eq!(result[0][0].object_id, id);
        }
    }

    #[test]
    fn rejects_ambiguous_membership() {
        let apps = vec![
            app("a", "/Applications/A.app"),
            app("helper", "/Applications/A.app/Contents/Helper.app"),
        ];
        assert!(
            resolve_application_processes(
                &apps,
                &[process(
                    1,
                    "/Applications/A.app/Contents/Helper.app/Contents/MacOS/helper"
                )]
            )
            .is_err()
        );
    }
}
