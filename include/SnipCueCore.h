#ifndef SNIPCUE_CORE_H
#define SNIPCUE_CORE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

#define SM_ABI_VERSION 1u
uint32_t sm_abi_version(void);

/* Buffers are borrowed only during a call. The owner guarantees that each
   pointer addresses the declared byte count, with no concurrent mutation.
   Top-left origin, positive stride in bytes; no colour or alpha conversion. */
#define SM_RGBA8 1u
#define SM_BGRA8 2u
typedef struct SMFrameView {
    const uint8_t *data;
    size_t len, stride;
    uint32_t width, height, format;
} SMFrameView;
typedef struct SMPixelRect {
    uint32_t x, y, width, height;
} SMPixelRect;
/* Crop, optionally exchange axes (not a rotation), write packed RGBA8.
   Output must not alias input. Invalid arguments leave output untouched. */
bool sm_copy_rgba(SMFrameView frame, SMPixelRect rect, bool transpose,
                  uint8_t *output, size_t output_len);

/* Registration uses equal, tightly packed RGBA8 frames, at most 32768 per axis.
   Returned rectangles are in original source pixels. Invalid input gives
   unknown layout, empty region or false respectively. */
#define SM_AXIS_UNKNOWN 0u
#define SM_AXIS_VERTICAL 1u
#define SM_AXIS_HORIZONTAL 2u
typedef struct SMScrollLayout {
    SMPixelRect region;
    uint32_t axis;
} SMScrollLayout;
SMScrollLayout sm_scroll_layout(SMFrameView first, SMFrameView second, bool discover_viewport);
SMPixelRect sm_vertical_region(SMFrameView first, SMFrameView second, int32_t delta);
bool sm_scroll_resampled(SMFrameView first, SMFrameView second);

typedef struct SMScrollEstimate {
    int32_t displacement;
    uint32_t reason; /* 0 matched, 1 stationary, 2 invalid, 3 texture, 4 candidate, 5 ambiguity, 6 verification */
    uint32_t overlap_rows;
    uint32_t evidence_rows;
    uint32_t agreeing_rows;
    uint32_t candidate_count;
    float quality;
    float alternative_quality;
    float elapsed_ms;
    /* Smoothed thin-line luminance phase, for diagnostics. */
    float phase_residual;
    uint32_t phase_frames; /* contributing frames in phase_residual, max 64 */
    /* Thin-line phase measured in the incoming frame, in pixels. */
    float frame_phase;
} SMScrollEstimate;
/* phase_state: pointer to a caller-owned i64 holding the session phase
   window; zero it when starting a new capture, pass NULL for stateless. */
SMScrollEstimate sm_estimate_scroll_diagnostics(const uint8_t *first, size_t first_len, const uint8_t *second, size_t second_len, uint32_t width, uint32_t height, int64_t *phase_state);
int32_t sm_estimate_scroll(const uint8_t *first, size_t first_len, const uint8_t *second, size_t second_len, uint32_t width, uint32_t height);
bool sm_mosaic_rgba(uint8_t *data, size_t len, uint32_t width, uint32_t height, uint32_t x, uint32_t y, uint32_t w, uint32_t h, uint32_t block);
uint32_t sm_detect_overlap_checked(const uint8_t *first, size_t first_len, const uint8_t *second, size_t second_len,
                                   uint32_t width, uint32_t height, uint32_t minimum, uint32_t maximum);
/* Legacy only: caller must guarantee width * height * 4 bytes per buffer. */
uint32_t sm_detect_overlap(const uint8_t *first, const uint8_t *second, uint32_t width, uint32_t height, uint32_t minimum, uint32_t maximum);
/* On success release the result exactly once with sm_free_bytes and output_len. */
uint8_t *sm_stitch_rgba(const uint8_t *first, size_t first_len, uint32_t first_height, const uint8_t *second, size_t second_len, uint32_t second_height, uint32_t width, uint32_t overlap, size_t *output_len);
void sm_free_bytes(uint8_t *data, size_t len);
bool sm_save_rgba(const char *path, const uint8_t *pixels, size_t len, uint32_t width, uint32_t height, bool jpeg, uint8_t quality, bool overwrite);
/* Input paths are UTF-8 C strings. Release the non-null result with sm_free_string. */
char *sm_unique_path(const char *directory, bool jpeg);
void sm_free_string(char *value);
#ifdef __cplusplus
}
#endif
#endif
