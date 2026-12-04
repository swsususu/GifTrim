// Minimal C bridge to the libvpx decoders (VP8 / VP9). See include/vpx_bridge.h.
#include "vpx_bridge.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <vpx/vp8dx.h>
#include <vpx/vpx_decoder.h>
#include <vpx/vpx_image.h>

struct GVpxDecoder {
    vpx_codec_ctx_t ctx;
    char error[512];
};

static void set_error(GVpxDecoder *d, const char *fallback) {
    const char *detail = vpx_codec_error_detail(&d->ctx);
    const char *message = vpx_codec_error(&d->ctx);
    snprintf(d->error, sizeof(d->error), "%s", detail ? detail : (message ? message : fallback));
}

GVpxDecoder *gvpx_decoder_create(int vp9, int threads) {
    GVpxDecoder *d = (GVpxDecoder *)calloc(1, sizeof(GVpxDecoder));
    if (!d) return NULL;
    vpx_codec_dec_cfg_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.threads = threads > 0 ? (unsigned int)threads : 1;
    vpx_codec_iface_t *iface = vp9 ? vpx_codec_vp9_dx() : vpx_codec_vp8_dx();
    if (vpx_codec_dec_init(&d->ctx, iface, &cfg, 0) != VPX_CODEC_OK) {
        free(d);
        return NULL;
    }
    return d;
}

int gvpx_decoder_decode(GVpxDecoder *d, const uint8_t *data, size_t size,
                        int64_t timestampMs, GVpxFrameCallback callback, void *opaque) {
    if (!d || !data || size == 0) return -1;
    d->error[0] = '\0';
    // libvpx hands user_priv back with each output picture; +1 keeps 0 distinguishable from "unset".
    void *priv = (void *)(intptr_t)(timestampMs + 1);
    vpx_codec_err_t err = vpx_codec_decode(&d->ctx, data, (unsigned int)size, priv, 0);
    if (err != VPX_CODEC_OK) {
        set_error(d, "vpx_codec_decode failed");
        return -1;
    }

    vpx_codec_iter_t iter = NULL;
    vpx_image_t *img;
    while ((img = vpx_codec_get_frame(&d->ctx, &iter)) != NULL) {
        // GifTrim's conversion path is 4:2:0; VP9 profiles 1/2 (4:2:2 / 4:4:4) are not supported.
        if (img->x_chroma_shift != 1 || img->y_chroma_shift != 1) {
            snprintf(d->error, sizeof(d->error), "unsupported chroma subsampling");
            return -1;
        }
        if (img->planes[0] == NULL || img->planes[1] == NULL || img->planes[2] == NULL) {
            snprintf(d->error, sizeof(d->error), "decoder returned an empty picture");
            return -1;
        }
        GVpxFrame frame;
        memset(&frame, 0, sizeof(frame));
        frame.y = img->planes[0];
        frame.u = img->planes[1];
        frame.v = img->planes[2];
        frame.yStride = img->stride[0];
        frame.uStride = img->stride[1];
        frame.vStride = img->stride[2];
        frame.width = (int)img->d_w;
        frame.height = (int)img->d_h;
        frame.bitDepth = img->bit_depth > 0 ? img->bit_depth : 8;
        frame.fullRange = img->range == VPX_CR_FULL_RANGE;
        switch (img->cs) {
            case VPX_CS_BT_601: frame.matrix = 0; break;
            case VPX_CS_BT_709: frame.matrix = 1; break;
            case VPX_CS_BT_2020: frame.matrix = 2; break;
            case VPX_CS_SRGB: frame.matrix = 3; break;
            default: frame.matrix = -1; break;
        }
        intptr_t ts = (intptr_t)img->user_priv;
        if (ts > 0) {
            frame.timestampMs = (int64_t)(ts - 1);
            frame.timestampEstimated = 0;
        } else {
            // Frame threading or a decoder that does not forward user_priv: fall back to the
            // timestamp of the packet that produced this picture.
            frame.timestampMs = timestampMs;
            frame.timestampEstimated = 1;
        }
        callback(opaque, &frame);
    }
    return 0;
}

const char *gvpx_decoder_error(GVpxDecoder *d) {
    return d && d->error[0] ? d->error : "";
}

void gvpx_decoder_destroy(GVpxDecoder *d) {
    if (!d) return;
    vpx_codec_destroy(&d->ctx);
    free(d);
}
