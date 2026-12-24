use crate::codec;
use anyhow::{Result, bail, ensure};
use hound::{SampleFormat, WavReader, WavSpec, WavWriter};
use std::io::Cursor;
use std::path::Path;

pub const RATE: u32 = 16_000;
pub const PER_MS: usize = 16;
pub fn wav(samples: &[i16]) -> Result<Vec<u8>> {
    let mut out = Vec::with_capacity(samples.len() * 2 + 44);
    let mut w = WavWriter::new(
        Cursor::new(&mut out),
        WavSpec {
            channels: 1,
            sample_rate: RATE,
            bits_per_sample: 16,
            sample_format: SampleFormat::Int,
        },
    )?;
    let mut buffer = w.get_i16_writer(samples.len() as u32);
    for &s in samples {
        buffer.write_sample(s)
    }
    buffer.flush()?;
    w.finalize()?;
    Ok(out)
}
pub fn encode(samples: &[i16]) -> Result<Vec<u8>> {
    Ok(codec::encode(&wav(samples)?)?)
}
pub fn load(path: &Path) -> Result<Vec<i16>> {
    ensure!(!path.is_symlink() && path.is_file(), "Missing audio");
    pcm(&codec::read(path)?)
}
pub fn pcm(bytes: &[u8]) -> Result<Vec<i16>> {
    let mut r = WavReader::new(Cursor::new(bytes))?;
    let spec = r.spec();
    ensure!(
        (8_000..=192_000).contains(&spec.sample_rate) && (1..=16).contains(&spec.channels),
        "Invalid recording format"
    );
    let raw = match (spec.sample_format, spec.bits_per_sample) {
        (SampleFormat::Int, 16) => r.samples::<i16>().collect::<Result<Vec<_>, _>>()?,
        (SampleFormat::Int, 24 | 32) => r
            .samples::<i32>()
            .map(|s| s.map(|x| (x >> (spec.bits_per_sample - 16)) as i16))
            .collect::<Result<Vec<_>, _>>()?,
        (SampleFormat::Float, 32) => r
            .samples::<f32>()
            .map(|s| s.map(|x| (x * 32767.0) as i16))
            .collect::<Result<Vec<_>, _>>()?,
        _ => bail!("Unsupported sample format"),
    };
    let mono = if spec.channels == 1 {
        raw
    } else {
        raw.chunks_exact(spec.channels as usize)
            .map(|frame| {
                (frame.iter().map(|&x| x as i32).sum::<i32>() / spec.channels as i32) as i16
            })
            .collect()
    };
    Ok(resample(&mono, spec.sample_rate))
}

// Area averaging preserves chunk duration, including non-integral device ratios.
pub fn resample(input: &[i16], rate: u32) -> Vec<i16> {
    if rate == RATE {
        return input.to_vec();
    }
    let count = input.len() * RATE as usize / rate as usize;
    let mut out = Vec::with_capacity(count);
    for i in 0..count {
        let a = i * rate as usize / RATE as usize;
        let b = ((i + 1) * rate as usize / RATE as usize).max(a + 1);
        let frame = &input[a..b];
        out.push((frame.iter().map(|&s| s as i32).sum::<i32>() / frame.len() as i32) as i16);
    }
    out
}

// Pitch-preserving overlap-add for listening overviews. Verification always uses 1x.
pub fn speed(input: Vec<i16>, speed: f64) -> Result<Vec<i16>> {
    if speed == 1. {
        return Ok(input);
    }
    ensure!(speed == 1.25 || speed == 1.5, "Use speed 1, 1.25 or 1.5");
    let hop = 320usize;
    let n = (input.len() as f64 / speed) as usize;
    let mut out = vec![0i16; n];
    for i in (0..n).step_by(hop) {
        let wanted = (i as f64 * speed) as usize;
        let len = hop.min(n - i);
        let offset = if i == 0 {
            0
        } else {
            (wanted.saturating_sub(80)..=(wanted + 80).min(input.len() - len))
                .step_by(2)
                .min_by_key(|&j| {
                    (0..len)
                        .step_by(4)
                        .map(|k| (out[i + k] as i64 - input[j + k] as i64).pow(2))
                        .sum::<i64>()
                })
                .unwrap_or(wanted)
        };
        for k in 0..(hop * 2).min(n - i).min(input.len() - offset) {
            let x = input[offset + k] as i32;
            out[i + k] = if k < hop && i != 0 {
                ((out[i + k] as i32 * (hop - k) as i32 + x * k as i32) / hop as i32) as i16
            } else {
                x as i16
            };
        }
    }
    Ok(out)
}

const ACTIVITY_RMS: i64 = 90;
fn above(block: &[i16], rms: i64) -> bool {
    block.iter().map(|&x| (x as i64).pow(2)).sum::<i64>() > block.len() as i64 * rms * rms
}

// Discard one faint secondary block only when a sustained signal on a
// different track exceeds its upper RMS bound by at least 20 dB.
#[derive(Debug, PartialEq, Eq)]
pub enum Signal {
    Quiet,
    FaintTransient,
    Active,
    Sustained,
}
pub fn reference_signal(samples: &[i16]) -> Signal {
    let mut active = 0;
    let mut strong = 0;
    let mut faint = true;
    for block in samples.chunks(100 * PER_MS) {
        if above(block, ACTIVITY_RMS) {
            active += 1;
            faint &= !above(block, 2 * ACTIVITY_RMS);
            if above(block, 20 * ACTIVITY_RMS) {
                strong += block.len();
            }
        }
    }
    match active {
        0 => Signal::Quiet,
        1 if faint => Signal::FaintTransient,
        _ if strong >= 1000 * PER_MS => Signal::Sustained,
        _ => Signal::Active,
    }
}

pub fn activity(samples: &[i16]) -> Vec<(i64, i64)> {
    let mut spans: Vec<(i64, i64)> = vec![];
    for (i, block) in samples.chunks(1600).enumerate() {
        if above(block, ACTIVITY_RMS) {
            let start = i as i64 * 100;
            let end = start + (block.len() / PER_MS) as i64;
            if let Some(last) = spans.last_mut()
                && start - last.1 <= 500
            {
                last.1 = end
            } else {
                spans.push((start, end))
            }
        }
    }
    spans
}
