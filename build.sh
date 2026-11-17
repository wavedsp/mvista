#!/bin/bash

set -e

ARCH="${ARCH:-$(uname -m)}"
BUILD_DIR="${BUILD_DIR:-build}"
CONFIG="${CONFIG:-Release}"
CLEAN=0

while [ $# -gt 0 ]; do
    case "$1" in
        --arm) ARCH="arm64" ;;
        --intel) ARCH="x86_64" ;;
        --universal) ARCH="arm64;x86_64" ;;
        --clean) CLEAN=1 ;;
        -h|--help)
            echo "Usage: ./build.sh [--arm|--intel|--universal] [--clean]"
            exit 0
            ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
    shift
done

if [ "$CLEAN" -eq 1 ]; then
    rm -rf "$BUILD_DIR"
fi

FFMPEG_LIB=third_party/ffmpeg/install/lib
FFMPEG_OK=1
for LIB in avutil swresample swscale avcodec avformat; do
    REAL="$(ls "$FFMPEG_LIB"/lib$LIB.[0-9]*.dylib 2>/dev/null | head -1)"
    if [ -z "$REAL" ] || [ ! -s "$REAL" ]; then FFMPEG_OK=0; break; fi
    # Copies that do not keep symlinks (zip tools, cloud folders) leave lib$LIB.dylib as an empty file.
    if [ ! -L "$FFMPEG_LIB/lib$LIB.dylib" ]; then ln -sf "$(basename "$REAL")" "$FFMPEG_LIB/lib$LIB.dylib"; fi
done
if [ "$FFMPEG_OK" -eq 0 ]; then
    ./tools/build-ffmpeg.sh
fi

cmake -S . -B "$BUILD_DIR" \
    -DCMAKE_BUILD_TYPE="$CONFIG" \
    -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=12.0
cmake --build "$BUILD_DIR" --config "$CONFIG" --parallel

for APP in mvista MacIPV MacVMP; do
    echo "App: $BUILD_DIR/$APP.app"
done
echo "Launch: open $BUILD_DIR/mvista.app (or MacIPV.app, MacVMP.app)"

