use std::ffi::{c_char, CStr, CString};
use std::path::{Path, PathBuf};
use std::slice;
use std::time::{SystemTime, UNIX_EPOCH};
mod frame;
mod motion;
mod viewport;

#[no_mangle]
pub extern "C" fn sm_abi_version() -> u32 { 1 }

fn bytes_len(width: u32, height: u32) -> Option<usize> {
    let size = (width as usize).checked_mul(height as usize)?.checked_mul(4)?;
    (size > 0 && size <= isize::MAX as usize).then_some(size)
}

/// # Safety
/// data must provide exclusive access to len bytes during this call.
#[no_mangle]
pub unsafe extern "C" fn sm_mosaic_rgba(
    data: *mut u8, len: usize, width: u32, height: u32,
    x: u32, y: u32, w: u32, h: u32, block: u32,
) -> bool {
    let Some(expected) = bytes_len(width, height) else { return false };
    if data.is_null() || len < expected || block == 0 { return false; }
    let pixels = slice::from_raw_parts_mut(data, expected);
    let end_x = x.saturating_add(w).min(width);
    let end_y = y.saturating_add(h).min(height);
    for by in (y.min(height)..end_y).step_by(block as usize) {
        for bx in (x.min(width)..end_x).step_by(block as usize) {
            let xx = bx.saturating_add(block).min(end_x);
            let yy = by.saturating_add(block).min(end_y);
            let mut sums = [0u64; 4];
            let mut count = 0u64;
            for py in by..yy {
                for px in bx..xx {
                    let i = (py as usize * width as usize + px as usize) * 4;
                    for c in 0..4 { sums[c] += pixels[i + c] as u64; }
                    count += 1;
                }
            }
            if count == 0 { continue; }
            for py in by..yy {
                for px in bx..xx {
                    let i = (py as usize * width as usize + px as usize) * 4;
                    for c in 0..4 { pixels[i + c] = (sums[c] / count) as u8; }
                }
            }
        }
    }
    true
}

fn row_signature(data: &[u8], width: usize, row: usize, start: usize, end: usize) -> (u64, bool) {
    let mut hash = 0xcbf29ce484222325u64;
    let mut transitions = 0usize;
    let mut previous: Option<[u8; 3]> = None;
    for col in (start..end).step_by(4) {
        let index = (row * width + col) * 4;
        let rgb = [data[index], data[index + 1], data[index + 2]];
        if let Some(before) = previous {
            if (0..3).any(|channel| before[channel].abs_diff(rgb[channel]) > 24) {
                transitions += 1;
            }
        }
        for channel in rgb { hash = (hash ^ u64::from(channel >> 3)).wrapping_mul(0x100000001b3); }
        previous = Some(rgb);
    }
    (hash, transitions >= 2)
}

fn binary_row_signature(data: &[u8], width: usize, row: usize, start: usize, end: usize) -> (u64, bool, u32) {
    let step = ((end - start).div_ceil(64)).max(4);
    let mut bits = 0u64;
    let mut samples = 0u32;
    let mut transitions = 0u32;
    let mut previous = None;
    for col in (start..end).step_by(step) {
        let index = (row * width + col) * 4;
        let bright = u32::from(data[index]) * 54
            + u32::from(data[index + 1]) * 183
            + u32::from(data[index + 2]) * 19 >= 128 * 256;
        if let Some(before) = previous {
            if before != bright { transitions += 1; }
        }
        if bright { bits |= 1u64 << samples; }
        previous = Some(bright);
        samples += 1;
    }
    (bits, transitions >= 2, samples)
}

fn detect_overlap_in_columns(
    a: &[u8], b: &[u8], width: usize, height: usize,
    columns: std::ops::Range<usize>, minimum: u32, maximum: u32,
) -> u32 {
    let (start, end) = (columns.start, columns.end);
    let first_rows: Vec<_> = (0..height)
        .map(|row| row_signature(a, width, row, start, end)).collect();
    let second_rows: Vec<_> = (0..height)
        .map(|row| row_signature(b, width, row, start, end)).collect();
    let mut stationary = (0usize, 0usize);
    for row in (0..height).step_by(2) {
        if first_rows[row].1 || second_rows[row].1 {
            stationary.1 += 1;
            if first_rows[row].0 == second_rows[row].0 { stationary.0 += 1; }
        }
    }
    let mut candidates = Vec::new();
    let max = maximum.min((height as u32).saturating_sub(1));
    for overlap in minimum.max(1)..=max {
        let mut matched = 0usize;
        let mut informative = 0usize;
        for row in (0..overlap as usize).step_by(2) {
            let first = first_rows[height - overlap as usize + row];
            let second = second_rows[row];
            if first.1 || second.1 {
                informative += 1;
                if first.0 == second.0 { matched += 1; }
            }
        }
        if informative < 8 || matched * 4 < informative * 3 { continue; }
        if stationary.1 > 0 && matched * stationary.1 <= stationary.0 * informative { continue; }
        candidates.push((overlap, matched, informative));
    }
    let Some(best) = candidates.iter().max_by(|a, b| {
        (a.1 * b.2).cmp(&(b.1 * a.2)).then(a.1.cmp(&b.1))
    }) else { return 0 };
    let ambiguous = candidates.iter().any(|candidate| {
        candidate.0.abs_diff(best.0) > 1
            && candidate.1 * 5 >= best.1 * 4
            && candidate.1 * best.2 * 20 >= best.1 * candidate.2 * 19
    });
    if ambiguous { 0 } else { best.0 }
}

fn detect_overlap_in_columns_tolerant(
    a: &[u8], b: &[u8], width: usize, height: usize,
    columns: std::ops::Range<usize>, minimum: u32, maximum: u32,
) -> u32 {
    let (start, end) = (columns.start, columns.end);
    let first_rows: Vec<_> = (0..height)
        .map(|row| binary_row_signature(a, width, row, start, end)).collect();
    let second_rows: Vec<_> = (0..height)
        .map(|row| binary_row_signature(b, width, row, start, end)).collect();
    let allowed = (first_rows[0].2 / 6).max(2);
    let same = |first: (u64, bool, u32), second: (u64, bool, u32)| {
        (first.0 ^ second.0).count_ones() <= allowed
    };
    let mut stationary = (0usize, 0usize);
    for row in (0..height).step_by(4) {
        if first_rows[row].1 || second_rows[row].1 {
            stationary.1 += 1;
            if same(first_rows[row], second_rows[row]) { stationary.0 += 1; }
        }
    }
    let mut candidates = Vec::new();
    let max = maximum.min((height as u32).saturating_sub(1));
    for overlap in minimum.max(1)..=max {
        let mut matched = 0usize;
        let mut informative = 0usize;
        for row in (0..overlap as usize).step_by(4) {
            let first = first_rows[height - overlap as usize + row];
            let second = second_rows[row];
            if first.1 || second.1 {
                informative += 1;
                if same(first, second) { matched += 1; }
            }
        }
        if informative < 6 || matched * 5 < informative * 3 { continue; }
        if stationary.1 > 0 && matched * stationary.1 * 10 <=
            stationary.0 * informative * 10 + informative * stationary.1 { continue; }
        candidates.push((overlap, matched, informative));
    }
    let Some(best) = candidates.iter().max_by(|a, b| {
        (a.1 * b.2).cmp(&(b.1 * a.2)).then(a.1.cmp(&b.1))
    }) else { return 0 };
    let ambiguous = candidates.iter().any(|candidate| {
        candidate.0.abs_diff(best.0) > 2
            && candidate.1 * 5 >= best.1 * 4
            && candidate.1 * best.2 * 20 >= best.1 * candidate.2 * 19
    });
    if ambiguous { 0 } else { best.0 }
}

fn consensus(votes: &[(usize, u32)]) -> u32 {
    let mut best = (0u32, 0usize);
    for &(strip, overlap) in votes {
        let support = votes.iter().filter(|&&(other_strip, other_overlap)| {
            strip.abs_diff(other_strip) <= 3 && overlap.abs_diff(other_overlap) <= 2
        }).count();
        if support > best.1 { best = (overlap, support); }
    }
    if best.1 < 2 { return 0; }
    if votes.iter().any(|&(_, overlap)| overlap.abs_diff(best.0) > 2 &&
        votes.iter().filter(|&&(_, other)| overlap.abs_diff(other) <= 2).count() >= best.1) {
        return 0;
    }
    best.0
}

// Find the scroll offset in the full image, then in vertical strips when fixed sidebars,
// sticky controls, or live content prevent whole-row signatures from matching.
/// # Safety
/// Legacy entry point. Both buffers must contain width * height * 4 readable bytes.
#[no_mangle]
pub unsafe extern "C" fn sm_detect_overlap(
    first: *const u8, second: *const u8, width: u32, height: u32,
    minimum: u32, maximum: u32,
) -> u32 {
    let Some(len) = bytes_len(width, height) else { return 0 };
    sm_detect_overlap_checked(first, len, second, len, width, height, minimum, maximum)
}

/// # Safety
/// Each pointer must provide its declared byte length for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn sm_detect_overlap_checked(
    first: *const u8, first_len: usize, second: *const u8, second_len: usize,
    width: u32, height: u32, minimum: u32, maximum: u32,
) -> u32 {
    let Some(len) = bytes_len(width, height) else { return 0 };
    if first.is_null() || second.is_null() || first_len < len || second_len < len
        || width < 8 || height < 8 { return 0; }
    let a = slice::from_raw_parts(first, len);
    let b = slice::from_raw_parts(second, len);
    let width = width as usize;
    let height = height as usize;
    let whole = detect_overlap_in_columns(a, b, width, height, 0..width, minimum, maximum);
    if whole > 0 { return whole; }
    if width < 160 {
        return detect_overlap_in_columns_tolerant(a, b, width, height, 0..width, minimum, maximum);
    }
    let mut votes = Vec::new();
    for strip in 0..8 {
        let start = width * strip / 8;
        let end = width * (strip + 1) / 8;
        if end - start < 20 { continue; }
        let overlap = detect_overlap_in_columns(a, b, width, height, start..end, minimum, maximum);
        if overlap > 0 { votes.push((strip, overlap)); }
    }
    let exact = consensus(&votes);
    if exact > 0 { return exact; }
    let whole_tolerant = detect_overlap_in_columns_tolerant(a, b, width, height, 0..width, minimum, maximum);
    if whole_tolerant > 0 { return whole_tolerant; }
    let mut tolerant_votes = Vec::new();
    for strip in 0..8 {
        let start = width * strip / 8;
        let end = width * (strip + 1) / 8;
        if end - start < 20 { continue; }
        let overlap = detect_overlap_in_columns_tolerant(a, b, width, height, start..end, minimum, maximum);
        if overlap > 0 { tolerant_votes.push((strip, overlap)); }
    }
    consensus(&tolerant_votes)
}

/// # Safety
/// Both input buffers must be readable. output_len must be a separate writable usize.
/// Pass each successful pointer and its returned length to sm_free_bytes exactly once.
#[no_mangle]
pub unsafe extern "C" fn sm_stitch_rgba(
    first: *const u8, first_len: usize, first_height: u32,
    second: *const u8, second_len: usize, second_height: u32,
    width: u32, overlap: u32, output_len: *mut usize,
) -> *mut u8 {
    let Some(a_len) = bytes_len(width, first_height) else { return std::ptr::null_mut() };
    let Some(b_len) = bytes_len(width, second_height) else { return std::ptr::null_mut() };
    if first.is_null() || second.is_null() || output_len.is_null()
        || first_len < a_len || second_len < b_len || overlap > first_height.min(second_height) {
        return std::ptr::null_mut();
    }
    let a = slice::from_raw_parts(first, a_len);
    let b = slice::from_raw_parts(second, b_len);
    let Some(capacity) = a_len.checked_add(b_len - overlap as usize * width as usize * 4) else {
        return std::ptr::null_mut();
    };
    let mut out = Vec::new();
    if out.try_reserve_exact(capacity).is_err() { return std::ptr::null_mut(); }
    out.extend_from_slice(a);
    out.extend_from_slice(&b[overlap as usize * width as usize * 4..]);
    *output_len = out.len();
    let boxed = out.into_boxed_slice();
    Box::into_raw(boxed) as *mut u8
}

/// # Safety
/// Pass only null or a live result of sm_stitch_rgba with its exact original length.
#[no_mangle]
pub unsafe extern "C" fn sm_free_bytes(data: *mut u8, len: usize) {
    if !data.is_null() { drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(data, len))); }
}

/// # Safety
/// path must be a terminated UTF-8 string and pixels must provide len readable bytes.
#[no_mangle]
pub unsafe extern "C" fn sm_save_rgba(
    path: *const c_char, pixels: *const u8, len: usize,
    width: u32, height: u32, jpeg: bool, quality: u8, overwrite: bool,
) -> bool {
    let Some(expected) = bytes_len(width, height) else { return false };
    if path.is_null() || pixels.is_null() || len < expected { return false; }
    let Ok(path) = CStr::from_ptr(path).to_str() else { return false };
    let data = slice::from_raw_parts(pixels, expected);
    let mut options = std::fs::OpenOptions::new();
    options.write(true);
    if overwrite { options.create(true).truncate(true); } else { options.create_new(true); }
    let Ok(file) = options.open(path) else { return false };
    let mut writer = std::io::BufWriter::new(file);
    if jpeg {
        let mut rgb = Vec::with_capacity(width as usize * height as usize * 3);
        for pixel in data.chunks_exact(4) {
            let alpha = pixel[3] as u16;
            for &channel in &pixel[..3] {
                rgb.push(((channel as u16 * alpha + 255 * (255 - alpha)) / 255) as u8);
            }
        }
        let mut encoder = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut writer, quality);
        encoder.encode(&rgb, width, height, image::ExtendedColorType::Rgb8).is_ok()
    } else {
        let encoder = image::codecs::png::PngEncoder::new(&mut writer);
        use image::ImageEncoder;
        encoder.write_image(data, width, height, image::ExtendedColorType::Rgba8).is_ok()
    }
}

/// # Safety
/// directory must be a terminated UTF-8 string. Free non-null results once with sm_free_string.
#[no_mangle]
pub unsafe extern "C" fn sm_unique_path(directory: *const c_char, jpeg: bool) -> *mut c_char {
    if directory.is_null() { return std::ptr::null_mut(); }
    let Ok(directory) = CStr::from_ptr(directory).to_str() else { return std::ptr::null_mut() };
    let directory = Path::new(directory);
    if !directory.is_dir() { return std::ptr::null_mut(); }
    let millis = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis();
    let extension = if jpeg { "jpg" } else { "png" };
    for suffix in 0..1000 {
        let name = if suffix == 0 { format!("SnipCue-{millis}.{extension}") }
            else { format!("SnipCue-{millis}-{suffix}.{extension}") };
        let candidate: PathBuf = directory.join(name);
        if !candidate.exists() {
            return CString::new(candidate.to_string_lossy().as_bytes()).map_or(std::ptr::null_mut(), CString::into_raw);
        }
    }
    std::ptr::null_mut()
}

/// # Safety
/// Pass only null or a live string returned by sm_unique_path.
#[no_mangle]
pub unsafe extern "C" fn sm_free_string(value: *mut c_char) {
    if !value.is_null() { drop(CString::from_raw(value)); }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn mosaic_and_stitch() {
        let mut image = vec![50u8; 8 * 8 * 4];
        image[0] = 255;
        assert!(unsafe { sm_mosaic_rgba(image.as_mut_ptr(), image.len(), 8, 8, 0, 0, 4, 4, 4) });
        assert!(image[0] < 255);
        let mut len = 0;
        let ptr = unsafe { sm_stitch_rgba(image.as_ptr(), image.len(), 8, image.as_ptr(), image.len(), 8, 8, 4, &mut len) };
        assert_eq!(len, 8 * 12 * 4);
        unsafe { sm_free_bytes(ptr, len) };
    }

    #[test]
    fn finds_scroll_overlap_and_rejects_unchanged_frame() {
        let width = 32usize;
        let height = 24usize;
        let frame = |offset: usize| {
            let mut pixels = vec![0u8; width * height * 4];
            for row in 0..height {
                for col in 0..width {
                    let value = ((row + offset) * 37 + col * 19) as u8;
                    let index = (row * width + col) * 4;
                    pixels[index..index + 4].copy_from_slice(&[value, value.wrapping_mul(3), value.wrapping_add(47), 255]);
                }
            }
            pixels
        };
        let first = frame(0);
        let shifted = frame(8);
        let overlap = unsafe { sm_detect_overlap(first.as_ptr(), shifted.as_ptr(), width as u32, height as u32, 4, 22) };
        assert_eq!(overlap, 16);
        let mut output_len = 0;
        let output = unsafe {
            sm_stitch_rgba(first.as_ptr(), first.len(), height as u32,
                           shifted.as_ptr(), shifted.len(), height as u32,
                           width as u32, overlap, &mut output_len)
        };
        let expected = {
            let mut result = first.clone();
            result.extend_from_slice(&shifted[overlap as usize * width * 4..]);
            result
        };
        assert_eq!(output_len, expected.len());
        assert_eq!(unsafe { slice::from_raw_parts(output, output_len) }, expected);
        unsafe { sm_free_bytes(output, output_len) };
        let unchanged = unsafe { sm_detect_overlap(first.as_ptr(), first.as_ptr(), width as u32, height as u32, 4, 22) };
        assert_eq!(unchanged, 0);
    }

    #[test]
    fn sparse_dark_frames_require_matching_content() {
        let width = 96usize;
        let height = 48usize;
        let make_frame = |offset: usize, changed: bool| {
            let mut pixels = vec![24u8; width * height * 4];
            for row in 0..height {
                for col in 0..width {
                    let index = (row * width + col) * 4;
                    if col > 12 && col < 82 && (row + offset) % 5 < 3 && col % 7 < 3 {
                        pixels[index..index + 3].fill(if changed { 140 } else { 220 });
                    }
                    pixels[index + 3] = 255;
                }
            }
            pixels
        };
        let first = make_frame(0, false);
        let scrolled = make_frame(12, false);
        let unrelated = make_frame(12, true);
        // Repeated horizontal bands admit several offsets; no stitch is safer than a guessed offset.
        assert_eq!(unsafe { sm_detect_overlap(first.as_ptr(), scrolled.as_ptr(), width as u32, height as u32, 8, 44) }, 0);
        assert_eq!(unsafe { sm_detect_overlap(first.as_ptr(), unrelated.as_ptr(), width as u32, height as u32, 8, 44) }, 0);
        let unique_frame = |offset: usize| {
            let mut pixels = vec![24u8; width * height * 4];
            for row in 0..height {
                for col in 0..width {
                    let index = (row * width + col) * 4;
                    if col > 12 && col < 82 && col % 7 < 3 {
                        let value = ((row + offset) * 13 + col * 5) as u8;
                        pixels[index..index + 3].fill(value);
                    }
                    pixels[index + 3] = 255;
                }
            }
            pixels
        };
        let unique_first = unique_frame(0);
        let unique_scrolled = unique_frame(12);
        assert_eq!(unsafe { sm_detect_overlap(unique_first.as_ptr(), unique_scrolled.as_ptr(), width as u32, height as u32, 8, 44) }, 36);
    }

    #[test]
    fn scrolls_with_a_fixed_sidebar_and_small_steps() {
        let width = 320usize;
        let height = 120usize;
        let frame = |offset: usize, seed: usize| {
            let mut pixels = vec![0u8; width * height * 4];
            for row in 0..height {
                for col in 0..width {
                    let content_row = if col < 80 { row } else { row + offset };
                    let value = ((content_row * 37 + col * 19 + seed) % 251) as u8;
                    let index = (row * width + col) * 4;
                    pixels[index..index + 4].copy_from_slice(&[value, value.wrapping_mul(3), value.wrapping_add(47), 255]);
                }
            }
            pixels
        };
        let first = frame(0, 0);
        let scrolled = frame(10, 0);
        let unrelated = frame(10, 41);
        assert_eq!(unsafe { sm_detect_overlap(first.as_ptr(), scrolled.as_ptr(), width as u32, height as u32, 20, 116) }, 110);
        assert_eq!(unsafe { sm_detect_overlap(first.as_ptr(), unrelated.as_ptr(), width as u32, height as u32, 20, 116) }, 0);
    }

    #[test]
    fn matches_text_content_despite_color_changes_and_fixed_panels() {
        let width = 320usize;
        let height = 128usize;
        let frame = |offset: usize, color_shift: u8, unrelated: bool| {
            let mut pixels = vec![255u8; width * height * 4];
            for row in 0..height {
                for col in 0..width {
                    let moving = (64..280).contains(&col) && row >= 16;
                    let content_row = if moving { row + offset } else { row };
                    let ink = if moving {
                        let seed = if unrelated { content_row * 3 + 47 } else { content_row };
                        (seed.wrapping_mul(73) ^ col.wrapping_mul(29) ^ (seed / 7).wrapping_mul(117)) % 17 < 5
                    } else {
                        (row / 7 + col / 13) % 9 == 0
                    };
                    let value = if ink { 28 + color_shift } else { 238 - color_shift };
                    let index = (row * width + col) * 4;
                    pixels[index..index + 4].copy_from_slice(&[value, value, value, 255]);
                }
            }
            pixels
        };
        let first = frame(0, 0, false);
        let scrolled = frame(12, 10, false);
        let unrelated = frame(12, 10, true);
        assert_eq!(unsafe { sm_detect_overlap(first.as_ptr(), scrolled.as_ptr(), width as u32, height as u32, 20, 124) }, 116);
        assert_eq!(unsafe { sm_detect_overlap(first.as_ptr(), unrelated.as_ptr(), width as u32, height as u32, 20, 124) }, 0);
    }
}
