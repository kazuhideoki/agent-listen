//! Storage-only Opus. All processing receives WAV, independent of the current setting.
//! libopus is statically linked; playback does not depend on WebKit's Ogg support.
use hound::{SampleFormat, WavReader, WavSpec, WavWriter};
use ogg::{PacketReader, PacketWriteEndInfo, PacketWriter};
use opusic_c::{Application, Bitrate, Channels, Decoder, Encoder, SampleRate};
use std::{
    fmt, fs,
    io::{self, Cursor, Read},
    path::Path,
};

const MAX_FILE_BYTES: u64 = 64 * 1024 * 1024;
const MAX_SAMPLES: usize = 48_000 * 600 * 2;

#[derive(Debug)]
pub enum Error {
    Io(io::Error),
    Wav(hound::Error),
    Opus(opusic_c::ErrorCode),
    Ogg(ogg::OggReadError),
    Format,
}
impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(e) => write!(f, "Audio storage: {e}"),
            Self::Wav(e) => write!(f, "Audio WAV: {e}"),
            Self::Opus(e) => write!(f, "Audio Opus: {e:?}"),
            Self::Ogg(e) => write!(f, "Audio container: {e}"),
            Self::Format => f.write_str("Invalid or unsupported stored audio"),
        }
    }
}
impl std::error::Error for Error {}
impl From<io::Error> for Error {
    fn from(e: io::Error) -> Self {
        Self::Io(e)
    }
}
impl From<hound::Error> for Error {
    fn from(e: hound::Error) -> Self {
        Self::Wav(e)
    }
}
impl From<opusic_c::ErrorCode> for Error {
    fn from(e: opusic_c::ErrorCode) -> Self {
        Self::Opus(e)
    }
}
impl From<ogg::OggReadError> for Error {
    fn from(e: ogg::OggReadError) -> Self {
        Self::Ogg(e)
    }
}

fn channels(count: u16) -> Result<Channels, Error> {
    match count {
        1 => Ok(Channels::Mono),
        2 => Ok(Channels::Stereo),
        _ => Err(Error::Format),
    }
}
fn sample_rate(rate: u32) -> Result<SampleRate, Error> {
    match rate {
        8000 => Ok(SampleRate::Hz8000),
        12000 => Ok(SampleRate::Hz12000),
        16000 => Ok(SampleRate::Hz16000),
        24000 => Ok(SampleRate::Hz24000),
        48000 => Ok(SampleRate::Hz48000),
        _ => Err(Error::Format),
    }
}
fn supported_rate(rate: u32) -> bool {
    matches!(rate, 8000 | 12000 | 16000 | 24000 | 48000)
}

pub fn encode(wav: &[u8]) -> Result<Vec<u8>, Error> {
    let mut reader = WavReader::new(Cursor::new(wav))?;
    let spec = reader.spec();
    if !supported_rate(spec.sample_rate)
        || spec.bits_per_sample != 16
        || spec.sample_format != SampleFormat::Int
        || reader.len() as usize > MAX_SAMPLES
    {
        return Err(Error::Format);
    }
    let mut encoder = Encoder::new(
        channels(spec.channels)?,
        sample_rate(spec.sample_rate)?,
        Application::Audio,
    )?;
    encoder.set_bitrate(Bitrate::Value(24_000))?;
    encoder.set_vbr(true)?;
    encoder.set_vbr_constraint(false)?;
    encoder.set_complexity(10)?;
    encoder.set_lsb_depth(16)?;
    let skip = usize::try_from(encoder.get_look_ahead()?).map_err(|_| Error::Format)?;
    let scale = 48_000 / spec.sample_rate;
    let pre_skip = u16::try_from(skip * scale as usize).map_err(|_| Error::Format)?;
    let samples = reader.samples::<i16>().collect::<Result<Vec<_>, _>>()?;
    if samples.is_empty() || samples.len() % usize::from(spec.channels) != 0 {
        return Err(Error::Format);
    }
    let frames = samples.len() / usize::from(spec.channels);
    let mut head = b"OpusHead".to_vec();
    head.extend([1, spec.channels as u8]);
    head.extend(pre_skip.to_le_bytes());
    head.extend(spec.sample_rate.to_le_bytes());
    head.extend([0, 0, 0]); // output gain 0, mapping family 0
    let mut writer = PacketWriter::new(Vec::new());
    writer.write_packet(head, 1, PacketWriteEndInfo::EndPage, 0)?;
    let mut tags = b"OpusTags".to_vec();
    tags.extend(12_u32.to_le_bytes());
    tags.extend(b"agent-listen");
    tags.extend(0_u32.to_le_bytes());
    writer.write_packet(tags, 1, PacketWriteEndInfo::EndPage, 0)?;
    let frame_size = spec.sample_rate as usize / 50;
    let packets = (frames + skip).div_ceil(frame_size);
    let mut frame = vec![0_u16; frame_size * usize::from(spec.channels)];
    for index in 0..packets {
        frame.fill(0);
        let start = index * frame.len();
        if start < samples.len() {
            let count = frame.len().min(samples.len() - start);
            for (out, input) in frame[..count]
                .iter_mut()
                .zip(&samples[start..start + count])
            {
                *out = *input as u16;
            }
        }
        let mut packet = vec![0_u8; 4000];
        let length = encoder.encode_to_slice(&frame, &mut packet)?;
        packet.truncate(length);
        let last = index + 1 == packets;
        let granule = if last {
            frames + skip
        } else {
            (index + 1) * frame_size
        } as u64
            * u64::from(scale);
        writer.write_packet(
            packet,
            1,
            if last {
                PacketWriteEndInfo::EndStream
            } else {
                PacketWriteEndInfo::NormalPacket
            },
            granule,
        )?;
    }
    Ok(writer.into_inner())
}

/// Decode only our supported Opus layout, compensating both lookahead and end padding.
/// WAV bytes are preserved exactly, including their existing headers and hashes.
pub fn decode(bytes: &[u8]) -> Result<Vec<u8>, Error> {
    if !bytes.starts_with(b"OggS") {
        return Ok(bytes.to_vec());
    }
    if bytes.len() as u64 > MAX_FILE_BYTES {
        return Err(Error::Format);
    }
    let mut reader = PacketReader::new(Cursor::new(bytes));
    let head = reader.read_packet()?.ok_or(Error::Format)?;
    if head.data.len() != 19
        || &head.data[..8] != b"OpusHead"
        || head.data[8] != 1
        || head.data[16..19] != [0, 0, 0]
        || !head.first_in_stream()
    {
        return Err(Error::Format);
    }
    let serial = head.stream_serial();
    let count = u16::from(head.data[9]);
    let rate = u32::from_le_bytes(head.data[12..16].try_into().map_err(|_| Error::Format)?);
    if !supported_rate(rate) {
        return Err(Error::Format);
    }
    let scale = u64::from(48_000 / rate);
    let pre_skip = u64::from(u16::from_le_bytes([head.data[10], head.data[11]]));
    if pre_skip > 3840 || pre_skip % scale != 0 {
        return Err(Error::Format);
    }
    let tags = reader.read_packet()?.ok_or(Error::Format)?;
    if !tags.data.starts_with(b"OpusTags") || tags.stream_serial() != serial {
        return Err(Error::Format);
    }
    let mut decoder = Decoder::new(channels(count)?, sample_rate(rate)?)?;
    let mut samples = Vec::new();
    let mut frame = vec![0_u16; rate as usize * 120 / 1000 * usize::from(count)];
    let mut end = None;
    while let Some(packet) = reader.read_packet()? {
        if end.is_some() || packet.stream_serial() != serial || packet.data.len() > 8000 {
            return Err(Error::Format);
        }
        let n = decoder.decode_to_slice(&packet.data, &mut frame, false)? * usize::from(count);
        if samples.len() + n > MAX_SAMPLES {
            return Err(Error::Format);
        }
        samples.extend(frame[..n].iter().map(|v| *v as i16));
        if packet.last_in_stream() {
            end = Some(packet.absgp_page());
        }
    }
    let end = end.ok_or(Error::Format)?;
    if end < pre_skip || end % scale != 0 {
        return Err(Error::Format);
    }
    let start = pre_skip as usize / scale as usize * usize::from(count);
    let end = interleaved_sample_index(end / scale, count)?;
    if start >= end || end > samples.len() {
        return Err(Error::Format);
    }
    let mut output = Cursor::new(Vec::new());
    let mut wav = WavWriter::new(
        &mut output,
        WavSpec {
            channels: count,
            sample_rate: rate,
            bits_per_sample: 16,
            sample_format: SampleFormat::Int,
        },
    )?;
    for sample in &samples[start..end] {
        wav.write_sample(*sample)?;
    }
    wav.finalize()?;
    Ok(output.into_inner())
}

fn interleaved_sample_index(frames: u64, channels: u16) -> Result<usize, Error> {
    usize::try_from(frames)
        .ok()
        .and_then(|n| n.checked_mul(usize::from(channels)))
        .ok_or(Error::Format)
}

pub fn read(path: &Path) -> Result<Vec<u8>, Error> {
    let mut bytes = Vec::new();
    fs::File::open(path)?
        .take(MAX_FILE_BYTES + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() as u64 > MAX_FILE_BYTES {
        return Err(Error::Format);
    }
    decode(&bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn checks_interleaved_end_position() {
        assert_eq!(interleaved_sample_index(48000, 2).unwrap(), 96000);
        assert!(interleaved_sample_index(u64::MAX, 2).is_err());
    }

    fn wav(rate: u32, count: u16, frames: usize) -> Vec<u8> {
        let mut out = Cursor::new(Vec::new());
        let mut w = WavWriter::new(
            &mut out,
            WavSpec {
                channels: count,
                sample_rate: rate,
                bits_per_sample: 16,
                sample_format: SampleFormat::Int,
            },
        )
        .unwrap();
        for i in 0..frames * usize::from(count) {
            w.write_sample(((i as f64 * 0.07).sin() * 10000.) as i16)
                .unwrap();
        }
        w.finalize().unwrap();
        out.into_inner()
    }
    #[test]
    fn preserves_length_rate_channels_and_canonical_processing_bytes() {
        for rate in [16000, 24000, 48000] {
            for count in [1, 2] {
                for n in [1, 721, rate as usize] {
                    let original = wav(rate, count, n);
                    let opus = encode(&original).unwrap();
                    let decoded = decode(&opus).unwrap();
                    let reader = WavReader::new(Cursor::new(&decoded)).unwrap();
                    assert_eq!(reader.duration(), n as u32);
                    assert_eq!(reader.spec().sample_rate, rate);
                    assert_eq!(reader.spec().channels, count);
                    assert_eq!(decode(&decoded).unwrap(), decoded);
                    assert_eq!(decode(&original).unwrap(), original);
                }
            }
        }
    }
    #[test]
    fn compresses_speech_band_audio_and_rejects_damage_or_truncation() {
        let original = wav(24000, 1, 24000 * 3);
        let mut encoded = encode(&original).unwrap();
        assert!(encoded.len() < original.len() / 8);
        assert!(decode(&encoded[..encoded.len() - 1]).is_err());
        encoded[50] ^= 1;
        assert!(decode(&encoded).is_err());
    }
}
