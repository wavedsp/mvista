#include "Settings.h"
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <thread>

namespace mvista {
namespace {
class FileLock {
public:
    explicit FileLock(const std::filesystem::path& path)
    {
        fd_ = ::open(path.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0644);
        if (fd_ < 0) throw std::runtime_error("Cannot open the settings lock " + path.string());
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        while (::flock(fd_, LOCK_EX | LOCK_NB) != 0) {
            if (std::chrono::steady_clock::now() >= deadline) {
                ::close(fd_);
                throw std::runtime_error("Another instance is still saving settings. Try again.");
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(20));
        }
    }
    ~FileLock() { ::flock(fd_, LOCK_UN); ::close(fd_); }
    FileLock(const FileLock&) = delete;
    FileLock& operator=(const FileLock&) = delete;

private:
    int fd_ = -1;
};

std::string invalid(const std::filesystem::path& path) { return "Invalid viewer settings: " + path.string(); }

NSString* nsText(const std::string& text) { return [NSString stringWithUTF8String:text.c_str()] ?: @""; }

bool isBoolean(id value)
{
    return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

bool isNumber(id value) { return [value isKindOfClass:NSNumber.class] && !isBoolean(value); }

bool missing(id value) { return value == nil || value == NSNull.null; }

double number(NSDictionary* document, NSString* key, double fallback, const std::filesystem::path& path)
{
    id value = document[key];
    if (missing(value)) return fallback;
    if (!isNumber(value)) throw std::runtime_error(invalid(path));
    return [value doubleValue];
}

bool flag(NSDictionary* document, NSString* key, bool fallback, const std::filesystem::path& path)
{
    id value = document[key];
    if (missing(value)) return fallback;
    if (!isBoolean(value)) throw std::runtime_error(invalid(path));
    return [value boolValue];
}

int enumeration(NSDictionary* document, NSString* key, int fallback, int count, const std::filesystem::path& path)
{
    id value = document[key];
    if (missing(value)) return fallback;
    if (!isNumber(value)) throw std::runtime_error(invalid(path));
    const double raw = [value doubleValue];
    if (raw != std::floor(raw) || raw < 0 || raw >= count) throw std::runtime_error(invalid(path));
    return static_cast<int>(raw);
}

std::optional<std::string> text(NSDictionary* document, NSString* key, const std::filesystem::path& path)
{
    id value = document[key];
    if (missing(value)) return std::nullopt;
    if (![value isKindOfClass:NSString.class]) throw std::runtime_error(invalid(path));
    return std::string([value UTF8String]);
}

std::optional<WindowPlacement> placement(NSDictionary* document, NSString* key, const std::filesystem::path& path)
{
    id value = document[key];
    if (missing(value)) return std::nullopt;
    if (![value isKindOfClass:NSDictionary.class]) throw std::runtime_error(invalid(path));
    WindowPlacement result;
    result.left = number(value, @"Left", 0, path);
    result.top = number(value, @"Top", 0, path);
    result.width = number(value, @"Width", 0, path);
    result.height = number(value, @"Height", 0, path);
    result.maximized = flag(value, @"Maximized", false, path);
    if (!result.valid()) throw std::runtime_error(invalid(path));
    return result;
}

id placementJson(const std::optional<WindowPlacement>& value)
{
    if (!value) return NSNull.null;
    return @{@"Left": @(value->left), @"Top": @(value->top), @"Width": @(value->width), @"Height": @(value->height),
             @"Maximized": @(value->maximized)};
}

id optionalText(const std::optional<std::string>& value) { return value ? (id)nsText(*value) : (id)NSNull.null; }

NSArray* memoryJson(const std::vector<FolderMemory>& memory)
{
    NSMutableArray* result = [NSMutableArray array];
    for (const auto& item : memory)
        [result addObject:@{@"Kind": @(static_cast<int>(item.kind)), @"Folder": nsText(item.folder),
                            @"File": nsText(item.file), @"Position": @(item.position)}];
    return result;
}

NSArray* tabsJson(const std::array<std::string, FolderTabCount>& tabs)
{
    NSMutableArray* result = [NSMutableArray array];
    for (const auto& tab : tabs) [result addObject:nsText(tab)];
    return result;
}

// Never throws: anything unexpected reads as no capabilities, so the formats are detected again.
std::optional<FormatCapabilities> capabilities(NSDictionary* document)
{
    id value = document[@"FormatCapabilities"];
    if (![value isKindOfClass:NSDictionary.class]) return std::nullopt;
    NSDictionary* object = value;
    id version = object[@"ProbeVersion"], app = object[@"AppVersion"];
    if (!isNumber(version) || [version doubleValue] != std::floor([version doubleValue]) || std::abs([version doubleValue]) > 1e9)
        return std::nullopt;
    if (![app isKindOfClass:NSString.class] || ![app UTF8String]) return std::nullopt;
    FormatCapabilities result;
    result.probeVersion = [version intValue];
    result.appVersion = [app UTF8String];
    for (NSString* key in @[@"ImageExtensions", @"VideoExtensions"]) {
        id list = object[key];
        if (missing(list)) continue;
        if (![list isKindOfClass:NSArray.class]) return std::nullopt;
        std::vector<std::string> extensions;
        for (id item in (NSArray*)list) {
            if (![item isKindOfClass:NSString.class] || ![item UTF8String]) return std::nullopt;
            extensions.push_back([item UTF8String]);
        }
        if ([key isEqualToString:@"ImageExtensions"]) result.imageExtensions = std::move(extensions);
        else result.videoExtensions = std::move(extensions);
    }
    return result;
}

NSArray* textsJson(const std::vector<std::string>& texts)
{
    NSMutableArray* result = [NSMutableArray array];
    for (const auto& text : texts) [result addObject:nsText(text)];
    return result;
}

id capabilitiesJson(const std::optional<FormatCapabilities>& value)
{
    if (!value) return NSNull.null;
    NSMutableDictionary* result = [NSMutableDictionary dictionary];
    result[@"ProbeVersion"] = @(value->probeVersion);
    result[@"AppVersion"] = nsText(value->appVersion);
    if (value->imageExtensions) result[@"ImageExtensions"] = textsJson(*value->imageExtensions);
    if (value->videoExtensions) result[@"VideoExtensions"] = textsJson(*value->videoExtensions);
    return result;
}

bool isDirectory(const std::string& path)
{
    std::error_code error;
    return !path.empty() && std::filesystem::is_directory(path, error);
}
} // namespace

std::string homeFolder()
{
    @autoreleasepool { return NSHomeDirectory().fileSystemRepresentation; }
}

std::string defaultFolder(MediaKind kind)
{
    @autoreleasepool {
        NSArray<NSString*>* found = NSSearchPathForDirectoriesInDomains(
            kind == MediaKind::Image ? NSPicturesDirectory : NSMoviesDirectory, NSUserDomainMask, YES);
        for (NSString* folder in found) if (isDirectory(folder.fileSystemRepresentation)) return folder.fileSystemRepresentation;
        return homeFolder();
    }
}

std::array<std::string, FolderTabCount>& folderTabs(ViewerSettings& settings, MediaKind kind)
{
    return kind == MediaKind::Image ? settings.imageTabs : settings.videoTabs;
}

int& activeTab(ViewerSettings& settings, MediaKind kind) { return kind == MediaKind::Image ? settings.imageTab : settings.videoTab; }

std::string tabFolder(const ViewerSettings& settings, MediaKind kind, int index)
{
    const auto& tabs = kind == MediaKind::Image ? settings.imageTabs : settings.videoTabs;
    const auto& folder = tabs[static_cast<std::size_t>(std::clamp(index, 0, FolderTabCount - 1))];
    if (isDirectory(folder)) return folder;
    return defaultFolder(kind);
}

void rememberFile(ViewerSettings& settings, MediaKind kind, const std::string& file, double position)
{
    const auto folder = std::filesystem::path(file).parent_path().string();
    auto& memory = settings.folderMemory;
    memory.erase(std::remove_if(memory.begin(), memory.end(),
                                [&](const FolderMemory& item) { return item.kind == kind && item.folder == folder; }),
                 memory.end());
    memory.insert(memory.begin(), {kind, folder, file, std::isfinite(position) ? std::max(0.0, position) : 0.0});
    const auto isTab = [&](const FolderMemory& item) {
        const auto& tabs = item.kind == MediaKind::Image ? settings.imageTabs : settings.videoTabs;
        return std::find(tabs.begin(), tabs.end(), item.folder) != tabs.end();
    };
    for (std::size_t i = memory.size(); i-- > 0 && memory.size() > MaxFolderMemory;)
        if (!isTab(memory[i])) memory.erase(memory.begin() + static_cast<std::ptrdiff_t>(i));
}

const FolderMemory* recallFolder(const ViewerSettings& settings, MediaKind kind, const std::string& folder)
{
    for (const auto& item : settings.folderMemory)
        if (item.kind == kind && item.folder == folder) return &item;
    return nullptr;
}

bool WindowPlacement::valid() const
{
    return std::isfinite(left) && std::isfinite(top) && std::isfinite(width) && std::isfinite(height) &&
           std::abs(left) <= 1'000'000 && std::abs(top) <= 1'000'000 && width >= 900 && width <= 32768 &&
           height >= 550 && height <= 32768;
}

SettingsStore::SettingsStore(std::filesystem::path directory) : directory_(std::filesystem::absolute(std::move(directory)))
{
    std::filesystem::create_directories(directory_);
    path_ = directory_ / "settings.json";
}

ViewerSettings SettingsStore::load() const
{
    FileLock lock(directory_ / "settings.lock");
    return read();
}

ViewerSettings SettingsStore::read() const
{
    ViewerSettings settings;
    std::error_code error;
    if (!std::filesystem::exists(path_, error)) return settings;
    @autoreleasepool {
        NSData* data = [NSData dataWithContentsOfFile:nsText(path_.string())];
        if (data == nil) throw std::runtime_error("Cannot read " + path_.string());
        NSError* parseError = nil;
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:&parseError];
        if (parsed == nil)
            throw std::runtime_error(invalid(path_) + "\n" + (parseError.localizedDescription.UTF8String ?: ""));
        if (![parsed isKindOfClass:NSDictionary.class]) throw std::runtime_error("Empty settings document: " + path_.string());
        NSDictionary* document = parsed;
        settings.lastFile = text(document, @"LastFile", path_);
        settings.lastFolder = text(document, @"LastFolder", path_);
        settings.kind = static_cast<MediaKind>(enumeration(document, @"Kind", 0, 2, path_));
        settings.position = number(document, @"Position", 0, path_);
        settings.infoExpanded = flag(document, @"InfoExpanded", false, path_);
        // Settings from before Auto only stored "ActualSize"; their Fit mode becomes the new Auto default.
        settings.sizing = flag(document, @"ActualSize", false, path_) ? ImageSizing::Actual : ImageSizing::Auto;
        if (!missing(document[@"ImageSizing"]))
            settings.sizing = static_cast<ImageSizing>(enumeration(document, @"ImageSizing", 0, 3, path_));
        settings.sidebarWidth = number(document, @"SidebarWidth", 245, path_);
        settings.volume = number(document, @"Volume", 75, path_);
        settings.muted = flag(document, @"Muted", false, path_);
        settings.theme = static_cast<AppTheme>(enumeration(document, @"Theme", 0, 3, path_));
        settings.accent = static_cast<AccentScheme>(enumeration(document, @"Accent", 0, 5, path_));
        settings.mode = static_cast<PlaybackMode>(enumeration(document, @"Mode", 1, 6, path_));
        settings.hardwareDecoding = flag(document, @"HardwareDecoding", true, path_);
        settings.imageWindow = placement(document, @"ImageWindow", path_);
        settings.videoWindow = placement(document, @"VideoWindow", path_);
        for (const auto kind : {MediaKind::Image, MediaKind::Video}) {
            id tabs = document[kind == MediaKind::Image ? @"ImageTabs" : @"VideoTabs"];
            if (missing(tabs)) continue;
            if (![tabs isKindOfClass:NSArray.class] || [tabs count] > FolderTabCount) throw std::runtime_error(invalid(path_));
            for (NSUInteger i = 0; i < [tabs count]; ++i) {
                id tab = tabs[i];
                if (!missing(tab) && ![tab isKindOfClass:NSString.class]) throw std::runtime_error(invalid(path_));
                folderTabs(settings, kind)[i] = [tab isKindOfClass:NSString.class] ? std::string([tab UTF8String]) : "";
            }
        }
        settings.imageTab = enumeration(document, @"ImageTab", 0, FolderTabCount, path_);
        settings.videoTab = enumeration(document, @"VideoTab", 0, FolderTabCount, path_);
        settings.formatCapabilities = capabilities(document);
        id memory = document[@"FolderMemory"];
        if (!missing(memory)) {
            if (![memory isKindOfClass:NSArray.class]) throw std::runtime_error(invalid(path_));
            for (id item in memory) {
                if (![item isKindOfClass:NSDictionary.class]) throw std::runtime_error(invalid(path_));
                const auto folder = text(item, @"Folder", path_), file = text(item, @"File", path_);
                if (!folder || !file) throw std::runtime_error(invalid(path_));
                const double position = number(item, @"Position", 0, path_);
                settings.folderMemory.push_back({static_cast<MediaKind>(enumeration(item, @"Kind", 0, 2, path_)), *folder,
                                                 *file, std::isfinite(position) ? std::max(0.0, position) : 0.0});
                if (settings.folderMemory.size() >= MaxFolderMemory) break;
            }
        } else if (settings.lastFolder) {
            // Settings from before folder tabs: the last folder becomes the first tab of its kind.
            folderTabs(settings, settings.kind)[0] = *settings.lastFolder;
            activeTab(settings, settings.kind) = 0;
            if (settings.lastFile && std::filesystem::path(*settings.lastFile).parent_path() == *settings.lastFolder)
                settings.folderMemory.push_back({settings.kind, *settings.lastFolder, *settings.lastFile,
                                                 std::max(0.0, settings.position)});
        }
    }
    if (!std::isfinite(settings.volume) || !std::isfinite(settings.position) || !std::isfinite(settings.sidebarWidth))
        throw std::runtime_error(invalid(path_));
    settings.volume = std::clamp(settings.volume, 0.0, MaxVolume);
    settings.position = std::max(0.0, settings.position);
    settings.sidebarWidth = std::clamp(settings.sidebarWidth, 170.0, 480.0);
    return settings;
}

void SettingsStore::save(ViewerSettings& settings, const std::set<MediaKind>* changedWindows) const
{
    FileLock lock(directory_ / "settings.lock");
    std::error_code error;
    if (changedWindows && std::filesystem::exists(path_, error)) {
        try {
            const auto latest = read();
            if (!changedWindows->count(MediaKind::Image)) settings.imageWindow = latest.imageWindow;
            if (!changedWindows->count(MediaKind::Video)) settings.videoWindow = latest.videoWindow;
        } catch (const std::exception&) {
            // An unreadable file is replaced by this instance's complete settings.
        }
    }
    @autoreleasepool {
        NSDictionary* document = @{
            @"LastFile": optionalText(settings.lastFile),
            @"LastFolder": optionalText(settings.lastFolder),
            @"Kind": @(static_cast<int>(settings.kind)),
            @"Position": @(settings.position),
            @"InfoExpanded": @(settings.infoExpanded),
            @"ImageSizing": @(static_cast<int>(settings.sizing)),
            @"ActualSize": @(settings.sizing == ImageSizing::Actual),
            @"SidebarWidth": @(settings.sidebarWidth),
            @"Volume": @(settings.volume),
            @"Muted": @(settings.muted),
            @"Theme": @(static_cast<int>(settings.theme)),
            @"Accent": @(static_cast<int>(settings.accent)),
            @"Mode": @(static_cast<int>(settings.mode)),
            @"HardwareDecoding": @(settings.hardwareDecoding),
            @"ImageWindow": placementJson(settings.imageWindow),
            @"VideoWindow": placementJson(settings.videoWindow),
            @"ImageTabs": tabsJson(settings.imageTabs),
            @"VideoTabs": tabsJson(settings.videoTabs),
            @"ImageTab": @(settings.imageTab),
            @"VideoTab": @(settings.videoTab),
            @"FolderMemory": memoryJson(settings.folderMemory),
            @"FormatCapabilities": capabilitiesJson(settings.formatCapabilities)};
        NSError* failure = nil;
        NSData* data = [NSJSONSerialization dataWithJSONObject:document
            options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:&failure];
        if (data == nil) throw std::runtime_error(std::string("Cannot encode settings: ") +
                                                  (failure.localizedDescription.UTF8String ?: ""));
        // NSDataWritingAtomic writes a temporary file beside settings.json and renames it into place.
        if (![data writeToFile:nsText(path_.string()) options:NSDataWritingAtomic error:&failure])
            throw std::runtime_error("Cannot write " + path_.string() + ": " + (failure.localizedDescription.UTF8String ?: ""));
    }
}
} // namespace mvista
