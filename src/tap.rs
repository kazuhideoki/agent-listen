unsafe extern "C" {
    fn agent_listen_process_tap_create(
        process_ids: *const u32,
        process_count: usize,
        mute_behavior: i32,
        sample_rate: *mut f64,
        bits_per_channel: *mut u32,
        is_float: *mut bool,
        error_buffer: *mut c_char,
        error_buffer_length: usize,
    ) -> *mut c_void;

    fn agent_listen_process_tap_read(
        tap: *mut c_void,
        output: *mut u8,
        output_capacity: usize,
        dropped_bytes: *mut u64,
    ) -> usize;

    fn agent_listen_process_tap_destroy(tap: *mut c_void);
    fn agent_listen_process_tap_update(
        tap: *mut c_void,
        ids: *const u32,
        count: usize,
        error: *mut c_char,
        error_length: usize,
    ) -> bool;
    pub fn agent_listen_default_input_device() -> u32;
}
use crate::apps;
use anyhow::{Result, bail, ensure};
use std::ffi::{CStr, c_char, c_void};
use std::time::{Duration, Instant};

pub struct Tap {
    ptr: *mut c_void,
    ids: Vec<u32>,
    target: String,
    pub rate: u32,
    float: bool,
    poll: Instant,
    scratch: Vec<u8>,
}

fn processes(bundle: &str) -> Result<Vec<u32>> {
    let s = apps::application_audio_snapshot()?;
    let targets = s
        .applications
        .into_iter()
        .filter(|a| a.bundle_id == bundle)
        .collect::<Vec<_>>();
    let groups = apps::resolve_application_processes(&targets, &s.processes)?;
    let mut ids: Vec<_> = groups.into_iter().flatten().map(|x| x.object_id).collect();
    ids.sort_unstable();
    ids.dedup();
    ensure!(!ids.is_empty(), "waiting_for_app_audio");
    Ok(ids)
}
impl Tap {
    pub fn start(bundle: &str) -> Result<Self> {
        let ids = processes(bundle)?;
        let (mut rate, mut bits, mut float) = (0., 0, false);
        let mut err = [0; 512];
        // All borrowed buffers are valid for this synchronous call. The tap copies IDs.
        let ptr = unsafe {
            agent_listen_process_tap_create(
                ids.as_ptr(),
                ids.len(),
                0,
                &mut rate,
                &mut bits,
                &mut float,
                err.as_mut_ptr(),
                err.len(),
            )
        };
        if ptr.is_null() {
            bail!(
                "{}",
                unsafe { CStr::from_ptr(err.as_ptr()) }.to_string_lossy()
            )
        }
        let tap = Self {
            ptr,
            ids,
            target: bundle.into(),
            rate: rate.round() as u32,
            float,
            poll: Instant::now(),
            scratch: vec![0; 131072],
        };
        ensure!((8000..=192000).contains(&tap.rate), "Invalid tap rate");
        Ok(tap)
    }
    pub fn read(&mut self, out: &mut Vec<i16>) -> Result<()> {
        if self.poll.elapsed() > Duration::from_millis(500) {
            self.poll = Instant::now();
            let ids = processes(&self.target)?;
            if self.ids != ids {
                let mut err = [0; 512];
                // Updating replaces the process list without muting regular playback.
                ensure!(
                    unsafe {
                        agent_listen_process_tap_update(
                            self.ptr,
                            ids.as_ptr(),
                            ids.len(),
                            err.as_mut_ptr(),
                            err.len(),
                        )
                    },
                    "Tap update failed"
                );
                self.ids = ids;
            }
        }
        let mut dropped = 0;
        let n = unsafe {
            agent_listen_process_tap_read(
                self.ptr,
                self.scratch.as_mut_ptr(),
                self.scratch.len(),
                &mut dropped,
            )
        };
        ensure!(dropped == 0, "Tap overrun");
        if self.float {
            out.extend(
                self.scratch[..n]
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .map(|b| (f32::from_le_bytes(*b) * 32767.) as i16),
            );
        } else {
            out.extend(
                self.scratch[..n]
                    .as_chunks::<2>()
                    .0
                    .iter()
                    .map(|b| i16::from_le_bytes(*b)),
            );
        }
        Ok(())
    }
}
impl Drop for Tap {
    fn drop(&mut self) {
        unsafe { agent_listen_process_tap_destroy(self.ptr) }
    }
}
