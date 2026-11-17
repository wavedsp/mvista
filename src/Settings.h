#pragma once
#include "FormatProbe.h"
#include "Media.h"
#include <algorithm>
#include <array>
#include <filesystem>
#include <optional>
#include <set>
#include <string>
#include <vector>

namespace mvista {
enum class AppTheme { System = 0, Light, Dark };
// Red is kept for settings compatibility with WVista; the menu offers Blue, Green, Purple and Grey.
enum class AccentScheme { Blue = 0, Green, Red, Purple, Grey };
// "ImageSizing" like WVista: Auto shows images 1:1 when they fit the view and fits larger ones.
enum class ImageSizing { Auto = 0, Fit, Actual };

// Left/Top are measured from the top-left of the main screen, like WVista's window coordinates.
struct WindowPlacement {
    double left = 0, top = 0, width = 1180, height = 780;
    bool maximized = true;
    bool valid() const;
};

constexpr int FolderTabCount = 3;
constexpr std::size_t MaxFolderMemory = 200;

// Volume slider limit in percent, like VLC's 125%: it lifts quietly mastered clips. AVFoundation caps volume at 1,
// so above 100% the audio is amplified digitally (FFPlayer scales its samples; AVPlayer items get an AudioBoost tap).
constexpr double MaxVolume = 125;
// Linear gain for a slider percentage: linear up to 100% as before, then cubic like libmpv (WVista) and GStreamer
// (XVista), so 125% is about 1.95x (+5.8 dB) on every platform.
inline float volumeGain(double percent)
{
    const double value = std::clamp(percent, 0.0, MaxVolume) / 100;
    return static_cast<float>(value <= 1 ? value : value * value * value);
}

// The file last selected in a folder, and its playback position for videos.
struct FolderMemory {
    MediaKind kind = MediaKind::Image;
    std::string folder;
    std::string file;
    double position = 0;
};

struct ViewerSettings {
    std::optional<std::string> lastFile;
    std::optional<std::string> lastFolder;
    MediaKind kind = MediaKind::Image;
    double position = 0;
    bool infoExpanded = false;
    ImageSizing sizing = ImageSizing::Auto;
    double sidebarWidth = 245;
    double volume = 75;
    bool muted = false;
    AppTheme theme = AppTheme::System;
    AccentScheme accent = AccentScheme::Blue;
    PlaybackMode mode = PlaybackMode::InOrder;
    bool hardwareDecoding = true;
    std::optional<WindowPlacement> imageWindow;
    std::optional<WindowPlacement> videoWindow;
    // Folder tabs per media kind; an empty folder means the default folder (see defaultFolder).
    std::array<std::string, FolderTabCount> imageTabs, videoTabs;
    int imageTab = 0, videoTab = 0;
    std::vector<FolderMemory> folderMemory; // Most recent first.
    // "FormatCapabilities"; missing or malformed in the file reads as nullopt, which makes the app detect again.
    std::optional<FormatCapabilities> formatCapabilities;
};

// ~/Pictures or ~/Movies, or the home folder when it does not exist.
std::string defaultFolder(MediaKind kind);
std::string homeFolder();
std::array<std::string, FolderTabCount>& folderTabs(ViewerSettings& settings, MediaKind kind);
int& activeTab(ViewerSettings& settings, MediaKind kind);
// The tab's folder when it still exists, otherwise the default folder.
std::string tabFolder(const ViewerSettings& settings, MediaKind kind, int index);
// Remembers file as its folder's selection. The oldest entries beyond MaxFolderMemory are dropped, except tab folders.
void rememberFile(ViewerSettings& settings, MediaKind kind, const std::string& file, double position = 0);
const FolderMemory* recallFolder(const ViewerSettings& settings, MediaKind kind, const std::string& folder);

// settings.json in the settings directory (default Product::settingsDirectory: ~/.mvista, ~/.macipv or ~/.macvmp),
// shared by every process of that product.
class SettingsStore {
public:
    explicit SettingsStore(std::filesystem::path directory);
    const std::filesystem::path& directory() const { return directory_; }
    const std::filesystem::path& path() const { return path_; }
    ViewerSettings load() const;
    // Window placements not in changedWindows keep the value another instance saved most recently.
    void save(ViewerSettings& settings, const std::set<MediaKind>* changedWindows = nullptr) const;

private:
    ViewerSettings read() const;
    std::filesystem::path directory_;
    std::filesystem::path path_;
};
} // namespace mvista
