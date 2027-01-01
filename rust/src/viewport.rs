//! Discover a scrolling layer from pixels alone. Coordinates are in the
//! original frame even when matching a transposed (horizontal) candidate.
use crate::frame::{copy_pixels, FrameView, PixelRect};
use std::ops::Range;

#[repr(C)]
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
pub struct ScrollLayout {
    region: PixelRect,
    axis: u32, // 0 unknown, 1 vertical, 2 horizontal
}

struct Pair<'a> {
    a: &'a [u8],
    b: &'a [u8],
    w: usize,
    h: usize,
}

impl<'a> Pair<'a> {
    unsafe fn from_views(a: &'a FrameView, b: &'a FrameView) -> Option<Self> {
        if (a.width, a.height) != (b.width, b.height) || a.width > 32768 || a.height > 32768 {
            return None;
        }
        Some(Self {
            a: a.packed_rgba()?,
            b: b.packed_rgba()?,
            w: a.width as usize,
            h: a.height as usize,
        })
    }

    fn full(&self) -> PixelRect {
        PixelRect {
            x: 0,
            y: 0,
            width: self.w as u32,
            height: self.h as u32,
        }
    }

    fn displacement(&self) -> Option<i32> {
        if self.w < 16 || self.h < 32 {
            return None;
        }
        let d = crate::motion::estimate(self.a, self.b, self.w, self.h).displacement;
        (d != i32::MIN && d != 0).then_some(d)
    }

    fn probe(&self, rect: PixelRect, transpose: bool) -> Option<i32> {
        let size = rect.size()?;
        let mut pixels = Vec::new();
        let total = size.checked_mul(2)?;
        pixels.try_reserve_exact(total).ok()?;
        pixels.resize(total, 0);
        let (a, b) = pixels.split_at_mut(size);
        copy_pixels(self.a, self.w * 4, false, rect, transpose, a);
        copy_pixels(self.b, self.w * 4, false, rect, transpose, b);
        let (w, h) = if transpose {
            (rect.height, rect.width)
        } else {
            (rect.width, rect.height)
        };
        Pair {
            a,
            b,
            w: w as usize,
            h: h as usize,
        }
        .displacement()
    }

    fn layout(&self, discover: bool) -> Option<ScrollLayout> {
        let full = self.full();
        if let Some(d) = self.displacement() {
            let region = if discover { self.vertical(d) } else { full };
            return Some(ScrollLayout { region, axis: 1 });
        }
        // A fixed shell can outvote the document. A change box only proposes
        // a candidate. Confirm it against the original pair before adopting.
        let candidate = self.motion_bounds(None);
        if discover
            && candidate != full
            && candidate.x <= full.width / 2
            && candidate.x + candidate.width > full.width / 2
            && candidate.y <= full.height / 2
            && candidate.y + candidate.height > full.height / 2
        {
            if let Some(d) = self.probe(candidate, false) {
                let region = self.vertical(d);
                if region != full && self.probe(region, false) == Some(d) {
                    return Some(ScrollLayout { region, axis: 1 });
                }
            }
        }
        let d = self.probe(candidate, true)?;
        Some(ScrollLayout {
            region: self.motion_bounds(Some(d)),
            axis: 2,
        })
    }

    fn motion_bounds(&self, horizontal: Option<i32>) -> PixelRect {
        let d = horizontal.unwrap_or(0);
        let (w, h) = (self.w, self.h);
        let leading = (-d).max(0) as usize;
        let trailing = d.max(0) as usize;
        let end = w - trailing;
        if end - leading < 32 {
            return self.full();
        }
        let step = (w / 384).max(1);
        let mut rows = vec![0; h];
        let mut columns = vec![0; w];
        let mut fixed_rows = vec![0; h];
        let mut fixed_columns = vec![0; w];
        for y in 0..h {
            for x in (leading..end).step_by(step) {
                let i = (y * w + x) * 4;
                let j = (y * w + x + trailing - leading) * 4;
                let mut stationary = 0;
                let mut moving = 0;
                for c in 0..3 {
                    stationary += self.a[i + c].abs_diff(self.b[i + c]) as usize;
                    moving += self.a[j + c].abs_diff(self.b[i + c]) as usize;
                }
                if stationary > 12 && (horizontal.is_none() || moving * 2 + 6 < stationary) {
                    rows[y] += 1;
                    columns[x] += 1;
                } else if horizontal.is_some() && stationary <= 6 && moving > 2 * stationary + 12 {
                    fixed_rows[y] += 1;
                    fixed_columns[x] += 1;
                }
            }
        }
        let rt = 4.max((end - leading) / step / 20);
        let ct = 4.max(h / 20);
        let Some(top) = rows.iter().position(|&n| n >= rt) else {
            return self.full();
        };
        let bottom = rows.iter().rposition(|&n| n >= rt).unwrap();
        if bottom - top < 32 {
            return self.full();
        }
        let Some(left) = columns.iter().position(|&n| n >= ct) else {
            return self.full();
        };
        let right = columns.iter().rposition(|&n| n >= ct).unwrap();
        let mut x0 = left.saturating_sub(leading);
        let mut x1 = w.min(right + step + trailing);
        let mut y0 = top;
        let mut y1 = bottom + 1;
        // Restore clipped evidence. Blank margins alone don't prove a boundary.
        if horizontal.is_some() {
            if fixed_rows[..y0].iter().all(|&n| n < rt) {
                y0 = 0;
            }
            if fixed_rows[y1..].iter().all(|&n| n < rt) {
                y1 = h;
            }
            if fixed_columns[..x0].iter().all(|&n| n < ct) {
                x0 = 0;
            }
            if fixed_columns[x1..].iter().all(|&n| n < ct) {
                x1 = w;
            }
        }
        if x0 < 8 {
            x0 = 0;
        }
        if y0 < 8 {
            y0 = 0;
        }
        if w - x1 < 8 {
            x1 = w;
        }
        if h - y1 < 8 {
            y1 = h;
        }
        PixelRect {
            x: x0 as u32,
            y: y0 as u32,
            width: (x1 - x0) as u32,
            height: (y1 - y0) as u32,
        }
    }

    fn vertical(&self, delta: i32) -> PixelRect {
        let (w, h) = (self.w, self.h);
        if delta == 0 || delta.unsigned_abs() as usize >= h || w < 16 {
            return self.full();
        }
        let stride = w * 4;
        let a0 = delta.max(0) as usize * stride;
        let b0 = (-delta).max(0) as usize * stride;
        let n = (h - delta.unsigned_abs() as usize) * stride;
        if self.a[a0..a0 + n] == self.b[b0..b0 + n] {
            return self.full();
        }

        // Compare both directions at clipped edges. Only distributed evidence
        // of motion inside AND texture outside may remove an outer band.
        let distance = |a: usize, b: usize| {
            let mut dist = 0;
            for c in 0..3 {
                dist = dist.max(self.a[a + c].abs_diff(self.b[b + c]) as i32);
            }
            dist
        };
        let vote = |x: usize, y: usize, rows: &Range<usize>| {
            let i = y * stride + x * 4;
            let stationary = distance(i, i);
            let f = y.wrapping_add_signed(delta as isize);
            let r = y.wrapping_add_signed(-(delta as isize));
            let forward = if rows.contains(&f) {
                distance(f * stride + x * 4, i)
            } else {
                -1
            };
            let reverse = if rows.contains(&r) {
                distance(i, r * stride + x * 4)
            } else {
                -1
            };
            let best = if forward.min(reverse) < 0 {
                forward.max(reverse)
            } else {
                forward.min(reverse)
            };
            if best < 0 {
                return 0;
            }
            if stationary > 2 * best + 6 {
                return 1;
            }
            if stationary <= 3 && forward.max(reverse) > 2 * stationary + 6 {
                return -1;
            }
            0
        };
        let columns = w.min(256);
        let rows = interval(h, columns, |y, j| vote(j * w / columns, y, &(0..h)));
        let samples = rows.len().min(192);
        let mut xs = interval(w, samples, |x, j| {
            vote(x, rows.start + j * rows.len() / samples, &rows)
        });
        // The last moving column is only a lower bound on document width.
        // A floating badge or scrollbar beyond a blank chat margin must not
        // turn that whole margin into a fixed sidebar. Require stationary
        // texture across both dimensions of each proposed exclusion.
        let sidebar = |band: Range<usize>| {
            let mut bands = [0usize; 8];
            for x in band.clone() {
                let mut hits = 0;
                let mut occupied = 0u8;
                for j in 0..samples {
                    if vote(x, rows.start + j * rows.len() / samples, &rows) < 0 {
                        hits += 1;
                        occupied |= 1 << (j * 8 / samples);
                    }
                }
                if hits >= 2.max(samples / 32) {
                    for (index, count) in bands.iter_mut().enumerate() {
                        if occupied & (1 << index) != 0 {
                            *count += 1;
                        }
                    }
                }
            }
            bands
                .iter()
                .filter(|&&n| n >= 4.max(band.len() / 8))
                .count()
                >= 3
        };
        if xs.start > 0 && !sidebar(0..xs.start) {
            xs.start = 0;
        }
        if xs.end < w && !sidebar(xs.end..w) {
            xs.end = w;
        }
        if rows.len() < 32 || xs.len() < 16 {
            return self.full();
        }
        PixelRect {
            x: xs.start as u32,
            y: rows.start as u32,
            width: xs.len() as u32,
            height: rows.len() as u32,
        }
    }
}

fn interval(length: usize, samples: usize, score: impl Fn(usize, usize) -> i32) -> Range<usize> {
    let (mut first, mut end, mut lines) = (length, 0, 0);
    let mut fixed = vec![0usize; length];
    let quorum = 2.max(samples / 32);
    for (i, count) in fixed.iter_mut().enumerate() {
        let mut moving = 0;
        for j in 0..samples {
            match score(i, j) {
                1 => moving += 1,
                -1 => *count += 1,
                _ => (),
            }
        }
        if moving >= quorum {
            first = first.min(i);
            end = i + 1;
            lines += 1;
        }
    }
    if lines < 6 || end - first < 16 {
        return 0..length;
    }
    let start = if fixed[..first].iter().any(|&n| n >= quorum) {
        first
    } else {
        0
    };
    let stop = if fixed[end..].iter().any(|&n| n >= quorum) {
        end
    } else {
        length
    };
    start..stop
}

/// # Safety
/// Both views must be readable for this call. Invalid or inconclusive pairs
/// return an unknown axis; no input is retained.
#[no_mangle]
pub unsafe extern "C" fn sm_scroll_layout(
    a: FrameView,
    b: FrameView,
    discover: bool,
) -> ScrollLayout {
    Pair::from_views(&a, &b)
        .and_then(|pair| pair.layout(discover))
        .unwrap_or_default()
}

/// # Safety
/// Both views must be readable for this call.
#[no_mangle]
pub unsafe extern "C" fn sm_vertical_region(a: FrameView, b: FrameView, delta: i32) -> PixelRect {
    Pair::from_views(&a, &b)
        .map(|pair| pair.vertical(delta))
        .unwrap_or_default()
}

impl Pair<'_> {
    // A compositor may filter the same frame vertically before a gesture
    // settles. Intersect possible mixing weights across all three channels.
    fn resampled(&self) -> bool {
        if self.h < 3 || self.a == self.b {
            return false;
        }
        let row = self.w * 4;
        'kernel: for (up, down) in [(row, row), (row, 0), (0, row)] {
            let (mut low, mut high) = (0.0_f64, 0.5_f64);
            let end = self.a.len() - down;
            for pixel in (up..end).step_by(4) {
                for i in pixel..pixel + 3 {
                    let change = self.b[i] as i32 - self.a[i] as i32;
                    let slope =
                        self.a[i - up] as i32 + self.a[i + down] as i32 - 2 * self.a[i] as i32;
                    if slope == 0 {
                        if change.abs() > 2 {
                            continue 'kernel;
                        }
                    } else {
                        let target = (slope.signum() * change) as f64;
                        let magnitude = slope.abs() as f64;
                        low = low.max((target - 2.5) / magnitude);
                        high = high.min((target + 2.5) / magnitude);
                        if low > high {
                            continue 'kernel;
                        }
                    }
                }
            }
            if low <= 0.0 {
                continue;
            }
            // The clipped tap can be any byte; the fitted weight still bounds
            // how much new content can have appeared at the edge.
            for (edge, neighbor) in [(0, down), (end, end - up)] {
                if (edge == 0 && up == 0) || edge == self.a.len() {
                    continue;
                }
                for pixel in (0..row).step_by(4) {
                    for j in pixel..pixel + 3 {
                        let i = edge + j;
                        let change = self.b[i] as f64 - self.a[i] as f64;
                        let base = self.a[neighbor + j] as f64 - 2.0 * self.a[i] as f64;
                        let smallest = (low * base).min(high * base) - 2.5;
                        let largest = (low * (base + 255.0)).max(high * (base + 255.0)) + 2.5;
                        if change < smallest || change > largest {
                            continue 'kernel;
                        }
                    }
                }
            }
            return true;
        }
        false
    }
}

/// # Safety
/// Both views must be readable for this call.
#[no_mangle]
pub unsafe extern "C" fn sm_scroll_resampled(a: FrameView, b: FrameView) -> bool {
    Pair::from_views(&a, &b).is_some_and(|pair| pair.resampled())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::frame::RGBA8;
    const W: usize = 116;
    const H: usize = 90;

    fn page(dx: usize, dy: usize, contrast: bool) -> Vec<u8> {
        let mut out = Vec::new();
        for y in 0..H {
            for x in 0..W {
                let moves = (12..W - 12).contains(&x) && (12..H - 12).contains(&y);
                let (i, j) = if moves { (x + dx, y + dy) } else { (x, y) };
                let v = (i as u32).wrapping_mul(747796405) ^ (j as u32).wrapping_mul(2891336453);
                let [r, g, b, _] = (v ^ (v >> 16)).wrapping_mul(2246822519).to_le_bytes();
                let ink = |c: u8| {
                    if !contrast {
                        c
                    } else if moves {
                        c / 3
                    } else {
                        170 + c / 3
                    }
                };
                out.extend_from_slice(&[ink(r), ink(g), ink(b), 255]);
            }
        }
        out
    }

    fn view(p: &[u8]) -> FrameView {
        FrameView {
            data: p.as_ptr(),
            len: p.len(),
            stride: W * 4,
            width: W as u32,
            height: H as u32,
            format: RGBA8,
        }
    }

    #[test]
    fn sparse_chat_keeps_blank_margins_but_excludes_a_fixed_sidebar() {
        for mirrored in [false, true] {
            for sidebar in [false, true] {
                let frame = |offset: usize| {
                    let mut bytes = vec![29; W * H * 4];
                    for y in 0..H {
                        for x in 0..W {
                            let col = if mirrored { W - 1 - x } else { x };
                            let i = (y * W + col) * 4;
                            bytes[i + 3] = 255;
                            if x < 24 {
                                bytes[i] = ((y + offset) * 43 + x) as u8;
                            } else if sidebar
                                || (x >= W - 3 && (20..50).contains(&y))
                                || (x >= W - 25 && y < 10)
                            {
                                bytes[i] = (y * 53) as u8;
                            }
                        }
                    }
                    bytes
                };
                let (a, b) = (frame(0), frame(7));
                for (first, second, d) in [(&a, &b, 7), (&b, &a, -7)] {
                    let r = unsafe { sm_vertical_region(view(first), view(second), d) };
                    assert_eq!(r.width, if sidebar { 24 } else { W as u32 });
                    assert_eq!(
                        r.x,
                        if sidebar && mirrored {
                            W as u32 - 24
                        } else {
                            0
                        }
                    );
                }
            }
        }
    }

    #[test]
    fn finds_bidirectional_content_inside_fixed_shell() {
        let seed = page(20, 20, true);
        for (x, y, axis) in [(20, 31, 1), (20, 9, 1), (31, 20, 2), (9, 20, 2)] {
            let current = page(x, y, true);
            let layout = unsafe { sm_scroll_layout(view(&seed), view(&current), true) };
            assert_eq!(
                layout,
                ScrollLayout {
                    axis,
                    region: PixelRect {
                        x: 12,
                        y: 12,
                        width: 92,
                        height: 66
                    }
                }
            );
        }
    }

    #[test]
    fn noisy_edge_matches_the_original_conservative_extent() {
        // No distinct colour bands. The 0.9.0 Swift probe extends the
        // uncertain trailing strip rather than clipping possible content.
        let seed = page(20, 20, false);
        for (dx, left) in [(31, 12), (9, 0)] {
            let frame = page(dx, 20, false);
            let layout = unsafe { sm_scroll_layout(view(&seed), view(&frame), true) };
            assert_eq!(
                layout,
                ScrollLayout {
                    axis: 2,
                    region: PixelRect {
                        x: left,
                        y: 12,
                        width: 104,
                        height: 66
                    }
                }
            );
        }
    }

    #[test]
    fn rejects_truncated_mismatched_and_noncanonical_views() {
        let seed = page(20, 20, true);
        let a = view(&seed);
        for b in [
            view(&seed[..seed.len() - 1]),
            FrameView { height: 1, ..a },
            FrameView {
                stride: W * 4 + 1,
                ..a
            },
            FrameView { format: 2, ..a },
        ] {
            unsafe {
                assert_eq!(sm_scroll_layout(a, b, true), ScrollLayout::default());
                assert_eq!(sm_vertical_region(a, b, 5), PixelRect::default());
                assert!(!sm_scroll_resampled(a, b));
            }
        }
        assert_eq!(
            unsafe { sm_vertical_region(a, a, i32::MIN) }.width,
            W as u32
        );
    }

    #[test]
    fn distinguishes_resampling_from_new_edge_pixels() {
        let seed = page(0, 0, false);
        let mut next = seed.clone();
        for i in W * 4..seed.len() {
            next[i] = ((seed[i] as u16 * 3 + seed[i - W * 4] as u16) / 4) as u8;
        }
        assert!(unsafe { sm_scroll_resampled(view(&seed), view(&next)) });
        next[0] = 255;
        assert!(!unsafe { sm_scroll_resampled(view(&seed), view(&next)) });
    }
}
