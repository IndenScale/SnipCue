//! Vertical registration of screen content, with explicit evidence and rejection.
//!
//! Pixels are integrated across the width before matching. This is important for
//! text: isolated point samples can miss every glyph in a wide, short selection.
//! A small vertical filter makes glyph edges comparable across rasterization
//! phases. Signed RGB gradients retain colour evidence while removing the large
//! uniform background that otherwise makes unrelated text appear to match.
use std::{slice, time::Instant};

const COLUMNS: usize = 128;
const CHANNELS: usize = COLUMNS * 3;
const UNKNOWN: i32 = i32::MIN;
const MIN_ENERGY: f64 = 400.0;
const ROW_CORRELATION: f64 = 0.80;

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct ScrollEstimate {
    pub displacement: i32,
    /// 0 matched, 1 stationary, 2 invalid input, 3 insufficient texture,
    /// 4 no candidate, 5 ambiguous, 6 inconsistent evidence.
    pub reason: u32,
    pub overlap_rows: u32,
    pub evidence_rows: u32,
    pub agreeing_rows: u32,
    pub candidate_count: u32,
    pub quality: f32,
    pub alternative_quality: f32,
    pub elapsed_ms: f32,
    /// Exponentially smoothed thin-line asymmetry, for diagnostics only.
    pub phase_residual: f32,
    /// Number of accumulated observations, capped at 64.
    pub phase_frames: u32,
    /// Thin-line asymmetry in the second frame, including on rejected pairs.
    pub frame_phase: f32,
}
impl ScrollEstimate {
    fn rejected(reason: u32) -> Self {
        Self { displacement: UNKNOWN, reason, overlap_rows: 0, evidence_rows: 0,
            agreeing_rows: 0, candidate_count: 0, quality: 0.0,
            alternative_quality: 0.0, elapsed_ms: 0.0, phase_residual: 0.0,
            phase_frames: 0, frame_phase: 0.0 }
    }
}

struct Features { rows: Vec<[i16; CHANNELS]>, energy: Vec<f64>, fixed_columns: [bool; COLUMNS] }

/// Signed asymmetry of isolated thin dark rules in the second frame. The
/// value depends on the content, even at fixed backing scale and position.
fn luminance_phase(frame: &[u8], width: usize, height: usize) -> f64 {
    const MIN_PEAK: i64 = 8192;     // Q6: ≥128 luma deficit at the line centre
    const MAX_PEAK: i64 = 262144;   // Q6: saturated bands are large graphics, not text
    let margin = (width / 256).max(1);
    let usable = width - 2 * margin;
    let mut luma = vec![0i32; height * COLUMNS];
    for y in 0..height {
        for x in 0..COLUMNS {
            let begin = margin + x * usable / COLUMNS;
            let end = (margin + (x + 1) * usable / COLUMNS).max(begin + 1).min(width);
            let mut sum = 0i64;
            for p in frame[(y * width + begin) * 4..(y * width + end) * 4].chunks_exact(4) {
                sum += 14 * i64::from(p[0]) + 75 * i64::from(p[1]) + 38 * i64::from(p[2]);
            }
            luma[y * COLUMNS + x] = (sum / (end - begin) as i64) as i32;
        }
    }
    // lap[y] = 1-2-1 vertical Laplacian (Q6): strongly positive at dark lines.
    let mut lap = vec![0i64; height * COLUMNS];
    for y in 1..height - 1 {
        for x in 0..COLUMNS {
            let centre = i64::from(luma[y * COLUMNS + x]);
            let above = i64::from(luma[(y - 1) * COLUMNS + x]);
            let below = i64::from(luma[(y + 1) * COLUMNS + x]);
            lap[y * COLUMNS + x] = above - 2 * centre + below;
        }
    }
    let mut sum = 0f64;
    let mut weight = 0f64;
    for x in 0..COLUMNS {
        for y in 2..height - 2 {
            let peak = lap[y * COLUMNS + x];
            if !(MIN_PEAK..=MAX_PEAK).contains(&peak) { continue; }
            let (da, db) = ((peak - lap[(y - 1) * COLUMNS + x]) as f64, (peak - lap[(y + 1) * COLUMNS + x]) as f64);
            // Require an isolated thin line: both neighbours must dip
            // clearly below the peak. A neighbour that does not dip is the
            // side of a flat dark region (graphics, borders, glyph
            // interiors) — no line there, and no phase information.
            if da < 1024.0 || db < 1024.0 { continue; }
            // First moment of the line's band: positive when more of the
            // deficit landed below the centre row, negative above.
            let offset = (db - da) / (2.0 * (peak as f64 + da + db));
            sum += peak as f64 * offset;
            weight += peak as f64;
        }
    }
    if weight < 1.0 { 0.0 } else { (sum / weight).clamp(-0.5, 0.5) }
}

fn features(image: &[u8], width: usize, height: usize) -> Features {
    // Read every pixel in the interior: no periodic sampling/line-spacing alias.
    // Exclude only the thin capture-selection/scrollbar border.
    let margin = (width / 256).max(1);
    let usable = width - 2 * margin;
    let mut means = vec![[0i16; CHANNELS]; height];
    for (y, row) in means.iter_mut().enumerate() {
        for x in 0..COLUMNS {
            let begin = margin + x * usable / COLUMNS;
            let end = (margin + (x + 1) * usable / COLUMNS).max(begin + 1).min(width);
            let mut sums = [0i32; 3];
            for p in image[(y * width + begin) * 4..(y * width + end) * 4].chunks_exact(4) {
                for c in 0..3 { sums[c] += p[c] as i32; }
            }
            for c in 0..3 { row[x * 3 + c] = (sums[c] / (end - begin) as i32) as i16; }
        }
    }
    let mut rows = vec![[0i16; CHANNELS]; height];
    let mut energy = vec![0f64; height];
    let mut histogram = vec![0u32; CHANNELS * 511];
    for y in 0..height {
        let above = &means[y.saturating_sub(1)];
        let here = &means[y];
        let below = &means[(y + 1).min(height - 1)];
        for x in 1..COLUMNS {
            for c in 0..3 {
                let i = x * 3 + c;
                let gradient = (above[i] - above[i-3] + 2*(here[i] - here[i-3]) + below[i] - below[i-3]) / 4;
                rows[y][i] = gradient;
                histogram[i * 511 + (gradient + 255) as usize] += 1;
            }
        }
    }
    // A strong gradient recurring at exactly the same column over a substantial
    // part of the viewport is a divider, scrollbar or long vertical stroke. It
    // provides no vertical position information. Compute masks per frame, then
    // apply their union to BOTH frames so cropping never changes feature space.
    let mut fixed_columns = [false; COLUMNS];
    for i in 0..CHANNELS {
        fixed_columns[i/3] |= histogram[i*511..(i+1)*511].iter().enumerate()
            .any(|(g, &count)| (g as i32 - 255).abs() > 6 && count as usize * 5 > height);
    }
    for (row, energy) in rows.iter().zip(&mut energy) {
        for &value in row { *energy += f64::from(value).powi(2); }
    }
    Features { rows, energy, fixed_columns }
}

fn remove_fixed_columns(a: &mut Features, b: &mut Features) {
    for x in 0..COLUMNS {
        if !a.fixed_columns[x] && !b.fixed_columns[x] { continue; }
        for frame in [&mut *a, &mut *b] {
            for y in 0..frame.rows.len() { for c in 0..3 {
                let i = x*3+c;
                frame.energy[y] -= f64::from(frame.rows[y][i]).powi(2);
                frame.rows[y][i] = 0;
            }}
        }
    }
}

fn correlation(a: &Features, ay: usize, b: &Features, by: usize) -> f64 {
    let ea = a.energy[ay]; let eb = b.energy[by];
    if ea < MIN_ENERGY || eb < MIN_ENERGY || ea.min(eb) * 12.0 < ea.max(eb) { return 0.0; }
    let dot: i64 = a.rows[ay].iter().zip(&b.rows[by])
        .map(|(&x, &y)| i64::from(x) * i64::from(y)).sum();
    (dot as f64 / (ea * eb).sqrt()).clamp(0.0, 1.0)
}

#[derive(Clone, Copy, Debug, Default)]
struct Evidence { rows: usize, good: usize, quality: f64, span: usize }
impl Evidence {
    fn accepted(&self) -> bool {
        self.good >= 6 && self.good * 100 >= self.rows * 72 && self.quality >= 0.86 && self.span >= 5
    }
}

fn verify(a: &Features, b: &Features, d: i32) -> Evidence {
    let ay = d.max(0) as usize;
    let by = (-d).max(0) as usize;
    let overlap = a.rows.len() - ay.max(by);
    let mut result = Evidence::default();
    let mut first = None;
    let mut total = 0.0;
    // Boundary filtering uses unavailable adjacent pixels: omit its 2-row halo.
    for y in 2..overlap.saturating_sub(2) {
        if a.energy[ay+y].max(b.energy[by+y]) < MIN_ENERGY { continue; }
        result.rows += 1;
        let q = correlation(a, ay+y, b, by+y);
        if q >= ROW_CORRELATION {
            result.good += 1;
            total += q;
            result.span = y - *first.get_or_insert(y);
        }
    }
    if result.good > 0 { result.quality = total / result.good as f64; }
    result
}

fn unique_exact_overlap(first: &[u8], second: &[u8], width: usize, height: usize,
                        candidates: impl Iterator<Item = i32>) -> Option<i32> {
    let row_bytes = width * 4;
    let mut exact = None;
    for d in candidates {
        let ay = d.max(0) as usize;
        let by = (-d).max(0) as usize;
        let overlap = height - ay.max(by);
        if overlap <= 4 { continue; }
        // Ignore the same two-row rendering halo as feature verification. Full
        // original pixels provide stronger evidence than smoothed descriptors.
        if first[(ay+2)*row_bytes..(ay+overlap-2)*row_bytes]
            == second[(by+2)*row_bytes..(by+overlap-2)*row_bytes] {
            if exact.is_some() { return None; }
            exact = Some(d);
        }
    }
    exact
}

pub(super) fn estimate(first: &[u8], second: &[u8], width: usize, height: usize) -> ScrollEstimate {
    // Phase of the frame being appended. Computed first so every outcome,
    // including the stationary early return and every rejection, reports it.
    let frame_phase = luminance_phase(second, width, height);
    if first == second {
        let mut result = ScrollEstimate::rejected(1);
        result.displacement = 0; result.overlap_rows = height as u32; result.quality = 1.0;
        result.frame_phase = frame_phase as f32;
        return result;
    }
    let mut a = features(first, width, height);
    let mut b = features(second, width, height);
    remove_fixed_columns(&mut a, &mut b);
    let textured: Vec<_> = (2..height-2).filter(|&y| b.energy[y] >= MIN_ENERGY).collect();
    let total_evidence = textured.len().min(a.energy.iter().filter(|&&e| e >= MIN_ENERGY).count());
    if total_evidence < 6 {
        let mut result = ScrollEstimate::rejected(3);
        result.frame_phase = frame_phase as f32;
        return result;
    }
    // Spread anchors through actual text, including small selections with only
    // one paragraph. Screen-quartile requirements incorrectly reject those.
    let count = textured.len().min(24);
    let anchors: Vec<_> = (0..count).map(|i| textured[i * textured.len() / count]).collect();
    let min_overlap = 24.max(height / 12);
    let limit = (height - min_overlap) as i32;
    let mut candidates: Vec<(i32, f64)> = Vec::new();
    for d in -limit..=limit {
        let mut seen = 0; let mut good = 0; let mut total = 0.0;
        for &by in &anchors {
            let ay = by as i32 + d;
            if ay < 2 || ay >= height as i32 - 2 { continue; }
            seen += 1;
            let q = correlation(&a, ay as usize, &b, by);
            if q >= ROW_CORRELATION { good += 1; total += q; }
        }
        if good >= 3 && good * 100 >= seen * 60 {
            candidates.push((d, total / good as f64));
        }
    }
    if candidates.is_empty() {
        let mut result = ScrollEstimate::rejected(4);
        result.frame_phase = frame_phase as f32;
        return result;
    }
    candidates.sort_unstable_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.abs().cmp(&b.0.abs())));
    let candidate_count = candidates.len() as u32;
    let mut verified = Vec::new();
    let mut rejected_evidence = None;
    // Keep all near-best proposals, so repetitive text cannot manufacture
    // confidence by truncating away its equally plausible alternatives.
    let best_proposal = candidates[0].1;
    for &(d, q) in &candidates {
        if q + 0.08 < best_proposal { continue; }
        let evidence = verify(&a, &b, d);
        if rejected_evidence.is_none() { rejected_evidence = Some((d, evidence)); }
        if evidence.accepted() {
            // Two spatially distinct explanations covering most available text
            // above 0.98 cannot be separated by a future perfect candidate.
            // Stop repetitive pages here instead of verifying hundreds of ties.
            if evidence.quality > 0.98 && evidence.good * 5 >= total_evidence * 3 {
                if let Some(&(_, prior)) = verified.iter().find(|&&(old, e): &&(i32, Evidence)|
                    old.abs_diff(d) > 4 && e.quality > 0.98 && e.good * 5 >= total_evidence * 3) {
                    return ScrollEstimate { displacement: UNKNOWN, reason: 5,
                        overlap_rows: (height - d.unsigned_abs() as usize) as u32,
                        evidence_rows: evidence.rows as u32, agreeing_rows: evidence.good as u32,
                        candidate_count, quality: evidence.quality as f32,
                        alternative_quality: prior.quality as f32, elapsed_ms: 0.0,
                        phase_residual: 0.0, phase_frames: 0,
                        frame_phase: frame_phase as f32 };
                }
            }
            verified.push((d, evidence));
        }
    }
    verified.sort_unstable_by(|a, b| b.1.quality.total_cmp(&a.1.quality));
    let Some(&(_, strongest)) = verified.first() else {
        let mut result = ScrollEstimate::rejected(6);
        result.candidate_count = candidate_count;
        result.frame_phase = frame_phase as f32;
        if let Some((d, evidence)) = rejected_evidence {
            result.overlap_rows = (height - d.unsigned_abs() as usize) as u32;
            result.evidence_rows = evidence.rows as u32;
            result.agreeing_rows = evidence.good as u32;
            result.quality = evidence.quality as f32;
        }
        return result;
    };
    // A short overlap containing one repeated sentence must not veto a much
    // larger overlap with many independent text lines. Among effectively equal
    // correlations, prefer the explanation with the most supporting pixels/rows.
    // An alternative only creates ambiguity if it explains comparable evidence.
    // A periodic page still has multiple large-overlap explanations and rejects.
    let &(best, evidence) = verified.iter()
        .filter(|(_, e)| e.quality >= strongest.quality - 0.002)
        .max_by_key(|(_, e)| e.good).unwrap();
    let alternative = verified.iter().filter(|&&(d, e)|
        d.abs_diff(best) > 2 && e.good * 2 >= evidence.good)
        .map(|(_, e)| e.quality).fold(0f64, f64::max);
    let mut result = ScrollEstimate { displacement: best, reason: u32::from(best == 0),
        overlap_rows: (height - best.unsigned_abs() as usize) as u32,
        evidence_rows: evidence.rows as u32, agreeing_rows: evidence.good as u32,
        candidate_count, quality: evidence.quality as f32, alternative_quality: alternative as f32,
        elapsed_ms: 0.0, phase_residual: 0.0, phase_frames: 0,
        frame_phase: frame_phase as f32 };
    if alternative > evidence.quality - 0.025 {
        let exact = unique_exact_overlap(first, second, width, height,
            verified.iter().filter(|(_, e)| e.good * 2 >= evidence.good
                && e.quality >= evidence.quality - 0.025).map(|(d, _)| *d));
        if let Some(d) = exact {
            result.displacement = d;
            result.reason = u32::from(d == 0);
            result.overlap_rows = (height - d.unsigned_abs() as usize) as u32;
        } else {
            result.displacement = UNKNOWN; result.reason = 5;
        }
    }
    result
}

/// Positive means scrolling down; negative means scrolling up. Only confident
/// matches return a displacement. Frames are tightly packed RGBA or BGRA (both
/// must use the same order). Alpha is not used in registration.
///
/// A caller collecting thin-line telemetry supplies its zero-initialised
/// accumulator once per observed frame. Retries with other anchors pass null.
#[no_mangle]
pub unsafe extern "C" fn sm_estimate_scroll_diagnostics(
    first: *const u8, first_len: usize, second: *const u8, second_len: usize,
    width: u32, height: u32, phase_state: *mut i64,
) -> ScrollEstimate {
    let started = Instant::now();
    let Some(len) = super::bytes_len(width, height) else { return ScrollEstimate::rejected(2); };
    if first.is_null() || second.is_null() || first_len < len || second_len < len
        || !(16..=32768).contains(&width) || !(32..=32768).contains(&height) {
        return ScrollEstimate::rejected(2);
    }
    let mut result = estimate(slice::from_raw_parts(first, len), slice::from_raw_parts(second, len), width as usize, height as usize);
    if !phase_state.is_null() {
        // Signed Q24 mean above the low byte, with the sample count below.
        const WINDOW: i64 = 64;
        const MEAN_LIMIT: i64 = 1i64 << 40;
        let state = *phase_state;
        let (mean, count) = (state >> 8, state & 0x7F);
        let sample = (f64::from(result.frame_phase) * 16777216.0).round() as i64;
        let mut mean = mean + (sample - mean) / WINDOW;
        // Saturating at the window length: phase_frames = min(64, frames).
        let mut count = (count + 1).min(WINDOW);
        if mean.abs() >= MEAN_LIMIT {
            // Impossible for honest ±0.5 offsets: a corrupt state, restart it.
            mean = sample;
            count = 1;
        }
        *phase_state = (mean << 8) | count;
        result.phase_residual = mean as f32 / 16777216.0;
        result.phase_frames = count as u32;
    }
    result.elapsed_ms = started.elapsed().as_secs_f32() * 1000.0;
    result
}

/// ABI compatibility for existing clients; INT32_MIN is explicitly unknown.
#[no_mangle]
pub unsafe extern "C" fn sm_estimate_scroll(
    first: *const u8, first_len: usize, second: *const u8, second_len: usize,
    width: u32, height: u32,
) -> i32 {
    sm_estimate_scroll_diagnostics(first, first_len, second, second_len, width, height, std::ptr::null_mut()).displacement
}

#[cfg(test)]
mod tests {
    use super::*;
    fn page(w: usize, h: usize, offset: usize) -> Vec<u8> {
        let mut out = vec![255; w * h * 4];
        for y in 0..h { for x in 0..w {
            let mut v = ((y + offset) as u32).wrapping_mul(747796405) ^ (x as u32).wrapping_mul(2891336453);
            v = (v ^ (v >> 16)).wrapping_mul(2246822519);
            let p = (y * w + x) * 4;
            out[p..p+3].copy_from_slice(&[v as u8, (v >> 8) as u8, (v >> 16) as u8]);
        }}
        out
    }
    fn check(a: &[u8], b: &[u8], w: usize, h: usize, d: i32) {
        let r = estimate(a,b,w,h);
        assert_eq!(r.displacement, d, "{r:?}");
    }
    #[test]
    fn exact_overlap_disambiguates_unique_pixels_and_preserves_periodic_rejection() {
        let w = 32; let h = 64;
        let a = page(w, h, 0); let b = page(w, h, 5);
        assert_eq!(unique_exact_overlap(&a, &b, w, h, [4, 5, 6, 12, -5].into_iter()), Some(5));
        let mut noisy = b.clone();
        noisy[20*w*4] ^= 1;
        assert_eq!(unique_exact_overlap(&a, &noisy, w, h, [4, 5, 6].into_iter()), None);
        let mut periodic = a.clone();
        for y in 0..h {
            periodic[y*w*4..(y+1)*w*4].copy_from_slice(&a[(y%8)*w*4..(y%8+1)*w*4]);
        }
        let mut shifted = periodic.clone(); shifted.rotate_left(4*w*4);
        assert_eq!(unique_exact_overlap(&periodic, &shifted, w, h, [4, 12].into_iter()), None);
    }
    #[test]
    fn signed_motion_small_fast_and_reverse() {
        for d in [1, 3, 40, 180] {
            let a = page(192, 256, 0); let b = page(192, 256, d);
            check(&a, &b, 192, 256, d as i32);
            check(&b, &a, 192, 256, -(d as i32));
        }
    }
    #[test]
    fn blank_repetition_and_missing_overlap_do_not_append() {
        check(&vec![20; 192*256*4], &vec![21; 192*256*4], 192, 256, UNKNOWN);
        let a = page(192, 256, 0); let b = page(192, 256, 500);
        check(&a, &b, 192, 256, UNKNOWN);
        let mut repeated = a.clone();
        for y in 0..256 { repeated[y*192*4..(y+1)*192*4].copy_from_slice(&a[(y%16)*192*4..(y%16+1)*192*4]); }
        let mut shifted = repeated.clone(); shifted.rotate_left(8*192*4);
        assert_eq!(estimate(&repeated, &shifted, 192, 256).reason, 5);
    }
    #[test]
    fn color_noise_and_local_loading() {
        let a = page(192, 256, 0); let mut b = page(192, 256, 37);
        for (i, value) in b.iter_mut().enumerate() { if i%4 != 3 { *value = value.saturating_add(3); } }
        check(&a, &b, 192, 256, 37);
        let mut loaded = a.clone(); loaded[80*192*4..96*192*4].fill(80);
        check(&a, &loaded, 192, 256, 0);
    }
    #[test]
    fn sparse_table_rows_do_not_require_content_in_three_quarters() {
        let w = 192; let h = 360;
        let mut document = page(w, h + 40, 0);
        for y in 0..h+40 {
            if !(30..46).contains(&y) && !(260..276).contains(&y) {
                for p in document[y*w*4..(y+1)*w*4].chunks_exact_mut(4) { p.copy_from_slice(&[24, 24, 24, 255]); }
            }
        }
        let a = &document[..h*w*4];
        for d in [1, 3, 8, 20] {
            let b = &document[d*w*4..(d+h)*w*4];
            check(a, b, w, h, d as i32); check(b, a, w, h, -(d as i32));
        }
    }
    // Small glyph-like strokes, large empty margins and irregular line spacing.
    // Unlike random-noise images, this exercises the actual text/background ratio.
    fn sparse_document(w: usize, h: usize) -> Vec<u8> {
        let mut out = vec![24; w*h*4];
        for pixel in out.chunks_exact_mut(4) { pixel[3] = 255; }
        for (line, baseline) in [26, 93, 207, 316, 371, 489, 558].iter().enumerate() {
            for glyph in 0..(8 + line*3) {
                let seed = (line*7919 + glyph*127 + 73) as u32;
                for gy in 0..13 { for gx in 0..7 {
                    // Distinct connected stems and crossbars at non-periodic x.
                    let on = (gx == 1 && gy > 1) || (gy == 2 + seed as usize%8 && gx > 0)
                        || (gx == 5 && ((seed >> (gy%13)) & 1) != 0)
                        || (gy == 11 && gx <= seed as usize%6);
                    let x = 19 + glyph*11 + gx;
                    let y = baseline + gy;
                    if on && x < w-1 && y < h {
                        let p = (y*w+x)*4;
                        out[p..p+3].copy_from_slice(&[210, 215, 220]);
                    }
                }}
            }
        }
        out
    }
    fn fractional_crop(document: &[u8], w: usize, h: usize, offset: f64) -> Vec<u8> {
        let whole = offset.floor() as usize; let fraction = offset - whole as f64;
        let mut out = vec![0; w*h*4];
        for y in 0..h { for x in 0..w*4 {
            let a = document[(y+whole)*w*4+x] as f64;
            let b = document[(y+whole+1)*w*4+x] as f64;
            out[y*w*4+x] = (a*(1.0-fraction)+b*fraction).round() as u8;
        }}
        out
    }
    #[test]
    fn wide_sparse_glyphs_and_subpixel_rasterization() {
        let w = 1529; let h = 379;
        let document = sparse_document(w, 800);
        let a = fractional_crop(&document, w, h, 7.0);
        for offset in [8.0, 10.0, 38.0, 74.0, 118.0, 184.0, 8.25, 10.4, 38.6, 74.75] {
            let b = fractional_crop(&document, w, h, offset);
            for (first, second, expected) in [(&a,&b,offset-7.0), (&b,&a,7.0-offset)] {
                let r = estimate(first, second, w, h);
                assert!((r.displacement as f64 - expected).abs() <= 0.6,
                    "fractional shift {expected}: {r:?}");
            }
        }
    }
    #[test]
    fn one_short_line_does_not_need_two_screen_bands() {
        let w = 1529; let h = 140;
        let mut document = sparse_document(w, 200);
        document[80*w*4..].fill(24);
        let a = fractional_crop(&document,w,h,0.0);
        let b = fractional_crop(&document,w,h,9.0);
        check(&a,&b,w,h,9); check(&b,&a,w,h,-9);
    }
    #[test]
    fn rejects_rgb_patterns_with_same_luminance_layout_but_different_colour() {
        let w = 192; let h = 256;
        let mut a = page(w,h,0); let mut b = page(w,h,37);
        for p in a.chunks_exact_mut(4) { p[1] = 0; p[2] = 0; }
        for p in b.chunks_exact_mut(4) { p[2] = p[0]; p[0] = 0; p[1] = 0; }
        check(&a,&b,w,h,UNKNOWN);
    }
    #[test]
    fn blank_only_overlap_between_unrelated_foregrounds_cannot_locate_scroll() {
        // Reproduces the information loss in the fast short-viewport WebKit
        // fixture: old bottom 60 rows and new top 224 rows are the same dark
        // background; the blue bubble and the later grey text never overlap.
        // No private captured pixels are needed to preserve this regression.
        let w = 768; let h = 380;
        let mut old = vec![23u8; w*h*4];
        let mut new = old.clone();
        for frame in [&mut old, &mut new] {
            for pixel in frame.chunks_exact_mut(4) { pixel[3] = 255; }
        }
        for y in 32..308 { for x in 430..738 {
            let p = (y*w+x)*4;
            old[p..p+3].copy_from_slice(&[25,75,145]);
        }}
        for (frame, baselines, start_x, colour) in [
            (&mut old, vec![48,96,148,204,270], 454, [95,170,250]),
            (&mut new, vec![228,269,316,362], 18, [215,215,215]),
        ] {
            for (line, baseline) in baselines.into_iter().enumerate() {
                for glyph in 0..19 { for gy in 0..13 { for gx in 0..7 {
                    let seed = line*73+glyph*31;
                    if gx == seed%6 || gy == 2+seed%8 || (gy == 11 && gx <= seed%6) {
                        let p = ((baseline+gy)*w+start_x+glyph*11+gx)*4;
                        frame[p..p+3].copy_from_slice(&colour);
                    }
                }}}
            }
        }
        assert_ne!(old, new);
        for displacement in 320..350 {
            // Thirty different translations fit EVERY overlapping pixel. An
            // exact match with zero foreground evidence is not a measurement.
            assert_eq!(&old[displacement*w*4..], &new[..(h-displacement)*w*4]);
        }
        check(&old,&new,w,h,UNKNOWN);
        check(&new,&old,w,h,UNKNOWN);
    }
    #[test]
    fn repeated_sentence_in_short_overlap_does_not_veto_full_document_evidence() {
        let w = 1529; let h = 720;
        let mut document = sparse_document(w, 900);
        // The final 168 rows repeat the first 168, while intervening paragraphs
        // are unique. A false -552px proposal sees ONLY the repeated tail; the
        // real +120px proposal explains six times more text. This was reproduced
        // in the native ScreenCaptureKit table fixture, not just invented input.
        let repeated_tail = document[..168*w*4].to_vec();
        document[672*w*4..840*w*4].copy_from_slice(&repeated_tail);
        let a = &document[..h*w*4]; let b = &document[120*w*4..840*w*4];
        check(a,b,w,h,120); check(b,a,w,h,-120);
    }
    #[test]
    fn fixed_vertical_dividers_are_not_motion_evidence() {
        let w = 1529; let h = 379;
        let document = sparse_document(w, 800);
        let mut a = fractional_crop(&document,w,h,0.0);
        let mut b = fractional_crop(&document,w,h,37.0);
        // A capture outline plus sidebar divider. Their extent changes between
        // frames, as happens while a overlay appears or an underlying panel ends.
        for (frame, end) in [(&mut a, h), (&mut b, h*2/3)] {
            for y in 0..end { for x in [7,8,9,w-23,w-22,w-21] {
                frame[(y*w+x)*4..(y*w+x)*4+3].copy_from_slice(&[0,150,255]);
            }}
        }
        check(&a,&b,w,h,37); check(&b,&a,w,h,-37);
        // Identical dividers without any shared text cannot establish a shift.
        let mut unrelated = b.clone();
        for y in 0..h { for x in 10..w-24 {
            unrelated[(y*w+x)*4..(y*w+x)*4+3].fill(24);
        }}
        assert_eq!(estimate(&a,&unrelated,w,h).displacement,UNKNOWN);
    }
    #[test]
    fn ffi_rejects_invalid_buffers_without_reading() {
        unsafe {
            assert_eq!(sm_estimate_scroll_diagnostics(std::ptr::null(), 0, std::ptr::null(), 0, 1529, 379, std::ptr::null_mut()).reason,2);
            let bytes = [0u8;16];
            assert_eq!(sm_estimate_scroll(bytes.as_ptr(),16,bytes.as_ptr(),16,1529,379),UNKNOWN);
        }
    }
    #[test]
    #[ignore = "set SNIPCUE_REPLAY_IMAGE to a local screenshot; no private screenshots stored in repository"]
    fn screenshot_fixture_replay() {
        let path = std::env::var("SNIPCUE_REPLAY_IMAGE").expect("SNIPCUE_REPLAY_IMAGE");
        let image = image::open(path).unwrap().to_rgba8();
        let w = image.width() as usize; let total = image.height() as usize;
        let h = (total/2).min(379); let data = image.as_raw();
        for origin in [0, total-h-181] {
            let a = &data[origin*w*4..(origin+h)*w*4];
            for d in [1,3,17,57,113,180] {
                let b = &data[(origin+d)*w*4..(origin+d+h)*w*4];
                check(a,b,w,h,d as i32); check(b,a,w,h,-(d as i32));
            }
        }
    }
    #[test]
    #[ignore = "manual release worst-case benchmark"]
    fn benchmark_repetitive_4k() {
        let w = 3840; let h = 2160;
        let source = page(w,16,0);
        let mut a = vec![0u8;w*h*4]; let mut b = a.clone();
        for y in 0..h {
            a[y*w*4..(y+1)*w*4].copy_from_slice(&source[(y%16)*w*4..(y%16+1)*w*4]);
            b[y*w*4..(y+1)*w*4].copy_from_slice(&source[((y+8)%16)*w*4..((y+8)%16+1)*w*4]);
        }
        let started = Instant::now();
        let result = estimate(&a,&b,w,h);
        assert_eq!(result.displacement,UNKNOWN,"{result:?}");
        eprintln!("repeated 4K registration: {:?}; {result:?}",started.elapsed());
    }
    #[test]
    #[ignore = "manual release benchmark"]
    fn benchmark_4k() {
        let a = page(3840, 2160, 0); let b = page(3840, 2160, 311);
        let start = std::time::Instant::now();
        for _ in 0..20 { check(&a, &b, 3840, 2160, 311); }
        eprintln!("4K registration mean: {:?}", start.elapsed()/20);
    }

    /// Synthetic text page rendered with an explicit sub-pixel vertical
    /// phase. `scale` is device pixels per page pixel; 1.0 is the capture
    /// grid, 1 ± 1/147 reproduces the fractional backing factor of an iOS
    /// window projected onto a Mac. Thin dark edges (1 device row at grid
    /// alignment, split across two rows when fractional) separated by 19
    /// page pixels, with 1-pixel-wide bright strokes between them so edges
    /// have lighter neighbours on both sides.
    fn text_page(width: usize, height: usize, scale: f64) -> Vec<u8> {
        let mut out = vec![255u8; width * height * 4];
        for p in out.chunks_exact_mut(4) { p[3] = 255; }
        let total = (height as f64 * 4.0) as usize;
        for page_y in 0..total {
            let device_y = page_y as f64 * scale;
            if device_y >= height as f64 - 1.0 { break; }
            let edge = (page_y % 19) == 0;
            let bright = (page_y % 19) == 9;
            if !edge && !bright { continue; }
            let value = if edge { 40u8 } else { 250u8 };
            let y0 = device_y.floor() as usize;
            let frac = device_y - device_y.floor();
            let y = if frac >= 0.5 { y0 + 1 } else { y0 };
            if y >= height { continue; }
            for x in 0..width {
                let p = (y * width + x) * 4;
                out[p..p + 3].fill(value);
            }
        }
        out
    }

    /// A single full-width dark line drawn with linear interpolation at a
    /// fractional device y — exactly what a projected iOS window composites
    /// at every text baseline. Returns the frame and its true sub-pixel
    /// phase (0 .. 1, the share of the line landing on the lower row).
    fn single_line(width: usize, height: usize, device: f64) -> Vec<u8> {
        let mut out = vec![255u8; width * height * 4];
        for p in out.chunks_exact_mut(4) { p[3] = 255; }
        let y0 = device.floor() as usize;
        let frac = device - device.floor();
        for (y, w) in [(y0, 1.0 - frac), (y0 + 1, frac)] {
            if y >= height { continue; }
            for x in 0..width {
                let p = (y * width + x) * 4;
                for c in 0..3 {
                    out[p + c] = (out[p + c] as f64 * (1.0 - w) + 40.0 * w).round() as u8;
                }
            }
        }
        out
    }

    #[test]
    fn on_grid_line_reports_no_content_phase() {
        for device in [200.0, 201.0, 123.0] {
            let frame = single_line(640, 400, device);
            let phase = luminance_phase(&frame, 640, 400);
            assert!(phase.abs() < 0.05, "on-grid line at {device} drifted to {phase}");
        }
    }

    #[test]
    fn fractional_line_phase_follows_the_deficit_centroid() {
        // The estimator reports where the dark line's luminance deficit
        // actually sits relative to the grid, not its nominal position.
        // Below the mid line the deficit centroid is above the sampled
        // centre row (negative estimate); above it, positive. Magnitude
        // peaks near mid-phase where the split is most ambiguous.
        let mut previous = 0.0f64;
        for phase in [0.2f64, 0.35] {
            let frame = single_line(640, 400, 200.0 + phase);
            let measured = luminance_phase(&frame, 640, 400);
            assert!(measured < 0.0, "phase {phase} must bias negative, got {measured}");
            assert!(measured < previous, "magnitude must grow with phase: {phase} → {measured} vs {previous}");
            previous = measured;
        }
        for phase in [0.65f64, 0.8] {
            let frame = single_line(640, 400, 200.0 + phase);
            let measured = luminance_phase(&frame, 640, 400);
            assert!(measured > 0.0, "phase {phase} must bias positive, got {measured}");
        }
        // Exactly half: symmetric deficit split, the estimate returns to centre.
        let half = luminance_phase(&single_line(640, 400, 200.5), 640, 400);
        assert!(half.abs() < 0.02, "half line must read ~0, got {half}");
    }

    #[test]
    fn fractional_backing_scale_shows_consistent_phase_across_many_lines() {
        // A page of text under a fractional backing factor (1 + 1/147) puts
        // most baselines between rows: the phase stays biased in one
        // direction across the page, unlike grid content which alternates.
        // (An earlier version of this test used an integer line pitch, which
        // is *invariant* under constant scaling — every baseline stays on
        // the grid, so no phase can exist. A prime pitch makes the
        // fractional positions distinct across the page.)
        let height = 800usize;
        let mut biased = 0usize; let mut total = 0usize;
        let mut grid_biased = 0usize;
        let scale = 1.0 + 1.0 / 147.0;
        for baseline in 0..40 {
            // A two-window slice around each of 40 baselines, as if the page
            // were panned to bring that baseline into view.
            let device = 40.0 + baseline as f64 * 19.0 * scale;
            let fractional = single_line(640, height, device);
            let grid = single_line(640, height, device.round());
            let f = luminance_phase(&fractional, 640, height);
            let g = luminance_phase(&grid, 640, height);
            total += 1;
            if f.abs() > 0.02 { biased += 1; }
            if g.abs() > 0.02 { grid_biased += 1; }
        }
        assert!(biased * 2 >= total, "fractional lines must mostly show a phase: {biased}/{total}");
        assert!(grid_biased == 0, "grid lines must not show a phase: {grid_biased}/{total}");
    }

    #[test]
    fn crisp_adjacent_row_step_keeps_its_evidence() {
        // Guard calibration: real 1px steps on crisp content must carry a
        // comfortable evidence margin above the freeze rejection line.
        let w = 384usize; let h = 192usize;
        let page = |offset: usize| -> Vec<u8> {
            let mut out = vec![255u8; w * h * 4];
            for p in out.chunks_exact_mut(4) { p[3] = 255; }
            for y in 0..h { for x in 0..w {
                let row = (y + offset) / 24; let inner = (y + offset) % 24;
                let ink = inner < 12 && (x + row * 7) % 13 < 4;
                let p = (y * w + x) * 4;
                if ink { out[p..p+3].copy_from_slice(&[30, 30, 30]); }
            }}
            out
        };
        for d in [1usize, 2, 4] {
            let a = page(0); let b = page(d);
            let e = unsafe { sm_estimate_scroll_diagnostics(a.as_ptr(), a.len(),
                b.as_ptr(), b.len(), 384, 192, std::ptr::null_mut()) };
            assert_eq!(e.displacement, d as i32, "crisp +{} must register (r={})", d, e.reason);
            assert!(e.evidence_rows > 0 && e.agreeing_rows * 5 >= e.evidence_rows,
                "crisp +{} evidence too thin to survive the freeze gate: rows={} good={}", d, e.evidence_rows, e.agreeing_rows);
        }
    }

    #[test]
    fn resampled_content_registers_by_relative_displacement() {
        let (w, h) = (384, 192);
        let document = sparse_document(w, h + 16);
        let crisp = fractional_crop(&document, w, h, 0.0);
        let half = fractional_crop(&document, w, h, 0.5);
        let estimate = estimate(&crisp, &half, w, h);
        // A one-sided half-row blend has moved half a pixel. Either adjacent
        // integer is a valid quantization of this observation.
        assert!((0..=1).contains(&estimate.displacement), "{estimate:?}");
        check(&crisp, &fractional_crop(&document, w, h, 8.0), w, h, 8);
        for d in [1, 2, 4] {
            let moved = fractional_crop(&document, w, h, 0.5 + f64::from(d));
            check(&half, &moved, w, h, d);
            check(&moved, &half, w, h, -d);
        }
    }

    #[test]
    fn phase_accumulator_is_stateless_when_null_and_bounded_when_shared() {
        let a = single_line(640, 400, 200.0);          // grid: phase-free
        let b = single_line(640, 400, 200.8);          // fractional: biased
        // Null state: every call independent, counters zero.
        let one = unsafe {
            sm_estimate_scroll_diagnostics(a.as_ptr(), a.len(), b.as_ptr(), b.len(), 640, 400, std::ptr::null_mut())
        };
        assert_eq!(one.phase_frames, 0);
        assert_eq!(one.phase_residual, 0.0);
        // Shared state: the running mean tracks the single-frame phase, and
        // the sliding count fills its window and stops there.
        let mut state = 0i64;
        let mut counts = Vec::new();
        let mut means = Vec::new();
        for _ in 0..120 {
            let r = unsafe {
                sm_estimate_scroll_diagnostics(a.as_ptr(), a.len(), b.as_ptr(), b.len(), 640, 400, &mut state)
            };
            assert!(r.frame_phase > 0.0, "fractional frame must report positive phase: {r:?}");
            counts.push(r.phase_frames);
            means.push(r.phase_residual);
            assert!((r.phase_residual - r.frame_phase).abs() < 0.08,
                "running mean drifted from frame phase: mean={}, frame={}",
                r.phase_residual, r.frame_phase);
        }
        let max_count = *counts.iter().max().unwrap();
        assert!((48..=64).contains(&max_count), "window count escaped its bound: {max_count}");
        assert!(means.windows(2).all(|w| (w[0] - w[1]).abs() < 0.05), "mean unstable: {means:?}");
    }

    #[test]
    fn phase_field_does_not_change_matching_decisions() {
        // Adding the phase field must not alter displacement behaviour:
        // identical on-grid frames stay stationary; a fractionally resampled
        // pair never yields a confident large jump.
        let a = text_page(640, 400, 1.0);
        let b = text_page(640, 400, 1.0);
        assert_eq!(estimate(&a, &b, 640, 400).displacement, 0);
        let up = text_page(640, 400, 1.0 + 1.0 / 147.0);
        let r = estimate(&b, &up, 640, 400);
        assert!(r.displacement == UNKNOWN || r.displacement.abs() < 4,
            "fractional resample produced a confident large jump: {r:?}");
    }
}
