#pragma once
#include <atomic>
#include <cstdint>
#include <filesystem>
#include <memory>
#include <optional>
#include <random>
#include <stdexcept>
#include <string>
#include <vector>

namespace mvista {
enum class MediaKind { Image = 0, Video = 1 };
enum class PlaybackMode { SingleFile = 0, InOrder, ListLoop, Shuffle, Random, RepeatOne };

// Thrown when a worker notices its cancellation token; callers drop the result silently.
struct Cancelled : std::runtime_error {
    Cancelled() : std::runtime_error("Operation cancelled.") {}
};

// Shared between the UI thread and a worker; cancel() is sticky.
class CancelToken {
public:
    void cancel() { cancelled_.store(true); }
    bool cancelled() const { return cancelled_.load(); }
    void check() const { if (cancelled()) throw Cancelled(); }

private:
    std::atomic<bool> cancelled_{false};
};
using CancelPtr = std::shared_ptr<CancelToken>;

extern const std::vector<std::string> ImageExtensions;
extern const std::vector<std::string> VideoExtensions;
extern const std::vector<std::string> SubtitleExtensions;
// The extensions mediaKind, folder scans and the Open panel accept: the lists above until setMediaExtensions installs
// the detected ones (see FormatProbe.h). Safe to call from any thread.
std::vector<std::string> acceptedExtensions(MediaKind kind);
void setMediaExtensions(std::vector<std::string> images, std::vector<std::string> videos);
std::optional<MediaKind> mediaKind(const std::filesystem::path& path);
// "m:ss", or "h:mm:ss" from one hour; invalid or negative values show "0:00" (WVista MediaFiles.Time).
std::string timeText(double seconds);
// Explorer-style ordering: case-insensitive, digit runs compared by value; ties fall back to byte order.
int naturalCompare(const std::string& first, const std::string& second);

struct FolderEntry {
    std::string path;
    std::string name;
    bool directory = false;
    bool parent = false;
};

struct FolderView {
    std::string path;
    MediaKind kind = MediaKind::Image;
    std::vector<FolderEntry> entries;
    std::vector<std::string> files;
};

// "..", then subfolders, then files of one kind, each in natural order. Hidden (dot) entries and bundles are skipped.
FolderView readFolder(const std::filesystem::path& path, MediaKind kind, const CancelToken* cancel = nullptr);

// The file to select when entering a folder: the remembered file, or when it is gone the file that now sorts in its
// place (else the last file), or the first file when nothing is remembered.
std::optional<std::string> resumeTarget(const std::vector<std::string>& files, const std::optional<std::string>& remembered);

// Folder navigation for Previous/Next and end-of-video advancing (WVista NavigationOrder).
class NavigationOrder {
public:
    explicit NavigationOrder(std::uint32_t seed = std::random_device{}()) : random_(seed) {}
    void reset();
    void select(const std::string& path);
    std::optional<std::string> next(const std::vector<std::string>& files, const std::string& current,
                                    PlaybackMode mode, bool ended = false);
    std::optional<std::string> previous(const std::vector<std::string>& files, const std::string& current,
                                        PlaybackMode mode);

private:
    std::mt19937 random_;
    std::vector<std::string> history_;
    std::vector<std::string> bag_;
    int historyIndex_ = -1;
    PlaybackMode lastMode_ = PlaybackMode::SingleFile;
    bool shuffleStarted_ = false;
};
} // namespace mvista
