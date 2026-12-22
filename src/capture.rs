use crate::{
    audio,
    config::{Config, Layout},
    store,
    tap::{self, Tap},
    time::now,
};
use anyhow::{Context, Result, ensure};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use std::{
    collections::BTreeMap,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

struct Mic {
    _stream: cpal::Stream,
    rx: mpsc::Receiver<Vec<i16>>,
    failed: Arc<AtomicBool>,
    rate: u32,
    device: u32,
    poll: Instant,
}
impl Mic {
    fn new() -> Result<Self> {
        let device = unsafe { tap::agent_listen_default_input_device() };
        let input = cpal::default_host()
            .default_input_device()
            .context("No default microphone")?;
        let config = input.default_input_config()?;
        let rate = config.sample_rate().0;
        let channels = config.channels() as usize;
        ensure!(
            (8_000..=192_000).contains(&rate) && channels > 0,
            "Unsupported microphone format"
        );
        let (tx, rx) = mpsc::sync_channel(256);
        let failed = Arc::new(AtomicBool::new(false));
        let error = failed.clone();
        let on_error = move |_: cpal::StreamError| error.store(true, Ordering::Release);
        let full = failed.clone();
        let send = move |buf: Vec<i16>| {
            if tx.try_send(buf).is_err() {
                full.store(true, Ordering::Release)
            }
        };
        let stream = match config.sample_format() {
            cpal::SampleFormat::F32 => input.build_input_stream(
                &config.into(),
                move |data: &[f32], _| {
                    send(
                        data.chunks_exact(channels)
                            .map(|f| (f.iter().sum::<f32>() * 32767. / channels as f32) as i16)
                            .collect(),
                    )
                },
                on_error,
                None,
            )?,
            cpal::SampleFormat::I16 => input.build_input_stream(
                &config.into(),
                move |data: &[i16], _| {
                    send(
                        data.chunks_exact(channels)
                            .map(|f| {
                                (f.iter().map(|v| *v as i32).sum::<i32>() / channels as i32) as i16
                            })
                            .collect(),
                    )
                },
                on_error,
                None,
            )?,
            _ => anyhow::bail!("Unsupported microphone format"),
        };
        stream.play()?;
        Ok(Self {
            _stream: stream,
            rx,
            failed,
            rate,
            device,
            poll: Instant::now(),
        })
    }
    fn read(&mut self, out: &mut Vec<i16>) -> Result<()> {
        if self.poll.elapsed() > Duration::from_secs(1) {
            ensure!(
                self.device == unsafe { tap::agent_listen_default_input_device() },
                "Default microphone changed"
            );
            self.poll = Instant::now();
        }
        ensure!(
            !self.failed.load(Ordering::Acquire),
            "Microphone interruption"
        );
        for data in self.rx.try_iter() {
            out.extend(data)
        }
        Ok(())
    }
}

enum Input {
    Mic(Mic),
    App(Tap),
}
type States = Arc<Mutex<BTreeMap<String, String>>>;
struct Worker {
    name: String,
    layout: Layout,
    transcribe: bool,
    states: States,
    stop: Arc<AtomicBool>,
}

impl Worker {
    fn state(&self, s: &str) {
        self.states
            .lock()
            .unwrap()
            .insert(self.name.clone(), s.to_owned());
    }
    fn stopping(&self) -> bool {
        self.stop.load(Ordering::Acquire)
    }
    fn run(self) {
        while !self.stopping() {
            self.state("starting");
            if let Err(e) = self.session() {
                self.state(&e.to_string());
                for _ in 0..20 {
                    if self.stopping() {
                        return;
                    }
                    thread::sleep(Duration::from_millis(100));
                }
            }
        }
    }
    fn session(&self) -> Result<()> {
        let mut input = if self.name == "microphone" {
            Input::Mic(Mic::new()?)
        } else {
            Input::App(Tap::start(
                self.name
                    .strip_prefix("application:")
                    .context("Invalid source")?,
            )?)
        };
        let rate = match &input {
            Input::Mic(m) => m.rate,
            Input::App(t) => t.rate,
        };
        let chunk_len = rate as usize * 15;
        let mut samples = Vec::with_capacity(chunk_len + rate as usize);
        let mut start = None;
        let mut received = Instant::now();
        loop {
            let n = samples.len();
            let read = match &mut input {
                Input::Mic(m) => m.read(&mut samples),
                Input::App(a) => a.read(&mut samples),
            };
            let timeout = received.elapsed() > Duration::from_secs(5);
            if n < samples.len() && !timeout {
                received = Instant::now();
                let observed = now() - (samples.len() as i64 * 1000 / rate as i64);
                if start.is_none() {
                    start = Some(observed);
                    self.state("recording")
                }
                if start.is_some_and(|s: i64| s.abs_diff(observed) > 1000) {
                    samples.truncate(n);
                    self.commit(start, &samples, rate)?;
                    anyhow::bail!("Clock discontinuity")
                }
            }
            if read.is_err() || timeout || self.stopping() {
                if timeout {
                    samples.truncate(n)
                }
                drop(input);
                self.commit(start, &samples, rate)?;
                read?;
                ensure!(!timeout, "Audio stream stalled");
                return Ok(());
            }
            if samples.len() >= chunk_len {
                self.commit(start, &samples[..chunk_len], rate)?;
                samples.drain(..chunk_len);
                start = start.map(|s| s + 15000);
            }
            thread::sleep(Duration::from_millis(25));
        }
    }
    fn commit(&self, start: Option<i64>, data: &[i16], rate: u32) -> Result<()> {
        if let Some(start) = start
            && !data.is_empty()
        {
            let indexed = store::record(
                &self.layout,
                &self.name,
                start,
                &audio::resample(data, rate),
                self.transcribe,
            )?;
            self.state(if indexed {
                "recording"
            } else {
                "recording_without_draft_index"
            });
        }
        Ok(())
    }
}

#[derive(Default)]
pub struct Capture {
    stop: Arc<AtomicBool>,
    states: States,
    workers: Vec<thread::JoinHandle<()>>,
}
impl Capture {
    pub fn start(&mut self, l: &Layout, cfg: &Config) {
        self.stop();
        self.stop = Arc::new(AtomicBool::new(false));
        for name in &cfg.sources {
            let w = Worker {
                name: name.clone(),
                layout: l.clone(),
                transcribe: cfg.transcription,
                states: self.states.clone(),
                stop: self.stop.clone(),
            };
            w.state("starting");
            self.workers.push(thread::spawn(move || w.run()));
        }
    }
    pub fn stop(&mut self) {
        self.stop.store(true, Ordering::Release);
        for w in self.workers.drain(..) {
            let _ = w.join();
        }
        self.states.lock().unwrap().clear();
    }
    pub fn states(&self) -> BTreeMap<String, String> {
        self.states.lock().unwrap().clone()
    }
}
impl Drop for Capture {
    fn drop(&mut self) {
        self.stop()
    }
}
