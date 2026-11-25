# MVista

MVista is the native macOS port of WVista: a folder-based image and video viewer
with a layout intentionally close to WVista (and its Linux port XVista). It uses
AppKit for the UI, ImageIO for still images and AVFoundation for video playback,
with a bundled FFmpeg 9.0.2 for the containers and codecs AVFoundation cannot play.

The same code base builds three app bundles, like WVista, WinIPV and WinVMP on
Windows:

| Bundle | Name | Shows | Bundle identifier | Settings |
| --- | --- | --- | --- | --- |
| `mvista.app` | MVista | Images and videos | `org.tianwang.mvista` | `~/.mvista` |
| `MacIPV.app` | MacIPV - Image and Photo Viewer for macOS | Images only | `org.tianwang.macipv` | `~/.macipv` |
| `MacVMP.app` | MacVMP - Movie and Video Player for macOS | Videos only | `org.tianwang.macvmp` | `~/.macvmp` |

MacIPV and MacVMP hide the Images / Videos switch and the controls of the other
kind, list only their own kind in folders, offer only their own extensions in
Open and Finder's Open With, and refuse a file of the other kind ("MacIPV opens
images only. Open videos with MacVMP or MVista."). The products are described
in `src/ProductNames.h` and `src/Product.h`; each bundle compiles only
`src/main.mm` and `src/CurrentProduct.mm` with its `MVISTA_PRODUCT`.

## Features

- Folder sidebar with Images / Videos switching, `..` navigation and three
  remembered folder tabs at the bottom
- Auto, actual size (1:1) and Fit image display, with neighbor prefetching for
  fast previous/next browsing. Auto (the default) shows an image 1:1 when it fits
  the view and fits larger ones; the current mode is the pressed button
- Image zoom from a quarter of the fitted size to 3200% with Control or Command +
  scroll (around the pointer), pinch, or Command-= / Command--; zoom steps stop at
  100% and at the fitted size. While zoomed, no sizing button is pressed. Images
  larger than the view can be dragged, scrolled or moved with W/A/S/D or
  Control/Option-arrows; zooming
  beyond the preview decodes the image at full size (up to 24 megapixels)
- Images: JPEG, HEIC/HEIF, PNG, BMP, WebP, AVIF, GIF, TIFF, JPEG XL, HDR and EXR
  (whatever ImageIO on the running macOS can decode), plus JFIF, ICO, ICNS, PSD,
  TGA, JPEG 2000 and camera RAW (DNG, CR2, CR3, NEF, NRW, ARW, ORF, RW2, RAF,
  PEF, SRW) where ImageIO supports them
- Videos: MP4, M4V, MOV, MPEG and 3GP/3G2 through AVFoundation; MKV, WebM, AVI,
  WMV/ASF, FLV/F4V, OGV, VOB, MXF and
  MPEG transport streams (TS, M2TS, MTS) through FFmpeg (H.264, HEVC and VP9
  use VideoToolbox only where the Mac has a hardware decoder; VP9 on Intel Macs
  is decoded by FFmpeg in software). VP8 and VP9 files in MP4 go straight to
  FFmpeg, and files that AVFoundation fails to open are retried with FFmpeg.
  AV1 plays only with a hardware AV1 decoder (Apple M3 or later) and only in
  Main profile (4:2:0, 8/10-bit); other AV1 is reported as not supported
- Video seeking, five-second skips, frame stepping, volume with 1% steps up to
  125% (above 100% the audio is amplified digitally to lift quietly mastered
  clips; loud sources may clip), mute
  and in-order / loop / shuffle / random / repeat-one / single-file playback
- File information panel: format, size, bit depth, color pipeline (ICC and
  HDR-to-SDR mapping), video/audio codec details and decoder; expandable
  EXIF / media metadata that can be copied
- Embedded subtitle tracks (including SRT, ASS and WebVTT text tracks inside
  MKV/WebM) plus external SRT/ASS subtitles
- Resume the last folder, file and video position on launch
- Separate window placement for images and videos; native fullscreen with
  auto-hiding controls
- Follow macOS appearance or choose Light/Dark, with Blue, Green, Red, Purple and
  Grey accents; selection, buttons and sliders share the accent
- Drag and drop files or folders onto the view; Finder Open With registration
- Help > MVista Help (MacIPV Help, MacVMP Help; ⌘?) opens a scrollable guide to
  folders and tabs, picture sizing, video playback, playing order and all
  shortcut keys; each app shows only the parts that apply to it, in the
  current appearance and accent

## Shortcuts

| Key | Action |
| --- | --- |
| Space | Play / pause |
| Left / Right | Previous / next image; seek five seconds in videos |
| Command-Left / Right | Previous / next file |
| `.` / `,` | Next / previous frame |
| Command-0 or Control-Return / `0` / `1` | Auto / Fit / actual size |
| Command-= / Command-- | Zoom in / out (also Control-scroll, Command-scroll, pinch) |
| W / A / S / D, Control-arrows, Option-arrows | Move an image larger than the view |
| I | Toggle file information |
| F5 | Refresh folder |
| F11 | Fullscreen (Escape leaves) |
| Command-O / Shift-Command-O | Open file / folder |
| Command-N | New window |
| Command-? | Help |

Click a video to pause or resume it; in fullscreen the controls appear while
it is paused. Double-click the view to enter or leave fullscreen. Clicking an
image in fullscreen shows or hides the controls.

## Build

Requirements:

- macOS 12 or later
- Xcode command line tools (`xcode-select --install`)
- CMake 3.20 or later (`brew install cmake`)
- `nasm` (`brew install nasm`), needed by FFmpeg's x86_64 assembly. The first
  build runs `tools/build-ffmpeg.sh`, which compiles a universal (arm64 and
  x86_64), decode-only FFmpeg into `third_party/ffmpeg/install`, so `nasm` is
  needed even on Apple silicon and for arm64-only app builds. Without it
  FFmpeg's configure stops with `nasm not found or too old`. Later builds reuse
  the installed libraries and do not need `nasm` again; delete
  `third_party/ffmpeg/install` to rebuild FFmpeg.
- An internet connection for that first FFmpeg build, unless
  `third_party/ffmpeg/ffmpeg-9.0.2.tar.xz` is already present

```bash
./build.sh                                     # native architecture
BUILD_DIR=build-universal ./build.sh --universal   # arm64 + x86_64
open build/mvista.app                          # or build/MacIPV.app, build/MacVMP.app
```

Each build produces `mvista.app`, `MacIPV.app` and `MacVMP.app` in the build
directory, each with its own icon (MacIPV shares the MVista artwork, MacVMP uses
`assets/macvmp.svg`, the WinVMP icon) and its own copy of FFmpeg.

Tests (core logic, a UI self-test and icon check per app):

```bash
cmake -S . -B build -DMVISTA_BUILD_TESTS=ON
cmake --build build
ctest --test-dir build
```

The tests are `core`, `ui-mvista`, `ui-MacIPV`, `ui-MacVMP`, `icon-mvista`,
`icon-MacIPV` and `icon-MacVMP`. The UI self-test (`--self-test`) uses a
temporary settings directory; MacIPV checks that videos are refused and MacVMP
that images are. Set `MVISTA_TEST_VIDEO` to an MKV, WebM, AVI or WMV file to also check FFmpeg
playback, seeking, pausing and frame stepping; also set `MVISTA_TEST_SUBTITLE`
to the embedded subtitle text expected at the middle of that video. Set
`MVISTA_TEST_AV_VIDEO` to an MP4 or MOV file to check that AVFoundation video is
drawn, including after the file is reopened.

## Settings

Settings are stored as JSON in `~/.mvista/settings.json` (`~/.macipv` for
MacIPV, `~/.macvmp` for MacVMP; folder tabs, last
file, video position, window placement, theme, accent and playback mode) using
WVista's field names. Use `--settings-dir DIR` to run with a different location.
Settings that name the other kind (copied from MVista, for example) are reset
to the product's kind, and its remembered file and folder are dropped.

### Supported formats

On first run, after an upgrade, or with Options > Detect Supported Formats, the
app checks a fixed candidate list (`src/FormatProbe.mm`) against what this Mac
can open: ImageIO's type identifiers for images, AVFoundation's audiovisual
types plus the bundled FFmpeg demuxers for video. The result is saved in
`settings.json` as `FormatCapabilities` (`ProbeVersion`, `AppVersion`,
`ImageExtensions` / `VideoExtensions`) and decides what folders list and what
Open, drag and drop and Finder's Open accept. Finder's Open With registration
keeps the static lists in `src/Media.mm`, which are also the fallback when
detection finds nothing.

## Differences from WVista

- Decoding uses ImageIO, AVFoundation and FFmpeg instead of WIC and Media
  Foundation. In the FFmpeg path, embedded text subtitles are read in the
  background and appear as they are found; bitmap subtitles (PGS, VobSub) are
  not shown, and HDR video is shown as decoded rather than tone-mapped to SDR.
- Hardware decoding is chosen automatically by VideoToolbox; the menu option is
  kept for settings compatibility.
- HDR video is tone-mapped to SDR through a BT.709 video composition.
- Menu shortcuts use Command combinations; plain-letter shortcuts work while the
  viewer has focus. Fullscreen uses macOS native fullscreen.
- File associations are registered with Launch Services for Open With; default
  apps are left unchanged.
- The app is ad-hoc signed.

## Third-party software

MVista, MacIPV and MacVMP bundle FFmpeg 9.0.2 as shared libraries in
`<App>.app/Contents/Frameworks`. It is built LGPL-only (no GPL or nonfree
components) by `tools/build-ffmpeg.sh`; the unmodified source tarball is kept in
`third_party/ffmpeg`, so the libraries can be rebuilt or replaced. FFmpeg is
licensed under the GNU Lesser General Public License 2.1 or later.
