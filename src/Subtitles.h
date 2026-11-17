#pragma once
#include <string>
#include <vector>

namespace mvista {
struct SubtitleCue {
    double start = 0, end = 0;
    std::string text; // Plain text; lines separated by '\n'.
};

// Parses SubRip (.srt) or Advanced/SubStation Alpha (.ass/.ssa) text. Formatting tags are removed.
std::vector<SubtitleCue> parseSrt(const std::string& text);
std::vector<SubtitleCue> parseAss(const std::string& text);
// Plain text of an ASS event as decoded by FFmpeg ("ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text").
std::string assEventText(const std::string& event);
// Reads a subtitle file (UTF-8, or UTF-16 with a byte order mark) and parses it by extension or content.
std::vector<SubtitleCue> loadSubtitleFile(const std::string& path);
// movie.srt / movie.ass / movie.ssa beside the video, or "" when none exists.
std::string sidecarSubtitle(const std::string& videoPath);
// Text of the cues active at time, joined with newlines.
std::string subtitleAt(const std::vector<SubtitleCue>& cues, double time);
} // namespace mvista
