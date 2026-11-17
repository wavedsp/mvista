#!/bin/bash
# Builds an LGPL-only, decode-only FFmpeg as universal (arm64 + x86_64) shared
# libraries into third_party/ffmpeg/install. The release tarball is kept in
# third_party/ffmpeg as the corresponding source for the bundled libraries.
set -e

VERSION="${FFMPEG_VERSION:-9.0.2}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIR="$ROOT/third_party/ffmpeg"
TARBALL="$DIR/ffmpeg-$VERSION.tar.xz"
WORK="${FFMPEG_WORK:-$DIR/work}"
INSTALL="$DIR/install"
JOBS="$(sysctl -n hw.ncpu)"
LIBS="avutil swresample swscale avcodec avformat"

mkdir -p "$DIR"
if [ ! -f "$TARBALL" ]; then
    curl -fL "https://ffmpeg.org/releases/ffmpeg-$VERSION.tar.xz" -o "$TARBALL.part"
    mv "$TARBALL.part" "$TARBALL"
fi

for ARCH in arm64 x86_64; do
    SRC="$WORK/src-$ARCH"
    PREFIX="$WORK/prefix-$ARCH"
    rm -rf "$SRC" "$PREFIX"
    mkdir -p "$SRC"
    tar -xf "$TARBALL" -C "$SRC" --strip-components 1
    EXTRA=()
    if [ "$ARCH" != "$(uname -m)" ]; then EXTRA+=(--enable-cross-compile); fi
    (
        cd "$SRC"
        PKG_CONFIG_LIBDIR=/nonexistent ./configure \
            --prefix="$PREFIX" --arch="$ARCH" --target-os=darwin "${EXTRA[@]}" \
            --cc="clang -arch $ARCH -mmacosx-version-min=12.0" \
            --extra-ldflags="-arch $ARCH -mmacosx-version-min=12.0" \
            --enable-shared --disable-static --install-name-dir=@rpath \
            --disable-programs --disable-doc --disable-avdevice --disable-avfilter \
            --disable-network --disable-encoders --disable-muxers --disable-filters \
            --disable-outdevs --disable-indevs \
            --disable-autodetect --enable-videotoolbox --enable-audiotoolbox --enable-zlib --enable-bzlib \
            --disable-debug --enable-pic
        make -j"$JOBS"
        make install
    )
done

rm -rf "$INSTALL"
mkdir -p "$INSTALL/lib"
cp -R "$WORK/prefix-arm64/include" "$INSTALL/include"
for LIB in $LIBS; do
    # Files are named after their @rpath install names (libavcodec.63.dylib) so the app bundle can copy them as-is.
    NAME="$(basename "$(otool -D "$WORK/prefix-arm64/lib/lib$LIB.dylib" | tail -1)")"
    lipo -create "$WORK/prefix-arm64/lib/lib$LIB.dylib" "$WORK/prefix-x86_64/lib/lib$LIB.dylib" -output "$INSTALL/lib/$NAME"
    ln -sf "$NAME" "$INSTALL/lib/lib$LIB.dylib"
done
rm -rf "$WORK"
echo "FFmpeg $VERSION installed in $INSTALL"
