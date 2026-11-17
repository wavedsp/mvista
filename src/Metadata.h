#pragma once
#include "Media.h"
#include <string>
#include <vector>

#ifdef __OBJC__
@class AVAsset;
#endif

namespace mvista {
struct MediaDetail {
    std::string name;
    std::string value;
};

// "File / Path", "File / Size" and "File / Modified" rows shown above the media fields.
std::vector<MediaDetail> fileDetails(const std::string& path);
// Image format and size, then EXIF, GPS, TIFF, IPTC and other ImageIO property groups.
std::vector<MediaDetail> readImageMetadata(const std::string& path, const CancelToken* cancel = nullptr);

struct VideoDescription {
    std::string format = "No video stream"; // "Codec | W x H | fps fps"
    std::string color = "none";             // "primaries / transfer / matrix -> SDR sRGB"
    std::string audio = "No audio";         // "codec | rate Hz | N channels"
    bool hdr = false;
    bool hasVideo = false;
};

std::string fourCCName(unsigned int code);
#ifdef __OBJC__
// Reads track formats of a loaded asset (tracks, format descriptions and nominal frame rates).
VideoDescription describeVideo(AVAsset* asset);
std::vector<MediaDetail> readVideoMetadata(AVAsset* asset);
#endif
} // namespace mvista
