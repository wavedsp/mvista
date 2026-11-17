#pragma once
#include "Media.h"
#import <CoreGraphics/CoreGraphics.h>
#include <cstddef>
#include <list>
#include <mutex>
#include <string>

namespace mvista {
constexpr double MaxImagePixels = 100'000'000;
constexpr double MaxActualSizePixels = 24'000'000;

// Decoded image converted to 8-bit sRGB. The CGImage is retained by the struct.
struct LoadedImage {
    std::string path;
    CGImageRef image = nullptr;
    int width = 0, height = 0;               // Displayed (oriented) pixel size of the decoded image.
    int sourceWidth = 0, sourceHeight = 0;   // Stored size after orientation.
    int requestedSize = 0;                   // Longest-side limit used for decoding; 0 = full size.
    std::string format;                      // "JPEG", "HEIC", ...
    int bitDepth = 8;
    long long bytes = 0;
    std::string profile;                     // Embedded ICC profile name, empty for untagged.
    bool hdr = false, toneMapped = false, gainMap = false, multiFrame = false;
    LoadedImage() = default;
    LoadedImage(const LoadedImage& other);
    LoadedImage& operator=(const LoadedImage& other);
    ~LoadedImage();
    std::size_t memory() const { return static_cast<std::size_t>(width) * height * 4; }
    std::string formatLine() const;
    std::string colorLine() const;
    std::string noteLine() const;
    std::string statusText() const;
};

// Preview decode limit: the view's longest side in pixels rounded up to 128, between 256 and 4096.
int previewSize(double widthPixels, double heightPixels);
// Decodes path with its orientation applied. maxSize limits the longest side (0 = full size).
LoadedImage loadImage(const std::string& path, int maxSize, const CancelToken* cancel = nullptr);

// At most three images or 64 MiB, most recently used first.
class ImageCache {
public:
    bool find(const std::string& path, int size, LoadedImage& image);
    void add(const LoadedImage& image);
    void clear();
    std::size_t count();

private:
    std::mutex mutex_;
    std::list<LoadedImage> items_;
};
} // namespace mvista
