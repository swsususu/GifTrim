# WebM test fixtures

Small, deterministic WebM files used by `WebMTests`.

| File | Content |
|---|---|
| `test-vp8.webm` | VP8, 320×180, 30 fps, 2 s (60 frames) |
| `test-vp9.webm` | Same frames encoded as VP9 |
| `test-unknown-size.webm` | VP8, using EBML “unknown size” Segment/Cluster (streamed layout) |

The picture is a blue background (BT.601 studio range), a red square in the top-left quarter and a
white marker moving across the middle, so tests can check orientation, colors, timing and GIF
export without a screen recording.

They were produced with libvpx's VP8/VP9 encoders and a minimal WebM muxer; there is no audio
track. Keep them small (tens of KB) and byte-stable: `WebMTests` samples pixels and frame counts
from them.
