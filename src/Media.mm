#include "Media.h"
#import <Foundation/Foundation.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <mutex>

namespace mvista {
const std::vector<std::string> ImageExtensions = {".jpg", ".jpeg", ".jpe", ".heic", ".heif", ".png", ".bmp", ".webp",
                                                  ".avif", ".gif", ".tif", ".tiff", ".jxl", ".hdr", ".exr"};
const std::vector<std::string> VideoExtensions = {".mp4", ".m4v", ".mov", ".wmv", ".avi", ".mkv",
                                                  ".webm", ".mpg", ".mpeg", ".ts", ".m2ts", ".mts"};
const std::vector<std::string> SubtitleExtensions = {".srt", ".ass", ".ssa"};

namespace {
std::string lowerAscii(std::string text)
{
    for (auto& c : text) if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    return text;
}

bool isDigit(unichar c) { return c >= '0' && c <= '9'; }

NSString* nsText(const std::string& text)
{
    NSString* value = [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding];
    return value ?: [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSISOLatin1StringEncoding];
}

// Replaced as a whole, so folder scans on worker threads keep a consistent pair; null means the static lists.
struct AcceptedLists {
    std::vector<std::string> images, videos;
};
std::mutex acceptedMutex;
std::shared_ptr<const AcceptedLists> acceptedLists;

std::shared_ptr<const AcceptedLists> accepted()
{
    std::lock_guard lock(acceptedMutex);
    return acceptedLists;
}
} // namespace

std::vector<std::string> acceptedExtensions(MediaKind kind)
{
    const auto lists = accepted();
    if (kind == MediaKind::Image) return lists ? lists->images : ImageExtensions;
    return lists ? lists->videos : VideoExtensions;
}

void setMediaExtensions(std::vector<std::string> images, std::vector<std::string> videos)
{
    std::shared_ptr<const AcceptedLists> lists = std::make_shared<AcceptedLists>(AcceptedLists{std::move(images), std::move(videos)});
    std::lock_guard lock(acceptedMutex);
    acceptedLists = std::move(lists);
}

std::optional<MediaKind> mediaKind(const std::filesystem::path& path)
{
    const auto extension = lowerAscii(path.extension().string());
    if (extension.empty()) return std::nullopt;
    const auto lists = accepted();
    const auto& images = lists ? lists->images : ImageExtensions;
    const auto& videos = lists ? lists->videos : VideoExtensions;
    if (std::find(images.begin(), images.end(), extension) != images.end()) return MediaKind::Image;
    if (std::find(videos.begin(), videos.end(), extension) != videos.end()) return MediaKind::Video;
    return std::nullopt;
}

std::string timeText(double seconds)
{
    if (!std::isfinite(seconds) || seconds < 0) return "0:00";
    const auto total = static_cast<long long>(std::floor(seconds));
    char buffer[48];
    if (total >= 3600) std::snprintf(buffer, sizeof buffer, "%lld:%02lld:%02lld", total / 3600, total / 60 % 60, total % 60);
    else std::snprintf(buffer, sizeof buffer, "%lld:%02lld", total / 60, total % 60);
    return buffer;
}

int naturalCompare(const std::string& first, const std::string& second)
{
    @autoreleasepool {
        NSString* left = nsText(first).lowercaseString;
        NSString* right = nsText(second).lowercaseString;
        const NSUInteger leftLength = left.length, rightLength = right.length;
        NSUInteger a = 0, b = 0;
        while (a < leftLength && b < rightLength) {
            unichar ca = [left characterAtIndex:a], cb = [right characterAtIndex:b];
            if (isDigit(ca) && isDigit(cb)) {
                while (a + 1 < leftLength && [left characterAtIndex:a] == '0' && isDigit([left characterAtIndex:a + 1])) ++a;
                while (b + 1 < rightLength && [right characterAtIndex:b] == '0' && isDigit([right characterAtIndex:b + 1])) ++b;
                NSUInteger endA = a, endB = b;
                while (endA < leftLength && isDigit([left characterAtIndex:endA])) ++endA;
                while (endB < rightLength && isDigit([right characterAtIndex:endB])) ++endB;
                if (endA - a != endB - b) return endA - a < endB - b ? -1 : 1;
                for (; a < endA; ++a, ++b) {
                    const unichar da = [left characterAtIndex:a], db = [right characterAtIndex:b];
                    if (da != db) return da < db ? -1 : 1;
                }
                continue;
            }
            if (ca != cb) return ca < cb ? -1 : 1;
            ++a;
            ++b;
        }
        if (a < leftLength || b < rightLength) return a < leftLength ? 1 : -1;
    }
    const int ordinal = first.compare(second);
    return ordinal < 0 ? -1 : ordinal > 0 ? 1 : 0;
}

std::optional<std::string> resumeTarget(const std::vector<std::string>& files, const std::optional<std::string>& remembered)
{
    if (files.empty()) return std::nullopt;
    if (!remembered) return files.front();
    if (std::find(files.begin(), files.end(), *remembered) != files.end()) return *remembered;
    const auto name = std::filesystem::path(*remembered).filename().string();
    for (const auto& file : files)
        if (naturalCompare(std::filesystem::path(file).filename().string(), name) > 0) return file;
    return files.back();
}

FolderView readFolder(const std::filesystem::path& input, MediaKind kind, const CancelToken* cancel)
{
    namespace fs = std::filesystem;
    const auto path = fs::absolute(input).lexically_normal();
    auto normal = path.string();
    if (normal.size() > 1 && normal.back() == '/') normal.pop_back();
    std::vector<FolderEntry> directories, files;
    @autoreleasepool {
        NSURL* url = [NSURL fileURLWithPath:nsText(normal) isDirectory:YES];
        NSError* error = nil;
        NSArray<NSURLResourceKey>* keys = @[NSURLIsDirectoryKey, NSURLIsPackageKey, NSURLIsHiddenKey];
        NSArray<NSURL*>* items = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:url
            includingPropertiesForKeys:keys options:0 error:&error];
        if (items == nil) {
            throw std::runtime_error(std::string("Cannot read folder ") + normal + ": " +
                                     (error.localizedDescription.UTF8String ?: "unknown error"));
        }
        for (NSURL* item in items) {
            if (cancel) cancel->check();
            NSString* name = item.lastPathComponent;
            if (name.length == 0 || [name hasPrefix:@"."]) continue;
            NSDictionary<NSURLResourceKey, id>* values = [item resourceValuesForKeys:keys error:nil];
            if ([values[NSURLIsHiddenKey] boolValue]) continue;
            // Joined to the folder as given: NSURL may resolve /var to /private/var, which would not match opened paths.
            const std::string itemName = name.UTF8String;
            const std::string itemPath = (fs::path(normal) / name.fileSystemRepresentation).string();
            const bool directory = [values[NSURLIsDirectoryKey] boolValue];
            const bool package = [values[NSURLIsPackageKey] boolValue];
            if (directory && !package) directories.push_back({itemPath, itemName, true, false});
            else if (!directory && mediaKind(itemName) == kind) files.push_back({itemPath, itemName, false, false});
        }
    }
    const auto order = [](const FolderEntry& x, const FolderEntry& y) { return naturalCompare(x.name, y.name) < 0; };
    std::sort(directories.begin(), directories.end(), order);
    std::sort(files.begin(), files.end(), order);
    FolderView view;
    view.path = normal;
    view.kind = kind;
    const auto parent = fs::path(normal).parent_path();
    if (normal != "/" && !parent.empty()) view.entries.push_back({parent.string(), "..", true, true});
    view.entries.insert(view.entries.end(), directories.begin(), directories.end());
    view.entries.insert(view.entries.end(), files.begin(), files.end());
    for (const auto& file : files) view.files.push_back(file.path);
    if (cancel) cancel->check();
    return view;
}

void NavigationOrder::reset()
{
    history_.clear();
    bag_.clear();
    historyIndex_ = -1;
    shuffleStarted_ = false;
}

void NavigationOrder::select(const std::string& path)
{
    if (historyIndex_ >= 0 && history_[static_cast<std::size_t>(historyIndex_)] == path) return;
    history_.resize(static_cast<std::size_t>(historyIndex_ + 1));
    history_.push_back(path);
    historyIndex_ = static_cast<int>(history_.size()) - 1;
    bag_.erase(std::remove(bag_.begin(), bag_.end(), path), bag_.end());
}

std::optional<std::string> NavigationOrder::next(const std::vector<std::string>& files, const std::string& current,
                                                 PlaybackMode mode, bool ended)
{
    const auto contains = [&](const std::string& path) { return std::find(files.begin(), files.end(), path) != files.end(); };
    if (files.empty() || (ended && mode == PlaybackMode::SingleFile)) return std::nullopt;
    if (ended && mode == PlaybackMode::RepeatOne) return current;
    if (lastMode_ != mode) { bag_.clear(); shuffleStarted_ = false; lastMode_ = mode; }
    if (mode == PlaybackMode::Shuffle || mode == PlaybackMode::Random) {
        while (historyIndex_ + 1 < static_cast<int>(history_.size())) {
            const auto& path = history_[static_cast<std::size_t>(++historyIndex_)];
            if (contains(path)) return path;
        }
    }
    std::string chosen;
    if (mode == PlaybackMode::Shuffle) {
        bag_.erase(std::remove_if(bag_.begin(), bag_.end(), [&](const std::string& p) { return !contains(p); }), bag_.end());
        if (bag_.empty()) {
            for (const auto& file : files) if (shuffleStarted_ || file != current) bag_.push_back(file);
            std::shuffle(bag_.begin(), bag_.end(), random_);
            shuffleStarted_ = true;
            if (bag_.empty()) bag_.push_back(files.front());
            if (bag_.size() > 1 && bag_[0] == current) std::swap(bag_[0], bag_[1]);
        }
        chosen = bag_.front();
        bag_.erase(bag_.begin());
    } else if (mode == PlaybackMode::Random) {
        std::vector<std::string> candidates;
        for (const auto& file : files) if (file != current) candidates.push_back(file);
        if (candidates.empty()) chosen = files.front();
        else chosen = candidates[std::uniform_int_distribution<std::size_t>(0, candidates.size() - 1)(random_)];
    } else {
        const auto found = std::find(files.begin(), files.end(), current);
        const long index = found == files.end() ? -1 : static_cast<long>(found - files.begin());
        if (index + 1 >= static_cast<long>(files.size()) && ended && mode == PlaybackMode::InOrder) return std::nullopt;
        chosen = files[static_cast<std::size_t>(index + 1) % files.size()];
    }
    select(chosen);
    return chosen;
}

std::optional<std::string> NavigationOrder::previous(const std::vector<std::string>& files, const std::string& current,
                                                     PlaybackMode mode)
{
    if (files.empty()) return std::nullopt;
    if (mode == PlaybackMode::Shuffle || mode == PlaybackMode::Random) {
        while (historyIndex_ > 0) {
            const auto& path = history_[static_cast<std::size_t>(--historyIndex_)];
            if (std::find(files.begin(), files.end(), path) != files.end()) return path;
        }
        return current.empty() ? files.front() : current;
    }
    const auto found = std::find(files.begin(), files.end(), current);
    const long index = current.empty() || found == files.end() ? 0 : static_cast<long>(found - files.begin());
    const auto count = static_cast<long>(files.size());
    const auto chosen = files[static_cast<std::size_t>((index - 1 + count) % count)];
    select(chosen);
    return chosen;
}
} // namespace mvista
