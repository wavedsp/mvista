#include "ImageLoader.h"
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#include <algorithm>
#include <cmath>
#include <sys/stat.h>

namespace mvista {
namespace {
std::string lowerExtension(const std::string& path)
{
    auto extension = std::filesystem::path(path).extension().string();
    for (auto& c : extension) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return extension;
}

// Format names follow WVista (Magick.NET enum spelling).
std::string formatName(CFStringRef type, const std::string& path)
{
    const auto extension = lowerExtension(path);
    NSString* uti = (__bridge NSString*)type;
    if ([uti isEqualToString:@"public.heic"] || [uti isEqualToString:@"public.heif"] || [uti isEqualToString:@"public.avif"])
        return extension == ".avif" ? "Avif" : extension == ".heif" ? "Heif" : "Heic";
    if ([uti isEqualToString:@"public.jpeg"]) return "Jpeg";
    if ([uti isEqualToString:@"public.png"]) return "Png";
    if ([uti isEqualToString:@"com.compuserve.gif"]) return "Gif";
    if ([uti isEqualToString:@"com.microsoft.bmp"]) return "Bmp";
    if ([uti isEqualToString:@"public.tiff"]) return "Tiff";
    if ([uti isEqualToString:@"org.webmproject.webp"]) return "WebP";
    if ([uti isEqualToString:@"public.jpeg-xl"]) return "Jxl";
    if ([uti isEqualToString:@"com.ilm.openexr-image"]) return "Exr";
    if ([uti isEqualToString:@"public.radiance"]) return "Hdr";
    if (!extension.empty()) {
        auto name = extension.substr(1);
        name[0] = static_cast<char>(std::toupper(static_cast<unsigned char>(name[0])));
        return name;
    }
    return "Unknown";
}

std::string grouped(long long value)
{
    auto digits = std::to_string(value);
    for (int i = static_cast<int>(digits.size()) - 3; i > 0; i -= 3) digits.insert(static_cast<std::size_t>(i), ",");
    return digits;
}

int intProperty(NSDictionary* properties, CFStringRef key, int fallback)
{
    id value = properties[(__bridge NSString*)key];
    return [value isKindOfClass:NSNumber.class] ? [value intValue] : fallback;
}
} // namespace

LoadedImage::LoadedImage(const LoadedImage& other) { *this = other; }

LoadedImage& LoadedImage::operator=(const LoadedImage& other)
{
    if (this == &other) return *this;
    if (other.image) CGImageRetain(other.image);
    if (image) CGImageRelease(image);
    path = other.path;
    image = other.image;
    width = other.width;
    height = other.height;
    sourceWidth = other.sourceWidth;
    sourceHeight = other.sourceHeight;
    requestedSize = other.requestedSize;
    format = other.format;
    bitDepth = other.bitDepth;
    bytes = other.bytes;
    profile = other.profile;
    hdr = other.hdr;
    toneMapped = other.toneMapped;
    gainMap = other.gainMap;
    multiFrame = other.multiFrame;
    return *this;
}

LoadedImage::~LoadedImage()
{
    if (image) CGImageRelease(image);
}

std::string LoadedImage::formatLine() const
{
    return format + " | " + std::to_string(sourceWidth) + " x " + std::to_string(sourceHeight) + " | " +
           std::to_string(bitDepth) + "-bit | " + grouped(std::llround(static_cast<double>(bytes) / 1024)) + " KB";
}

std::string LoadedImage::colorLine() const { return profile.empty() ? "SDR -> sRGB" : profile + " -> sRGB (ICC)"; }

std::string LoadedImage::noteLine() const
{
    if (format == "Heic" || format == "Heif")
        return toneMapped ? "HDR primary image rendered to SDR; auxiliary gain maps are not applied."
                          : "Primary SDR rendition; auxiliary HDR gain maps are not applied on SDR.";
    if (format == "Gif" || format == "Tiff") return "First image/frame; animation and multi-page navigation are not enabled.";
    return "Image";
}

std::string LoadedImage::statusText() const { return toneMapped ? "HDR image tone-mapped to SDR sRGB" : "SDR sRGB image"; }

int previewSize(double widthPixels, double heightPixels)
{
    const double side = std::max(widthPixels, heightPixels);
    if (!std::isfinite(side)) return 4096;
    return static_cast<int>(std::clamp(std::ceil(side / 128) * 128, 256.0, 4096.0));
}

LoadedImage loadImage(const std::string& path, int maxSize, const CancelToken* cancel)
{
    @autoreleasepool {
        if (cancel) cancel->check();
        NSURL* url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path.c_str()] ?: @""];
        NSDictionary* sourceOptions = @{(__bridge NSString*)kCGImageSourceShouldCache: @NO};
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, (__bridge CFDictionaryRef)sourceOptions);
        if (!source || CGImageSourceGetCount(source) == 0) {
            if (source) CFRelease(source);
            throw std::runtime_error("This image format is not supported by macOS ImageIO: " +
                                     std::filesystem::path(path).filename().string());
        }
        struct Release { CGImageSourceRef s; ~Release() { CFRelease(s); } } release{source};
        NSDictionary* properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, nullptr));
        int width = intProperty(properties, kCGImagePropertyPixelWidth, 0);
        int height = intProperty(properties, kCGImagePropertyPixelHeight, 0);
        if (width <= 0 || height <= 0) throw std::runtime_error("The image has no readable size.");
        const int orientation = intProperty(properties, kCGImagePropertyOrientation, 1);
        if (orientation >= 5 && orientation <= 8) std::swap(width, height);
        const double pixels = static_cast<double>(width) * height;
        if (pixels > MaxImagePixels)
            throw std::runtime_error("The image is larger than 100 megapixels (" + std::to_string(width) + " x " +
                                     std::to_string(height) + ").");
        if (maxSize == 0 && pixels > MaxActualSizePixels)
            throw std::runtime_error("Actual size is limited to 24 megapixels; this image is " + std::to_string(width) + " x " +
                                     std::to_string(height) + ".");

        LoadedImage result;
        result.path = path;
        result.sourceWidth = width;
        result.sourceHeight = height;
        result.requestedSize = maxSize;
        result.format = formatName(CGImageSourceGetType(source), path);
        result.bitDepth = intProperty(properties, kCGImagePropertyDepth, 8);
        result.multiFrame = CGImageSourceGetCount(source) > 1;
        struct stat info {};
        if (::stat(path.c_str(), &info) == 0) result.bytes = info.st_size;
        id profile = properties[(__bridge NSString*)kCGImagePropertyProfileName];
        if ([profile isKindOfClass:NSString.class]) result.profile = [profile UTF8String];

        const int longest = std::max(width, height);
        NSMutableDictionary* options = [@{
            (__bridge NSString*)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (__bridge NSString*)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (__bridge NSString*)kCGImageSourceShouldCacheImmediately: @YES,
            (__bridge NSString*)kCGImageSourceThumbnailMaxPixelSize: @(maxSize > 0 ? std::min(maxSize, longest) : longest),
        } mutableCopy];
        if (@available(macOS 14.0, *)) {
            options[(__bridge NSString*)kCGImageSourceDecodeRequest] = (__bridge NSString*)kCGImageSourceDecodeToSDR;
        }
        if (cancel) cancel->check();
        CGImageRef decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
        if (!decoded) throw std::runtime_error("macOS could not decode " + std::filesystem::path(path).filename().string() + ".");
        CGColorSpaceRef decodedSpace = CGImageGetColorSpace(decoded);
        if (decodedSpace) {
            if (@available(macOS 11.0, *)) {
                result.hdr = CGColorSpaceUsesITUR_2100TF(decodedSpace);
            }
        }
        if (result.bitDepth > 8 && (result.format == "Exr" || result.format == "Hdr")) result.hdr = true;
        if (NSDictionary* aux = CFBridgingRelease(CGImageSourceCopyAuxiliaryDataInfoAtIndex(
                source, 0, kCGImageAuxiliaryDataTypeHDRGainMap))) {
            result.gainMap = aux.count > 0;
        }
        id headroom = properties[@"Headroom"];
        if ([headroom isKindOfClass:NSNumber.class] && [headroom doubleValue] > 1.0) result.hdr = true;
        if (@available(macOS 14.0, *)) result.toneMapped = result.hdr;

        // Draw into 8-bit sRGB so every embedded profile is converted for the display, like WVista.
        const auto outWidth = CGImageGetWidth(decoded), outHeight = CGImageGetHeight(decoded);
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef context = CGBitmapContextCreate(nullptr, outWidth, outHeight, 8, 0, srgb,
                                                     kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(srgb);
        if (!context) {
            CGImageRelease(decoded);
            throw std::runtime_error("Not enough memory to convert the image.");
        }
        CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
        CGContextDrawImage(context, CGRectMake(0, 0, outWidth, outHeight), decoded);
        CGImageRelease(decoded);
        result.image = CGBitmapContextCreateImage(context);
        CGContextRelease(context);
        if (!result.image) throw std::runtime_error("Could not convert the image to sRGB.");
        result.width = static_cast<int>(outWidth);
        result.height = static_cast<int>(outHeight);
        if (cancel) cancel->check();
        return result;
    }
}

bool ImageCache::find(const std::string& path, int size, LoadedImage& image)
{
    std::lock_guard lock(mutex_);
    for (auto it = items_.begin(); it != items_.end(); ++it) {
        if (it->path != path || it->requestedSize != size) continue;
        image = *it;
        items_.splice(items_.begin(), items_, it);
        return true;
    }
    return false;
}

void ImageCache::add(const LoadedImage& image)
{
    std::lock_guard lock(mutex_);
    items_.remove_if([&](const LoadedImage& item) { return item.path == image.path && item.requestedSize == image.requestedSize; });
    items_.push_front(image);
    std::size_t total = 0;
    for (const auto& item : items_) total += item.memory();
    while (items_.size() > 3 || (items_.size() > 1 && total > 64u * 1024 * 1024)) {
        total -= items_.back().memory();
        items_.pop_back();
    }
}

void ImageCache::clear()
{
    std::lock_guard lock(mutex_);
    items_.clear();
}

std::size_t ImageCache::count()
{
    std::lock_guard lock(mutex_);
    return items_.size();
}
} // namespace mvista
