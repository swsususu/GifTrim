#!/usr/bin/env bash
# Builds libvpx (VP8/VP9 decoders) as a universal static library for macOS 14+.
# The app only links the decoders; tools, examples and the WebM demuxer are disabled.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/Vendor/libvpx"
OUT="$ROOT/Vendor/lib"
BUILD="$ROOT/Vendor/libvpx-build"
export MACOSX_DEPLOYMENT_TARGET=14.0

if [ ! -f "$SRC/configure" ]; then
  git -C "$ROOT" submodule update --init Vendor/libvpx
fi

ARCHS=(${LIBVPX_ARCHS:-arm64 x86_64})
LIBS=()
mkdir -p "$OUT" "$BUILD"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"

for arch in "${ARCHS[@]}"; do
  case "$arch" in
    arm64) target="arm64-darwin24-gcc" ;;
    x86_64) target="x86_64-darwin24-gcc" ;;
    *) echo "error: unsupported arch $arch (use arm64 or x86_64)" >&2; exit 1 ;;
  esac
  if [ "$arch" = "x86_64" ] && ! command -v nasm >/dev/null 2>&1; then
    echo "error: building libvpx for x86_64 needs nasm (brew install nasm)" >&2
    exit 1
  fi
  dir="$BUILD/$arch"
  mkdir -p "$dir"
  if [ ! -f "$dir/Makefile" ]; then
    (cd "$dir" && "$SRC/configure" \
      --target="$target" \
      --disable-shared --enable-static \
      --disable-examples --disable-tools --disable-docs --disable-unit-tests \
      --disable-webm-io --disable-libyuv \
      --enable-vp8 --enable-vp9 \
      --enable-runtime-cpu-detect --enable-multithread \
      --prefix="$dir/prefix" > "$dir/configure.log" 2>&1)
  fi
  make -C "$dir" -j"$JOBS" > "$dir/make.log" 2>&1
  LIBS+=("$dir/libvpx.a")
done

lipo -create "${LIBS[@]}" -output "$OUT/libvpx.a"

# Public headers used by Sources/CVpx (the bridge hides the rest of libvpx from Swift).
mkdir -p "$ROOT/Sources/CVpx/vpx-include/vpx"
for header in vp8.h vp8dx.h vpx_codec.h vpx_decoder.h vpx_image.h vpx_integer.h vpx_frame_buffer.h; do
  cp "$SRC/vpx/$header" "$ROOT/Sources/CVpx/vpx-include/vpx/$header"
done
echo "Built $OUT/libvpx.a ($(lipo -archs "$OUT/libvpx.a"))"
