//! WSOLA (waveform-similarity overlap-add) time stretching that keeps the
//! pitch. Streaming: the player asks for output blocks while it walks
//! through the source at `speed` source frames per output frame.

/// Streaming WSOLA state for interleaved audio with 1 or 2 channels.
pub struct Wsola {
    channels: usize,
    /// Frame (window) length and synthesis hop (n/2), in frames.
    n: usize,
    hs: usize,
    /// Search tolerance in frames (±).
    tol: usize,
    window: Vec<f32>,
    /// Overlap-add accumulator (n frames, interleaved).
    acc: Vec<f32>,
    /// Start (source frame) of the previously chosen segment, if any.
    prev: Option<usize>,
    /// Ready output samples (interleaved) and read position in it.
    ready: Vec<f32>,
    ready_pos: usize,
    /// Nominal source position (frames, fractional).
    pub pos: f64,
}

impl Wsola {
    pub fn new(rate: u32, channels: usize) -> Self {
        // ~46 ms window, 50 % overlap, ±~11 ms search.
        let n = ((rate as f64 * 0.046) as usize).next_power_of_two().max(256);
        let hs = n / 2;
        let tol = n / 4;
        let window = (0..n)
            .map(|i| 0.5 - 0.5 * (2.0 * std::f32::consts::PI * i as f32 / n as f32).cos())
            .collect();
        Wsola {
            channels,
            n,
            hs,
            tol,
            window,
            acc: vec![0.0; n * channels],
            prev: None,
            ready: Vec::new(),
            ready_pos: 0,
            pos: 0.0,
        }
    }

    /// Jump to a source position (clears the overlap state).
    pub fn reset(&mut self, pos: f64) {
        self.pos = pos.max(0.0);
        self.prev = None;
        self.acc.iter_mut().for_each(|v| *v = 0.0);
        self.ready.clear();
        self.ready_pos = 0;
    }

    fn mono_at(src: &[f32], ch: usize, frame: usize) -> f32 {
        let i = frame * ch;
        if i + ch > src.len() {
            return 0.0;
        }
        if ch == 1 { src[i] } else { 0.5 * (src[i] + src[i + 1]) }
    }

    /// Cross-correlation of the source segments starting at `a` and `b`
    /// (mono, every `step`-th frame, length `len`).
    fn xcorr(src: &[f32], ch: usize, a: usize, b: usize, len: usize, step: usize) -> f32 {
        let mut s = 0.0f32;
        let mut i = 0;
        while i < len {
            s += Self::mono_at(src, ch, a + i) * Self::mono_at(src, ch, b + i);
            i += step;
        }
        s
    }

    /// Choose the segment start near `nominal` that best continues the
    /// previous segment.
    fn best_start(&self, src: &[f32], nominal: usize) -> usize {
        let Some(prev) = self.prev else { return nominal };
        let natural = prev + self.hs;
        let total = src.len() / self.channels;
        let lo = nominal.saturating_sub(self.tol);
        let hi = (nominal + self.tol).min(total.saturating_sub(self.n));
        if hi <= lo {
            return nominal.min(total.saturating_sub(1));
        }
        // Coarse search, then a fine search around the best coarse lag.
        let len = self.n / 2;
        let mut best = lo;
        let mut best_v = f32::NEG_INFINITY;
        let mut k = lo;
        while k <= hi {
            let v = Self::xcorr(src, self.channels, natural, k, len, 4);
            if v > best_v {
                best_v = v;
                best = k;
            }
            k += 4;
        }
        // The fine search sums twice as many products: compare it only with
        // itself, not with the coarse score.
        best_v = f32::NEG_INFINITY;
        let coarse = best;
        let flo = coarse.saturating_sub(4).max(lo);
        let fhi = (coarse + 4).min(hi);
        for k in flo..=fhi {
            let v = Self::xcorr(src, self.channels, natural, k, len, 2);
            if v > best_v {
                best_v = v;
                best = k;
            }
        }
        best
    }

    /// Produce the next `hs` output frames into `ready`.
    fn step(&mut self, src: &[f32], speed: f64) {
        let ch = self.channels;
        let nominal = self.pos.round().max(0.0) as usize;
        let start = self.best_start(src, nominal);
        for i in 0..self.n {
            let w = self.window[i];
            let si = (start + i) * ch;
            for c in 0..ch {
                let s = src.get(si + c).copied().unwrap_or(0.0);
                self.acc[i * ch + c] += w * s;
            }
        }
        // The first hs frames are complete (Hann at 50 % overlap sums to 1).
        self.ready.clear();
        self.ready.extend_from_slice(&self.acc[..self.hs * ch]);
        self.ready_pos = 0;
        self.acc.copy_within(self.hs * ch.., 0);
        let tail = self.acc.len() - self.hs * ch;
        self.acc[tail..].iter_mut().for_each(|v| *v = 0.0);
        self.prev = Some(start);
        self.pos += self.hs as f64 * speed;
    }

    /// Fill `out` (interleaved, same channel count as the source). Returns
    /// the number of frames written; fewer than requested at the end.
    pub fn process(&mut self, src: &[f32], speed: f64, out: &mut [f32]) -> usize {
        let ch = self.channels;
        let want = out.len() / ch;
        let total = src.len() / ch;
        let mut written = 0;
        while written < want {
            if self.ready_pos >= self.ready.len() {
                if self.pos >= total as f64 {
                    break;
                }
                self.step(src, speed);
            }
            let avail = (self.ready.len() - self.ready_pos) / ch;
            let take = avail.min(want - written);
            out[written * ch..(written + take) * ch]
                .copy_from_slice(&self.ready[self.ready_pos..self.ready_pos + take * ch]);
            self.ready_pos += take * ch;
            written += take;
        }
        written
    }

    /// Source position of the next output frame (for position reports):
    /// nominal position minus what is still buffered.
    pub fn source_pos(&self, speed: f64) -> f64 {
        let buffered = (self.ready.len().saturating_sub(self.ready_pos) / self.channels.max(1)) as f64;
        (self.pos - buffered * speed).max(0.0)
    }
}

/// Offline stretch of a whole clip (used by tests).
#[cfg(test)]
pub fn stretch(src: &[f32], channels: usize, rate: u32, speed: f64) -> Vec<f32> {
    let mut w = Wsola::new(rate, channels);
    let mut out = Vec::new();
    let mut block = vec![0.0f32; 1024 * channels];
    loop {
        let n = w.process(src, speed, &mut block);
        out.extend_from_slice(&block[..n * channels]);
        if n < 1024 {
            break;
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use rustfft::{FftPlanner, num_complex::Complex};

    fn sine(freq: f32, secs: f32, rate: u32) -> Vec<f32> {
        (0..(secs * rate as f32) as usize)
            .map(|i| 0.5 * (2.0 * std::f32::consts::PI * freq * i as f32 / rate as f32).sin())
            .collect()
    }

    fn dominant_freq(x: &[f32], rate: u32) -> f32 {
        let n = 1 << 15;
        let start = (x.len().saturating_sub(n)) / 2;
        let mut buf: Vec<Complex<f32>> = (0..n)
            .map(|i| {
                let w = 0.5 - 0.5 * (2.0 * std::f32::consts::PI * i as f32 / n as f32).cos();
                Complex::new(x.get(start + i).copied().unwrap_or(0.0) * w, 0.0)
            })
            .collect();
        FftPlanner::new().plan_fft_forward(n).process(&mut buf);
        let k = (1..n / 2).max_by(|a, b| buf[*a].norm().partial_cmp(&buf[*b].norm()).unwrap()).unwrap();
        k as f32 * rate as f32 / n as f32
    }

    #[test]
    fn keeps_length_ratio_and_pitch() {
        let rate = 44100;
        let x = sine(440.0, 3.0, rate);
        for speed in [0.4, 0.5, 0.75, 1.0, 1.1, 1.2] {
            let y = stretch(&x, 1, rate, speed);
            let ratio = y.len() as f64 / x.len() as f64;
            assert!((ratio - 1.0 / speed).abs() < 0.03, "speed {speed}: ratio {ratio}");
            let f = dominant_freq(&y, rate);
            assert!((f - 440.0).abs() < 3.0, "speed {speed}: freq {f}");
        }
    }

    #[test]
    fn stereo_keeps_channels_apart() {
        let rate = 48000;
        let l = sine(330.0, 2.0, rate);
        let r = sine(660.0, 2.0, rate);
        let x: Vec<f32> = l.iter().zip(&r).flat_map(|(a, b)| [*a, *b]).collect();
        let y = stretch(&x, 2, rate, 0.6);
        let yl: Vec<f32> = y.chunks(2).map(|f| f[0]).collect();
        let yr: Vec<f32> = y.chunks(2).map(|f| f[1]).collect();
        assert!((dominant_freq(&yl, rate) - 330.0).abs() < 3.0);
        assert!((dominant_freq(&yr, rate) - 660.0).abs() < 3.0);
        assert!(((yl.len() as f64 / l.len() as f64) - 1.0 / 0.6).abs() < 0.03);
    }

    #[test]
    fn output_is_smooth_amplitude() {
        // A steady sine must not get holes or bursts: RMS of 50 ms blocks
        // stays within 25 % of the input RMS.
        let rate = 44100;
        let x = sine(220.0, 2.0, rate);
        let y = stretch(&x, 1, rate, 0.5);
        let blk = rate as usize / 20;
        let rms_in = (0.5f32 * 0.5 / 2.0).sqrt();
        for b in y.chunks(blk).skip(2).take(y.len() / blk - 4) {
            let rms = (b.iter().map(|v| v * v).sum::<f32>() / b.len() as f32).sqrt();
            assert!((rms / rms_in - 1.0).abs() < 0.25, "rms {rms}");
        }
    }

    #[test]
    fn faster_than_the_song_has_the_expected_length() {
        // 120 %: 3 s of source become 2.5 s (frames rounded to whole synthesis hops).
        let rate = 44100;
        let x = sine(440.0, 3.0, rate);
        let y = stretch(&x, 1, rate, 1.2);
        let hs = Wsola::new(rate, 1).hs;
        let expected = (x.len() as f64 / (hs as f64 * 1.2)).ceil() as usize * hs;
        assert_eq!(y.len(), expected);
        assert!((y.len() as f64 - x.len() as f64 / 1.2).abs() <= hs as f64);
        // stereo at 120 % keeps both channels and the length
        let r = sine(660.0, 3.0, rate);
        let st: Vec<f32> = x.iter().zip(&r).flat_map(|(a, b)| [*a, *b]).collect();
        let ys = stretch(&st, 2, rate, 1.2);
        assert_eq!(ys.len(), 2 * expected);
        let yr: Vec<f32> = ys.chunks(2).map(|f| f[1]).collect();
        assert!((dominant_freq(&yr, rate) - 660.0).abs() < 3.0);
    }

    #[test]
    fn output_is_smooth_at_the_range_ends() {
        let rate = 44100;
        let x = sine(220.0, 2.0, rate);
        let blk = rate as usize / 20;
        let rms_in = (0.5f32 * 0.5 / 2.0).sqrt();
        for speed in [0.4, 1.2] {
            let y = stretch(&x, 1, rate, speed);
            for b in y.chunks(blk).skip(2).take(y.len() / blk - 4) {
                let rms = (b.iter().map(|v| v * v).sum::<f32>() / b.len() as f32).sqrt();
                assert!((rms / rms_in - 1.0).abs() < 0.25, "speed {speed}: rms {rms}");
            }
        }
    }

    /// Regression: with only negative correlations the fine search must
    /// still pick its own best lag (it sums twice as many products as the
    /// coarse search, so comparing both scores was wrong).
    #[test]
    fn fine_search_works_with_negative_correlation() {
        let mut w = Wsola::new(8000, 1); // n 512, hs 256, tol 128
        let (m, c) = (40usize, 19814usize);
        let src: Vec<f32> = (0..30000)
            .map(|j| {
                if j < 10000 {
                    if j == w.hs + m { 1.0 } else { 0.1 }
                } else {
                    let d = (j as f32 - c as f32) / 1.5;
                    -1.0 + 0.9 * (-d * d).exp()
                }
            })
            .collect();
        w.prev = Some(0);
        // lo = 19772; the exact match is at c - m = 19774 (not on the coarse grid).
        assert_eq!(w.best_start(&src, 19900), c - m);
    }
}
