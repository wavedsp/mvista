#include "Metadata.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <ImageIO/ImageIO.h>
#import <VideoToolbox/VideoToolbox.h>
#include "ImageLoader.h"
#include <cmath>
#include <ctime>
#include <sys/stat.h>

namespace mvista {
namespace {
std::string utf8(NSString* text) { return text.UTF8String ?: ""; }

std::string clean(std::string value)
{
    for (auto& c : value)
        if (c == '\r' || c == '\n' || c == '\t') c = ' ';
    while (!value.empty() && (value.back() == ' ' || value.back() == '\0')) value.pop_back();
    if (value.size() > 2000) value = value.substr(0, 2000) + "...";
    return value;
}

std::string grouped(long long value)
{
    auto digits = std::to_string(value);
    for (int i = static_cast<int>(digits.size()) - 3; i > 0; i -= 3) digits.insert(static_cast<std::size_t>(i), ",");
    return digits;
}

std::string number(double value)
{
    if (!std::isfinite(value)) return "0";
    char buffer[64];
    std::snprintf(buffer, sizeof buffer, "%.3f", value);
    std::string text = buffer;
    while (!text.empty() && text.back() == '0') text.pop_back();
    if (!text.empty() && text.back() == '.') text.pop_back();
    return text;
}

std::string describe(id value)
{
    if ([value isKindOfClass:NSString.class]) return clean(utf8(value));
    if ([value isKindOfClass:NSNumber.class]) return clean(utf8([value stringValue]));
    if ([value isKindOfClass:NSArray.class]) {
        std::string text;
        for (id item in (NSArray*)value) {
            if (!text.empty()) text += ", ";
            text += describe(item);
        }
        return text;
    }
    if ([value isKindOfClass:NSData.class]) return grouped(static_cast<long long>([value length])) + " bytes";
    return clean(utf8([value description]));
}

void addGroup(std::vector<MediaDetail>& rows, NSDictionary* group, const std::string& prefix, const CancelToken* cancel)
{
    if (![group isKindOfClass:NSDictionary.class]) return;
    NSArray* keys = [group.allKeys sortedArrayUsingSelector:@selector(compare:)];
    for (NSString* key in keys) {
        if (cancel && cancel->cancelled()) return;
        id value = group[key];
        if ([value isKindOfClass:NSDictionary.class]) {
            addGroup(rows, value, prefix + utf8(key) + " / ", cancel);
            continue;
        }
        auto text = describe(value);
        if (!text.empty()) rows.push_back({prefix + utf8(key), text});
    }
}

std::string extensionText(CMFormatDescriptionRef format, CFStringRef key)
{
    CFTypeRef value = CMFormatDescriptionGetExtension(format, key);
    if (!value || CFGetTypeID(value) != CFStringGetTypeID()) return {};
    return utf8((__bridge NSString*)value);
}

std::string primariesName(const std::string& value)
{
    if (value.empty()) return "bt.709";
    if (value.find("709") != std::string::npos) return "bt.709";
    if (value.find("2020") != std::string::npos) return "bt.2020";
    if (value.find("P3") != std::string::npos) return "display-p3";
    if (value.find("SMPTE_C") != std::string::npos) return "bt.601-525";
    if (value.find("EBU") != std::string::npos) return "bt.601-625";
    return value;
}

std::string transferName(const std::string& value, bool& hdr)
{
    if (value.find("2084") != std::string::npos) { hdr = true; return "pq"; }
    if (value.find("HLG") != std::string::npos) { hdr = true; return "hlg"; }
    if (value.empty() || value.find("709") != std::string::npos) return "bt.1886";
    if (value.find("sRGB") != std::string::npos || value.find("IEC_sRGB") != std::string::npos) return "srgb";
    if (value.find("Linear") != std::string::npos) return "linear";
    return value;
}

std::string matrixName(const std::string& value)
{
    if (value.empty() || value.find("709") != std::string::npos) return "bt.709";
    if (value.find("601") != std::string::npos) return "bt.601";
    if (value.find("2020") != std::string::npos) return "bt.2020-ncl";
    return value;
}
} // namespace

std::string fourCCName(unsigned int code)
{
    switch (code) {
    case 'avc1': case 'avc3': return "h264";
    case 'hvc1': case 'hev1': return "hevc";
    case 'dvh1': case 'dvhe': return "hevc (Dolby Vision)";
    case 'av01': return "av1";
    case 'vp09': return "vp9";
    case 'mp4v': return "mpeg4";
    case 'mp2v': case 'mpg2': return "mpeg2video";
    case 'jpeg': return "mjpeg";
    case 'apcn': case 'apch': case 'apcs': case 'apco': case 'ap4h': case 'ap4x': return "prores";
    case 'mp4a': case 'aac ': return "aac";
    case 'ac-3': return "ac3";
    case 'ec-3': return "eac3";
    case 'alac': return "alac";
    case 'flac': return "flac";
    case 'opus': return "opus";
    case '.mp3': return "mp3";
    case 'lpcm': return "pcm";
    default: break;
    }
    std::string text;
    for (int shift = 24; shift >= 0; shift -= 8) {
        const char c = static_cast<char>((code >> shift) & 0xFF);
        text += c >= 32 && c < 127 ? c : '?';
    }
    while (!text.empty() && text.back() == ' ') text.pop_back();
    return text;
}

std::vector<MediaDetail> fileDetails(const std::string& path)
{
    std::vector<MediaDetail> rows{{"File / Path", path}};
    struct stat info {};
    if (::stat(path.c_str(), &info) != 0) return rows;
    rows.push_back({"File / Size", grouped(info.st_size) + " bytes"});
    std::tm local {};
    localtime_r(&info.st_mtime, &local);
    char text[32] = {};
    std::strftime(text, sizeof text, "%Y-%m-%d %H:%M:%S", &local);
    rows.push_back({"File / Modified", text});
    return rows;
}

std::vector<MediaDetail> readImageMetadata(const std::string& path, const CancelToken* cancel)
{
    std::vector<MediaDetail> rows;
    @autoreleasepool {
        NSURL* url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path.c_str()] ?: @""];
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, nullptr);
        if (!source) throw std::runtime_error("The image could not be opened.");
        NSDictionary* properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, nullptr));
        NSString* type = (__bridge NSString*)CGImageSourceGetType(source);
        const size_t frames = CGImageSourceGetCount(source);
        CFRelease(source);
        if (cancel) cancel->check();
        const int width = [properties[(__bridge NSString*)kCGImagePropertyPixelWidth] intValue];
        const int height = [properties[(__bridge NSString*)kCGImagePropertyPixelHeight] intValue];
        rows.push_back({"Image / Format", type ? utf8(type) : "Unknown"});
        rows.push_back({"Image / Size", std::to_string(width) + " x " + std::to_string(height)});
        if (id depth = properties[(__bridge NSString*)kCGImagePropertyDepth])
            rows.push_back({"Image / Depth", describe(depth) + "-bit"});
        if (id orientation = properties[(__bridge NSString*)kCGImagePropertyOrientation])
            rows.push_back({"Image / Orientation", describe(orientation)});
        if (id model = properties[(__bridge NSString*)kCGImagePropertyColorModel])
            rows.push_back({"Image / Color model", describe(model)});
        if (id profile = properties[(__bridge NSString*)kCGImagePropertyProfileName])
            rows.push_back({"Image / Color profile", describe(profile)});
        if (frames > 1) rows.push_back({"Image / Frames", std::to_string(frames)});
        const std::pair<CFStringRef, const char*> groups[] = {
            {kCGImagePropertyExifDictionary, "EXIF / "},       {kCGImagePropertyExifAuxDictionary, "EXIF Aux / "},
            {kCGImagePropertyGPSDictionary, "GPS / "},         {kCGImagePropertyTIFFDictionary, "TIFF / "},
            {kCGImagePropertyIPTCDictionary, "IPTC / "},       {kCGImagePropertyPNGDictionary, "PNG / "},
            {kCGImagePropertyGIFDictionary, "GIF / "},         {kCGImagePropertyJFIFDictionary, "JFIF / "},
            {kCGImagePropertyMakerAppleDictionary, "Apple / "}, {CFSTR("{HEIF}"), "HEIF / "},
        };
        for (const auto& [key, prefix] : groups) addGroup(rows, properties[(__bridge NSString*)key], prefix, cancel);
        if (cancel) cancel->check();
    }
    return rows;
}

VideoDescription describeVideo(AVAsset* asset)
{
    VideoDescription result;
    std::string decoder;
    AVAssetTrack* video = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (video) {
        result.hasVideo = true;
        CMFormatDescriptionRef format = (__bridge CMFormatDescriptionRef)video.formatDescriptions.firstObject;
        const CGSize size = CGSizeApplyAffineTransform(video.naturalSize, video.preferredTransform);
        const float fps = video.nominalFrameRate;
        std::string codec = format ? fourCCName(CMFormatDescriptionGetMediaSubType(format)) : "unknown";
        result.format = codec + " | " + std::to_string(static_cast<int>(std::lround(std::abs(size.width)))) + " x " +
                        std::to_string(static_cast<int>(std::lround(std::abs(size.height)))) + " | " +
                        (fps > 0 ? number(fps) : std::string("variable")) + " fps";
        bool hdr = false;
        const auto primaries = format ? extensionText(format, kCMFormatDescriptionExtension_ColorPrimaries) : "";
        const auto transfer = format ? extensionText(format, kCMFormatDescriptionExtension_TransferFunction) : "";
        const auto matrix = format ? extensionText(format, kCMFormatDescriptionExtension_YCbCrMatrix) : "";
        result.color = primariesName(primaries) + " / " + transferName(transfer, hdr) + " / " + matrixName(matrix);
        result.hdr = hdr;
        decoder = format && VTIsHardwareDecodeSupported(CMFormatDescriptionGetMediaSubType(format))
            ? " | Decoder: VideoToolbox (hardware)" : " | Decoder: software";
        result.audio = "No audio" + decoder;
    }
    AVAssetTrack* audio = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    if (audio) {
        CMAudioFormatDescriptionRef format = (__bridge CMAudioFormatDescriptionRef)audio.formatDescriptions.firstObject;
        const AudioStreamBasicDescription* basic = format ? CMAudioFormatDescriptionGetStreamBasicDescription(format) : nullptr;
        const std::string codec = format ? fourCCName(CMFormatDescriptionGetMediaSubType(format)) : "unknown";
        result.audio = codec + " | " + std::to_string(basic ? static_cast<long>(std::lround(basic->mSampleRate)) : 0) +
                       " Hz | " + std::to_string(basic ? basic->mChannelsPerFrame : 0) + " channels" +
                       decoder;
    } else if (!video) {
        result.audio = "No audio";
    }
    return result;
}

std::vector<MediaDetail> readVideoMetadata(AVAsset* asset)
{
    std::vector<MediaDetail> rows;
    const double duration = CMTIME_IS_NUMERIC(asset.duration) ? CMTimeGetSeconds(asset.duration) : 0;
    rows.push_back({"duration", number(duration)});
    for (AVMetadataItem* item in asset.commonMetadata) {
        NSString* key = item.commonKey ?: [item.key description];
        const auto value = describe(item.value);
        if (key && !value.empty()) rows.push_back({"metadata / " + utf8(key), value});
    }
    int index[3] = {0, 0, 0};
    for (AVAssetTrack* track in asset.tracks) {
        int kind = [track.mediaType isEqualToString:AVMediaTypeVideo] ? 0 : [track.mediaType isEqualToString:AVMediaTypeAudio] ? 1 : 2;
        const char* name = kind == 0 ? "video" : kind == 1 ? "audio" : "subtitle";
        const std::string prefix = "track-list / " + std::string(name) + " " + std::to_string(index[kind]++) + " / ";
        CMFormatDescriptionRef format = (__bridge CMFormatDescriptionRef)track.formatDescriptions.firstObject;
        if (format) rows.push_back({prefix + "codec", fourCCName(CMFormatDescriptionGetMediaSubType(format))});
        if (track.languageCode.length) rows.push_back({prefix + "language", utf8(track.languageCode)});
        if (track.estimatedDataRate > 0) rows.push_back({prefix + "bitrate", grouped(std::llround(track.estimatedDataRate))});
        if (kind == 0) {
            rows.push_back({prefix + "params / width", std::to_string(static_cast<int>(track.naturalSize.width))});
            rows.push_back({prefix + "params / height", std::to_string(static_cast<int>(track.naturalSize.height))});
            rows.push_back({prefix + "params / framerate", number(track.nominalFrameRate)});
            if (format) {
                const auto primaries = extensionText(format, kCMFormatDescriptionExtension_ColorPrimaries);
                const auto transfer = extensionText(format, kCMFormatDescriptionExtension_TransferFunction);
                const auto matrix = extensionText(format, kCMFormatDescriptionExtension_YCbCrMatrix);
                if (!primaries.empty()) rows.push_back({prefix + "params / color-primaries", primaries});
                if (!transfer.empty()) rows.push_back({prefix + "params / transfer-function", transfer});
                if (!matrix.empty()) rows.push_back({prefix + "params / matrix", matrix});
            }
        } else if (kind == 1 && format) {
            if (const auto* basic = CMAudioFormatDescriptionGetStreamBasicDescription((CMAudioFormatDescriptionRef)format)) {
                rows.push_back({prefix + "params / rate", number(basic->mSampleRate)});
                rows.push_back({prefix + "params / channels", std::to_string(basic->mChannelsPerFrame)});
            }
        }
        for (AVMetadataItem* item in track.commonMetadata) {
            const auto value = describe(item.value);
            if (item.commonKey && !value.empty()) rows.push_back({prefix + "metadata / " + utf8(item.commonKey), value});
        }
    }
    return rows;
}
} // namespace mvista
