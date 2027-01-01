//! Borrowed top-down image buffers. Only the platform adapter knows about
//! screen surfaces. No retained pointers, colour conversion or alpha changes.
use std::slice;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FrameView {
    pub data: *const u8,
    pub len: usize,
    pub stride: usize,
    pub width: u32,
    pub height: u32,
    pub format: u32,
}

pub const RGBA8: u32 = 1;
pub const BGRA8: u32 = 2;

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PixelRect {
    pub x: u32,
    pub y: u32,
    pub width: u32,
    pub height: u32,
}

impl PixelRect {
    pub fn size(self) -> Option<usize> {
        super::bytes_len(self.width, self.height)
    }

    fn fits(self, frame: &FrameView) -> bool {
        self.width <= frame.width
            && self.height <= frame.height
            && self.x <= frame.width - self.width
            && self.y <= frame.height - self.height
    }
}

impl FrameView {
    /// # Safety
    /// The caller owns readable storage of at least len bytes for the duration
    /// of the borrow. Padding after the last row is optional.
    unsafe fn bytes(&self) -> Option<&[u8]> {
        let row = super::bytes_len(self.width, 1)?;
        if self.data.is_null() || !matches!(self.format, RGBA8 | BGRA8) || self.stride < row {
            return None;
        }
        let last = self.height.checked_sub(1)? as usize;
        let required = last.checked_mul(self.stride)?.checked_add(row)?;
        if required > self.len || required > isize::MAX as usize {
            return None;
        }
        Some(slice::from_raw_parts(self.data, required))
    }

    pub unsafe fn packed_rgba(&self) -> Option<&[u8]> {
        if self.format != RGBA8 || self.stride != super::bytes_len(self.width, 1)? {
            return None;
        }
        self.bytes()
    }
}

// Both the caller-owned C output and the internal motion probe use this path.
pub fn copy_pixels(
    input: &[u8],
    stride: usize,
    bgra: bool,
    rect: PixelRect,
    transpose: bool,
    output: &mut [u8],
) {
    let (w, h) = (rect.width as usize, rect.height as usize);
    let input = &input[rect.y as usize * stride + rect.x as usize * 4..];
    if !transpose {
        for (src, dst) in input.chunks(stride).zip(output.chunks_exact_mut(w * 4)) {
            if bgra {
                for (s, d) in src.chunks_exact(4).zip(dst.chunks_exact_mut(4)) {
                    d.copy_from_slice(&[s[2], s[1], s[0], s[3]]);
                }
            } else {
                dst.copy_from_slice(&src[..w * 4]);
            }
        }
        return;
    }
    // Keep writes local when exchanging axes for horizontal registration.
    for top in (0..h).step_by(32) {
        for left in (0..w).step_by(32) {
            for y in top..(top + 32).min(h) {
                for x in left..(left + 32).min(w) {
                    let i = y * stride + x * 4;
                    let j = (x * h + y) * 4;
                    let pixel = &mut output[j..j + 4];
                    pixel.copy_from_slice(&input[i..i + 4]);
                    if bgra {
                        pixel.swap(0, 2);
                    }
                }
            }
        }
    }
}

/// # Safety
/// Input and output must describe live, disjoint buffers for this call.
#[no_mangle]
pub unsafe extern "C" fn sm_copy_rgba(
    frame: FrameView,
    rect: PixelRect,
    transpose: bool,
    output: *mut u8,
    output_len: usize,
) -> bool {
    let Some(size) = rect.size() else {
        return false;
    };
    if !rect.fits(&frame) || output.is_null() || output_len < size {
        return false;
    }
    let Some(input) = frame.bytes() else {
        return false;
    };
    let dst = slice::from_raw_parts_mut(output, size);
    copy_pixels(
        input,
        frame.stride,
        frame.format == BGRA8,
        rect,
        transpose,
        dst,
    );
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn padded_last_row_crop_and_transpose() {
        let data = [
            0, 0, 0, 0, 3, 2, 1, 4, 7, 6, 5, 8, 99, 99, 0, 0, 0, 0, 11, 10, 9, 12, 15, 14, 13, 16,
        ];
        let view = FrameView {
            data: data.as_ptr(),
            len: data.len(),
            stride: 14,
            width: 3,
            height: 2,
            format: BGRA8,
        };
        let rect = PixelRect {
            x: 1,
            y: 0,
            width: 2,
            height: 2,
        };
        let mut out = [0xaa; 17];
        unsafe {
            assert!(sm_copy_rgba(view, rect, false, out.as_mut_ptr(), out.len()));
            assert_eq!(
                out,
                [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 0xaa]
            );
            assert!(sm_copy_rgba(view, rect, true, out.as_mut_ptr(), out.len()));
            assert_eq!(
                out,
                [1, 2, 3, 4, 9, 10, 11, 12, 5, 6, 7, 8, 13, 14, 15, 16, 0xaa]
            );
        }
    }

    #[test]
    fn invalid_view_leaves_output_intact() {
        let input = [0u8; 16];
        let view = FrameView {
            data: input.as_ptr(),
            len: 16,
            stride: 8,
            width: 2,
            height: 2,
            format: RGBA8,
        };
        let rect = PixelRect {
            x: 0,
            y: 0,
            width: 2,
            height: 2,
        };
        let mut out = [7; 16];
        unsafe {
            for bad in [
                FrameView {
                    data: std::ptr::null(),
                    ..view
                },
                FrameView { len: 15, ..view },
                FrameView { stride: 7, ..view },
                FrameView {
                    stride: usize::MAX,
                    ..view
                },
                FrameView { format: 3, ..view },
                FrameView { height: 0, ..view },
            ] {
                assert!(!sm_copy_rgba(bad, rect, false, out.as_mut_ptr(), 16));
            }
            for bad in [
                PixelRect { width: 0, ..rect },
                PixelRect {
                    x: u32::MAX,
                    ..rect
                },
                PixelRect { y: 1, ..rect },
            ] {
                assert!(!sm_copy_rgba(view, bad, false, out.as_mut_ptr(), 16));
            }
            assert!(!sm_copy_rgba(view, rect, false, out.as_mut_ptr(), 15));
            assert!(!sm_copy_rgba(view, rect, false, std::ptr::null_mut(), 16));
        }
        assert_eq!(out, [7; 16]);
    }
}
