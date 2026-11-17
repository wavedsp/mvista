#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include "FormatProbe.h"
#include "ImageLoader.h"
#include "Media.h"
#include "Metadata.h"
#include "Product.h"
#include "Settings.h"
#include "Subtitles.h"
#include <algorithm>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <set>

using namespace mvista;
namespace fs = std::filesystem;

static int failures = 0;
#define CHECK(condition)                                                                              \
    do {                                                                                              \
        if (!(condition)) {                                                                           \
            ++failures;                                                                               \
            std::cerr << __FILE__ << ":" << __LINE__ << ": check failed: " #condition << std::endl;   \
        }                                                                                             \
    } while (0)
#define CHECK_EQ(actual, expected)                                                                    \
    do {                                                                                              \
        const auto a_ = (actual);                                                                     \
        const auto e_ = (expected);                                                                   \
        if (!(a_ == e_)) {                                                                            \
            ++failures;                                                                               \
            std::cerr << __FILE__ << ":" << __LINE__ << ": " #actual " == " << a_ << ", expected " << e_ << std::endl; \
        }                                                                                             \
    } while (0)

static void touch(const fs::path& path, const std::string& content = "x")
{
    fs::create_directories(path.parent_path());
    std::ofstream(path) << content;
}

// Writes a width x height image whose left half is red and right half blue, with optional orientation and profile.
static void writeImage(const fs::path& path, CFStringRef type, int width, int height, int orientation = 1,
                       CFStringRef colorSpaceName = kCGColorSpaceSRGB)
{
    CGColorSpaceRef space = CGColorSpaceCreateWithName(colorSpaceName);
    CGContextRef context = CGBitmapContextCreate(nullptr, width, height, 8, 0, space,
                                                 kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGContextSetRGBFillColor(context, 1, 0, 0, 1);
    CGContextFillRect(context, CGRectMake(0, 0, width / 2.0, height));
    CGContextSetRGBFillColor(context, 0, 0, 1, 1);
    CGContextFillRect(context, CGRectMake(width / 2.0, 0, width / 2.0, height));
    CGImageRef image = CGBitmapContextCreateImage(context);
    NSURL* url = [NSURL fileURLWithPath:@(path.c_str())];
    CGImageDestinationRef destination = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, type, 1, nullptr);
    NSDictionary* properties = @{(__bridge NSString*)kCGImagePropertyOrientation: @(orientation),
                                 (__bridge NSString*)kCGImagePropertyExifDictionary:
                                     @{(__bridge NSString*)kCGImagePropertyExifUserComment: @"mvista test"}};
    CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);
    CGImageDestinationFinalize(destination);
    CFRelease(destination);
    CGImageRelease(image);
    CGContextRelease(context);
    CGColorSpaceRelease(space);
}

static void pixel(CGImageRef image, int x, int y, unsigned char rgba[4])
{
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(rgba, 1, 1, 8, 4, space, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGContextDrawImage(context, CGRectMake(-x, -(static_cast<double>(CGImageGetHeight(image)) - 1 - y),
                                           CGImageGetWidth(image), CGImageGetHeight(image)), image);
    CGContextRelease(context);
    CGColorSpaceRelease(space);
}

// A short H.264 video with an AAC-less track, frames of solid gray.
static bool writeVideo(const fs::path& path, int frames)
{
    NSError* error = nil;
    AVAssetWriter* writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:@(path.c_str())]
                                                     fileType:AVFileTypeQuickTimeMovie error:&error];
    if (!writer) return false;
    AVAssetWriterInput* input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:@{
        AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @320, AVVideoHeightKey: @240}];
    AVAssetWriterInputPixelBufferAdaptor* adaptor = [AVAssetWriterInputPixelBufferAdaptor
        assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input sourcePixelBufferAttributes:@{
            (NSString*)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (NSString*)kCVPixelBufferWidthKey: @320, (NSString*)kCVPixelBufferHeightKey: @240}];
    [writer addInput:input];
    [writer startWriting];
    [writer startSessionAtSourceTime:kCMTimeZero];
    for (int i = 0; i < frames; ++i) {
        while (!input.readyForMoreMediaData) [NSThread sleepForTimeInterval:0.01];
        CVPixelBufferRef buffer = nullptr;
        CVPixelBufferPoolCreatePixelBuffer(nullptr, adaptor.pixelBufferPool, &buffer);
        if (!buffer) return false;
        CVPixelBufferLockBaseAddress(buffer, 0);
        memset(CVPixelBufferGetBaseAddress(buffer), 40 + i * 4, CVPixelBufferGetDataSize(buffer));
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        [adaptor appendPixelBuffer:buffer withPresentationTime:CMTimeMake(i, 25)];
        CVPixelBufferRelease(buffer);
    }
    [input markAsFinished];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return writer.status == AVAssetWriterStatusCompleted;
}

static void testNaturalOrder()
{
    CHECK(naturalCompare("file2.jpg", "file10.jpg") < 0);
    CHECK(naturalCompare("File10.jpg", "file2.jpg") > 0);
    CHECK(naturalCompare("a.jpg", "B.jpg") < 0);
    CHECK(naturalCompare("img007", "img7") != 0);
    CHECK(naturalCompare("x", "x") == 0);
    CHECK(naturalCompare("photo 1", "photo 1 copy") < 0);
    CHECK(naturalCompare("\xC3\xA9t\xC3\xA9", "zebra") < 0 || naturalCompare("\xC3\xA9t\xC3\xA9", "zebra") > 0);
    CHECK_EQ(timeText(0), std::string("0:00"));
    CHECK_EQ(timeText(65.9), std::string("1:05"));
    CHECK_EQ(timeText(3725), std::string("1:02:05"));
    CHECK_EQ(timeText(-1), std::string("0:00"));
    CHECK(mediaKind("a/B.JPG") == MediaKind::Image);
    CHECK(mediaKind("clip.MKV") == MediaKind::Video);
    CHECK(!mediaKind("notes.txt"));
    CHECK(!mediaKind("jpg"));
}

static void testFolders(const fs::path& root)
{
    const auto folder = root / "folder";
    touch(folder / "img10.jpg");
    touch(folder / "img2.JPG");
    touch(folder / "img1.png");
    touch(folder / ".hidden.jpg");
    touch(folder / "clip.mp4");
    touch(folder / "notes.txt");
    fs::create_directories(folder / "Sub 2");
    fs::create_directories(folder / "sub 10");
    fs::create_directories(folder / ".git");
    fs::create_directories(folder / "Bundle.app");
    const auto images = readFolder(folder, MediaKind::Image);
    CHECK_EQ(images.entries.size(), static_cast<std::size_t>(6));
    if (images.entries.size() == 6) {
        CHECK(images.entries[0].parent && images.entries[0].name == "..");
        CHECK_EQ(images.entries[1].name, std::string("Sub 2"));
        CHECK_EQ(images.entries[2].name, std::string("sub 10"));
        CHECK_EQ(images.entries[3].name, std::string("img1.png"));
        CHECK_EQ(images.entries[4].name, std::string("img2.JPG"));
        CHECK_EQ(images.entries[5].name, std::string("img10.jpg"));
    }
    CHECK_EQ(images.files.size(), static_cast<std::size_t>(3));
    const auto videos = readFolder(folder, MediaKind::Video);
    CHECK_EQ(videos.files.size(), static_cast<std::size_t>(1));
    bool threw = false;
    try { readFolder(root / "missing", MediaKind::Image); } catch (const std::exception&) { threw = true; }
    CHECK(threw);
    CancelToken cancel;
    cancel.cancel();
    threw = false;
    try { readFolder(folder, MediaKind::Image, &cancel); } catch (const Cancelled&) { threw = true; }
    CHECK(threw);
    const auto top = readFolder("/", MediaKind::Image);
    CHECK(top.entries.empty() || !top.entries[0].parent);

    const std::vector<std::string> files = {"/f/a1.jpg", "/f/a3.jpg", "/f/a5.jpg"};
    CHECK_EQ(*resumeTarget(files, std::nullopt), std::string("/f/a1.jpg"));
    CHECK_EQ(*resumeTarget(files, std::string("/f/a3.jpg")), std::string("/f/a3.jpg"));
    CHECK_EQ(*resumeTarget(files, std::string("/f/a4.jpg")), std::string("/f/a5.jpg"));
    CHECK_EQ(*resumeTarget(files, std::string("/f/a9.jpg")), std::string("/f/a5.jpg"));
    CHECK(!resumeTarget({}, std::string("/f/a1.jpg")));
}

static void testNavigation()
{
    const std::vector<std::string> files = {"a", "b", "c"};
    NavigationOrder order(7);
    CHECK_EQ(*order.next(files, "a", PlaybackMode::InOrder), std::string("b"));
    CHECK(!order.next(files, "c", PlaybackMode::InOrder, true));
    CHECK_EQ(*order.next(files, "c", PlaybackMode::InOrder), std::string("a"));
    CHECK_EQ(*order.next(files, "c", PlaybackMode::ListLoop, true), std::string("a"));
    CHECK_EQ(*order.previous(files, "a", PlaybackMode::InOrder), std::string("c"));
    CHECK(!order.next(files, "b", PlaybackMode::SingleFile, true));
    CHECK_EQ(*order.next(files, "b", PlaybackMode::SingleFile), std::string("c"));
    CHECK_EQ(*order.next(files, "b", PlaybackMode::RepeatOne, true), std::string("b"));

    NavigationOrder shuffle(11);
    shuffle.select("a");
    std::set<std::string> seen;
    std::string current = "a";
    for (int i = 0; i < 2; ++i) {
        current = *shuffle.next(files, current, PlaybackMode::Shuffle);
        seen.insert(current);
    }
    CHECK_EQ(seen.size(), static_cast<std::size_t>(2));
    CHECK(!seen.count("a"));
    const auto back = *shuffle.previous(files, current, PlaybackMode::Shuffle);
    CHECK(back != current);
    CHECK_EQ(*shuffle.next(files, back, PlaybackMode::Shuffle), current);

    NavigationOrder random(3);
    for (int i = 0; i < 20; ++i) {
        const auto chosen = *random.next(files, "b", PlaybackMode::Random);
        CHECK(chosen != "b");
    }
    CHECK(!random.next({}, "", PlaybackMode::InOrder));
}

static void testSettings(const fs::path& root)
{
    const auto directory = root / "settings";
    SettingsStore store(directory);
    auto settings = store.load();
    CHECK(settings.kind == MediaKind::Image);
    CHECK(settings.mode == PlaybackMode::InOrder);
    CHECK_EQ(settings.volume, 75.0);
    CHECK_EQ(settings.sidebarWidth, 245.0);
    CHECK(!settings.infoExpanded);
    CHECK(settings.sizing == ImageSizing::Auto);
    settings.sizing = ImageSizing::Fit;
    settings.lastFile = "/tmp/x.jpg";
    settings.kind = MediaKind::Video;
    settings.volume = 33;
    settings.muted = true;
    settings.theme = AppTheme::Dark;
    settings.accent = AccentScheme::Purple;
    settings.mode = PlaybackMode::Shuffle;
    settings.videoTabs[1] = root.string();
    settings.videoTab = 1;
    settings.imageWindow = WindowPlacement{10, 20, 1000, 700, false};
    rememberFile(settings, MediaKind::Video, "/movies/a.mp4", 12.5);
    store.save(settings);
    auto loaded = store.load();
    CHECK(loaded.lastFile == std::optional<std::string>("/tmp/x.jpg"));
    CHECK(loaded.kind == MediaKind::Video);
    CHECK_EQ(loaded.volume, 33.0);
    CHECK(loaded.muted);
    CHECK(loaded.theme == AppTheme::Dark);
    CHECK(loaded.accent == AccentScheme::Purple);
    CHECK(loaded.mode == PlaybackMode::Shuffle);
    CHECK(loaded.sizing == ImageSizing::Fit);
    CHECK_EQ(loaded.videoTabs[1], root.string());
    CHECK_EQ(loaded.videoTab, 1);
    CHECK(loaded.imageWindow && loaded.imageWindow->width == 1000 && !loaded.imageWindow->maximized);
    CHECK(!loaded.videoWindow);
    const auto* memory = recallFolder(loaded, MediaKind::Video, "/movies");
    CHECK(memory && memory->file == "/movies/a.mp4" && memory->position == 12.5);
    CHECK(!recallFolder(loaded, MediaKind::Image, "/movies"));
    CHECK_EQ(tabFolder(loaded, MediaKind::Video, 1), root.string());
    CHECK_EQ(tabFolder(loaded, MediaKind::Video, 0), defaultFolder(MediaKind::Video));

    // Another instance changed the video window; saving without changing it keeps the other value.
    auto other = loaded;
    other.videoWindow = WindowPlacement{0, 0, 1200, 800, true};
    store.save(other);
    std::set<MediaKind> changed{MediaKind::Image};
    loaded.imageWindow = WindowPlacement{5, 5, 950, 600, false};
    store.save(loaded, &changed);
    const auto merged = store.load();
    CHECK(merged.videoWindow && merged.videoWindow->width == 1200);
    CHECK(merged.imageWindow && merged.imageWindow->width == 950);

    // Folder memory keeps at most 200 entries but never drops tab folders.
    ViewerSettings many;
    many.imageTabs[0] = "/tab";
    rememberFile(many, MediaKind::Image, "/tab/one.jpg");
    for (int i = 0; i < 260; ++i) rememberFile(many, MediaKind::Image, "/f" + std::to_string(i) + "/x.jpg");
    CHECK_EQ(many.folderMemory.size(), MaxFolderMemory);
    CHECK(recallFolder(many, MediaKind::Image, "/tab"));
    CHECK(recallFolder(many, MediaKind::Image, "/f259"));
    CHECK(!recallFolder(many, MediaKind::Image, "/f0"));

    // Legacy WVista settings with only LastFolder.
    const auto legacy = root / "legacy";
    fs::create_directories(legacy);
    touch(legacy / "settings.json",
          "{\"LastFile\":\"/old/b.jpg\",\"LastFolder\":\"/old\",\"Kind\":0,\"Volume\":250,\"SidebarWidth\":20}");
    const auto migrated = SettingsStore(legacy).load();
    CHECK_EQ(migrated.imageTabs[0], std::string("/old"));
    CHECK(recallFolder(migrated, MediaKind::Image, "/old") && recallFolder(migrated, MediaKind::Image, "/old")->file == "/old/b.jpg");
    CHECK_EQ(migrated.volume, 125.0);
    // Linear to 100%, then a cubic boost that matches libmpv and GStreamer at 125%.
    CHECK(volumeGain(50) == 0.5f && volumeGain(100) == 1.0f && volumeGain(-5) == 0.0f);
    CHECK(std::abs(volumeGain(125) - 1.953125f) < 1e-6f && volumeGain(400) == volumeGain(MaxVolume));
    CHECK_EQ(migrated.sidebarWidth, 170.0);
    CHECK(migrated.sizing == ImageSizing::Auto);
    // Before Auto, only "ActualSize" was stored.
    touch(legacy / "settings.json", "{\"ActualSize\":true}");
    CHECK(SettingsStore(legacy).load().sizing == ImageSizing::Actual);

    const auto bad = root / "bad";
    fs::create_directories(bad);
    touch(bad / "settings.json", "{\"Theme\":7}");
    bool threw = false;
    try { SettingsStore(bad).load(); } catch (const std::exception&) { threw = true; }
    CHECK(threw);
    touch(bad / "settings.json", "{\"ImageWindow\":{\"Left\":0,\"Top\":0,\"Width\":100,\"Height\":100,\"Maximized\":false}}");
    threw = false;
    try { SettingsStore(bad).load(); } catch (const std::exception&) { threw = true; }
    CHECK(threw);
}

static void testSubtitles(const fs::path& root)
{
    const auto srt = parseSrt("1\r\n00:00:01,000 --> 00:00:02,500\r\n<i>Hello</i>\r\nworld\r\n\r\n"
                              "2\n00:00:03.000 --> 00:00:04.000 X1:1\nSecond\n");
    CHECK_EQ(srt.size(), static_cast<std::size_t>(2));
    if (srt.size() == 2) {
        CHECK_EQ(srt[0].start, 1.0);
        CHECK_EQ(srt[0].end, 2.5);
        CHECK_EQ(srt[0].text, std::string("Hello\nworld"));
        CHECK_EQ(srt[1].text, std::string("Second"));
    }
    CHECK_EQ(subtitleAt(srt, 1.5), std::string("Hello\nworld"));
    CHECK_EQ(subtitleAt(srt, 2.7), std::string());
    const auto ass = parseAss("[Script Info]\nTitle: x\n\n[Events]\n"
                              "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"
                              "Dialogue: 0,0:00:05.00,0:00:06.50,Default,,0,0,0,,{\\b1}Bold{\\b0}, comma\\Nnext\n");
    CHECK_EQ(ass.size(), static_cast<std::size_t>(1));
    if (!ass.empty()) {
        CHECK_EQ(ass[0].start, 5.0);
        CHECK_EQ(ass[0].end, 6.5);
        CHECK_EQ(ass[0].text, std::string("Bold, comma\nnext"));
    }
    // FFmpeg's decoded ASS events: ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text.
    CHECK_EQ(assEventText("3,0,Default,,0,0,0,,{\\i1}Hi{\\i0}, there\\Nnext"), std::string("Hi, there\nnext"));
    CHECK_EQ(assEventText("broken"), std::string());
    touch(root / "subs" / "movie.mp4");
    CHECK_EQ(sidecarSubtitle((root / "subs" / "movie.mp4").string()), std::string());
    // UTF-16 LE with BOM.
    const std::string text = "1\n00:00:00,000 --> 00:00:01,000\nCaf\xC3\xA9\n";
    NSData* utf16 = [@(text.c_str()) dataUsingEncoding:NSUTF16LittleEndianStringEncoding];
    NSMutableData* withBom = [NSMutableData dataWithBytes:"\xFF\xFE" length:2];
    [withBom appendData:utf16];
    [withBom writeToFile:@((root / "subs" / "movie.srt").c_str()) atomically:YES];
    CHECK_EQ(sidecarSubtitle((root / "subs" / "movie.mp4").string()), (root / "subs" / "movie.srt").string());
    const auto loaded = loadSubtitleFile((root / "subs" / "movie.srt").string());
    CHECK(loaded.size() == 1 && loaded[0].text == "Caf\xC3\xA9");
}

static void testImages(const fs::path& root)
{
    CHECK_EQ(previewSize(1000, 700), 1024);
    CHECK_EQ(previewSize(100, 80), 256);
    CHECK_EQ(previewSize(9000, 100), 4096);
    const auto jpeg = root / "images" / "rotated.jpg";
    fs::create_directories(jpeg.parent_path());
    writeImage(jpeg, (__bridge CFStringRef)UTTypeJPEG.identifier, 400, 200, 6);
    auto image = loadImage(jpeg.string(), 0);
    CHECK_EQ(image.format, std::string("Jpeg"));
    CHECK_EQ(image.sourceWidth, 200);
    CHECK_EQ(image.sourceHeight, 400);
    CHECK_EQ(image.width, 200);
    CHECK_EQ(image.height, 400);
    CHECK(image.formatLine().rfind("Jpeg | 200 x 400 | 8-bit | ", 0) == 0);
    CHECK_EQ(image.noteLine(), std::string("Image"));
    CHECK_EQ(image.statusText(), std::string("SDR sRGB image"));
    // Orientation 6 rotates 90 degrees clockwise: the left (red) half becomes the top.
    unsigned char rgba[4];
    pixel(image.image, 100, 20, rgba);
    CHECK(rgba[0] > 200 && rgba[2] < 60);
    pixel(image.image, 100, 380, rgba);
    CHECK(rgba[2] > 200 && rgba[0] < 60);

    const auto small = loadImage(jpeg.string(), 256);
    CHECK_EQ(small.height, 256);
    CHECK_EQ(small.width, 128);
    CHECK_EQ(small.sourceHeight, 400);

    const auto p3 = root / "images" / "p3.png";
    writeImage(p3, (__bridge CFStringRef)UTTypePNG.identifier, 64, 64, 1, kCGColorSpaceDisplayP3);
    const auto wide = loadImage(p3.string(), 0);
    CHECK(wide.colorLine().find("-> sRGB (ICC)") != std::string::npos);
    CHECK(wide.colorLine().find("P3") != std::string::npos);
    CHECK_EQ(wide.format, std::string("Png"));

    const auto gif = root / "images" / "a.gif";
    writeImage(gif, (__bridge CFStringRef)UTTypeGIF.identifier, 32, 32);
    CHECK(loadImage(gif.string(), 0).noteLine().find("First image/frame") == 0);

    bool threw = false;
    touch(root / "images" / "broken.jpg", "not an image");
    try { loadImage((root / "images" / "broken.jpg").string(), 0); } catch (const std::exception&) { threw = true; }
    CHECK(threw);

    ImageCache cache;
    LoadedImage found;
    cache.add(image);
    cache.add(small);
    cache.add(wide);
    CHECK(cache.find(jpeg.string(), 0, found) && found.width == 200);
    cache.add(loadImage(gif.string(), 0));
    CHECK_EQ(cache.count(), static_cast<std::size_t>(3));
    CHECK(!cache.find(jpeg.string(), 256, found));
    CHECK(cache.find(jpeg.string(), 0, found));

    const auto rows = readImageMetadata(jpeg.string());
    bool size = false, comment = false;
    for (const auto& row : rows) {
        size |= row.name == "Image / Size" && row.value == "400 x 200";
        comment |= row.name.rfind("EXIF / ", 0) == 0 && row.value == "mvista test";
    }
    CHECK(size);
    CHECK(comment);
    const auto file = fileDetails(jpeg.string());
    CHECK(file.size() == 3 && file[0].name == "File / Path" && file[1].value.find(" bytes") != std::string::npos);
}

static void testVideo(const fs::path& root)
{
    const auto path = root / "video" / "clip.mov";
    fs::create_directories(path.parent_path());
    CHECK(writeVideo(path, 25));
    AVURLAsset* asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:@(path.c_str())] options:nil];
    const auto description = describeVideo(asset);
    CHECK(description.hasVideo);
    CHECK_EQ(description.format, std::string("h264 | 320 x 240 | 25 fps"));
    CHECK(!description.hdr);
    CHECK(description.color.rfind("bt.709 / ", 0) == 0);
    CHECK(description.audio.rfind("No audio | Decoder: ", 0) == 0);
    const auto rows = readVideoMetadata(asset);
    bool codec = false;
    for (const auto& row : rows) codec |= row.name == "track-list / video 0 / codec" && row.value == "h264";
    CHECK(codec);
    CHECK_EQ(fourCCName('avc1'), std::string("h264"));
    CHECK_EQ(fourCCName('abcd'), std::string("abcd"));
}

// The rules that separate MVista, MacIPV and MacVMP (WVista's product tests).
static void testProducts()
{
    const Product& mvista = Product::byId(ProductId::MVista);
    const Product& ipv = Product::byId(ProductId::MacIPV);
    const Product& vmp = Product::byId(ProductId::MacVMP);
    CHECK(mvista.bothKinds());
    CHECK(!ipv.bothKinds() && ipv.images && !ipv.videos);
    CHECK(!vmp.bothKinds() && !vmp.images && vmp.videos);
    CHECK_EQ(std::string(ipv.name), std::string("MacIPV"));
    CHECK_EQ(std::string(vmp.description), std::string("Movie and Video Player for macOS"));

    CHECK(mvista.accept(MediaKind::Video) == MediaKind::Video);
    CHECK(ipv.accept(MediaKind::Video) == MediaKind::Image);
    CHECK(vmp.accept(MediaKind::Image) == MediaKind::Video);
    CHECK(vmp.accept(MediaKind::Video) == MediaKind::Video);

    CHECK_EQ(mvista.extensions().size(), ImageExtensions.size() + VideoExtensions.size());
    CHECK(ipv.extensions() == ImageExtensions);
    CHECK(vmp.extensions() == VideoExtensions);

    CHECK_EQ(mvista.refusal("/a/photo.jpg") + mvista.refusal("/a/clip.mkv"), std::string());
    CHECK_EQ(ipv.refusal("/a/clip.mkv"), std::string("MacIPV opens images only. Open videos with MacVMP or MVista."));
    CHECK_EQ(vmp.refusal("/a/photo.jpg"), std::string("MacVMP plays videos only. Open images with MacIPV or MVista."));
    CHECK_EQ(ipv.refusal("/a/photo.jpg") + vmp.refusal("/a/clip.mkv"), std::string());
    // Unknown extensions and folders are reported by the normal open path, not as the other kind.
    CHECK_EQ(ipv.refusal("/a/notes.txt") + vmp.refusal("/a/folder"), std::string());

    CHECK_EQ(ipv.title(std::string("/a/photo.jpg")), std::string("photo.jpg - MacIPV"));
    CHECK_EQ(vmp.title(std::nullopt), std::string("MacVMP"));
    CHECK_EQ(mvista.settingsDirectory("/Users/me"), fs::path("/Users/me/.mvista"));
    CHECK_EQ(vmp.settingsDirectory("/Users/me"), fs::path("/Users/me/.macvmp"));

    ViewerSettings settings;
    settings.kind = MediaKind::Video;
    settings.lastFile = "/a/clip.mkv";
    settings.lastFolder = "/a";
    settings.position = 12.5;
    ViewerSettings kept = settings;
    mvista.normalize(kept);
    CHECK(kept.kind == MediaKind::Video && kept.lastFile == settings.lastFile && kept.lastFolder == settings.lastFolder);
    CHECK_EQ(kept.position, 12.5);
    vmp.normalize(kept);
    CHECK(kept.lastFile == settings.lastFile && kept.position == 12.5);
    ipv.normalize(settings);
    CHECK(settings.kind == MediaKind::Image);
    CHECK(!settings.lastFile && !settings.lastFolder);
    CHECK_EQ(settings.position, 0.0);
}

// First-run format detection (FormatProbe.h): the list rules, the re-probe decision, settings and the real probe.
static void testFormats(const fs::path& root)
{
    using List = std::vector<std::string>;
    CHECK(normalizeExtensions({"PNG", ".jpg", "png", "", ".", ".Jpg"}) == (List{".jpg", ".png"}));
    // Only candidates are taken from detection and the always-on list; nothing left means the fallback.
    CHECK(selectExtensions({".jpg", ".png", ".psd"}, {"PNG", "xyz", "jpg"}, {}, {".gif"}) == (List{".jpg", ".png"}));
    CHECK(selectExtensions({".mkv", ".mp4"}, {"MP4"}, {".mkv", ".exe"}, {}) == (List{".mkv", ".mp4"}));
    CHECK(selectExtensions({".jpg"}, {"xyz"}, {}, {".JPG", ".gif"}) == (List{".gif", ".jpg"}));

    const FormatCapabilities valid{FormatProbeVersion, "1.0.0", List{".jpg"}, List{".mp4"}};
    CHECK(needsFormatProbe(std::nullopt, "1.0.0", true, true));
    CHECK(!needsFormatProbe(valid, "1.0.0", true, true));
    CHECK(needsFormatProbe(valid, "1.0.1", true, true));
    auto older = valid;
    older.probeVersion = FormatProbeVersion - 1;
    CHECK(needsFormatProbe(older, "1.0.0", true, true));
    auto imagesOnly = valid;
    imagesOnly.videoExtensions.reset();
    CHECK(!needsFormatProbe(imagesOnly, "1.0.0", true, false));
    CHECK(needsFormatProbe(imagesOnly, "1.0.0", true, true));
    auto unknown = imagesOnly;
    unknown.imageExtensions = List{".exe"};
    CHECK(needsFormatProbe(unknown, "1.0.0", true, false));

    const auto directory = root / "formats";
    SettingsStore store(directory);
    auto settings = store.load();
    CHECK(!settings.formatCapabilities);
    settings.formatCapabilities = imagesOnly;
    store.save(settings);
    const auto saved = store.load().formatCapabilities;
    CHECK(saved && saved->probeVersion == FormatProbeVersion && saved->appVersion == "1.0.0");
    CHECK(saved && saved->imageExtensions == imagesOnly.imageExtensions && !saved->videoExtensions);
    // A malformed object does not fail the settings; it only makes the app detect again.
    for (const char* json : {"{\"FormatCapabilities\":[1],\"Volume\":40}",
                             "{\"FormatCapabilities\":{\"ProbeVersion\":\"1\",\"AppVersion\":\"1.0.0\"},\"Volume\":40}",
                             "{\"FormatCapabilities\":{\"ProbeVersion\":1,\"AppVersion\":\"1.0.0\",\"ImageExtensions\":[2]},\"Volume\":40}"}) {
        touch(directory / "settings.json", json);
        const auto malformed = store.load();
        CHECK(!malformed.formatCapabilities && malformed.volume == 40);
    }

    // The real probe: never empty, candidates only, every FFmpeg container included (all demuxers are built).
    const auto images = detectImageExtensions(), videos = detectVideoExtensions();
    const auto has = [](const List& list, const std::string& extension) {
        return std::find(list.begin(), list.end(), extension) != list.end();
    };
    CHECK(has(images, ".jpg") && has(images, ".png"));
    CHECK(has(videos, ".mp4") && has(videos, ".mov"));
    for (const auto& extension : images) CHECK(has(ImageCandidates, extension));
    for (const auto& extension : videos) CHECK(has(VideoCandidates, extension));
    for (const auto& container : FFmpegContainers) CHECK(has(videos, container.extension));
    std::cout << "Detected images: " << images.size() << ", videos: " << videos.size() << std::endl;

    // Applied lists are the gate; a kind without a list keeps the static one.
    applyFormats({FormatProbeVersion, "1.0.0", List{".PSD", ".jpg", ".exe"}, std::nullopt});
    CHECK(mediaKind("a/b.psd") == MediaKind::Image);
    CHECK(!mediaKind("a/b.png") && !mediaKind("a/b.exe"));
    CHECK(mediaKind("a/b.mkv") == MediaKind::Video);
    CHECK(Product::byId(ProductId::MacIPV).extensions() == (List{".jpg", ".psd"}));
    setMediaExtensions(ImageExtensions, VideoExtensions);
    CHECK(mediaKind("a/b.png") == MediaKind::Image && !mediaKind("a/b.psd"));
}

int main()
{
    @autoreleasepool {
        const auto root = fs::temp_directory_path() / ("mvista-tests-" + std::to_string(getpid()));
        fs::remove_all(root);
        fs::create_directories(root);
        try {
            testNaturalOrder();
            testFolders(root);
            testNavigation();
            testSettings(root);
            testSubtitles(root);
            testImages(root);
            testVideo(root);
            testProducts();
            testFormats(root);
        } catch (const std::exception& error) {
            ++failures;
            std::cerr << "Unexpected exception: " << error.what() << std::endl;
        }
        fs::remove_all(root);
        if (failures) std::cerr << failures << " check(s) failed." << std::endl;
        else std::cout << "All MVista core tests passed." << std::endl;
        return failures ? 1 : 0;
    }
}
