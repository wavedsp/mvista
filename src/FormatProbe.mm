/************************************************************************
 *
 *  MVista - Format Probe
 *
 *  FILE:      FormatProbe.mm
 *
 *  PURPOSE:   Candidate lists, the pure list rules (normalising, merging,
 *             the re-probe decision) and the detection itself: ImageIO's
 *             CGImageSourceCopyTypeIdentifiers for images, AVURLAsset's
 *             audiovisualTypes plus the bundled FFmpeg demuxers for video.
 *             Every candidate is decoded through the generic ImageIO or
 *             AVFoundation / FFPlayer paths, so ImageLoader, Metadata and
 *             FFPlayer need no per-format code.
 *
 *  Update:    2026.11 First-run format capability detection
 *
 ************************************************************************/

#include "FormatProbe.h"
#include "Media.h"
#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <algorithm>
#include <filesystem>
#include <set>

// AVFoundation uses the same name for its NSString media-type typedef.
#define AVMediaType FFMediaType
extern "C" {
#include <libavformat/avformat.h>
}
#undef AVMediaType

namespace mvista {
const std::vector<std::string> ImageCandidates = {
    ".jpg", ".jpeg", ".jpe", ".jfif", ".heic", ".heif", ".png", ".bmp", ".webp", ".avif", ".gif", ".tif", ".tiff", ".jxl",
    ".hdr", ".exr", ".ico", ".icns", ".psd", ".tga", ".jp2", ".dng", ".cr2", ".cr3", ".nef", ".nrw", ".arw", ".orf", ".rw2",
    ".raf", ".pef", ".srw"};
const std::vector<std::string> VideoCandidates = {
    ".mp4", ".m4v", ".mov", ".wmv", ".avi", ".mkv", ".webm", ".mpg", ".mpeg", ".ts", ".m2ts", ".mts",
    ".flv", ".f4v", ".ogv", ".3gp", ".3g2", ".asf", ".vob", ".mxf"};
// av_find_input_format matches any name of a demuxer, so "matroska" also finds "matroska,webm".
const std::vector<FFmpegContainer> FFmpegContainers = {
    {".mkv", "matroska"}, {".webm", "matroska"}, {".avi", "avi"},    {".wmv", "asf"},     {".asf", "asf"},
    {".flv", "flv"},      {".f4v", "mov"},       {".ogv", "ogg"},    {".ts", "mpegts"},   {".m2ts", "mpegts"},
    {".mts", "mpegts"},   {".vob", "mpeg"},      {".mxf", "mxf"}};

namespace {
std::string lowerAscii(std::string text)
{
    for (auto& c : text) if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    return text;
}

// Adds the filename extensions of each type identifier, and each candidate whose own type is one of them. With
// movies, only identifiers conforming to public.movie or public.audiovisual-content count.
void addExtensions(NSArray* identifiers, const std::vector<std::string>& candidates, bool movies,
                   std::vector<std::string>& found)
{
    NSMutableSet<NSString*>* accepted = [NSMutableSet set];
    for (id identifier in identifiers) {
        if (![identifier isKindOfClass:NSString.class]) continue;
        UTType* type = [UTType typeWithIdentifier:identifier];
        if (!type) continue;
        if (movies && ![type conformsToType:UTTypeMovie] && ![type conformsToType:UTTypeAudiovisualContent]) continue;
        [accepted addObject:type.identifier];
        for (NSString* extension in type.tags[UTTagClassFilenameExtension])
            if (extension.UTF8String) found.push_back(extension.UTF8String);
    }
    for (const auto& candidate : candidates) {
        NSString* extension = [NSString stringWithUTF8String:candidate.c_str() + (candidate[0] == '.' ? 1 : 0)];
        UTType* type = extension ? [UTType typeWithFilenameExtension:extension] : nil;
        if (type && [accepted containsObject:type.identifier]) found.push_back(candidate);
    }
}
} // namespace

bool needsFFmpeg(const std::string& path)
{
    const auto extension = lowerAscii(std::filesystem::path(path).extension().string());
    return std::any_of(FFmpegContainers.begin(), FFmpegContainers.end(),
                       [&](const FFmpegContainer& container) { return extension == container.extension; });
}

std::vector<std::string> normalizeExtensions(const std::vector<std::string>& extensions)
{
    std::set<std::string> result;
    for (auto extension : extensions) {
        extension = lowerAscii(extension);
        if (!extension.empty() && extension[0] != '.') extension.insert(0, 1, '.');
        if (extension.size() > 1) result.insert(extension);
    }
    return {result.begin(), result.end()};
}

std::vector<std::string> selectExtensions(const std::vector<std::string>& candidates, const std::vector<std::string>& detected,
                                          const std::vector<std::string>& alwaysOn, const std::vector<std::string>& fallback)
{
    const auto allowed = normalizeExtensions(candidates);
    const auto found = normalizeExtensions(detected);
    std::vector<std::string> result;
    for (const auto& extension : allowed)
        if (std::binary_search(found.begin(), found.end(), extension)) result.push_back(extension);
    for (const auto& extension : normalizeExtensions(alwaysOn))
        if (std::binary_search(allowed.begin(), allowed.end(), extension)) result.push_back(extension);
    result = normalizeExtensions(result);
    return result.empty() ? normalizeExtensions(fallback) : result;
}

bool needsFormatProbe(const std::optional<FormatCapabilities>& saved, const std::string& appVersion, bool images, bool videos)
{
    if (!saved || saved->probeVersion != FormatProbeVersion || saved->appVersion != appVersion) return true;
    const auto lacks = [](const std::optional<std::vector<std::string>>& list, const std::vector<std::string>& candidates) {
        return !list || selectExtensions(candidates, *list, {}, {}).empty();
    };
    return (images && lacks(saved->imageExtensions, ImageCandidates)) || (videos && lacks(saved->videoExtensions, VideoCandidates));
}

std::vector<std::string> detectImageExtensions()
{
    std::vector<std::string> found;
    try {
        @autoreleasepool {
            NSArray* identifiers = CFBridgingRelease(CGImageSourceCopyTypeIdentifiers());
            addExtensions(identifiers, ImageCandidates, false, found);
        }
    } catch (...) {
        found.clear();
    }
    return selectExtensions(ImageCandidates, found, {}, ImageExtensions);
}

std::vector<std::string> detectVideoExtensions()
{
    std::vector<std::string> found;
    try {
        @autoreleasepool {
            addExtensions([AVURLAsset audiovisualTypes], VideoCandidates, true, found);
        }
    } catch (...) {
        found.clear();
    }
    // FFmpeg is always linked (CMakeLists.txt requires it), so the containers sent to it count only when its demuxer
    // is built in, whatever AVFoundation reports for them.
    std::vector<std::string> avFoundation, ffmpeg;
    for (const auto& extension : normalizeExtensions(found))
        if (!needsFFmpeg("file" + extension)) avFoundation.push_back(extension);
    for (const auto& container : FFmpegContainers)
        if (av_find_input_format(container.demuxer)) ffmpeg.push_back(container.extension);
    return selectExtensions(VideoCandidates, avFoundation, ffmpeg, VideoExtensions);
}

FormatCapabilities detectFormats(const std::string& appVersion, bool images, bool videos)
{
    FormatCapabilities result;
    result.probeVersion = FormatProbeVersion;
    result.appVersion = appVersion;
    if (images) result.imageExtensions = detectImageExtensions();
    if (videos) result.videoExtensions = detectVideoExtensions();
    return result;
}

void applyFormats(const FormatCapabilities& capabilities)
{
    const auto accepted = [](const std::optional<std::vector<std::string>>& saved, const std::vector<std::string>& candidates,
                             const std::vector<std::string>& fallback) {
        return saved ? selectExtensions(candidates, *saved, {}, fallback) : fallback;
    };
    setMediaExtensions(accepted(capabilities.imageExtensions, ImageCandidates, ImageExtensions),
                       accepted(capabilities.videoExtensions, VideoCandidates, VideoExtensions));
}
} // namespace mvista
