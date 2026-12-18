//! Decoding (symphonia) and resampling (rubato).

use crate::protocol::{EResult, EngineError, ErrorCode, err};
use std::fs::File;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

use symphonia::core::codecs::audio::AudioDecoderOptions;
use symphonia::core::errors::Error as SymError;
use symphonia::core::formats::probe::Hint;
use symphonia::core::formats::{FormatOptions, TrackType};
use symphonia::core::io::MediaSourceStream;
use symphonia::core::meta::{MetadataOptions, StandardTag};

/// Sample rate used for analysis.
pub const ANALYSIS_RATE: u32 = 22050;
/// Default maximum track length when the caller omits `max_seconds` (30 minutes).
pub const DEFAULT_MAX_SECONDS: f64 = 30.0 * 60.0;
/// Hard ceiling for `max_seconds` (120 minutes).
pub const MAX_SECONDS: f64 = 120.0 * 60.0;
/// Accepted sample rates (others are rejected as unsupported).
pub const MIN_RATE: u32 = 8000;
pub const MAX_RATE: u32 = 384_000;

fn check_rate(rate: u32) -> EResult<()> {
    if (MIN_RATE..=MAX_RATE).contains(&rate) {
        Ok(())
    } else {
        err(ErrorCode::UnsupportedFormat, format!("unsupported sample rate {rate} Hz"))
    }
}

/// Replace NaN/Inf by silence and clamp to −1…1.
pub fn sanitize(s: &mut [f32]) {
    for v in s.iter_mut() {
        *v = if v.is_finite() { v.clamp(-1.0, 1.0) } else { 0.0 };
    }
}

/// File extensions announced in `hello`.
pub const FORMATS: &[&str] = &["wav", "flac", "mp3", "ogg", "oga", "m4a", "mp4", "aac"];

/// Decoded audio at its original rate, at most two channels, interleaved.
#[derive(Clone, Debug)]
pub struct Decoded {
    pub samples: Vec<f32>,
    pub channels: usize,
    pub sample_rate: u32,
    pub title: Option<String>,
    /// The file's genre tag (ID3 `TCON`, Vorbis `GENRE`, MP4 `©gen`/`gnre`, RIFF `IGNR`, …),
    /// trimmed, control characters dropped, at most [`MAX_GENRE_CHARS`] characters.
    pub genre: Option<String>,
}

/// The longest genre text a `load` reply carries.
pub const MAX_GENRE_CHARS: usize = 80;

/// A tag value fit for a reply: control characters removed, whitespace trimmed, at most
/// `max` characters; `None` when nothing is left.
pub fn clean_tag(raw: &str, max: usize) -> Option<String> {
    // streamed: a huge crafted tag never gets copied, only its first `max` characters
    let taken: String = raw
        .chars()
        .filter(|c| !c.is_control())
        .skip_while(|c| c.is_whitespace())
        .take(max)
        .collect();
    let trimmed = taken.trim_end();
    if trimmed.is_empty() {
        return None;
    }
    Some(trimmed.to_string())
}

impl Decoded {
    pub fn frames(&self) -> usize {
        self.samples.len() / self.channels.max(1)
    }
    pub fn duration(&self) -> f64 {
        self.frames() as f64 / self.sample_rate.max(1) as f64
    }
}

fn map_sym_error(e: SymError) -> EngineError {
    match e {
        SymError::IoError(io) => EngineError::new(ErrorCode::Io, format!("read error: {io}")),
        SymError::Unsupported(what) => {
            EngineError::new(ErrorCode::UnsupportedFormat, format!("unsupported: {what}"))
        }
        other => EngineError::new(ErrorCode::UnsupportedFormat, format!("cannot decode: {other}")),
    }
}

/// Open `path` for reading only when it is a regular file. `O_NONBLOCK` keeps
/// a FIFO from blocking the job thread in open(2), where `cancel` cannot reach
/// it; fstat then refuses a FIFO, device, socket or directory, so the decoder
/// never waits on, or reads endlessly from, something that is not a file.
/// Symlinks to regular files are fine (a library may link its audio).
pub fn open_regular(path: &Path) -> EResult<File> {
    open_regular_flags(path, false)
}

/// [`open_regular`] that also refuses a symlink as the last path element
/// (`O_NOFOLLOW`), for files the engine finds by itself in a song folder.
pub fn open_regular_nofollow(path: &Path) -> EResult<File> {
    open_regular_flags(path, true)
}

fn open_regular_flags(path: &Path, nofollow: bool) -> EResult<File> {
    let cant = |what: String| EngineError::new(ErrorCode::Io, format!("cannot open {}: {what}", path.display()));
    let mut opts = std::fs::OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        let extra = if nofollow { libc::O_NOFOLLOW } else { 0 };
        opts.custom_flags(libc::O_NONBLOCK | libc::O_CLOEXEC | extra);
    }
    #[cfg(not(unix))]
    {
        if nofollow && std::fs::symlink_metadata(path).map(|m| m.file_type().is_symlink()).unwrap_or(false) {
            return Err(cant("is a symbolic link".into()));
        }
    }
    let file = opts.open(path).map_err(|e| cant(e.to_string()))?;
    let meta = file.metadata().map_err(|e| cant(e.to_string()))?;
    if meta.is_dir() {
        return Err(cant("is a directory".into()));
    }
    if !meta.is_file() {
        return Err(cant("not a regular file".into()));
    }
    Ok(file)
}

/// Decode a whole file using [`DEFAULT_MAX_SECONDS`] (30 minutes).
#[cfg(test)]
pub fn decode_file(
    path: &Path,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<Decoded> {
    decode_file_with_limit(path, DEFAULT_MAX_SECONDS, cancel, progress)
}

/// Decode a whole file up to `max_seconds` (clamped to [`MAX_SECONDS`]).
/// `progress(fraction)` is called now and then; `cancel` is checked between packets.
pub fn decode_file_with_limit(
    path: &Path,
    max_seconds: f64,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<Decoded> {
    decode_opened(open_regular(path)?, path, max_seconds, cancel, progress)
}

/// [`decode_file_with_limit`] that refuses a symlink (see [`open_regular_nofollow`]).
pub fn decode_file_nofollow(
    path: &Path,
    max_seconds: f64,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<Decoded> {
    decode_opened(open_regular_nofollow(path)?, path, max_seconds, cancel, progress)
}

fn decode_opened(
    file: File,
    path: &Path,
    max_seconds: f64,
    cancel: &AtomicBool,
    progress: &mut dyn FnMut(f64),
) -> EResult<Decoded> {
    let limit = max_seconds.clamp(60.0, MAX_SECONDS);
    let limit_min = (limit / 60.0).round() as u32;
    let mss = MediaSourceStream::new(Box::new(file), Default::default());
    let mut hint = Hint::new();
    if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
        hint.with_extension(&ext.to_ascii_lowercase());
    }
    let mut format = symphonia::default::get_probe()
        .probe(&hint, mss, FormatOptions::default(), MetadataOptions::default())
        .map_err(map_sym_error)?;

    let track = format
        .default_track(TrackType::Audio)
        .ok_or_else(|| EngineError::new(ErrorCode::UnsupportedFormat, "no audio track"))?
        .clone();
    let params = track
        .codec_params
        .as_ref()
        .and_then(|p| p.audio())
        .ok_or_else(|| EngineError::new(ErrorCode::UnsupportedFormat, "unknown audio codec"))?
        .clone();
    let mut decoder = symphonia::default::get_codecs()
        .make_audio_decoder(&params, &AudioDecoderOptions::default())
        .map_err(map_sym_error)?;

    let mut rate = params.sample_rate.unwrap_or(0);
    if rate != 0 {
        check_rate(rate)?;
    }
    let total_frames = track.num_frames;
    if let (Some(n), true) = (total_frames, rate > 0)
        && n as f64 / rate as f64 > limit
    {
        return err(ErrorCode::TooLong, format!("track is longer than {limit_min} minutes"));
    }

    let (title, genre) = {
        let mut t = None;
        let mut g = None;
        if let Some(rev) = format.metadata().current() {
            for tag in &rev.media.tags {
                match &tag.std {
                    Some(StandardTag::TrackTitle(s)) => t = Some(s.to_string()),
                    // the first genre wins (ID3 may list several)
                    Some(StandardTag::Genre(s)) if g.is_none() => g = clean_tag(s, MAX_GENRE_CHARS),
                    _ => {}
                }
            }
        }
        (t.filter(|s| !s.trim().is_empty()), g)
    };

    let mut out: Vec<f32> = Vec::new();
    let mut channels_out = 0usize;
    let mut scratch: Vec<f32> = Vec::new();
    let mut frames_done: u64 = 0;
    let mut last_report = 0.0f64;
    let mut errors = 0usize;

    loop {
        if cancel.load(Ordering::Relaxed) {
            return err(ErrorCode::Cancelled, "cancelled");
        }
        let packet = match format.next_packet() {
            Ok(Some(p)) => p,
            Ok(None) => break,
            Err(SymError::IoError(e)) if e.kind() == std::io::ErrorKind::UnexpectedEof => break,
            Err(SymError::ResetRequired) => break,
            Err(e) => {
                if out.is_empty() {
                    return Err(map_sym_error(e));
                }
                break;
            }
        };
        if packet.track_id != track.id {
            continue;
        }
        let buf = match decoder.decode(&packet) {
            Ok(b) => b,
            Err(SymError::DecodeError(_)) => {
                errors += 1;
                if errors > 1000 {
                    return err(ErrorCode::UnsupportedFormat, "too many decode errors");
                }
                continue;
            }
            // A truncated last packet ends the stream.
            Err(SymError::IoError(e))
                if e.kind() == std::io::ErrorKind::UnexpectedEof && !out.is_empty() =>
            {
                break;
            }
            Err(e) => return Err(map_sym_error(e)),
        };
        let spec_rate = buf.spec().rate();
        let ch = buf.spec().channels().count().max(1);
        if rate == 0 {
            check_rate(spec_rate)?;
            rate = spec_rate;
        }
        if channels_out == 0 {
            channels_out = ch.min(2);
        }
        let frames = buf.frames();
        scratch.resize(buf.samples_interleaved(), 0.0);
        buf.copy_to_slice_interleaved(&mut scratch[..]);
        sanitize(&mut scratch);
        // Keep at most two channels: mono stays mono, else L/R mix-down.
        for f in 0..frames {
            let frame = &scratch[f * ch..(f + 1) * ch];
            match (ch, channels_out) {
                (1, 1) => out.push(frame[0]),
                (1, 2) => {
                    out.push(frame[0]);
                    out.push(frame[0]);
                }
                (_, 1) => out.push(frame.iter().sum::<f32>() / ch as f32),
                (2, 2) => {
                    out.push(frame[0]);
                    out.push(frame[1]);
                }
                _ => {
                    // Surround: average the even channels to the left and
                    // the odd ones to the right (no clipping, balanced).
                    let (mut l, mut r) = (0.0f32, 0.0f32);
                    for (i, s) in frame.iter().enumerate() {
                        if i % 2 == 0 {
                            l += s;
                        } else {
                            r += s;
                        }
                    }
                    out.push(l / ch.div_ceil(2) as f32);
                    out.push(r / (ch / 2) as f32);
                }
            }
        }
        frames_done += frames as u64;
        if rate > 0 && frames_done as f64 / rate as f64 > limit {
            return err(ErrorCode::TooLong, format!("track is longer than {limit_min} minutes"));
        }
        if let Some(n) = total_frames
            && n > 0
        {
            let f = (frames_done as f64 / n as f64).min(1.0);
            if f - last_report >= 0.02 {
                last_report = f;
                progress(f);
            }
        }
    }
    if out.is_empty() || rate == 0 || channels_out == 0 {
        return err(ErrorCode::UnsupportedFormat, "no audio samples decoded");
    }
    progress(1.0);
    Ok(Decoded { samples: out, channels: channels_out, sample_rate: rate, title, genre })
}

/// Mix interleaved audio down to mono.
pub fn to_mono(samples: &[f32], channels: usize) -> Vec<f32> {
    if channels <= 1 {
        return samples.to_vec();
    }
    samples
        .chunks_exact(channels)
        .map(|f| f.iter().sum::<f32>() / channels as f32)
        .collect()
}

/// Resample interleaved audio with rubato's FFT resampler.
pub fn resample(samples: &[f32], channels: usize, from: u32, to: u32) -> EResult<Vec<f32>> {
    use rubato::audioadapter_buffers::direct::InterleavedSlice;
    use rubato::{Fft, FixedSync, Resampler};
    if from == to || samples.is_empty() {
        return Ok(samples.to_vec());
    }
    let frames = samples.len() / channels;
    let mut rs = Fft::<f32>::new(from as usize, to as usize, 1024, channels, FixedSync::Both)
        .map_err(|e| EngineError::new(ErrorCode::Internal, format!("resampler: {e}")))?;
    let input = InterleavedSlice::new(&samples[..frames * channels], channels, frames)
        .map_err(|e| EngineError::new(ErrorCode::Internal, format!("resampler input: {e}")))?;
    let out = rs
        .process_all(&input, frames, None)
        .map_err(|e| EngineError::new(ErrorCode::Internal, format!("resampling failed: {e}")))?;
    Ok(out.take_data())
}

/// Mono signal at [`ANALYSIS_RATE`].
pub fn analysis_signal(d: &Decoded) -> EResult<Vec<f32>> {
    let mono = to_mono(&d.samples, d.channels);
    resample(&mono, 1, d.sample_rate, ANALYSIS_RATE)
}

#[cfg(test)]
pub mod tests {
    use super::*;

    /// Write a 16-bit PCM WAV file.
    pub fn write_wav(path: &Path, samples: &[f32], channels: u16, rate: u32) {
        let data_len = (samples.len() * 2) as u32;
        let mut b: Vec<u8> = Vec::with_capacity(44 + data_len as usize);
        b.extend_from_slice(b"RIFF");
        b.extend_from_slice(&(36 + data_len).to_le_bytes());
        b.extend_from_slice(b"WAVEfmt ");
        b.extend_from_slice(&16u32.to_le_bytes());
        b.extend_from_slice(&1u16.to_le_bytes());
        b.extend_from_slice(&channels.to_le_bytes());
        b.extend_from_slice(&rate.to_le_bytes());
        b.extend_from_slice(&(rate * channels as u32 * 2).to_le_bytes());
        b.extend_from_slice(&(channels * 2).to_le_bytes());
        b.extend_from_slice(&16u16.to_le_bytes());
        b.extend_from_slice(b"data");
        b.extend_from_slice(&data_len.to_le_bytes());
        for s in samples {
            let v = (s.clamp(-1.0, 1.0) * 32767.0).round() as i16;
            b.extend_from_slice(&v.to_le_bytes());
        }
        std::fs::write(path, b).unwrap();
    }

    /// 16-bit mono PCM WAV behind an ID3v2.3 tag with the given text frames, e.g.
    /// `(*b"TCON", "Hard Rock")` (symphonia reads a leading ID3v2 tag for every format; it does
    /// not hand on a WAV's own `LIST`/`INFO` chunk).
    pub fn write_wav_tagged(path: &Path, samples: &[f32], rate: u32, frames: &[([u8; 4], &str)]) {
        let mut body: Vec<u8> = Vec::new();
        for (id, text) in frames {
            let mut v = vec![0u8]; // ISO-8859-1 (ASCII texts only)
            v.extend_from_slice(text.as_bytes());
            body.extend_from_slice(id);
            body.extend_from_slice(&(v.len() as u32).to_be_bytes());
            body.extend_from_slice(&[0, 0]);
            body.extend_from_slice(&v);
        }
        let n = body.len() as u32;
        let syncsafe = [((n >> 21) & 0x7f) as u8, ((n >> 14) & 0x7f) as u8, ((n >> 7) & 0x7f) as u8, (n & 0x7f) as u8];
        let mut b: Vec<u8> = b"ID3\x03\x00\x00".to_vec();
        b.extend_from_slice(&syncsafe);
        b.extend_from_slice(&body);
        let wav = path.with_extension("tmp-wav");
        write_wav(&wav, samples, 1, rate);
        b.extend_from_slice(&std::fs::read(&wav).unwrap());
        std::fs::remove_file(&wav).ok();
        std::fs::write(path, b).unwrap();
    }

    #[test]
    fn genre_tag_is_read_cleaned_and_capped() {
        let dir = temp_dir("genre");
        let tone: Vec<f32> = (0..22050).map(|i| (i as f32 * 0.05).sin() * 0.3).collect();
        let tagged = dir.join("tagged.wav");
        write_wav_tagged(&tagged, &tone, 22050, &[(*b"TIT2", "My Song"), (*b"TCON", "  Hard Rock ")]);
        let d = decode_file(&tagged, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert_eq!(d.title.as_deref(), Some("My Song"));
        assert_eq!(d.genre.as_deref(), Some("Hard Rock"));

        let long = "x".repeat(200);
        let capped = dir.join("long.wav");
        write_wav_tagged(&capped, &tone, 22050, &[(*b"TCON", &long)]);
        let d = decode_file(&capped, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert_eq!(d.genre.map(|g| g.chars().count()), Some(MAX_GENRE_CHARS));

        let plain = dir.join("plain.wav");
        write_wav(&plain, &tone, 1, 22050);
        let d = decode_file(&plain, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert_eq!(d.genre, None);
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn clean_tag_drops_control_characters_and_blank_values() {
        assert_eq!(clean_tag("\u{1b}[31mRock\n", 80).as_deref(), Some("[31mRock"));
        assert_eq!(clean_tag("  \t ", 80), None);
        assert_eq!(clean_tag("Singer / Songwriter", 6).as_deref(), Some("Singer"));
        assert_eq!(clean_tag("  \u{7}Folk  Rock \t", 80).as_deref(), Some("Folk  Rock"));
        assert_eq!(clean_tag(" Folk Rock", 5).as_deref(), Some("Folk"));
        assert_eq!(clean_tag("", 80), None);
        assert_eq!(clean_tag("Rock", 0), None);
        let huge = format!("   {}", "\u{1}é".repeat(1_000_000));
        assert_eq!(clean_tag(&huge, MAX_GENRE_CHARS).map(|t| t.chars().count()), Some(MAX_GENRE_CHARS));
    }

    pub fn temp_dir(name: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!(
            "mce-test-{}-{}-{name}",
            std::process::id(),
            std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
        ));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    /// WAV with arbitrary format tag / bits (3 = IEEE float 32).
    pub fn write_wav_raw(path: &Path, data: &[u8], channels: u16, rate: u32, fmt: u16, bits: u16) {
        let mut b: Vec<u8> = Vec::new();
        b.extend_from_slice(b"RIFF");
        b.extend_from_slice(&(36 + data.len() as u32).to_le_bytes());
        b.extend_from_slice(b"WAVEfmt ");
        b.extend_from_slice(&16u32.to_le_bytes());
        b.extend_from_slice(&fmt.to_le_bytes());
        b.extend_from_slice(&channels.to_le_bytes());
        b.extend_from_slice(&rate.to_le_bytes());
        b.extend_from_slice(&(rate * channels as u32 * bits as u32 / 8).to_le_bytes());
        b.extend_from_slice(&(channels * bits / 8).to_le_bytes());
        b.extend_from_slice(&bits.to_le_bytes());
        b.extend_from_slice(b"data");
        b.extend_from_slice(&(data.len() as u32).to_le_bytes());
        b.extend_from_slice(data);
        std::fs::write(path, b).unwrap();
    }

    #[test]
    fn non_finite_float_samples_are_sanitized() {
        let dir = temp_dir("nan");
        let p = dir.join("nan.wav");
        let mut v: Vec<f32> = (0..44100).map(|i| (i as f32 * 0.05).sin() * 0.5).collect();
        v[100] = f32::NAN;
        v[200] = f32::INFINITY;
        v[300] = 7.0;
        let data: Vec<u8> = v.iter().flat_map(|x| x.to_le_bytes()).collect();
        write_wav_raw(&p, &data, 1, 44100, 3, 32);
        let d = decode_file(&p, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert!(d.samples.iter().all(|s| s.is_finite() && s.abs() <= 1.0));
        assert_eq!(d.samples[100], 0.0);
        // Resampling (which panicked on NaN) now works.
        assert!(!analysis_signal(&d).unwrap().is_empty());
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn absurd_sample_rates_are_rejected_fast() {
        let dir = temp_dir("rates");
        for rate in [1u32, 10_000_000] {
            let p = dir.join(format!("r{rate}.wav"));
            write_wav_raw(&p, &vec![0u8; 20000], 1, rate, 1, 16);
            let t = std::time::Instant::now();
            let e = decode_file(&p, &AtomicBool::new(false), &mut |_| {}).unwrap_err();
            assert_eq!(e.code, ErrorCode::UnsupportedFormat, "rate {rate}");
            assert!(t.elapsed().as_secs() < 2);
        }
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn default_and_custom_duration_caps_are_exact() {
        let dir = temp_dir("cap30");
        let p = dir.join("long.wav");
        // 1800.5 s at 8 kHz mono exceeds the default 30-minute limit.
        write_wav(&p, &vec![0.0; (1800.5 * 8000.0) as usize], 1, 8000);
        let e = decode_file(&p, &AtomicBool::new(false), &mut |_| {}).unwrap_err();
        assert_eq!(e.code, ErrorCode::TooLong);
        // Custom 60 s limit rejects a 61 s track cleanly.
        let p2 = dir.join("61s.wav");
        write_wav(&p2, &vec![0.0; (61.0 * 8000.0) as usize], 1, 8000);
        let e2 = decode_file_with_limit(&p2, 60.0, &AtomicBool::new(false), &mut |_| {}).unwrap_err();
        assert_eq!(e2.code, ErrorCode::TooLong);
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn three_channel_downmix_is_balanced() {
        let dir = temp_dir("3ch");
        let p = dir.join("3ch.wav");
        write_wav(&p, &vec![0.9; 3 * 1000], 3, 8000);
        let d = decode_file(&p, &AtomicBool::new(false), &mut |_| {}).unwrap();
        assert_eq!(d.channels, 2);
        assert!((d.samples[0] - 0.9).abs() < 1e-3 && (d.samples[1] - 0.9).abs() < 1e-3, "{:?}", &d.samples[..2]);
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn decodes_generated_stereo_wav() {
        let dir = temp_dir("wav");
        let path = dir.join("tone.wav");
        let rate = 44100u32;
        let n = rate as usize * 2;
        let mut s = Vec::with_capacity(n * 2);
        for i in 0..n {
            let t = i as f32 / rate as f32;
            s.push(0.5 * (2.0 * std::f32::consts::PI * 440.0 * t).sin());
            s.push(0.25 * (2.0 * std::f32::consts::PI * 220.0 * t).sin());
        }
        write_wav(&path, &s, 2, rate);
        let cancel = AtomicBool::new(false);
        let mut last = 0.0;
        let d = decode_file(&path, &cancel, &mut |f| last = f).unwrap();
        assert_eq!(d.sample_rate, rate);
        assert_eq!(d.channels, 2);
        assert_eq!(d.frames(), n);
        assert!((d.duration() - 2.0).abs() < 1e-6);
        assert_eq!(last, 1.0);
        // Samples survive the 16-bit round trip.
        assert!((d.samples[2 * 100] - s[2 * 100]).abs() < 1e-3);
        let mono = analysis_signal(&d).unwrap();
        let expect = 2 * ANALYSIS_RATE as usize;
        assert!((mono.len() as i64 - expect as i64).abs() < 64, "len {}", mono.len());
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn rejects_garbage_file() {
        let dir = temp_dir("bad");
        let path = dir.join("noise.wav");
        std::fs::write(&path, b"this is not audio at all, really not").unwrap();
        let cancel = AtomicBool::new(false);
        let e = decode_file(&path, &cancel, &mut |_| {}).unwrap_err();
        assert_eq!(e.code, ErrorCode::UnsupportedFormat);
        std::fs::remove_dir_all(dir).ok();
    }

    /// A FIFO (or a device, or a directory) given as `path` is refused at
    /// once: open(2) of a FIFO used to block the job thread until a writer
    /// came, out of reach of `cancel`, and the engine stayed `busy`.
    #[test]
    fn fifo_device_and_directory_are_refused_without_blocking() {
        let dir = temp_dir("fifo");
        let fifo = dir.join("pipe.wav");
        let c = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
        // SAFETY: mkfifo with a valid NUL-terminated path.
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
        for p in [fifo.as_path(), Path::new("/dev/zero"), dir.as_path()] {
            let (tx, rx) = std::sync::mpsc::channel();
            let p2 = p.to_path_buf();
            std::thread::spawn(move || {
                let _ = tx.send(decode_file(&p2, &AtomicBool::new(false), &mut |_| {}).map(|_| ()));
            });
            let r = rx.recv_timeout(std::time::Duration::from_secs(5)).expect("decode blocked");
            assert_eq!(r.unwrap_err().code, ErrorCode::Io, "{}", p.display());
        }
        // A symlink to a regular file still decodes.
        let wav = dir.join("tone.wav");
        write_wav(&wav, &vec![0.1; 8000], 1, 8000);
        std::os::unix::fs::symlink(&wav, dir.join("link.wav")).unwrap();
        assert!(decode_file(&dir.join("link.wav"), &AtomicBool::new(false), &mut |_| {}).is_ok());
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn missing_file_is_io_error() {
        let cancel = AtomicBool::new(false);
        let e = decode_file(Path::new("/nonexistent/x.wav"), &cancel, &mut |_| {}).unwrap_err();
        assert_eq!(e.code, ErrorCode::Io);
    }

    #[test]
    fn cancel_stops_decoding() {
        let dir = temp_dir("cancel");
        let path = dir.join("tone.wav");
        write_wav(&path, &vec![0.1; 44100], 1, 44100);
        let cancel = AtomicBool::new(true);
        let e = decode_file(&path, &cancel, &mut |_| {}).unwrap_err();
        assert_eq!(e.code, ErrorCode::Cancelled);
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn resample_keeps_frequency() {
        let rate = 48000u32;
        let s: Vec<f32> = (0..rate)
            .map(|i| (2.0 * std::f32::consts::PI * 1000.0 * i as f32 / rate as f32).sin())
            .collect();
        let r = resample(&s, 1, rate, ANALYSIS_RATE).unwrap();
        assert!((r.len() as i64 - ANALYSIS_RATE as i64).abs() < 16);
        // Count zero crossings: 1000 Hz → ~2000 per second.
        let zc = r.windows(2).filter(|w| w[0] <= 0.0 && w[1] > 0.0).count();
        assert!((zc as i64 - 1000).abs() <= 3, "zero crossings {zc}");
    }
}
