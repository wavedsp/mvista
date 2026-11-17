#include "Subtitles.h"
#import <Foundation/Foundation.h>
#include <algorithm>
#include <filesystem>
#include <sstream>
#include <stdexcept>

namespace mvista {
namespace {
std::string trim(const std::string& value)
{
    const auto begin = value.find_first_not_of(" \t\r\n\xEF\xBB\xBF");
    if (begin == std::string::npos) return {};
    const auto end = value.find_last_not_of(" \t\r\n");
    return value.substr(begin, end - begin + 1);
}

std::vector<std::string> lines(const std::string& text)
{
    std::vector<std::string> result;
    std::string line;
    std::istringstream input(text);
    while (std::getline(input, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        result.push_back(line);
    }
    return result;
}

// "h:mm:ss,mmm", "hh:mm:ss.mmm", "h:mm:ss.cc" or "mm:ss.mmm"; -1 when invalid.
double timestamp(std::string value)
{
    value = trim(value);
    std::replace(value.begin(), value.end(), ',', '.');
    double parts[3] = {0, 0, 0};
    int count = 0;
    std::size_t start = 0;
    while (count < 3) {
        const auto colon = value.find(':', start);
        const auto piece = value.substr(start, colon == std::string::npos ? std::string::npos : colon - start);
        if (piece.empty() || piece.find_first_not_of("0123456789.") != std::string::npos) return -1;
        try { parts[count++] = std::stod(piece); } catch (...) { return -1; }
        if (colon == std::string::npos) break;
        start = colon + 1;
    }
    if (count == 3) return parts[0] * 3600 + parts[1] * 60 + parts[2];
    if (count == 2) return parts[0] * 60 + parts[1];
    return -1;
}

std::string stripTags(const std::string& text, bool ass)
{
    std::string result;
    for (std::size_t i = 0; i < text.size(); ++i) {
        const char c = text[i];
        if (ass && c == '{') {
            const auto close = text.find('}', i);
            if (close != std::string::npos) { i = close; continue; }
        }
        if (!ass && c == '<') {
            const auto close = text.find('>', i);
            if (close != std::string::npos) { i = close; continue; }
        }
        if (ass && c == '\\' && i + 1 < text.size() && (text[i + 1] == 'N' || text[i + 1] == 'n')) {
            result += '\n';
            ++i;
            continue;
        }
        if (ass && c == '\\' && i + 1 < text.size() && text[i + 1] == 'h') {
            result += ' ';
            ++i;
            continue;
        }
        result += c;
    }
    return trim(result);
}

void finish(std::vector<SubtitleCue>& cues)
{
    std::stable_sort(cues.begin(), cues.end(), [](const SubtitleCue& a, const SubtitleCue& b) { return a.start < b.start; });
}

std::string lowerExtension(const std::string& path)
{
    auto extension = std::filesystem::path(path).extension().string();
    for (auto& c : extension) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return extension;
}
} // namespace

std::vector<SubtitleCue> parseSrt(const std::string& text)
{
    std::vector<SubtitleCue> cues;
    const auto all = lines(text);
    for (std::size_t i = 0; i < all.size(); ++i) {
        const auto arrow = all[i].find("-->");
        if (arrow == std::string::npos) continue;
        auto endText = all[i].substr(arrow + 3);
        // Drop SRT position hints such as "X1:40 X2:600".
        endText = trim(endText);
        if (const auto space = endText.find(' '); space != std::string::npos) endText = endText.substr(0, space);
        const double start = timestamp(all[i].substr(0, arrow)), end = timestamp(endText);
        if (start < 0 || end < start) continue;
        std::string body;
        for (++i; i < all.size() && !trim(all[i]).empty(); ++i) {
            if (all[i].find("-->") != std::string::npos) { --i; break; }
            if (!body.empty()) body += '\n';
            body += all[i];
        }
        body = stripTags(body, false);
        if (!body.empty()) cues.push_back({start, end, body});
    }
    finish(cues);
    return cues;
}

std::string assEventText(const std::string& event)
{
    std::size_t start = 0;
    for (int field = 0; field < 8; ++field) {
        const auto comma = event.find(',', start);
        if (comma == std::string::npos) return "";
        start = comma + 1;
    }
    return stripTags(event.substr(start), true);
}

std::vector<SubtitleCue> parseAss(const std::string& text)
{
    std::vector<SubtitleCue> cues;
    bool events = false;
    std::vector<std::string> format = {"Layer", "Start", "End", "Style", "Name", "MarginL", "MarginR", "MarginV", "Effect", "Text"};
    for (const auto& raw : lines(text)) {
        const auto line = trim(raw);
        if (line.empty() || line[0] == ';') continue;
        if (line[0] == '[') { events = line == "[Events]"; continue; }
        if (!events) continue;
        const auto colon = line.find(':');
        if (colon == std::string::npos) continue;
        const auto key = line.substr(0, colon);
        const auto value = line.substr(colon + 1);
        if (key == "Format") {
            format.clear();
            std::istringstream fields(value);
            std::string field;
            while (std::getline(fields, field, ',')) format.push_back(trim(field));
            continue;
        }
        if (key != "Dialogue") continue;
        std::vector<std::string> fields;
        std::size_t start = 0;
        for (std::size_t n = 0; n + 1 < format.size(); ++n) {
            const auto comma = value.find(',', start);
            if (comma == std::string::npos) break;
            fields.push_back(value.substr(start, comma - start));
            start = comma + 1;
        }
        fields.push_back(value.substr(std::min(start, value.size())));
        if (fields.size() != format.size()) continue;
        double begin = -1, end = -1;
        std::string body;
        for (std::size_t n = 0; n < format.size(); ++n) {
            if (format[n] == "Start") begin = timestamp(fields[n]);
            else if (format[n] == "End") end = timestamp(fields[n]);
            else if (format[n] == "Text") body = stripTags(fields[n], true);
        }
        if (begin >= 0 && end >= begin && !body.empty()) cues.push_back({begin, end, body});
    }
    finish(cues);
    return cues;
}

std::vector<SubtitleCue> loadSubtitleFile(const std::string& path)
{
    @autoreleasepool {
        NSData* data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path.c_str()] ?: @""];
        if (data == nil) throw std::runtime_error("Cannot read subtitles " + path);
        NSString* text = nil;
        const auto* bytes = static_cast<const unsigned char*>(data.bytes);
        if (data.length >= 2 && ((bytes[0] == 0xFF && bytes[1] == 0xFE) || (bytes[0] == 0xFE && bytes[1] == 0xFF)))
            text = [[NSString alloc] initWithData:data encoding:NSUTF16StringEncoding];
        if (text == nil) text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (text == nil) text = [[NSString alloc] initWithData:data encoding:NSWindowsCP1252StringEncoding];
        if (text == nil) throw std::runtime_error("Unsupported subtitle text encoding: " + path);
        const std::string content = text.UTF8String;
        const auto extension = lowerExtension(path);
        if (extension == ".ass" || extension == ".ssa" || content.find("[Events]") != std::string::npos) return parseAss(content);
        return parseSrt(content);
    }
}

std::string sidecarSubtitle(const std::string& videoPath)
{
    std::filesystem::path path(videoPath);
    for (const char* extension : {".srt", ".ass", ".ssa", ".SRT", ".ASS", ".SSA"}) {
        auto candidate = path;
        candidate.replace_extension(extension);
        std::error_code error;
        if (std::filesystem::is_regular_file(candidate, error)) return candidate.string();
    }
    return {};
}

std::string subtitleAt(const std::vector<SubtitleCue>& cues, double time)
{
    std::string result;
    for (const auto& cue : cues) {
        if (cue.start > time) break;
        if (time < cue.end) {
            if (!result.empty()) result += '\n';
            result += cue.text;
        }
    }
    return result;
}
} // namespace mvista
