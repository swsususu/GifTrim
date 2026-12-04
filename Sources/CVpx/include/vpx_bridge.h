// Minimal C bridge to the libvpx decoders (VP8 / VP9).
//
// libvpx keeps most of its state in a large, versioned struct; exposing it to Swift is fragile.
// This wrapper hides the codec context and hands decoded frames to a callback with plain YUV
// plane pointers, so GifTrimCore only sees a tiny, stable interface.
#ifndef GIFTRIM_VPX_BRIDGE_H
#define GIFTRIM_VPX_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

typedef struct GVpxDecoder GVpxDecoder;

/// One decoded picture (always 4:2:0; planes stay valid until the next decode call).
typedef struct {
    const uint8_t *y;
    const uint8_t *u;
    const uint8_t *v;
    int yStride;
    int uStride;
    int vStride;
    int width;
    int height;
    /// 8 or 10/12 for high-bit-depth VP9 (planes are uint16 then).
    int bitDepth;
    /// 1 = full range, 0 = studio ("limited") range.
    int fullRange;
    /// 0 = BT.601, 1 = BT.709, 2 = BT.2020, 3 = sRGB, -1 = unknown.
    int matrix;
    /// Presentation timestamp handed to gvpx_decoder_decode, in milliseconds.
    int64_t timestampMs;
    /// 1 when libvpx could not attribute a timestamp (the value is then a best guess).
    int timestampEstimated;
} GVpxFrame;

typedef void (*GVpxFrameCallback)(void *opaque, const GVpxFrame *frame);

/// Creates a decoder; `vp9` selects the codec, `threads` 0 means "auto" (libvpx picks).
/// Returns NULL on failure (out of memory / unknown codec).
GVpxDecoder *gvpx_decoder_create(int vp9, int threads);

/// Decodes one compressed frame from `data`. Every picture it produces is passed to `callback`.
/// Returns 0 on success, -1 on a fatal decode error (see gvpx_decoder_error).
int gvpx_decoder_decode(GVpxDecoder *decoder, const uint8_t *data, size_t size,
                        int64_t timestampMs, GVpxFrameCallback callback, void *opaque);

/// Human-readable description of the last error, or "" if there was none.
const char *gvpx_decoder_error(GVpxDecoder *decoder);

void gvpx_decoder_destroy(GVpxDecoder *decoder);

#endif /* GIFTRIM_VPX_BRIDGE_H */
