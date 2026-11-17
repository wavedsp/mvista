/************************************************************************
 *
 *  MVista - Format Probe
 *
 *  FILE:      FormatProbe.h
 *
 *  PURPOSE:   Detects which image and video extensions this Mac can open
 *             (ImageIO, AVFoundation and the bundled FFmpeg), from a
 *             curated candidate list per kind. The result is saved in
 *             settings.json as "FormatCapabilities" and becomes the gate
 *             used by mediaKind, folder scans and the Open panel. The
 *             static lists in Media.mm stay the fallback and the Finder
 *             document types.
 *
 *  Update:    2026.11 First-run format capability detection
 *
 ************************************************************************/

#pragma once
#include <optional>
#include <string>
#include <vector>

namespace mvista {
// Bump when the candidates or the detection change, so saved lists are detected again.
constexpr int FormatProbeVersion = 1;

// The settings object "FormatCapabilities". A list is absent when the product does not show that kind.
struct FormatCapabilities {
    int probeVersion = 0;
    std::string appVersion;
    std::optional<std::vector<std::string>> imageExtensions;
    std::optional<std::vector<std::string>> videoExtensions;
};

// The only extensions detection may accept, with their leading dots.
extern const std::vector<std::string> ImageCandidates;
extern const std::vector<std::string> VideoCandidates;

// Containers AVFoundation cannot open, with the FFmpeg demuxer that reads each; they go straight to FFmpeg.
struct FFmpegContainer {
    const char* extension;
    const char* demuxer;
};
extern const std::vector<FFmpegContainer> FFmpegContainers;
bool needsFFmpeg(const std::string& path);

// Lowercase, with a leading dot, without duplicates or empty entries, sorted.
std::vector<std::string> normalizeExtensions(const std::vector<std::string>& extensions);
// The candidates found in detected, plus alwaysOn; fallback when that leaves nothing. Normalized.
std::vector<std::string> selectExtensions(const std::vector<std::string>& candidates, const std::vector<std::string>& detected,
                                          const std::vector<std::string>& alwaysOn, const std::vector<std::string>& fallback);
// True when saved is missing or malformed, was made by another probe or app version, or lacks a kind the product shows.
bool needsFormatProbe(const std::optional<FormatCapabilities>& saved, const std::string& appVersion, bool images, bool videos);

// ImageIO types; the static list when nothing is found or detection fails.
std::vector<std::string> detectImageExtensions();
// AVFoundation types plus the FFmpeg containers whose demuxer is built in; the static list when nothing is found.
std::vector<std::string> detectVideoExtensions();
// Detects the kinds the product shows; never throws.
FormatCapabilities detectFormats(const std::string& appVersion, bool images, bool videos);
// Makes the saved lists the gate (see setMediaExtensions); a kind without a list keeps the static list.
void applyFormats(const FormatCapabilities& capabilities);
} // namespace mvista
