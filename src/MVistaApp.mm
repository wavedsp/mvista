#import <AVFoundation/AVFoundation.h>
#import <Cocoa/Cocoa.h>
#import <CoreServices/CoreServices.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <VideoToolbox/VideoToolbox.h>
#include "AudioBoost.h"
#include "FFPlayer.h"
#include "FormatProbe.h"
#include "HelpWindow.h"
#include "ImageLoader.h"
#include "Media.h"
#include "Metadata.h"
#include "Product.h"
#include "Settings.h"
#include "Subtitles.h"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <memory>
#include <optional>
#include <set>

using namespace mvista;
namespace fs = std::filesystem;

namespace {
NSString* initialMessage()
{
    const Product& product = Product::current();
    if (product.bothKinds()) return @"Open an image, video or folder.\nDrop a file here, or press \u2318O.";
    return product.images ? @"Open an image or folder.\nDrop a file here, or press \u2318O."
                          : @"Open a video or folder.\nDrop a file here, or press \u2318O.";
}

// The About panel text after the product description; each product names only the engines it uses.
NSString* aboutDetails()
{
    switch (Product::current().productId) {
    case ProductId::MacIPV:
        return @"macOS port of WinIPV. Images are decoded with ImageIO and shown as 8-bit sRGB; HDR images are rendered "
                "to SDR.";
    case ProductId::MacVMP:
        return @"macOS port of WinVMP. Video uses AVFoundation with VideoToolbox hardware decoding, and the bundled FFmpeg "
                "for the containers and codecs AVFoundation cannot play; HDR video is rendered to SDR.";
    case ProductId::MVista:
        break;
    }
    return @"macOS ports of WVista, MIPV and MVMP. Images are decoded with ImageIO and shown as 8-bit sRGB; HDR images and "
            "video are rendered to SDR. Video uses AVFoundation with VideoToolbox hardware decoding.";
}

NSArray<NSString*>* const ModeLabels = @[@"One file only", @"In order", @"List loop", @"Shuffle", @"Random", @"One file loop"];
// Accent and dark accent text (WVista Appearance.cs): Blue, Green, Red, Purple, Grey.
const unsigned AccentLight[] = {0x2563EB, 0x157347, 0xC43B3B, 0x7B3FB7, 0x586575};
const unsigned AccentDark[] = {0x8DB9FF, 0x7ED7A5, 0xFFAAAA, 0xD4ABFF, 0xCED7E3};
NSArray<NSString*>* const AccentNames = @[@"Blue", @"Green", @"Red", @"Purple", @"Grey"];
int currentAccent = 0;

NSColor* rgb(unsigned value)
{
    return [NSColor colorWithSRGBRed:((value >> 16) & 0xFF) / 255.0 green:((value >> 8) & 0xFF) / 255.0
                                blue:(value & 0xFF) / 255.0 alpha:1];
}

// The accent for fills (selection, slider), and a lighter variant for glyphs on dark backgrounds.
NSColor* accentColor() { return rgb(AccentLight[std::clamp(currentAccent, 0, 4)]); }

NSColor* accentTextColor()
{
    const int index = std::clamp(currentAccent, 0, 4);
    return [NSColor colorWithName:nil dynamicProvider:^NSColor*(NSAppearance* appearance) {
        const bool dark = [[appearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]]
            isEqualToString:NSAppearanceNameDarkAqua];
        return rgb(dark ? AccentDark[index] : AccentLight[index]);
    }];
}

NSString* ns(const std::string& text) { return [NSString stringWithUTF8String:text.c_str()] ?: @""; }
std::string str(NSString* text) { return text.fileSystemRepresentation ?: ""; }
std::string utf8(NSString* text) { return text.UTF8String ?: ""; }

// AVFoundation decodes AV1 only in hardware, and only Main profile; anything else stalls on a black picture.
bool avFoundationDecodesAV1(CMFormatDescriptionRef description)
{
    if (!VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) return false;
    NSDictionary* atoms = (__bridge NSDictionary*)CMFormatDescriptionGetExtension(description, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    NSData* config = [atoms[@"av1C"] isKindOfClass:NSData.class] ? atoms[@"av1C"] : nil;
    // av1C: marker/version byte, then seq_profile in the top three bits.
    return config.length < 2 || (static_cast<const uint8_t*>(config.bytes)[1] >> 5) == 0;
}

// VP8, VP9 and AV1 that AVFoundation cannot decode go to FFmpeg, which plays them or explains why it cannot.
bool preferFFmpeg(AVAsset* asset)
{
    for (AVAssetTrack* track in [asset tracksWithMediaType:AVMediaTypeVideo])
        for (id item in track.formatDescriptions) {
            const auto description = (__bridge CMFormatDescriptionRef)item;
            const FourCharCode codec = CMFormatDescriptionGetMediaSubType(description);
            if (codec == kCMVideoCodecType_VP9 || codec == 'vp08') return true;
            if (codec == kCMVideoCodecType_AV1 && !avFoundationDecodesAV1(description)) return true;
        }
    return false;
}

std::string ffColorName(const std::string& name)
{
    if (name == "bt709") return "bt.709";
    if (name == "bt2020" || name == "bt2020nc" || name == "bt2020c") return "bt.2020";
    if (name == "smpte170m" || name == "bt470bg" || name == "smpte240m") return "bt.601";
    if (name == "smpte2084") return "PQ (HDR)";
    if (name == "arib-std-b67") return "HLG (HDR)";
    if (name == "iec61966-2-1") return "sRGB";
    return name.empty() ? "unknown" : name;
}
std::string fileName(const std::string& path) { return fs::path(path).filename().string(); }

NSTextField* label(NSString* text, CGFloat size = 0, NSFontWeight weight = NSFontWeightRegular)
{
    NSTextField* field = [NSTextField labelWithString:text ?: @""];
    field.font = [NSFont systemFontOfSize:size > 0 ? size : NSFont.systemFontSize weight:weight];
    field.lineBreakMode = NSLineBreakByTruncatingTail;
    field.translatesAutoresizingMaskIntoConstraints = NO;
    [field setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    return field;
}

NSButton* symbolButton(NSString* symbol, NSString* name, NSString* tip, id target, SEL action)
{
    NSButton* button = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:name]
                                          target:target action:action];
    button.bezelStyle = NSBezelStyleTexturedRounded;
    button.toolTip = tip ?: name;
    button.accessibilityLabel = name;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    return button;
}

// Auto, 1:1 and Fit: exclusive push-on buttons; the current mode is drawn pressed.
NSButton* sizingButton(NSString* title, NSString* tip, id target, SEL action)
{
    NSButton* button = [NSButton buttonWithTitle:title target:target action:action];
    button.bezelStyle = NSBezelStyleTexturedRounded;
    [button setButtonType:NSButtonTypePushOnPushOff];
    button.toolTip = tip;
    button.translatesAutoresizingMaskIntoConstraints = NO;
    return button;
}

void setSymbol(NSButton* button, NSString* symbol, NSString* name)
{
    button.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:name];
    button.accessibilityLabel = name;
}

NSStackView* stack(NSUserInterfaceLayoutOrientation orientation, CGFloat spacing, NSArray<NSView*>* views = @[])
{
    NSStackView* view = [NSStackView stackViewWithViews:views];
    view.orientation = orientation;
    view.spacing = spacing;
    view.alignment = orientation == NSUserInterfaceLayoutOrientationHorizontal ? NSLayoutAttributeCenterY : NSLayoutAttributeLeading;
    view.translatesAutoresizingMaskIntoConstraints = NO;
    return view;
}

NSMenuItem* menuItem(NSMenu* menu, NSString* title, SEL action, NSString* key = @"",
                     NSEventModifierFlags modifiers = NSEventModifierFlagCommand)
{
    NSMenuItem* item = [menu addItemWithTitle:title action:action keyEquivalent:key];
    item.keyEquivalentModifierMask = key.length ? modifiers : 0;
    return item;
}

NSString* functionKey(unichar key) { return [NSString stringWithCharacters:&key length:1]; }
} // namespace

// Rows painted with the accent like WVista's list selection.
@interface MVistaRowView : NSTableRowView
@end

@implementation MVistaRowView
- (void)drawSelectionInRect:(NSRect)dirtyRect
{
    (void)dirtyRect;
    [(self.emphasized ? accentColor() : [accentColor() colorWithAlphaComponent:0.35]) setFill];
    NSRectFill(self.bounds);
}
- (NSBackgroundStyle)interiorBackgroundStyle
{
    return self.selected && self.emphasized ? NSBackgroundStyleEmphasized : NSBackgroundStyleNormal;
}
@end

@interface MVistaSliderCell : NSSliderCell
@end

@implementation MVistaSliderCell
- (void)drawBarInside:(NSRect)rect flipped:(BOOL)flipped
{
    (void)flipped;
    rect.size.height = 4;
    rect.origin.y = NSMidY(self.controlView.bounds) - 2;
    [NSColor.quaternaryLabelColor setFill];
    [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:2 yRadius:2] fill];
    const CGFloat fraction = self.maxValue > self.minValue ? (self.doubleValue - self.minValue) / (self.maxValue - self.minValue) : 0;
    rect.size.width *= std::clamp<CGFloat>(fraction, 0, 1);
    [(self.enabled ? accentColor() : NSColor.tertiaryLabelColor) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:rect xRadius:2 yRadius:2] fill];
}
@end

// 0..MaxVolume (125%) volume: arrows and the wheel move 1%, Page Up/Down 5% (WVista slider SmallChange/LargeChange).
@interface MVistaVolumeSlider : NSSlider
@end

@implementation MVistaVolumeSlider
+ (Class)cellClass { return MVistaSliderCell.class; }
- (BOOL)adjustBy:(NSInteger)change
{
    if (!self.enabled) return NO;
    self.doubleValue = std::clamp<NSInteger>(std::lround(self.doubleValue) + change, 0, std::lround(self.maxValue));
    [self sendAction:self.action to:self.target];
    NSAccessibilityPostNotification(self, NSAccessibilityValueChangedNotification);
    return YES;
}
- (void)keyDown:(NSEvent*)event
{
    const unichar key = event.charactersIgnoringModifiers.length ? [event.charactersIgnoringModifiers characterAtIndex:0] : 0;
    if (key == NSRightArrowFunctionKey || key == NSUpArrowFunctionKey) [self adjustBy:1];
    else if (key == NSLeftArrowFunctionKey || key == NSDownArrowFunctionKey) [self adjustBy:-1];
    else if (key == NSPageUpFunctionKey) [self adjustBy:5];
    else if (key == NSPageDownFunctionKey) [self adjustBy:-5];
    else [super keyDown:event];
}
- (void)scrollWheel:(NSEvent*)event
{
    const CGFloat delta = event.scrollingDeltaY != 0 ? event.scrollingDeltaY : -event.scrollingDeltaX;
    if (delta != 0) [self adjustBy:delta > 0 ? 1 : -1];
}
- (BOOL)accessibilityPerformIncrement { return [self adjustBy:1]; }
- (BOOL)accessibilityPerformDecrement { return [self adjustBy:-1]; }
- (NSString*)accessibilityValueDescription { return [NSString stringWithFormat:@"%ld%%", std::lround(self.doubleValue)]; }
@end

// Keeps a document smaller than the view centered (1:1 images).
@interface MVistaCenteringClipView : NSClipView
@end

@implementation MVistaCenteringClipView
- (NSRect)constrainBoundsRect:(NSRect)proposed
{
    NSRect rect = [super constrainBoundsRect:proposed];
    const NSRect document = self.documentView.frame;
    if (document.size.width < rect.size.width) rect.origin.x = (document.size.width - rect.size.width) / 2;
    if (document.size.height < rect.size.height) rect.origin.y = (document.size.height - rect.size.height) / 2;
    return rect;
}
@end

@protocol MVistaImageZoomDelegate
// windowPoint (NAN for the view centre) keeps the image point under it; snap stops at 100 % and at Fit.
- (void)zoomImageBy:(double)factor at:(NSPoint)windowPoint snap:(BOOL)snap;
- (BOOL)imagePannable;
@end

// Ctrl or Command + scroll and pinch zoom the image; a left drag moves an image larger than the view.
// A click without movement still reaches the view area (fullscreen controls, double-click fullscreen).
@interface MVistaImageScrollView : NSScrollView
@property(nonatomic, weak) id<MVistaImageZoomDelegate> zoomDelegate;
@end

@implementation MVistaImageScrollView {
    NSPoint _dragStart, _originStart;
    BOOL _dragging, _dragMoved;
}
- (NSView*)hitTest:(NSPoint)point
{
    NSView* hit = [super hitTest:point];
    return hit == self.contentView ? self : hit;
}
- (void)scrollWheel:(NSEvent*)event
{
    if (!(event.modifierFlags & (NSEventModifierFlagControl | NSEventModifierFlagCommand))) {
        [super scrollWheel:event];
        return;
    }
    const CGFloat delta = event.scrollingDeltaY;
    if (delta == 0) return;
    // A wheel notch is one 25 % step; trackpad scrolling zooms smoothly.
    const double steps = event.hasPreciseScrollingDeltas ? delta / 30 : (delta > 0 ? 1 : -1);
    [self.zoomDelegate zoomImageBy:std::pow(1.25, steps) at:event.locationInWindow snap:!event.hasPreciseScrollingDeltas];
}
- (void)magnifyWithEvent:(NSEvent*)event
{
    [self.zoomDelegate zoomImageBy:1 + event.magnification at:event.locationInWindow snap:NO];
}
- (void)mouseDown:(NSEvent*)event
{
    _dragging = [self.zoomDelegate imagePannable];
    _dragMoved = NO;
    _dragStart = event.locationInWindow;
    _originStart = self.contentView.bounds.origin;
    if (!_dragging) [super mouseDown:event];
}
- (void)mouseDragged:(NSEvent*)event
{
    if (!_dragging) {
        [super mouseDragged:event];
        return;
    }
    const NSPoint point = event.locationInWindow;
    const CGFloat dx = point.x - _dragStart.x, dy = point.y - _dragStart.y;
    if (!_dragMoved && std::hypot(dx, dy) < 4) return;
    if (!_dragMoved) [NSCursor.closedHandCursor push];
    _dragMoved = YES;
    // The window and the (unflipped) clip view both grow upwards, so the picture follows the pointer.
    NSClipView* clip = self.contentView;
    NSRect bounds = clip.bounds;
    bounds.origin = NSMakePoint(_originStart.x - dx, _originStart.y - dy);
    [clip scrollToPoint:[clip constrainBoundsRect:bounds].origin];
    [self reflectScrolledClipView:clip];
}
- (void)mouseUp:(NSEvent*)event
{
    const BOOL moved = _dragMoved;
    if (moved) [NSCursor pop];
    _dragging = _dragMoved = NO;
    if (!moved) [super mouseUp:event];
}
@end

// The picture is drawn into the whole view, which is sized to the display scale (Auto, Fit, 1:1 or a zoom) inside
// the scroll view; a view smaller than the scroll view is centred.
@interface MVistaImageView : NSView
@property(nonatomic) CGImageRef image;
@end

@implementation MVistaImageView
- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.contentsGravity = kCAGravityResize;
        self.layer.minificationFilter = kCAFilterTrilinear;
        self.accessibilityLabel = @"Image view";
        self.accessibilityRole = NSAccessibilityImageRole;
    }
    return self;
}
- (BOOL)wantsUpdateLayer { return YES; }
- (void)updateLayer { self.layer.contents = (__bridge id)_image; }
- (void)setImage:(CGImageRef)image
{
    if (image) CGImageRetain(image);
    if (_image) CGImageRelease(_image);
    _image = image;
    self.layer.contents = (__bridge id)image;
}
- (void)dealloc
{
    if (_image) CGImageRelease(_image);
}
- (NSView*)hitTest:(NSPoint)point { (void)point; return nil; }
@end

@interface MVistaVideoView : NSView
@property(nonatomic, readonly) AVPlayerLayer* playerLayer;
// Hosts an FFmpeg display layer above the (empty) AVPlayerLayer; nil removes it.
- (void)showLayer:(CALayer*)layer;
@end

@implementation MVistaVideoView {
    CALayer* _ffmpegLayer;
}
- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.accessibilityLabel = @"Video view";
    }
    return self;
}
- (CALayer*)makeBackingLayer
{
    _playerLayer = [AVPlayerLayer layer];
    _playerLayer.videoGravity = AVLayerVideoGravityResizeAspect;
    _playerLayer.backgroundColor = NSColor.blackColor.CGColor;
    return _playerLayer;
}
- (void)showLayer:(CALayer*)layer
{
    // Only the FFmpeg layer is removed: AVPlayerLayer draws its own video through internal sublayers.
    [_ffmpegLayer removeFromSuperlayer];
    _ffmpegLayer = layer;
    if (!layer) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.frame = _playerLayer.bounds;
    layer.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    [_playerLayer addSublayer:layer];
    [CATransaction commit];
}
- (void)layout
{
    [super layout];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _ffmpegLayer.frame = _playerLayer.bounds;
    [CATransaction commit];
}
- (NSView*)hitTest:(NSPoint)point { (void)point; return nil; }
@end

@protocol MVistaViewAreaDelegate
- (void)viewAreaClicked:(NSInteger)clicks;
- (void)viewAreaRightClicked;
- (void)openDroppedPath:(NSString*)path;
@end

// The black media area; also the drop target for files and folders.
@interface MVistaViewArea : NSView
@property(nonatomic, weak) id<MVistaViewAreaDelegate> delegate;
@end

@implementation MVistaViewArea
- (instancetype)initWithFrame:(NSRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.backgroundColor = NSColor.blackColor.CGColor;
        self.layer.masksToBounds = YES;
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    }
    return self;
}
- (BOOL)acceptsFirstMouse:(NSEvent*)event { (void)event; return YES; }
- (void)mouseUp:(NSEvent*)event { [self.delegate viewAreaClicked:event.clickCount]; }
- (void)rightMouseUp:(NSEvent*)event { (void)event; [self.delegate viewAreaRightClicked]; }
- (NSURL*)droppedURL:(id<NSDraggingInfo>)info
{
    NSArray<NSURL*>* urls = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class]
                                                                   options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    return urls.firstObject;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info { return [self droppedURL:info] ? NSDragOperationCopy : NSDragOperationNone; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info
{
    NSURL* url = [self droppedURL:info];
    if (!url) return NO;
    [self.delegate openDroppedPath:url.path];
    return YES;
}
@end

@interface MVistaSubtitleTrack : NSObject
@property(nonatomic, copy) NSString* title;
@property(nonatomic, copy) NSString* language;
@property(nonatomic) BOOL external;
@property(nonatomic, strong) AVMediaSelectionOption* option;
@property(nonatomic) std::shared_ptr<std::vector<SubtitleCue>> cues;
@end

@implementation MVistaSubtitleTrack
@end

@interface MVistaAppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate,
                                         NSSplitViewDelegate, NSMenuItemValidation, MVistaViewAreaDelegate,
                                         MVistaImageZoomDelegate>
@end

@interface MVistaAppDelegate ()
// Views and objects owned by the controller.
@property(nonatomic, strong) NSWindow* window;
@property(nonatomic, strong) NSSplitView* splitView;
@property(nonatomic, strong) NSView* sidebar;
@property(nonatomic, strong) NSTextField* folderHeading;
@property(nonatomic, strong) NSSegmentedControl* kindSwitch;
@property(nonatomic, strong) NSTableView* entries;
@property(nonatomic, strong) NSSegmentedControl* tabs;
@property(nonatomic, strong) NSStackView* mainColumn;
@property(nonatomic, strong) MVistaViewArea* viewArea;
@property(nonatomic, strong) NSScrollView* imageScroll;
@property(nonatomic, strong) MVistaImageView* imageView;
@property(nonatomic, strong) MVistaVideoView* videoView;
@property(nonatomic, strong) NSTextField* viewMessage;
@property(nonatomic, strong) NSTextField* subtitleText;
@property(nonatomic, strong) NSVisualEffectView* controls;
@property(nonatomic, strong) NSArray<NSLayoutConstraint*>* overlayConstraints;
@property(nonatomic, strong) NSTextField* fileHeading;
@property(nonatomic, strong) NSTextField* stateLabel;
@property(nonatomic, strong) NSButton* infoButton;
@property(nonatomic, strong) NSStackView* infoLines;
@property(nonatomic, strong) NSTextField* infoFormat;
@property(nonatomic, strong) NSTextField* infoColor;
@property(nonatomic, strong) NSTextField* infoAudio;
@property(nonatomic, strong) NSTextField* infoPath;
@property(nonatomic, strong) NSButton* metadataExpander;
@property(nonatomic, strong) NSTextField* metadataStatus;
@property(nonatomic, strong) NSScrollView* metadataScroll;
@property(nonatomic, strong) NSTableView* metadataTable;
@property(nonatomic, strong) NSSlider* position;
@property(nonatomic, strong) NSTextField* clock;
@property(nonatomic, strong) NSStackView* transportRow;
@property(nonatomic, strong) NSStackView* transportButtons;
@property(nonatomic, strong) NSStackView* playbackOptions;
@property(nonatomic, strong) NSStackView* transportWrap;
@property(nonatomic, strong) NSButton* playButton;
@property(nonatomic, strong) NSButton* autoSizeButton;
@property(nonatomic, strong) NSButton* actualSizeButton;
@property(nonatomic, strong) NSTextField* zoomLabel;
@property(nonatomic, strong) NSButton* fitButton;
@property(nonatomic, strong) NSButton* subtitlesButton;
@property(nonatomic, strong) NSPopUpButton* subtitleTracksButton;
@property(nonatomic, strong) NSButton* muteButton;
@property(nonatomic, strong) MVistaVolumeSlider* volume;
@property(nonatomic, strong) NSTextField* volumeText;
@property(nonatomic, strong) NSPopUpButton* mode;
@property(nonatomic, strong) NSView* statusBar;
@property(nonatomic, strong) NSTextField* statusLabel;
@property(nonatomic, strong) NSTextField* folderSummary;
@property(nonatomic, strong) NSTimer* timer;
@property(nonatomic, strong) AVPlayer* player;
@property(nonatomic, strong) AVURLAsset* videoAsset;
@property(nonatomic, strong) FFPlayer* ffPlayer;
@property(nonatomic, strong) NSArray<MVistaSubtitleTrack*>* subtitleTracks;
@property(nonatomic, strong) MVistaSubtitleTrack* selectedTrack;
@property(nonatomic, strong) id endObserver;
@property(nonatomic, strong) id keyMonitor;
@property(nonatomic, copy) void (^selfTestStep)(void);
@end

@implementation MVistaAppDelegate {
    std::unique_ptr<SettingsStore> _store;
    ViewerSettings _settings;
    // Gain of the AudioBoost tap on the current AVPlayer item (null without one); above 1 amplifies.
    std::shared_ptr<std::atomic<float>> _audioBoost;
    std::set<MediaKind> _changedWindows;
    MediaKind _windowKind;
    std::optional<FolderView> _folder;
    std::optional<std::string> _currentPath;
    std::optional<std::string> _initialPath;
    std::optional<std::pair<MediaKind, int>> _pendingTab;
    NavigationOrder _order;
    ImageCache _images;
    std::optional<LoadedImage> _currentImage;
    int _loadedSize;
    // Device pixels per original image pixel after Ctrl/Command + scroll, pinch or zoom commands; none = sizing mode.
    std::optional<double> _zoom;
    std::string _detailKey;
    CancelPtr _folderCancel, _mediaCancel, _prefetchCancel, _metadataCancel;
    std::string _prefetchKey;
    std::optional<std::string> _metadataPath;
    std::vector<MediaDetail> _metadataRows;
    bool _selecting, _updating, _seeking, _slideShow, _mediaFailed, _eofHandled, _closing, _fullscreen;
    bool _videoEnded, _subtitlesShown, _ready, _selfTest;
    std::chrono::steady_clock::time_point _slideDue;
    std::optional<std::chrono::steady_clock::time_point> _resizeDue;
    NSSize _viewSize;
    std::string _videoPath;
    VideoDescription _videoInfo;
    bool _videoPaused;
    double _videoPosition;
    std::shared_ptr<std::vector<SubtitleCue>> _externalCues;
}

- (instancetype)init
{
    if ((self = [super init])) {
        _folderCancel = std::make_shared<CancelToken>();
        _mediaCancel = std::make_shared<CancelToken>();
        _prefetchCancel = std::make_shared<CancelToken>();
        _metadataCancel = std::make_shared<CancelToken>();
        _subtitlesShown = true;
        _loadedSize = 0;
    }
    return self;
}


- (void)applicationWillFinishLaunching:(NSNotification*)notification
{
    (void)notification;
    NSArray<NSString*>* arguments = NSProcessInfo.processInfo.arguments;
    const Product& product = Product::current();
    const fs::path productDirectory = product.settingsDirectory(homeFolder());
    fs::path directory = productDirectory;
    for (NSUInteger i = 1; i < arguments.count; ++i) {
        NSString* argument = arguments[i];
        if ([argument isEqualToString:@"--settings-dir"] && i + 1 < arguments.count) directory = str(arguments[++i]);
        else if ([argument isEqualToString:@"--self-test"]) {
            // The self-test never touches the user's settings unless a directory is given explicitly.
            _selfTest = true;
            if (directory == productDirectory)
                directory = fs::temp_directory_path() / ("mvista-ui-settings-" + std::to_string(getpid()));
        }
        else if ([argument hasPrefix:@"-NS"] || [argument hasPrefix:@"-Apple"]) ++i;
        else if (![argument hasPrefix:@"-"] && !_initialPath) _initialPath = str(argument);
    }
    NSString* name = ns(product.name);
    bool readable = true;
    try {
        _store = std::make_unique<SettingsStore>(directory);
        _settings = _store->load();
    } catch (const std::exception& error) {
        readable = false;
        // WVista refuses to overwrite settings it cannot read; the viewer runs with defaults and does not save.
        NSAlert* alert = [[NSAlert alloc] init];
        alert.messageText = [name stringByAppendingString:@" settings could not be read"];
        alert.informativeText = [NSString stringWithFormat:@"%@\n\n%@ will use default settings for this session.",
                                 ns(error.what()), name];
        if (!_selfTest) [alert runModal];
        if (!_store) _store = std::make_unique<SettingsStore>(fs::temp_directory_path() / "mvista-fallback");
        _settings = ViewerSettings{};
        _settings.lastFile.reset();
    }
    product.normalize(_settings);
    [self loadFormats:readable];
    currentAccent = static_cast<int>(_settings.accent);
    _windowKind = _settings.kind;
    [self buildMenu];
}

// Detects the supported formats on first run, after an upgrade or a probe change; otherwise the saved lists are used.
// Detected lists are saved at once unless the settings file could not be read (it is not overwritten).
- (void)loadFormats:(bool)save
{
    const Product& product = Product::current();
    if (needsFormatProbe(_settings.formatCapabilities, MVISTA_VERSION, product.images, product.videos)) {
        _settings.formatCapabilities = detectFormats(MVISTA_VERSION, product.images, product.videos);
        if (save) {
            try {
                _store->save(_settings, &_changedWindows);
            } catch (const std::exception& error) {
                std::cerr << "mvista: could not save settings: " << error.what() << '\n';
            }
        }
    }
    applyFormats(*_settings.formatCapabilities);
}

- (void)applicationDidFinishLaunching:(NSNotification*)notification
{
    (void)notification;
    [self buildWindow];
    [self applyTheme];
    [self restorePlacement];
    [self.window layoutIfNeeded];
    [self.splitView setPosition:std::clamp(_settings.sidebarWidth, 170.0, 480.0) ofDividerAtIndex:0];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    __weak MVistaAppDelegate* weakSelf = self;
    self.keyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent*(NSEvent* event) {
        MVistaAppDelegate* strongSelf = weakSelf;
        return strongSelf && [strongSelf handleKey:event] ? nil : event;
    }];
    self.timer = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer*) { [weakSelf poll]; }];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
    // Wait one layout pass so previews are decoded for the real view size.
    dispatch_async(dispatch_get_main_queue(), ^{
        MVistaAppDelegate* strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_ready = true;
        [strongSelf.window layoutIfNeeded];
        strongSelf->_viewSize = strongSelf.viewArea.bounds.size;
        if (strongSelf->_selfTest) {
            [strongSelf runSelfTest];
        } else if (strongSelf->_initialPath) {
            [strongSelf openPath:*strongSelf->_initialPath];
        } else {
            // The active tab of the last kind, resuming its remembered file and video position.
            const auto kind = strongSelf->_settings.kind;
            [strongSelf browse:tabFolder(strongSelf->_settings, kind, activeTab(strongSelf->_settings, kind)) kind:kind
                    autoSelect:YES then:nil fromChild:std::nullopt];
        }
    });
}

- (void)application:(NSApplication*)application openURLs:(NSArray<NSURL*>*)urls
{
    (void)application;
    NSURL* url = urls.firstObject;
    if (!url.isFileURL) return;
    if (!_ready) _initialPath = str(url.path);
    else [self openPath:str(url.path)];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)sender { (void)sender; return YES; }

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)sender
{
    (void)sender;
    [self saveAndClose];
    return NSTerminateNow;
}

- (void)buildMenu
{
    const Product& product = Product::current();
    NSString* name = ns(product.name);
    NSMenu* bar = [[NSMenu alloc] init];
    NSMenu* app = [[NSMenu alloc] initWithTitle:name];
    menuItem(app, [@"About " stringByAppendingString:name], @selector(about:));
    [app addItem:NSMenuItem.separatorItem];
    menuItem(app, [@"Hide " stringByAppendingString:name], @selector(hide:), @"h");
    menuItem(app, @"Hide Others", @selector(hideOtherApplications:), @"h", NSEventModifierFlagCommand | NSEventModifierFlagOption);
    menuItem(app, @"Show All", @selector(unhideAllApplications:));
    [app addItem:NSMenuItem.separatorItem];
    menuItem(app, [@"Quit " stringByAppendingString:name], @selector(terminate:), @"q");

    NSMenu* file = [[NSMenu alloc] initWithTitle:@"File"];
    menuItem(file, @"Open file...", @selector(openFileDialog:), @"o");
    menuItem(file, @"Open folder...", @selector(openFolderDialog:), @"o", NSEventModifierFlagCommand | NSEventModifierFlagShift);
    menuItem(file, @"New window", @selector(newWindow:), @"n");
    [file addItem:NSMenuItem.separatorItem];
    menuItem(file, @"Show in Finder", @selector(showInFinder:));
    menuItem(file, @"Register Open With associations...", @selector(registerAssociations:));
    [file addItem:NSMenuItem.separatorItem];
    menuItem(file, @"Close", @selector(performClose:), @"w");

    NSMenu* view = [[NSMenu alloc] initWithTitle:@"View"];
    menuItem(view, @"Fullscreen", @selector(toggleFullscreen:), functionKey(NSF11FunctionKey), 0);
    if (product.images) {
        menuItem(view, @"Auto size", @selector(autoSize:), @"0");
        menuItem(view, @"Fit image (0)", @selector(fit:));
        menuItem(view, @"Actual image size (1:1) (1)", @selector(actualSize:));
        menuItem(view, @"Zoom in", @selector(zoomIn:), @"=");
        menuItem(view, @"Zoom out", @selector(zoomOut:), @"-");
    }
    menuItem(view, @"File information (I)", @selector(toggleInfo:));
    [view addItem:NSMenuItem.separatorItem];
    menuItem(view, @"Refresh folder", @selector(refresh:), functionKey(NSF5FunctionKey), 0);

    NSMenu* playback = [[NSMenu alloc] initWithTitle:@"Playback"];
    menuItem(playback, product.videos ? @"Play / Pause (Space)" : @"Slideshow (Space)", @selector(playPause:));
    menuItem(playback, @"Stop", @selector(stop:));
    menuItem(playback, @"Previous file", @selector(previous:), functionKey(NSLeftArrowFunctionKey));
    menuItem(playback, @"Next file", @selector(next:), functionKey(NSRightArrowFunctionKey));
    if (product.videos) {
        menuItem(playback, @"Next frame (.)", @selector(frameNext:));
        menuItem(playback, @"Previous frame (,)", @selector(framePrevious:));
        [playback addItem:NSMenuItem.separatorItem];
        menuItem(playback, @"Load subtitles...", @selector(loadSubtitles:));
        menuItem(playback, @"Show subtitles", @selector(toggleSubtitles:));
    }

    NSMenu* options = [[NSMenu alloc] initWithTitle:@"Options"];
    NSMenu* appearance = [[NSMenu alloc] initWithTitle:@"Appearance"];
    NSArray<NSString*>* themes = @[@"Follow system", @"Light", @"Dark"];
    for (NSUInteger i = 0; i < themes.count; ++i) menuItem(appearance, themes[i], @selector(setTheme:)).tag = static_cast<NSInteger>(i);
    [appearance addItem:NSMenuItem.separatorItem];
    for (NSInteger accent : {0, 1, 3, 4}) menuItem(appearance, AccentNames[accent], @selector(setAccent:)).tag = accent;
    [options addItemWithTitle:@"Appearance" action:nil keyEquivalent:@""].submenu = appearance;
    if (product.videos) menuItem(options, @"Hardware decoding", @selector(toggleHardwareDecoding:));
    [options addItem:NSMenuItem.separatorItem];
    menuItem(options, @"Detect Supported Formats", @selector(detectSupportedFormats:));

    NSMenu* window = [[NSMenu alloc] initWithTitle:@"Window"];
    menuItem(window, @"Minimize", @selector(performMiniaturize:), @"m");
    menuItem(window, @"Zoom", @selector(performZoom:));
    NSMenu* help = [[NSMenu alloc] initWithTitle:@"Help"];
    menuItem(help, [name stringByAppendingString:@" Help"], @selector(showHelp:), @"?");
    [help addItem:NSMenuItem.separatorItem];
    menuItem(help, [@"About " stringByAppendingString:name], @selector(about:));

    for (NSMenu* menu in @[app, file, view, playback, options, window, help]) [bar addItemWithTitle:menu.title action:nil keyEquivalent:@""].submenu = menu;
    NSApp.mainMenu = bar;
    NSApp.windowsMenu = window;
    NSApp.helpMenu = help;
}

- (BOOL)validateMenuItem:(NSMenuItem*)item
{
    const SEL action = item.action;
    const bool image = [self isImage];
    if (action == @selector(setTheme:)) item.state = item.tag == static_cast<NSInteger>(_settings.theme) ? NSControlStateValueOn : NSControlStateValueOff;
    else if (action == @selector(setAccent:)) item.state = item.tag == static_cast<NSInteger>(_settings.accent) ? NSControlStateValueOn : NSControlStateValueOff;
    else if (action == @selector(toggleHardwareDecoding:)) item.state = _settings.hardwareDecoding ? NSControlStateValueOn : NSControlStateValueOff;
    else if (action == @selector(toggleInfo:)) item.state = _settings.infoExpanded ? NSControlStateValueOn : NSControlStateValueOff;
    else if (action == @selector(autoSize:) || action == @selector(fit:) || action == @selector(actualSize:)) {
        const ImageSizing mode = action == @selector(autoSize:) ? ImageSizing::Auto
                                 : action == @selector(fit:)    ? ImageSizing::Fit
                                                                : ImageSizing::Actual;
        item.state = !_zoom && _settings.sizing == mode ? NSControlStateValueOn : NSControlStateValueOff;
        return image;
    }
    else if (action == @selector(zoomIn:) || action == @selector(zoomOut:)) return image && _currentImage && !self.imageScroll.hidden;
    else if (action == @selector(toggleFullscreen:)) item.state = _fullscreen ? NSControlStateValueOn : NSControlStateValueOff;
    else if (action == @selector(toggleSubtitles:)) {
        item.state = _subtitlesShown ? NSControlStateValueOn : NSControlStateValueOff;
        return self.subtitleTracks.count > 0;
    }
    else if (action == @selector(frameNext:) || action == @selector(framePrevious:) || action == @selector(loadSubtitles:))
        return [self isVideo];
    else if (action == @selector(showInFinder:)) return _currentPath || self.entries.selectedRow >= 0;
    else if (action == @selector(refresh:)) return _folder.has_value();
    return YES;
}

#pragma mark - Window

- (NSView*)buildSidebar
{
    NSTextField* title = label(@"Folders", 13, NSFontWeightSemibold);
    NSButton* open = symbolButton(@"folder", @"Open folder", @"Open folder", self, @selector(openFolderDialog:));
    open.bordered = NO;
    NSView* spacer = [[NSView alloc] init];
    spacer.translatesAutoresizingMaskIntoConstraints = NO;
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView* titleRow = stack(NSUserInterfaceLayoutOrientationHorizontal, 6, @[title, spacer, open]);
    self.folderHeading = label(@"Choose a folder", 12, NSFontWeightSemibold);
    self.folderHeading.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.kindSwitch = [NSSegmentedControl segmentedControlWithLabels:@[@"Images", @"Videos"]
                                                         trackingMode:NSSegmentSwitchTrackingSelectOne
                                                               target:self action:@selector(kindChanged:)];
    self.kindSwitch.segmentDistribution = NSSegmentDistributionFillEqually;
    self.kindSwitch.translatesAutoresizingMaskIntoConstraints = NO;
    [self.kindSwitch setImage:[NSImage imageWithSystemSymbolName:@"photo" accessibilityDescription:nil] forSegment:0];
    [self.kindSwitch setImage:[NSImage imageWithSystemSymbolName:@"film" accessibilityDescription:nil] forSegment:1];
    [self.kindSwitch setToolTip:@"Browse images" forSegment:0];
    [self.kindSwitch setToolTip:@"Browse videos" forSegment:1];

    self.entries = [[NSTableView alloc] init];
    NSTableColumn* column = [[NSTableColumn alloc] initWithIdentifier:@"name"];
    column.resizingMask = NSTableColumnAutoresizingMask;
    [self.entries addTableColumn:column];
    self.entries.headerView = nil;
    self.entries.rowHeight = 24;
    self.entries.style = NSTableViewStyleFullWidth;
    self.entries.columnAutoresizingStyle = NSTableViewFirstColumnOnlyAutoresizingStyle;
    self.entries.dataSource = self;
    self.entries.delegate = self;
    self.entries.target = self;
    self.entries.doubleAction = @selector(entryActivated:);
    self.entries.accessibilityLabel = @"Folder files";
    NSMenu* context = [[NSMenu alloc] init];
    menuItem(context, @"Show in Finder", @selector(showInFinder:));
    self.entries.menu = context;
    NSScrollView* scroll = [[NSScrollView alloc] init];
    scroll.documentView = self.entries;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;

    self.tabs = [NSSegmentedControl segmentedControlWithLabels:@[@"", @"", @""] trackingMode:NSSegmentSwitchTrackingSelectOne
                                                        target:self action:@selector(tabChanged:)];
    self.tabs.segmentDistribution = NSSegmentDistributionFillEqually;
    self.tabs.translatesAutoresizingMaskIntoConstraints = NO;
    // Long folder names are truncated instead of widening the sidebar.
    for (NSSegmentedControl* control in @[self.tabs, self.kindSwitch])
        [control setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    for (NSInteger i = 0; i < FolderTabCount; ++i)
        [self.tabs setImage:[NSImage imageWithSystemSymbolName:@"folder" accessibilityDescription:nil] forSegment:i];

    // Single-kind products have nothing to switch; the control still exists so tab and accent code stays shared.
    NSMutableArray<NSView*>* rows = [NSMutableArray arrayWithObjects:titleRow, self.folderHeading, nil];
    if (Product::current().bothKinds()) [rows addObject:self.kindSwitch];
    [rows addObjectsFromArray:@[scroll, self.tabs]];
    NSStackView* column1 = stack(NSUserInterfaceLayoutOrientationVertical, 8, rows);
    column1.edgeInsets = NSEdgeInsetsMake(10, 10, 10, 10);
    column1.alignment = NSLayoutAttributeLeading;
    for (NSView* view in rows)
        [view.widthAnchor constraintEqualToAnchor:column1.widthAnchor constant:-20].active = YES;
    [scroll setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];
    [column1 setCustomSpacing:4 afterView:titleRow];
    [column1 setHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];
    NSVisualEffectView* sidebar = [[NSVisualEffectView alloc] init];
    sidebar.material = NSVisualEffectMaterialSidebar;
    sidebar.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    [sidebar addSubview:column1];
    [NSLayoutConstraint activateConstraints:@[
        [column1.leadingAnchor constraintEqualToAnchor:sidebar.leadingAnchor],
        [column1.trailingAnchor constraintEqualToAnchor:sidebar.trailingAnchor],
        [column1.topAnchor constraintEqualToAnchor:sidebar.topAnchor],
        [column1.bottomAnchor constraintEqualToAnchor:sidebar.bottomAnchor],
        [sidebar.widthAnchor constraintGreaterThanOrEqualToConstant:170],
    ]];
    return sidebar;
}

- (NSView*)buildViewArea
{
    self.viewArea = [[MVistaViewArea alloc] init];
    self.viewArea.delegate = self;
    self.viewArea.translatesAutoresizingMaskIntoConstraints = NO;
    self.imageView = [[MVistaImageView alloc] initWithFrame:NSZeroRect];
    MVistaImageScrollView* imageScroll = [[MVistaImageScrollView alloc] init];
    imageScroll.zoomDelegate = self;
    self.imageScroll = imageScroll;
    self.imageScroll.contentView = [[MVistaCenteringClipView alloc] init];
    self.imageScroll.documentView = self.imageView;
    self.imageScroll.drawsBackground = NO;
    self.imageScroll.backgroundColor = NSColor.blackColor;
    self.imageScroll.hasVerticalScroller = YES;
    self.imageScroll.hasHorizontalScroller = YES;
    self.imageScroll.autohidesScrollers = YES;
    self.imageScroll.scrollerStyle = NSScrollerStyleOverlay;
    self.imageScroll.hidden = YES;
    self.videoView = [[MVistaVideoView alloc] init];
    self.videoView.hidden = YES;
    self.viewMessage = label(initialMessage(), 14);
    self.viewMessage.textColor = [NSColor colorWithWhite:0.82 alpha:1];
    self.viewMessage.alignment = NSTextAlignmentCenter;
    self.viewMessage.maximumNumberOfLines = 0;
    self.viewMessage.lineBreakMode = NSLineBreakByWordWrapping;
    self.subtitleText = label(@"", 22, NSFontWeightSemibold);
    self.subtitleText.textColor = NSColor.whiteColor;
    self.subtitleText.alignment = NSTextAlignmentCenter;
    self.subtitleText.maximumNumberOfLines = 0;
    self.subtitleText.lineBreakMode = NSLineBreakByWordWrapping;
    NSShadow* shadow = [[NSShadow alloc] init];
    shadow.shadowColor = NSColor.blackColor;
    shadow.shadowBlurRadius = 3;
    shadow.shadowOffset = NSMakeSize(0, -1);
    self.subtitleText.shadow = shadow;
    self.subtitleText.hidden = YES;
    for (NSView* view in @[self.imageScroll, self.videoView]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [self.viewArea addSubview:view];
        [NSLayoutConstraint activateConstraints:@[
            [view.leadingAnchor constraintEqualToAnchor:self.viewArea.leadingAnchor],
            [view.trailingAnchor constraintEqualToAnchor:self.viewArea.trailingAnchor],
            [view.topAnchor constraintEqualToAnchor:self.viewArea.topAnchor],
            [view.bottomAnchor constraintEqualToAnchor:self.viewArea.bottomAnchor],
        ]];
    }
    [self.viewArea addSubview:self.viewMessage];
    [self.viewArea addSubview:self.subtitleText];
    [NSLayoutConstraint activateConstraints:@[
        [self.viewMessage.centerXAnchor constraintEqualToAnchor:self.viewArea.centerXAnchor],
        [self.viewMessage.centerYAnchor constraintEqualToAnchor:self.viewArea.centerYAnchor],
        [self.viewMessage.widthAnchor constraintLessThanOrEqualToAnchor:self.viewArea.widthAnchor constant:-40],
        [self.subtitleText.centerXAnchor constraintEqualToAnchor:self.viewArea.centerXAnchor],
        [self.subtitleText.bottomAnchor constraintEqualToAnchor:self.viewArea.bottomAnchor constant:-28],
        [self.subtitleText.widthAnchor constraintLessThanOrEqualToAnchor:self.viewArea.widthAnchor multiplier:0.9],
        [self.viewArea.widthAnchor constraintGreaterThanOrEqualToConstant:320],
        [self.viewArea.heightAnchor constraintGreaterThanOrEqualToConstant:180],
    ]];
    return self.viewArea;
}

- (NSView*)buildControls
{
    self.fileHeading = label(@"No file open", 13, NSFontWeightSemibold);
    self.fileHeading.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.stateLabel = label(@"Stopped", 12);
    self.stateLabel.textColor = NSColor.secondaryLabelColor;
    [self.stateLabel setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    self.infoButton = symbolButton(@"chevron.down", @"Show file information", @"Show file information (I)", self, @selector(toggleInfo:));
    self.infoButton.bordered = NO;
    NSStackView* header = stack(NSUserInterfaceLayoutOrientationHorizontal, 10, @[self.fileHeading, self.stateLabel, self.infoButton]);
    [self.fileHeading setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];

    self.infoFormat = label(@"");
    self.infoColor = label(@"");
    self.infoAudio = label(@"");
    self.infoPath = label(@"");
    self.infoPath.lineBreakMode = NSLineBreakByTruncatingMiddle;
    for (NSTextField* line in @[self.infoFormat, self.infoColor, self.infoAudio, self.infoPath]) {
        line.textColor = NSColor.secondaryLabelColor;
        line.selectable = YES;
    }
    self.metadataExpander = [NSButton buttonWithTitle:@"EXIF / media metadata" target:self action:@selector(toggleMetadata:)];
    self.metadataExpander.bezelStyle = NSBezelStyleDisclosure;
    [self.metadataExpander setButtonType:NSButtonTypePushOnPushOff];
    self.metadataExpander.title = @"";
    self.metadataExpander.accessibilityLabel = @"EXIF / media metadata";
    NSTextField* expanderTitle = label(@"EXIF / media metadata", 12, NSFontWeightMedium);
    NSClickGestureRecognizer* click = [[NSClickGestureRecognizer alloc] initWithTarget:self action:@selector(metadataTitleClicked:)];
    [expanderTitle addGestureRecognizer:click];
    NSStackView* expanderRow = stack(NSUserInterfaceLayoutOrientationHorizontal, 2, @[self.metadataExpander, expanderTitle]);
    self.metadataStatus = label(@"Open a file to read its metadata.", 11);
    self.metadataStatus.textColor = NSColor.secondaryLabelColor;
    self.metadataStatus.hidden = YES;
    self.metadataTable = [[NSTableView alloc] init];
    NSTableColumn* field = [[NSTableColumn alloc] initWithIdentifier:@"field"];
    field.title = @"Field";
    field.width = 190;
    field.minWidth = 190;
    field.maxWidth = 190;
    field.resizingMask = NSTableColumnNoResizing;
    NSTableColumn* value = [[NSTableColumn alloc] initWithIdentifier:@"value"];
    value.title = @"Value";
    value.resizingMask = NSTableColumnAutoresizingMask;
    [self.metadataTable addTableColumn:field];
    [self.metadataTable addTableColumn:value];
    self.metadataTable.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    self.metadataTable.rowHeight = 20;
    self.metadataTable.usesAlternatingRowBackgroundColors = YES;
    self.metadataTable.style = NSTableViewStyleFullWidth;
    self.metadataTable.dataSource = self;
    self.metadataTable.delegate = self;
    self.metadataTable.allowsMultipleSelection = YES;
    self.metadataTable.accessibilityLabel = @"EXIF and media metadata";
    NSMenu* copyMenu = [[NSMenu alloc] init];
    menuItem(copyMenu, @"Copy", @selector(copy:));
    self.metadataTable.menu = copyMenu;
    self.metadataScroll = [[NSScrollView alloc] init];
    self.metadataScroll.documentView = self.metadataTable;
    self.metadataScroll.hasVerticalScroller = YES;
    self.metadataScroll.autohidesScrollers = YES;
    self.metadataScroll.borderType = NSBezelBorder;
    self.metadataScroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.metadataScroll.hidden = YES;
    [self.metadataScroll.heightAnchor constraintEqualToConstant:180].active = YES;
    self.infoLines = stack(NSUserInterfaceLayoutOrientationVertical, 3,
                           @[self.infoFormat, self.infoColor, self.infoAudio, self.infoPath, expanderRow, self.metadataStatus, self.metadataScroll]);
    for (NSView* view in @[self.infoFormat, self.infoColor, self.infoAudio, self.infoPath, self.metadataStatus, self.metadataScroll])
        [view.widthAnchor constraintEqualToAnchor:self.infoLines.widthAnchor].active = YES;

    self.position = [[NSSlider alloc] init];
    self.position.cell = [[MVistaSliderCell alloc] init];
    self.position.minValue = 0;
    self.position.maxValue = 1;
    self.position.continuous = YES;
    self.position.enabled = NO;
    self.position.target = self;
    self.position.action = @selector(positionChanged:);
    self.position.toolTip = @"Position";
    self.position.accessibilityLabel = @"Position";
    self.position.translatesAutoresizingMaskIntoConstraints = NO;
    [self.position setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    self.clock = label(@"0:00 / 0:00", 12);
    self.clock.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    self.clock.alignment = NSTextAlignmentRight;
    [self.clock setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.clock.widthAnchor constraintGreaterThanOrEqualToConstant:90].active = YES;
    NSStackView* positionRow = stack(NSUserInterfaceLayoutOrientationHorizontal, 10, @[self.position, self.clock]);

    const Product& product = Product::current();
    NSButton* previous = symbolButton(@"backward.end.fill", @"Previous file", @"Previous file", self, @selector(previous:));
    NSButton* rewind = symbolButton(@"gobackward.5", @"Rewind", @"Back five seconds", self, @selector(rewind:));
    NSButton* stop = symbolButton(@"stop.fill", @"Stop", @"Stop", self, @selector(stop:));
    NSString* playTip = product.bothKinds() ? @"Play / pause video or image slideshow"
                        : product.images     ? @"Start / stop image slideshow"
                                             : @"Play / pause video";
    self.playButton = symbolButton(@"play.fill", @"Play", playTip, self, @selector(playPause:));
    self.playButton.contentTintColor = accentTextColor();
    NSButton* forward = symbolButton(@"goforward.5", @"Fast forward", @"Forward five seconds", self, @selector(fastForward:));
    NSButton* next = symbolButton(@"forward.end.fill", @"Next file", @"Next file", self, @selector(next:));
    self.autoSizeButton = sizingButton(@"Auto", @"Images only: 1:1 when the image fits the view, otherwise fit it (\u23180)",
                                       self, @selector(autoSize:));
    self.actualSizeButton = sizingButton(@"1:1", @"Images only: one image pixel per screen pixel (1)", self, @selector(actualSize:));
    self.fitButton = sizingButton(@"Fit", @"Images only: fit the entire image in the view (0)", self, @selector(fit:));
    self.zoomLabel = label(@"", 12);
    self.zoomLabel.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    self.zoomLabel.textColor = NSColor.secondaryLabelColor;
    self.zoomLabel.toolTip = @"Zoom: Ctrl or \u2318 + scroll, pinch, or \u2318= / \u2318-. Drag, W/A/S/D or Control/Option-arrows move a large image.";
    [self.zoomLabel.widthAnchor constraintGreaterThanOrEqualToConstant:50].active = YES;
    NSBox* separator = [[NSBox alloc] init];
    separator.boxType = NSBoxSeparator;
    separator.translatesAutoresizingMaskIntoConstraints = NO;
    [separator.heightAnchor constraintEqualToConstant:18].active = YES;
    // Single-kind products leave out the controls that only act on the other kind.
    NSMutableArray<NSView*>* transport = [NSMutableArray arrayWithObject:previous];
    if (product.videos) [transport addObject:rewind];
    [transport addObjectsFromArray:@[stop, self.playButton]];
    if (product.videos) [transport addObject:forward];
    [transport addObject:next];
    if (product.images) [transport addObjectsFromArray:@[separator, self.autoSizeButton, self.actualSizeButton, self.fitButton, self.zoomLabel]];
    self.transportButtons = stack(NSUserInterfaceLayoutOrientationHorizontal, 4, transport);

    self.subtitlesButton = symbolButton(@"captions.bubble", @"Subtitles", @"No subtitles available", self, @selector(toggleSubtitles:));
    self.subtitleTracksButton = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:YES];
    self.subtitleTracksButton.bezelStyle = NSBezelStyleTexturedRounded;
    self.subtitleTracksButton.toolTip = @"Select subtitle track";
    self.subtitleTracksButton.accessibilityLabel = @"Select subtitle track";
    self.subtitleTracksButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.subtitleTracksButton.widthAnchor constraintEqualToConstant:34].active = YES;
    NSButton* fullscreen = symbolButton(@"arrow.up.left.and.arrow.down.right", @"Fullscreen",
                                        @"Fullscreen (F11); Esc returns to the main window", self, @selector(toggleFullscreen:));
    self.muteButton = symbolButton(@"speaker.wave.2.fill", @"Mute", @"Mute", self, @selector(toggleMute:));
    self.volume = [[MVistaVolumeSlider alloc] init];
    self.volume.minValue = 0;
    self.volume.maxValue = MaxVolume;
    self.volume.continuous = YES;
    self.volume.target = self;
    self.volume.action = @selector(volumeChanged:);
    self.volume.toolTip = @"Volume";
    self.volume.accessibilityLabel = @"Volume";
    self.volume.translatesAutoresizingMaskIntoConstraints = NO;
    [self.volume.widthAnchor constraintEqualToConstant:96].active = YES;
    self.volumeText = label(@"75%", 12);
    self.volumeText.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    [self.volumeText.widthAnchor constraintEqualToConstant:38].active = YES;
    self.mode = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.mode addItemsWithTitles:ModeLabels];
    self.mode.toolTip = @"Folder playback order";
    self.mode.accessibilityLabel = @"Folder playback order";
    self.mode.target = self;
    self.mode.action = @selector(modeChanged:);
    self.mode.translatesAutoresizingMaskIntoConstraints = NO;
    NSArray<NSView*>* options = product.videos
        ? @[self.subtitlesButton, self.subtitleTracksButton, fullscreen, self.muteButton, self.volume, self.volumeText, self.mode]
        : @[fullscreen, self.mode];
    self.playbackOptions = stack(NSUserInterfaceLayoutOrientationHorizontal, 4, options);
    if (product.videos) [self.playbackOptions setCustomSpacing:10 afterView:self.volumeText];
    self.transportRow = stack(NSUserInterfaceLayoutOrientationHorizontal, 8, @[self.transportButtons]);
    self.transportWrap = stack(NSUserInterfaceLayoutOrientationVertical, 6, @[self.transportRow]);
    self.transportWrap.alignment = NSLayoutAttributeTrailing;
    [self.transportRow.widthAnchor constraintEqualToAnchor:self.transportWrap.widthAnchor].active = YES;
    [self placeOptions:NO];

    NSStackView* column = stack(NSUserInterfaceLayoutOrientationVertical, 6, @[header, self.infoLines, positionRow, self.transportWrap]);
    column.edgeInsets = NSEdgeInsetsMake(8, 14, 10, 14);
    for (NSView* view in @[header, self.infoLines, positionRow, self.transportWrap])
        [view.widthAnchor constraintEqualToAnchor:column.widthAnchor constant:-28].active = YES;
    self.controls = [[NSVisualEffectView alloc] init];
    self.controls.material = NSVisualEffectMaterialContentBackground;
    self.controls.blendingMode = NSVisualEffectBlendingModeWithinWindow;
    self.controls.translatesAutoresizingMaskIntoConstraints = NO;
    [self.controls addSubview:column];
    [NSLayoutConstraint activateConstraints:@[
        [column.leadingAnchor constraintEqualToAnchor:self.controls.leadingAnchor],
        [column.trailingAnchor constraintEqualToAnchor:self.controls.trailingAnchor],
        [column.topAnchor constraintEqualToAnchor:self.controls.topAnchor],
        [column.bottomAnchor constraintEqualToAnchor:self.controls.bottomAnchor],
    ]];
    [self.controls setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
    return self.controls;
}

// Options join the transport row when they fit, otherwise they wrap to a right-aligned second row (WVista UpdateTransportLayout).
- (void)placeOptions:(BOOL)wrapped
{
    [self.playbackOptions removeFromSuperview];
    while (self.transportWrap.arrangedSubviews.count > 1) {
        NSView* row = self.transportWrap.arrangedSubviews.lastObject;
        [self.transportWrap removeArrangedSubview:row];
        [row removeFromSuperview];
    }
    if (wrapped) {
        [self.transportWrap addArrangedSubview:self.playbackOptions];
    } else {
        NSView* spacer = [[NSView alloc] init];
        spacer.translatesAutoresizingMaskIntoConstraints = NO;
        [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
        while (self.transportRow.arrangedSubviews.count > 1) {
            NSView* view = self.transportRow.arrangedSubviews.lastObject;
            [self.transportRow removeArrangedSubview:view];
            [view removeFromSuperview];
        }
        [self.transportRow addArrangedSubview:spacer];
        [self.transportRow addArrangedSubview:self.playbackOptions];
    }
}

- (void)updateTransportLayout
{
    const CGFloat available = self.transportWrap.frame.size.width;
    if (available <= 0) return;
    const CGFloat needed = self.transportButtons.fittingSize.width + self.playbackOptions.fittingSize.width + 8;
    const bool wrapped = self.playbackOptions.superview == self.transportWrap;
    if (needed > available - 22 && !wrapped) [self placeOptions:YES];
    else if (needed <= available - 22 && wrapped) [self placeOptions:NO];
}

- (void)buildWindow
{
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1180, 780)
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                        NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                                backing:NSBackingStoreBuffered defer:NO];
    self.window.title = ns(Product::current().name);
    self.window.minSize = NSMakeSize(900, 550);
    self.window.delegate = self;
    self.window.releasedWhenClosed = NO;
    self.window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    self.window.tabbingMode = NSWindowTabbingModeDisallowed;

    self.sidebar = [self buildSidebar];
    NSView* view = [self buildViewArea];
    NSView* controls = [self buildControls];
    self.mainColumn = stack(NSUserInterfaceLayoutOrientationVertical, 0, @[view, controls]);
    self.mainColumn.distribution = NSStackViewDistributionFill;
    for (NSView* child in @[view, controls]) [child.widthAnchor constraintEqualToAnchor:self.mainColumn.widthAnchor].active = YES;
    [view setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];
    [self.mainColumn setHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];
    [self.mainColumn setClippingResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationVertical];

    self.splitView = [[NSSplitView alloc] init];
    self.splitView.vertical = YES;
    self.splitView.dividerStyle = NSSplitViewDividerStyleThin;
    self.splitView.delegate = self;
    self.splitView.translatesAutoresizingMaskIntoConstraints = NO;
    self.sidebar.translatesAutoresizingMaskIntoConstraints = YES;
    self.mainColumn.translatesAutoresizingMaskIntoConstraints = YES;
    [self.splitView addArrangedSubview:self.sidebar];
    [self.splitView addArrangedSubview:self.mainColumn];
    [self.splitView setHoldingPriority:NSLayoutPriorityDefaultHigh forSubviewAtIndex:0];
    [self.splitView setHoldingPriority:NSLayoutPriorityDefaultLow forSubviewAtIndex:1];

    self.statusLabel = label(@"Ready", 11);
    self.statusLabel.textColor = NSColor.secondaryLabelColor;
    self.folderSummary = label(@"", 11);
    self.folderSummary.textColor = NSColor.secondaryLabelColor;
    self.folderSummary.alignment = NSTextAlignmentRight;
    [self.folderSummary setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.statusLabel setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView* statusRow = stack(NSUserInterfaceLayoutOrientationHorizontal, 12, @[self.statusLabel, self.folderSummary]);
    statusRow.edgeInsets = NSEdgeInsetsMake(0, 12, 0, 12);
    NSBox* line = [[NSBox alloc] init];
    line.boxType = NSBoxSeparator;
    line.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusBar = [[NSView alloc] init];
    self.statusBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.statusBar addSubview:line];
    [self.statusBar addSubview:statusRow];

    NSView* content = self.window.contentView;
    [content addSubview:self.splitView];
    [content addSubview:self.statusBar];
    [NSLayoutConstraint activateConstraints:@[
        [self.splitView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [self.splitView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [self.splitView.topAnchor constraintEqualToAnchor:content.topAnchor],
        [self.splitView.bottomAnchor constraintEqualToAnchor:self.statusBar.topAnchor],
        [self.statusBar.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [self.statusBar.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [self.statusBar.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [self.statusBar.heightAnchor constraintEqualToConstant:24],
        [line.leadingAnchor constraintEqualToAnchor:self.statusBar.leadingAnchor],
        [line.trailingAnchor constraintEqualToAnchor:self.statusBar.trailingAnchor],
        [line.topAnchor constraintEqualToAnchor:self.statusBar.topAnchor],
        [statusRow.leadingAnchor constraintEqualToAnchor:self.statusBar.leadingAnchor],
        [statusRow.trailingAnchor constraintEqualToAnchor:self.statusBar.trailingAnchor],
        [statusRow.centerYAnchor constraintEqualToAnchor:self.statusBar.centerYAnchor],
    ]];

    self.volume.doubleValue = std::lround(_settings.volume);
    [self.mode selectItemAtIndex:static_cast<NSInteger>(_settings.mode)];
    [self updateImageButtons];
    [self updateVolume];
    [self updateInfoVisibility];
    [self updateTabs];
    [self updateSubtitleControls];
    [self setPlaybackState:@"Stopped"];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(viewResized:) name:NSViewFrameDidChangeNotification
                                             object:self.viewArea];
    self.viewArea.postsFrameChangedNotifications = YES;
}

- (CGFloat)splitView:(NSSplitView*)splitView constrainMinCoordinate:(CGFloat)proposed ofSubviewAt:(NSInteger)index
{
    (void)splitView; (void)proposed; (void)index;
    return 170;
}

- (CGFloat)splitView:(NSSplitView*)splitView constrainMaxCoordinate:(CGFloat)proposed ofSubviewAt:(NSInteger)index
{
    (void)proposed; (void)index;
    return std::min<CGFloat>(480, splitView.bounds.size.width - 420);
}

- (BOOL)splitView:(NSSplitView*)splitView canCollapseSubview:(NSView*)subview
{
    (void)splitView;
    return subview == self.sidebar && _fullscreen;
}

// Equal segment widths from the sidebar width, so long folder names are truncated inside the sidebar.
- (void)splitViewDidResizeSubviews:(NSNotification*)notification
{
    (void)notification;
    const CGFloat available = self.sidebar.frame.size.width - 20;
    if (available <= 60) return;
    for (NSSegmentedControl* control in @[self.tabs, self.kindSwitch]) {
        const CGFloat width = std::floor((available - 2 * control.segmentCount - 4) / control.segmentCount);
        for (NSInteger i = 0; i < control.segmentCount; ++i) [control setWidth:width forSegment:i];
    }
}

- (void)viewResized:(NSNotification*)notification
{
    (void)notification;
    [self updateTransportLayout];
    if (self.imageScroll.hidden || !_currentImage) return;
    [self layoutImage];
    [self updateImageButtons];
    if (_settings.sizing != ImageSizing::Actual && !_zoom) _resizeDue = std::chrono::steady_clock::now() + std::chrono::milliseconds(250);
}

#pragma mark - Folder

- (void)run:(void (^)(void))action
{
    try {
        action();
    } catch (const Cancelled&) {
    } catch (const std::exception& error) {
        [self showError:ns(error.what())];
    }
}

- (void)openPath:(const std::string&)rawPath
{
    [self run:^{
        const auto path = fs::absolute(rawPath).lexically_normal().string();
        std::error_code error;
        if (fs::is_directory(path, error)) {
            [self browse:path kind:self->_settings.kind autoSelect:YES then:nil fromChild:std::nullopt];
            return;
        }
        if (!fs::is_regular_file(path, error)) throw std::runtime_error("The selected file no longer exists.");
        const std::string refusal = Product::current().refusal(path);
        if (!refusal.empty()) {
            [self refuse:ns(refusal) parent:fs::path(path).parent_path().string()];
            return;
        }
        const auto kind = mediaKind(path);
        if (!kind) throw std::runtime_error("This file extension is not supported.");
        const auto parent = fs::path(path).parent_path().string();
        void (^open)(void) = ^{ [self openMedia:path paused:NO position:0]; };
        if (!self->_folder || self->_folder->path != parent || self->_folder->kind != *kind)
            [self browse:parent kind:*kind autoSelect:NO then:open fromChild:std::nullopt];
        else open();
    }];
}

// A file of the kind this product does not show (WVista Product::Refusal). Without a folder yet - a file opened
// from Finder at launch - its folder is still listed so the window is not left empty.
- (void)refuse:(NSString*)message parent:(const std::string&)parent
{
    if (!_folder) [self browse:parent kind:_settings.kind autoSelect:YES then:nil fromChild:std::nullopt];
    [self setStatus:message];
    if (_selfTest) return;
    NSAlert* alert = [[NSAlert alloc] init];
    alert.messageText = message;
    [alert beginSheetModalForWindow:self.window completionHandler:nil];
}

- (void)browse:(const std::string&)rawPath kind:(MediaKind)kind autoSelect:(BOOL)autoSelect then:(void (^)(void))then
     fromChild:(std::optional<std::string>)fromChild
{
    const auto path = fs::absolute(rawPath).lexically_normal().string();
    _folderCancel->cancel();
    _folderCancel = std::make_shared<CancelToken>();
    const auto cancel = _folderCancel;
    _pendingTab.reset();
    [self rememberCurrent];
    // Going up keeps the file on screen; the parent's list shows the folder that was left selected.
    const bool keep = fromChild && _currentPath && _folder && _folder->kind == kind;
    if (!keep) {
        [self clearMedia];
        [self setMessage:@"Reading folder..."];
    }
    [self setStatus:[@"Opening " stringByAppendingString:ns(path)]];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        auto result = std::make_shared<FolderView>();
        std::string failure;
        try {
            *result = readFolder(path, kind, cancel.get());
        } catch (const Cancelled&) {
            return;
        } catch (const std::exception& error) {
            failure = error.what();
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (cancel->cancelled() || self->_closing) return;
            if (!failure.empty()) {
                self->_pendingTab.reset();
                [self updateTabs];
                [self showError:ns(failure)];
                return;
            }
            [self folderRead:std::move(*result) keep:keep autoSelect:autoSelect then:then fromChild:fromChild];
        });
    });
}

- (void)folderRead:(FolderView)folder keep:(bool)keep autoSelect:(BOOL)autoSelect then:(void (^)(void))then
         fromChild:(const std::optional<std::string>&)fromChild
{
    const auto kind = folder.kind;
    if (_windowKind != kind) {
        [self rememberPlacement];
        _windowKind = kind;
        [self restorePlacement];
    }
    _folder = std::move(folder);
    _order.reset();
    _settings.kind = kind;
    _settings.lastFolder = _folder->path;
    if (_pendingTab && _pendingTab->first == kind) activeTab(_settings, kind) = _pendingTab->second;
    _pendingTab.reset();
    folderTabs(_settings, kind)[static_cast<std::size_t>(activeTab(_settings, kind))] = _folder->path;
    _selecting = true;
    [self.entries reloadData];
    [self.entries deselectAll:nil];
    _selecting = false;
    [self refreshBindings];
    [self updateTabs];
    [self setStatus:ns(_folder->path)];
    if (keep) {
        if (_currentPath) _order.select(*_currentPath);
    } else {
        [self setPlaybackState:@"Stopped"];
        [self setInfoLines:@"" color:@"" audio:@""];
        self.position.enabled = NO;
        [self setMessage:_folder->files.empty()
            ? [NSString stringWithFormat:@"No %@ files in this folder.", kind == MediaKind::Image ? @"image" : @"video"]
            : @"Select a file to view."];
    }
    if (fromChild) {
        for (std::size_t i = 0; i < _folder->entries.size(); ++i) {
            if (_folder->entries[i].directory && _folder->entries[i].path == *fromChild) {
                [self selectRow:static_cast<NSInteger>(i) center:YES];
                break;
            }
        }
    }
    if (autoSelect && !then && !keep && !_currentPath) [self resumeFolder];
    if (then) [self run:then];
}

- (void)selectRow:(NSInteger)row center:(BOOL)center
{
    _selecting = true;
    if (row >= 0) [self.entries selectRowIndexes:[NSIndexSet indexSetWithIndex:static_cast<NSUInteger>(row)] byExtendingSelection:NO];
    else [self.entries deselectAll:nil];
    _selecting = false;
    if (row < 0) return;
    if (center) {
        const NSRect rect = [self.entries rectOfRow:row];
        NSClipView* clip = self.entries.enclosingScrollView.contentView;
        CGFloat y = NSMidY(rect) - clip.bounds.size.height / 2;
        y = std::clamp<CGFloat>(y, 0, std::max<CGFloat>(0, self.entries.frame.size.height - clip.bounds.size.height));
        [clip scrollToPoint:NSMakePoint(0, y)];
        [self.entries.enclosingScrollView reflectScrolledClipView:clip];
    } else {
        [self.entries scrollRowToVisible:row];
    }
}

- (void)resumeFolder
{
    if (!_folder) return;
    const auto* memory = recallFolder(_settings, _folder->kind, _folder->path);
    const auto target = resumeTarget(_folder->files, memory ? std::optional<std::string>(memory->file) : std::nullopt);
    if (!target) {
        // No media here: select the first subfolder instead of "..".
        for (std::size_t i = 0; i < _folder->entries.size(); ++i) {
            if (_folder->entries[i].directory && !_folder->entries[i].parent) {
                [self selectRow:static_cast<NSInteger>(i) center:YES];
                break;
            }
        }
        return;
    }
    const bool exact = memory && *target == memory->file;
    const bool video = _folder->kind == MediaKind::Video;
    const double position = exact && video ? memory->position : 0;
    const std::string missing = memory && !exact ? memory->file : "";
    // Videos are loaded paused so entering a folder or switching tabs never starts sound by itself.
    [self openMedia:*target paused:video position:position];
    if (!missing.empty()) [self setStatus:[@"The last viewed file is no longer available: " stringByAppendingString:ns(missing)]];
}

- (void)rememberCurrent
{
    if (!_currentPath) return;
    const auto kind = mediaKind(*_currentPath);
    if (!kind) return;
    double position = 0;
    if (*kind == MediaKind::Video && [self videoLoaded] && !_videoEnded) position = [self videoTime];
    rememberFile(_settings, *kind, *_currentPath, position);
}

- (void)tabChanged:(id)sender
{
    (void)sender;
    if (_updating) return;
    const int index = static_cast<int>(self.tabs.selectedSegment);
    const auto kind = _settings.kind;
    if (index == activeTab(_settings, kind) && _folder && _folder->kind == kind) {
        [self updateTabs];
        return;
    }
    [self browse:tabFolder(_settings, kind, index) kind:kind autoSelect:YES then:nil fromChild:std::nullopt];
    _pendingTab = std::make_pair(kind, index);
}

- (void)kindChanged:(id)sender
{
    (void)sender;
    if (_updating) return;
    const auto kind = self.kindSwitch.selectedSegment == 1 ? MediaKind::Video : MediaKind::Image;
    if (_folder && _folder->kind == kind) return;
    [self browse:tabFolder(_settings, kind, activeTab(_settings, kind)) kind:kind autoSelect:YES then:nil fromChild:std::nullopt];
}

- (void)updateTabs
{
    const auto kind = _folder ? _folder->kind : _settings.kind;
    const int active = activeTab(_settings, kind);
    const bool wasUpdating = _updating;
    _updating = true;
    for (int i = 0; i < FolderTabCount; ++i) {
        const auto folder = tabFolder(_settings, kind, i);
        NSString* name = ns(fs::path(folder).filename().string());
        if (folder == homeFolder()) name = @"Home";
        if (!name.length) name = ns(folder);
        [self.tabs setLabel:name forSegment:i];
        [self.tabs setToolTip:ns(folder) forSegment:i];
    }
    self.tabs.selectedSegment = active;
    self.kindSwitch.selectedSegment = kind == MediaKind::Video ? 1 : 0;
    _updating = wasUpdating;
}

- (void)refreshBindings
{
    NSString* name = _currentPath ? ns(fileName(*_currentPath)) : nil;
    self.window.title = ns(Product::current().title(_currentPath));
    if (_currentPath) self.window.representedURL = [NSURL fileURLWithPath:ns(*_currentPath)];
    self.fileHeading.stringValue = name ?: @"No file open";
    self.fileHeading.toolTip = _currentPath ? ns(*_currentPath) : nil;
    self.infoPath.stringValue = _currentPath ? ns(*_currentPath) : @"";
    NSString* folder = _folder ? ns(fs::path(_folder->path).filename().string()) : @"Choose a folder";
    if (_folder && !folder.length) folder = ns(_folder->path);
    self.folderHeading.stringValue = folder;
    self.folderHeading.toolTip = _folder ? ns(_folder->path) : nil;
    self.folderSummary.stringValue = _folder ? [NSString stringWithFormat:@"%zu %@", _folder->files.size(),
                                                _folder->kind == MediaKind::Image ? @"images" : @"videos"] : @"";
}

- (NSInteger)numberOfRowsInTableView:(NSTableView*)tableView
{
    if (tableView == self.metadataTable) return static_cast<NSInteger>(_metadataRows.size());
    return _folder ? static_cast<NSInteger>(_folder->entries.size()) : 0;
}

- (NSTableRowView*)tableView:(NSTableView*)tableView rowViewForRow:(NSInteger)row
{
    (void)row;
    return tableView == self.entries ? [[MVistaRowView alloc] init] : nil;
}

- (NSView*)tableView:(NSTableView*)tableView viewForTableColumn:(NSTableColumn*)column row:(NSInteger)row
{
    if (tableView == self.metadataTable) {
        NSTextField* text = [tableView makeViewWithIdentifier:column.identifier owner:self];
        if (!text) {
            text = [NSTextField labelWithString:@""];
            text.identifier = column.identifier;
            text.lineBreakMode = NSLineBreakByTruncatingTail;
            text.font = [NSFont systemFontOfSize:11];
            text.selectable = YES;
        }
        if (row < static_cast<NSInteger>(_metadataRows.size())) {
            const auto& detail = _metadataRows[static_cast<std::size_t>(row)];
            text.stringValue = ns([column.identifier isEqualToString:@"field"] ? detail.name : detail.value);
            text.toolTip = text.stringValue;
        }
        return text;
    }
    NSTableCellView* cell = [tableView makeViewWithIdentifier:@"entry" owner:self];
    if (!cell) {
        cell = [[NSTableCellView alloc] init];
        cell.identifier = @"entry";
        NSImageView* icon = [NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:@"folder" accessibilityDescription:nil]];
        icon.translatesAutoresizingMaskIntoConstraints = NO;
        NSTextField* text = label(@"");
        cell.imageView = icon;
        cell.textField = text;
        [cell addSubview:icon];
        [cell addSubview:text];
        [NSLayoutConstraint activateConstraints:@[
            [icon.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:4],
            [icon.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            [icon.widthAnchor constraintEqualToConstant:18],
            [text.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:7],
            [text.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-4],
            [text.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    if (_folder && row < static_cast<NSInteger>(_folder->entries.size())) {
        const auto& entry = _folder->entries[static_cast<std::size_t>(row)];
        NSString* symbol = entry.parent ? @"arrow.turn.left.up" : entry.directory ? @"folder"
                         : _folder->kind == MediaKind::Image ? @"photo" : @"film";
        cell.imageView.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
        cell.imageView.contentTintColor = entry.directory ? accentTextColor() : NSColor.secondaryLabelColor;
        cell.textField.stringValue = ns(entry.name);
        cell.toolTip = entry.parent ? @"Parent folder" : ns(entry.path);
    }
    return cell;
}

- (void)tableViewSelectionDidChange:(NSNotification*)notification
{
    if (notification.object != self.entries || _selecting || !_folder) return;
    const NSInteger row = self.entries.selectedRow;
    if (row < 0 || row >= static_cast<NSInteger>(_folder->entries.size())) return;
    const auto entry = _folder->entries[static_cast<std::size_t>(row)];
    if (entry.directory) return;
    _slideShow = false;
    [self run:^{ [self openMedia:entry.path paused:NO position:0]; }];
}

// Double click or Enter: folders open; a paused video in the list plays.
- (void)entryActivated:(id)sender
{
    (void)sender;
    if (!_folder) return;
    const NSInteger row = self.entries.selectedRow;
    if (row < 0 || row >= static_cast<NSInteger>(_folder->entries.size())) return;
    const auto entry = _folder->entries[static_cast<std::size_t>(row)];
    if (entry.directory) {
        const auto kind = _folder->kind;
        const std::optional<std::string> child = entry.parent ? std::optional<std::string>(_folder->path) : std::nullopt;
        [self browse:entry.path kind:kind autoSelect:YES then:nil fromChild:child];
    } else if ([self isVideo] && _currentPath && *_currentPath == entry.path && (![self hasVideoPlayer] || [self videoPaused])) {
        [self playPause:nil];
    }
}

- (void)copy:(id)sender
{
    (void)sender;
    NSIndexSet* rows = self.metadataTable.selectedRowIndexes;
    if (!rows.count) return;
    NSMutableArray<NSString*>* lines = [NSMutableArray array];
    [rows enumerateIndexesUsingBlock:^(NSUInteger row, BOOL*) {
        if (row < self->_metadataRows.size())
            [lines addObject:[NSString stringWithFormat:@"%@\t%@", ns(self->_metadataRows[row].name), ns(self->_metadataRows[row].value)]];
    }];
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:[lines componentsJoinedByString:@"\n"] forType:NSPasteboardTypeString];
}

#pragma mark - Media

- (bool)isImage { return _currentPath && mediaKind(*_currentPath) == MediaKind::Image; }
- (bool)isVideo { return _currentPath && mediaKind(*_currentPath) == MediaKind::Video; }

- (void)clearMedia
{
    _mediaCancel->cancel();
    _prefetchCancel->cancel();
    _prefetchKey.clear();
    _slideShow = false;
    [self stopVideo];
    _currentPath.reset();
    [self resetMetadata:std::nullopt];
    _mediaFailed = false;
    _currentImage.reset();
    _zoom.reset();
    _detailKey.clear();
    self.imageView.image = nullptr;
    self.videoView.hidden = YES;
    self.imageScroll.hidden = YES;
}

- (void)openMedia:(const std::string&)requested paused:(BOOL)paused position:(double)position
{
    // A copy: blocks capture C++ reference parameters by reference.
    const std::string path = requested;
    _seeking = false;
    _folderCancel->cancel();
    if (_pendingTab) {
        _pendingTab.reset();
        [self updateTabs];
    }
    _mediaCancel->cancel();
    _mediaCancel = std::make_shared<CancelToken>();
    const auto cancel = _mediaCancel;
    _currentPath = path;
    [self resetMetadata:path];
    _mediaFailed = false;
    _currentImage.reset();
    _zoom.reset();
    _detailKey.clear();
    _eofHandled = false;
    [self setInfoLines:@"" color:@"" audio:@""];
    [self setPlaybackState:@"Loading"];
    [self setMessage:[NSString stringWithFormat:@"Opening %@...", ns(fileName(path))]];
    [self setStatus:ns(path)];
    [self selectEntry:path];
    _order.select(path);
    [self refreshBindings];
    [self updateImageButtons];
    if (mediaKind(path) == MediaKind::Image) {
        [self stopVideo];
        self.videoView.hidden = YES;
        const int size = _settings.sizing == ImageSizing::Actual ? 0 : [self previewSize];
        LoadedImage cached;
        if (_images.find(path, size, cached)) {
            _loadedSize = size;
            [self showImage:cached];
            [self queuePrefetch:path size:size];
            return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            auto image = std::make_shared<LoadedImage>();
            std::string failure;
            try {
                *image = loadImage(path, size, cancel.get());
                self->_images.add(*image);
            } catch (const Cancelled&) {
                return;
            } catch (const std::exception& error) {
                failure = error.what();
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (cancel->cancelled() || self->_closing) return;
                if (!failure.empty()) {
                    [self showError:ns(failure)];
                    return;
                }
                self->_loadedSize = size;
                [self showImage:*image];
                [self queuePrefetch:path size:size];
            });
        });
    } else {
        self.imageView.image = nullptr;
        self.imageScroll.hidden = YES;
        [self openVideo:path paused:paused position:position];
    }
}

- (int)previewSize
{
    const CGFloat scale = self.window.backingScaleFactor ?: 1;
    const NSSize size = self.viewArea.bounds.size;
    return mvista::previewSize(size.width * scale, size.height * scale);
}

- (void)showImage:(const LoadedImage&)image
{
    _currentImage = image;
    self.imageView.image = image.image;
    self.imageScroll.hidden = NO;
    _zoom.reset();
    [self layoutImage];
    [self scrollImageCentre:NSMakePoint(NSMidX(self.imageView.frame), NSMidY(self.imageView.frame))];
    [self updateImageButtons];
    self.viewMessage.hidden = YES;
    [self setInfoLines:ns(image.formatLine()) color:ns(image.colorLine()) audio:ns(image.noteLine())];
    [self setPlaybackState:_slideShow ? @"Slideshow" : @"Image"];
    [self setPlayIcon:_slideShow];
    std::size_t index = 0, count = _folder ? _folder->files.size() : 0;
    if (_folder) index = static_cast<std::size_t>(std::find(_folder->files.begin(), _folder->files.end(), image.path) - _folder->files.begin());
    self.clock.stringValue = [NSString stringWithFormat:@"%zu / %zu", index < count ? index + 1 : 0, count];
    self.position.enabled = NO;
    self.position.doubleValue = 0;
    [self setStatus:ns(image.statusText())];
    [self ensureMetadata];
}

// Scales are device pixels per original image pixel; previews are decoded smaller than the original.
- (double)fitScale
{
    if (!_currentImage || _currentImage->sourceWidth <= 0 || _currentImage->sourceHeight <= 0) return 1;
    const CGFloat backing = self.window.backingScaleFactor ?: 1;
    const NSSize view = self.imageScroll.contentSize;
    return std::max(1e-6, std::min(view.width * backing / _currentImage->sourceWidth, view.height * backing / _currentImage->sourceHeight));
}

- (double)decodedScale
{
    return _currentImage && _currentImage->sourceWidth > 0 ? static_cast<double>(_currentImage->width) / _currentImage->sourceWidth : 1;
}

// Fit enlarges small images; Auto shows them 1:1 and fits only images larger than the view.
- (double)displayScale
{
    if (_zoom) return *_zoom;
    switch (_settings.sizing) {
    case ImageSizing::Actual: return [self decodedScale];
    case ImageSizing::Fit: return [self fitScale];
    case ImageSizing::Auto: break;
    }
    return std::min(1.0, [self fitScale]);
}

- (BOOL)imagePannable
{
    if (!_currentImage || self.imageScroll.hidden) return NO;
    const NSSize view = self.imageScroll.contentSize, size = self.imageView.frame.size;
    return size.width > view.width + 0.5 || size.height > view.height + 0.5;
}

// Sizes the picture for the display scale, keeping the visible centre on the same image point.
- (void)layoutImage
{
    if (!_currentImage) return;
    NSClipView* clip = self.imageScroll.contentView;
    const NSSize old = self.imageView.frame.size;
    const NSPoint centre = NSMakePoint(old.width > 0 ? NSMidX(clip.bounds) / old.width : 0.5, old.height > 0 ? NSMidY(clip.bounds) / old.height : 0.5);
    const CGFloat backing = self.window.backingScaleFactor ?: 1;
    const double scale = [self displayScale];
    const NSSize size = NSMakeSize(std::max(1.0, std::round(_currentImage->sourceWidth * scale)) / backing,
                                   std::max(1.0, std::round(_currentImage->sourceHeight * scale)) / backing);
    // Enlarged pixels stay sharp from 4x like WVista; smaller enlargements are smoothed.
    self.imageView.layer.magnificationFilter = scale / [self decodedScale] >= 4 ? kCAFilterNearest : kCAFilterLinear;
    self.imageView.frame = NSMakeRect(0, 0, size.width, size.height);
    const BOOL pannable = [self imagePannable];
    self.imageScroll.hasHorizontalScroller = pannable;
    self.imageScroll.hasVerticalScroller = pannable;
    self.imageScroll.documentCursor = pannable ? NSCursor.openHandCursor : nil;
    [self scrollImageCentre:NSMakePoint(centre.x * size.width, centre.y * size.height)];
}

- (void)scrollImageCentre:(NSPoint)point
{
    NSClipView* clip = self.imageScroll.contentView;
    const NSSize view = clip.bounds.size;
    [clip scrollToPoint:[clip constrainBoundsRect:NSMakeRect(point.x - view.width / 2, point.y - view.height / 2, view.width, view.height)].origin];
    [self.imageScroll reflectScrolledClipView:clip];
}

// Zooms between a quarter of the smaller of Fit and 1:1 and 3200 %; wheel steps stop at 100 % and at Fit on the
// way through so both are easy to land on.
- (void)zoomImageBy:(double)factor at:(NSPoint)windowPoint snap:(BOOL)snap
{
    if (![self isImage] || !_currentImage || self.imageScroll.hidden || !std::isfinite(factor) || factor <= 0) return;
    const double before = [self displayScale], fit = [self fitScale];
    double after = std::clamp(before * factor, std::min(fit, 1.0) / 4, std::max(32.0, fit));
    if (snap) {
        double nearest = after;
        for (const double stop : {1.0, fit}) {
            const bool crossed = (before < stop && after > stop) || (before > stop && after < stop);
            if (crossed && std::abs(std::log(stop / before)) < std::abs(std::log(nearest / before))) nearest = stop;
        }
        after = nearest;
    }
    if (std::abs(after - before) < before * 1e-9) return;
    NSClipView* clip = self.imageScroll.contentView;
    const NSRect visible = clip.bounds;
    // The image view sits at the clip view's origin, so clip coordinates are picture coordinates.
    const NSPoint anchor = std::isnan(windowPoint.x) ? NSMakePoint(NSMidX(visible), NSMidY(visible))
                                                     : [clip convertPoint:windowPoint fromView:nil];
    const NSSize old = self.imageView.frame.size;
    const double u = anchor.x / old.width, v = anchor.y / old.height;
    _zoom = after;
    [self layoutImage];
    const NSSize size = self.imageView.frame.size;
    NSRect target = clip.bounds;
    target.origin = NSMakePoint(u * size.width - (anchor.x - visible.origin.x), v * size.height - (anchor.y - visible.origin.y));
    [clip scrollToPoint:[clip constrainBoundsRect:target].origin];
    [self.imageScroll reflectScrolledClipView:clip];
    [self updateImageButtons];
    [self loadDetail];
}

// W/A/S/D move the view over a large image by a tenth of the view.
- (void)panImageX:(int)dx y:(int)dy
{
    NSClipView* clip = self.imageScroll.contentView;
    NSRect bounds = clip.bounds;
    bounds.origin.x += dx * std::max<CGFloat>(32, bounds.size.width / 10);
    bounds.origin.y -= dy * std::max<CGFloat>(32, bounds.size.height / 10);
    [clip scrollToPoint:[clip constrainBoundsRect:bounds].origin];
    [self.imageScroll reflectScrolledClipView:clip];
}

// Zoomed beyond the decoded preview: decode the image at full size, or as large as the 1:1 limit allows.
- (void)loadDetail
{
    if (!_currentImage || !_currentPath || !_zoom) return;
    const LoadedImage& image = *_currentImage;
    if (image.sourceWidth <= 0 || image.sourceHeight <= 0 || *_zoom <= [self decodedScale] * 1.001) return;
    const double pixels = static_cast<double>(image.sourceWidth) * image.sourceHeight;
    const int size = pixels <= MaxActualSizePixels ? 0
        : static_cast<int>(std::ceil(std::max(image.sourceWidth, image.sourceHeight) * std::sqrt(MaxActualSizePixels / pixels)));
    if (size != 0 && size <= std::max(image.width, image.height)) return;
    const std::string path = *_currentPath;
    const std::string key = path + "|" + std::to_string(size);
    if (key == _detailKey) return;
    _detailKey = key;
    const auto cancel = _mediaCancel;
    // Not cached: a detail picture can be larger than the whole cache.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        auto detail = std::make_shared<LoadedImage>();
        try {
            *detail = loadImage(path, size, cancel.get());
        } catch (const Cancelled&) {
            return;
        } catch (const std::exception& error) {
            std::cerr << "mvista: could not load detail for " << path << ": " << error.what() << '\n';
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (cancel->cancelled() || self->_closing || !self->_currentImage || !self->_currentPath || *self->_currentPath != path) return;
            // Same original size, so the frame and the scroll position stay; only the pixels get sharper.
            self->_currentImage = *detail;
            self.imageView.image = detail->image;
            [self layoutImage];
        });
    });
}

- (void)queuePrefetch:(const std::string&)path size:(int)size
{
    if (!_folder) return;
    const auto& files = _folder->files;
    const auto found = std::find(files.begin(), files.end(), path);
    if (found == files.end() || found + 1 == files.end()) return;
    const auto next = *(found + 1);
    const auto key = next + "|" + std::to_string(size);
    if (key == _prefetchKey) return;
    _prefetchCancel->cancel();
    _prefetchCancel = std::make_shared<CancelToken>();
    _prefetchKey = key;
    const auto cancel = _prefetchCancel;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        LoadedImage existing;
        if (self->_images.find(next, size, existing)) return;
        try {
            self->_images.add(loadImage(next, size, cancel.get()));
        } catch (const Cancelled&) {
        } catch (const std::exception& error) {
            std::cerr << "mvista: could not prefetch " << next << ": " << error.what() << '\n';
        }
    });
}

- (void)selectEntry:(const std::string&)path
{
    NSInteger position = -1;
    if (_folder) {
        for (std::size_t i = 0; i < _folder->entries.size(); ++i)
            if (!_folder->entries[i].directory && _folder->entries[i].path == path) position = static_cast<NSInteger>(i);
    }
    [self selectRow:position center:NO];
}

// The current sizing mode is pressed; after zooming none is, and the label shows the zoom.
- (void)updateImageButtons
{
    const bool image = [self isImage];
    NSArray<NSButton*>* buttons = @[self.autoSizeButton, self.actualSizeButton, self.fitButton];
    const ImageSizing modes[] = {ImageSizing::Auto, ImageSizing::Actual, ImageSizing::Fit};
    for (NSUInteger i = 0; i < buttons.count; ++i) {
        const bool on = !_zoom && _settings.sizing == modes[i];
        buttons[i].enabled = image;
        buttons[i].state = on ? NSControlStateValueOn : NSControlStateValueOff;
        buttons[i].contentTintColor = on ? accentTextColor() : nil;
    }
    const bool shown = image && _currentImage && !self.imageScroll.hidden;
    self.zoomLabel.stringValue = shown ? [NSString stringWithFormat:@"%ld %%", std::lround([self displayScale] * 100)] : @"";
}

- (void)setMessage:(NSString*)text
{
    self.viewMessage.stringValue = text;
    self.viewMessage.hidden = NO;
    self.subtitleText.hidden = YES;
}

- (void)setStatus:(NSString*)text { self.statusLabel.stringValue = text ?: @""; self.statusLabel.toolTip = text; }

- (void)setPlaybackState:(NSString*)state { self.stateLabel.stringValue = state; }

- (void)setPlayIcon:(bool)playing
{
    setSymbol(self.playButton, playing ? @"pause.fill" : @"play.fill", playing ? @"Pause" : @"Play");
}

- (void)setInfoLines:(NSString*)format color:(NSString*)color audio:(NSString*)audio
{
    if (![self.infoFormat.stringValue isEqualToString:format]) self.infoFormat.stringValue = format;
    if (![self.infoColor.stringValue isEqualToString:color]) self.infoColor.stringValue = color;
    if (![self.infoAudio.stringValue isEqualToString:audio]) self.infoAudio.stringValue = audio;
    self.infoFormat.toolTip = format;
    self.infoColor.toolTip = color;
    self.infoAudio.toolTip = audio;
}

- (void)showError:(NSString*)text
{
    _mediaFailed = true;
    _slideShow = false;
    [self setPlaybackState:@"Error"];
    [self setPlayIcon:false];
    [self setMessage:text];
    [self setStatus:text];
    self.imageScroll.hidden = YES;
    self.videoView.hidden = YES;
}

#pragma mark - Information

- (void)toggleInfo:(id)sender
{
    (void)sender;
    _settings.infoExpanded = !_settings.infoExpanded;
    [self updateInfoVisibility];
}

- (void)updateInfoVisibility
{
    self.infoLines.hidden = !_settings.infoExpanded;
    setSymbol(self.infoButton, _settings.infoExpanded ? @"chevron.down" : @"chevron.up", @"File information");
    self.infoButton.toolTip = _settings.infoExpanded ? @"Hide file information (I)" : @"Show file information (I)";
    if (_settings.infoExpanded) [self ensureMetadata];
}

- (void)metadataTitleClicked:(id)sender
{
    (void)sender;
    self.metadataExpander.state = self.metadataExpander.state == NSControlStateValueOn ? NSControlStateValueOff : NSControlStateValueOn;
    [self toggleMetadata:self.metadataExpander];
}

- (void)toggleMetadata:(id)sender
{
    (void)sender;
    const bool expanded = self.metadataExpander.state == NSControlStateValueOn;
    self.metadataStatus.hidden = !expanded;
    self.metadataScroll.hidden = !expanded || _metadataRows.empty();
    [self ensureMetadata];
}

- (std::string)metadataIdentity:(const std::string&)path
{
    std::error_code error;
    const auto size = fs::file_size(path, error);
    const auto time = fs::last_write_time(path, error);
    return path + "|" + std::to_string(size) + "|" + std::to_string(static_cast<long long>(time.time_since_epoch().count()));
}

- (void)resetMetadata:(const std::optional<std::string>&)path
{
    std::optional<std::string> identity;
    if (path) {
        identity = [self metadataIdentity:*path];
        if (identity == _metadataPath) return;
    }
    _metadataCancel->cancel();
    _metadataCancel = std::make_shared<CancelToken>();
    _metadataPath = identity;
    _metadataRows.clear();
    [self.metadataTable reloadData];
    self.metadataScroll.hidden = YES;
    self.metadataStatus.stringValue = @"Open a file to read its metadata.";
    objc_setAssociatedObject(self.metadataTable, "loaded", nil, OBJC_ASSOCIATION_RETAIN);
}

// Metadata is read on demand only while the expander is open (WVista EnsureMetadata).
- (void)ensureMetadata
{
    if (self.metadataExpander.state != NSControlStateValueOn || !_settings.infoExpanded || !_currentPath || _closing) return;
    NSString* loaded = objc_getAssociatedObject(self.metadataTable, "loaded");
    if ([loaded isEqualToString:ns(*_currentPath)]) return;
    if ([self isVideo] && ![self videoLoaded]) {
        self.metadataStatus.stringValue = @"Metadata is available after the video has loaded.";
        return;
    }
    const auto path = *_currentPath;
    objc_setAssociatedObject(self.metadataTable, "loaded", ns(path), OBJC_ASSOCIATION_RETAIN);
    const auto cancel = _metadataCancel;
    self.metadataStatus.stringValue = @"Reading metadata...";
    if ([self isImage]) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            auto details = std::make_shared<std::vector<MediaDetail>>();
            std::string failure;
            try {
                *details = readImageMetadata(path, cancel.get());
            } catch (const Cancelled&) {
                return;
            } catch (const std::exception& error) {
                failure = error.what();
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (cancel->cancelled() || self->_closing || self->_currentPath != path) return;
                if (failure.empty()) [self showMetadata:path details:*details];
                else self.metadataStatus.stringValue = [@"Could not read metadata: " stringByAppendingString:ns(failure)];
            });
        });
    } else {
        try {
            if (self.ffPlayer) {
                std::vector<MediaDetail> details;
                for (NSArray<NSString*>* row in self.ffPlayer.metadata) details.push_back({utf8(row[0]), utf8(row[1])});
                [self showMetadata:path details:details];
                return;
            }
            [self showMetadata:path details:readVideoMetadata(self.videoAsset)];
        } catch (const std::exception& error) {
            self.metadataStatus.stringValue = [@"Could not read metadata: " stringByAppendingString:ns(error.what())];
        }
    }
}

- (void)showMetadata:(const std::string&)path details:(const std::vector<MediaDetail>&)details
{
    _metadataRows = fileDetails(path);
    _metadataRows.insert(_metadataRows.end(), details.begin(), details.end());
    [self.metadataTable reloadData];
    self.metadataScroll.hidden = self.metadataExpander.state != NSControlStateValueOn;
    NSNumberFormatter* formatter = [[NSNumberFormatter alloc] init];
    formatter.numberStyle = NSNumberFormatterDecimalStyle;
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US"];
    self.metadataStatus.stringValue = [NSString stringWithFormat:@"%@ metadata fields. Values can be selected and copied.",
                                       [formatter stringFromNumber:@(details.size())]];
}

#pragma mark - Video

- (bool)hasVideoPlayer { return self.player || self.ffPlayer; }

- (bool)videoLoaded
{
    if (!_currentPath || _videoPath != *_currentPath) return false;
    return self.ffPlayer || (self.player && self.player.currentItem.status == AVPlayerItemStatusReadyToPlay);
}

- (double)videoTime
{
    const double time = self.ffPlayer ? self.ffPlayer.currentTime : CMTimeGetSeconds(self.player.currentTime);
    return std::isfinite(time) && time > 0 ? time : 0;
}

- (double)videoDuration
{
    const double duration = self.ffPlayer ? self.ffPlayer.duration : CMTimeGetSeconds(self.player.currentItem.duration);
    return std::isfinite(duration) && duration > 0 ? duration : 0;
}

- (bool)videoPaused { return self.ffPlayer ? !self.ffPlayer.playing : self.player.rate == 0; }

- (void)videoPlay
{
    if (self.ffPlayer) [self.ffPlayer play];
    else [self.player play];
}

- (void)videoPause
{
    if (self.ffPlayer) [self.ffPlayer pause];
    else [self.player pause];
}

- (void)stopVideo
{
    if (self.endObserver) [NSNotificationCenter.defaultCenter removeObserver:self.endObserver];
    self.endObserver = nil;
    [self.player pause];
    [self.player replaceCurrentItemWithPlayerItem:nil];
    self.videoView.playerLayer.player = nil;
    self.player = nil;
    _audioBoost.reset();
    self.videoAsset = nil;
    [self.ffPlayer stop];
    self.ffPlayer = nil;
    [self.videoView showLayer:nil];
    _videoPath.clear();
    _videoEnded = false;
    _videoInfo = VideoDescription{};
    _externalCues.reset();
    self.subtitleTracks = @[];
    self.selectedTrack = nil;
    self.subtitleText.hidden = YES;
    [self updateSubtitleControls];
}

- (void)openVideo:(const std::string&)requested paused:(BOOL)paused position:(double)position
{
    const std::string path = requested;
    [self stopVideo];
    self.videoView.hidden = NO;
    _videoPaused = paused;
    _videoPosition = position;
    // Containers AVFoundation cannot open go straight to FFmpeg; other files fall back to it on failure.
    if (needsFFmpeg(path)) {
        [self openFFmpegVideo:path avError:nil];
        return;
    }
    const auto cancel = _mediaCancel;
    AVURLAsset* asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:ns(path)]
                                            options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    self.videoAsset = asset;
    // Track formats are read first: asking AVFoundation whether it can play VP9 can stall on Intel Macs, and it shows
    // only a black picture for VP8, VP9 and AV1 it cannot decode, so those files go straight to FFmpeg.
    [asset loadValuesAsynchronouslyForKeys:@[@"tracks"] completionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (cancel->cancelled() || self->_closing || self.videoAsset != asset) return;
            if ([asset statusOfValueForKey:@"tracks" error:nil] == AVKeyValueStatusLoaded && preferFFmpeg(asset)) {
                [self openFFmpegVideo:path avError:nil];
                return;
            }
            NSArray<NSString*>* keys = @[@"playable", @"tracks", @"duration", @"availableMediaCharacteristicsWithMediaSelectionOptions"];
            [asset loadValuesAsynchronouslyForKeys:keys completionHandler:^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (cancel->cancelled() || self->_closing || self.videoAsset != asset) return;
                    for (NSString* key in keys) {
                        NSError* error = nil;
                        if ([asset statusOfValueForKey:key error:&error] == AVKeyValueStatusFailed) {
                            [self videoFailed:path error:error];
                            return;
                        }
                    }
                    if (!asset.playable) {
                        [self videoFailed:path error:nil];
                        return;
                    }
                    [self startVideo:path asset:asset paused:paused position:position];
                });
            }];
        });
    }];
}

// AVFoundation could not open or play the file: retry once with FFmpeg before reporting the failure.
- (void)videoFailed:(const std::string&)path error:(NSError*)error
{
    if (self.ffPlayer) {
        [self showVideoFailure:path error:error];
        return;
    }
    [self openFFmpegVideo:path avError:error];
}

- (void)showVideoFailure:(const std::string&)path error:(NSError*)error
{
    NSString* reason = error.localizedFailureReason ?: error.localizedDescription;
    NSString* text = [NSString stringWithFormat:@"This video format is not supported: %@", ns(fileName(path))];
    if (reason.length) text = [text stringByAppendingFormat:@"\n%@", reason];
    [self showError:text];
}

- (void)openFFmpegVideo:(const std::string&)requested avError:(NSError*)avError
{
    const std::string path = requested;
    if (self.endObserver) [NSNotificationCenter.defaultCenter removeObserver:self.endObserver];
    self.endObserver = nil;
    [self.player pause];
    [self.player replaceCurrentItemWithPlayerItem:nil];
    self.videoView.playerLayer.player = nil;
    self.player = nil;
    _audioBoost.reset();
    self.videoAsset = nil;
    const auto cancel = _mediaCancel;
    // Opening probes the streams, so it runs off the main thread; the worker then prerolls the first frames.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError* error = nil;
        [CATransaction begin];
        FFPlayer* player = cancel->cancelled() ? nil : [[FFPlayer alloc] initWithPath:ns(path) video:YES error:&error];
        [CATransaction commit];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (cancel->cancelled() || self->_closing || !self->_currentPath || *self->_currentPath != path || self.ffPlayer) {
                [player stop];
                return;
            }
            if (!player) {
                [self showVideoFailure:path error:error ?: avError];
                return;
            }
            [self startFFmpegVideo:path player:player];
        });
    });
}

- (void)startFFmpegVideo:(const std::string&)path player:(FFPlayer*)player
{
    self.ffPlayer = player;
    _videoPath = path;
    _videoEnded = false;
    [self describeFFmpegVideo];
    [self.videoView showLayer:player.videoLayer];
    [self applyVolume];
    __weak MVistaAppDelegate* weakSelf = self;
    player.onEnd = ^{
        MVistaAppDelegate* strongSelf = weakSelf;
        if (strongSelf && strongSelf.ffPlayer == player) strongSelf->_videoEnded = true;
    };
    [self loadSubtitleTracks:path asset:nil item:nil];
    [self scanEmbeddedSubtitles:path];
    if (_videoPosition > 0) player.currentTime = _videoPosition;
    if (!_videoPaused) [player play];
}

- (void)describeFFmpegVideo
{
    FFPlayer* player = self.ffPlayer;
    VideoDescription info;
    const std::string decoder = player.hasVideo ? (player.hardwareDecoding ? " | Decoder: FFmpeg + VideoToolbox (hardware)" : " | Decoder: FFmpeg (software)")
                                                : " | Decoder: FFmpeg";
    if (player.hasVideo) {
        info.hasVideo = true;
        info.hdr = player.hdr;
        info.format = utf8(player.videoCodec) + " | " + std::to_string(static_cast<int>(player.videoSize.width)) + " x " +
                      std::to_string(static_cast<int>(player.videoSize.height)) + " | " +
                      (player.frameRate > 0 ? [NSString stringWithFormat:@"%.3f", player.frameRate].UTF8String : "variable") + " fps";
        while (info.format.find(".000 fps") != std::string::npos) info.format.replace(info.format.find(".000 fps"), 4, "");
        info.color = ffColorName(utf8(player.colorPrimaries)) + " / " + ffColorName(utf8(player.colorTransfer)) + " / " +
                     ffColorName(utf8(player.colorMatrix));
    }
    info.audio = player.hasAudio ? utf8(player.audioCodec) + " | " + std::to_string(player.sampleRate) + " Hz | " +
                                       std::to_string(player.channels) + " channels" + decoder
                                 : "No audio" + decoder;
    _videoInfo = info;
}

- (void)startVideo:(const std::string&)path asset:(AVURLAsset*)asset paused:(BOOL)paused position:(double)position
{
    _videoInfo = describeVideo(asset);
    if (!_videoInfo.hasVideo && asset.tracks.count == 0) {
        [self videoFailed:path error:nil];
        return;
    }
    AVPlayerItem* item = [AVPlayerItem playerItemWithAsset:asset];
    if (_videoInfo.hdr && _videoInfo.hasVideo) {
        // WVista renders HDR video tone-mapped to SDR; a BT.709 composition makes AVFoundation do the same.
        AVMutableVideoComposition* composition = [AVMutableVideoComposition videoCompositionWithPropertiesOfAsset:asset];
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2;
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2;
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2;
        item.videoComposition = composition;
    }
    _audioBoost = attachAudioBoost(item, asset);
    self.player = [AVPlayer playerWithPlayerItem:item];
    self.player.appliesMediaSelectionCriteriaAutomatically = NO;
    self.player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
    self.videoView.playerLayer.player = self.player;
    _videoPath = path;
    _videoEnded = false;
    [self applyVolume];
    __weak MVistaAppDelegate* weakSelf = self;
    self.endObserver = [NSNotificationCenter.defaultCenter addObserverForName:AVPlayerItemDidPlayToEndTimeNotification object:item
                                                                        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification*) {
        MVistaAppDelegate* strongSelf = weakSelf;
        if (strongSelf) strongSelf->_videoEnded = true;
    }];
    [self loadSubtitleTracks:path asset:asset item:item];
    if (position > 0) [self.player seekToTime:CMTimeMakeWithSeconds(position, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    if (!paused) [self.player play];
}

- (void)applyVolume
{
    // AVFoundation caps volume at 1; the rest of the gain is applied to the samples (AudioBoost tap / FFPlayer).
    const float gain = volumeGain(_settings.volume);
    self.player.volume = std::min(gain, 1.0f);
    self.player.muted = _settings.muted;
    if (_audioBoost) _audioBoost->store(std::max(gain, 1.0f));
    self.ffPlayer.volume = gain;
    self.ffPlayer.muted = _settings.muted;
}

- (void)updateVolume
{
    const long value = std::lround(std::clamp(_settings.volume, 0.0, MaxVolume));
    self.volumeText.stringValue = [NSString stringWithFormat:@"%ld%%", value];
    self.volume.toolTip = [NSString stringWithFormat:@"Volume %ld%%", value];
    setSymbol(self.muteButton, _settings.muted || value == 0 ? @"speaker.slash.fill" : @"speaker.wave.2.fill", @"Mute");
    self.muteButton.toolTip = @"Mute / restore volume";
    [self applyVolume];
}

- (void)volumeChanged:(id)sender
{
    (void)sender;
    _settings.volume = std::lround(self.volume.doubleValue);
    [self updateVolume];
}

- (void)toggleMute:(id)sender
{
    (void)sender;
    _settings.muted = !_settings.muted;
    [self updateVolume];
}

- (void)modeChanged:(id)sender
{
    (void)sender;
    _settings.mode = static_cast<PlaybackMode>(std::clamp<NSInteger>(self.mode.indexOfSelectedItem, 0, 5));
    _order.reset();
    if (_currentPath) _order.select(*_currentPath);
}

#pragma mark - Subtitles

- (void)loadSubtitleTracks:(const std::string&)path asset:(AVAsset*)asset item:(AVPlayerItem*)item
{
    NSMutableArray<MVistaSubtitleTrack*>* tracks = [NSMutableArray array];
    AVMediaSelectionGroup* group = [asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible];
    for (AVMediaSelectionOption* option in group.options) {
        MVistaSubtitleTrack* track = [[MVistaSubtitleTrack alloc] init];
        track.option = option;
        track.title = option.displayName;
        track.language = option.extendedLanguageTag ?: option.locale.languageCode;
        [tracks addObject:track];
    }
    self.subtitleTracks = tracks;
    const auto sidecar = sidecarSubtitle(path);
    if (!sidecar.empty()) [self addExternalSubtitle:sidecar];
    else if (tracks.count) [self selectTrack:tracks.firstObject];
    (void)item;
    [self updateSubtitleControls];
}

// Embedded text subtitles of FFmpeg-played files are read in the background; cues are added as they are found,
// so the first lines are available long before a large file has been read.
- (void)scanEmbeddedSubtitles:(const std::string&)videoPath
{
    const std::string path = videoPath;
    const auto cancel = _mediaCancel;
    NSString* file = ns(path);
    __weak MVistaAppDelegate* weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        __block NSMutableArray<MVistaSubtitleTrack*>* embedded = nil;
        [FFPlayer scanSubtitles:file cancelled:^BOOL { return cancel->cancelled(); }
                       progress:^(NSArray<NSDictionary<NSString*, id>*>* tracks, NSArray<NSArray<NSArray*>*>* cues, BOOL done) {
            (void)done;
            std::vector<std::vector<SubtitleCue>> found(cues.count);
            for (NSUInteger t = 0; t < cues.count; ++t) {
                for (NSArray* cue in cues[t]) {
                    const double start = [cue[0] doubleValue];
                    const double end = [cue[1] doubleValue];
                    auto text = assEventText(utf8(cue[2]));
                    if (!text.empty()) found[t].push_back({start, end > start ? end : start + 5, std::move(text)});
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                MVistaAppDelegate* me = weakSelf;
                if (!me || cancel->cancelled() || me->_videoPath != path) return;
                if (!embedded) {
                    embedded = [NSMutableArray array];
                    for (NSDictionary<NSString*, id>* info in tracks) {
                        MVistaSubtitleTrack* track = [[MVistaSubtitleTrack alloc] init];
                        track.title = [info[@"title"] length] ? info[@"title"] : nil;
                        track.language = info[@"language"];
                        track.cues = std::make_shared<std::vector<SubtitleCue>>();
                        [embedded addObject:track];
                    }
                    if (!embedded.count) return;
                    MVistaSubtitleTrack* preferred = embedded.firstObject;
                    for (NSUInteger t = 0; t < tracks.count; ++t)
                        if ([tracks[t][@"default"] boolValue]) { preferred = embedded[t]; break; }
                    // Like the AVFoundation path: embedded tracks come first and a sidecar file keeps priority.
                    const bool sidecar = me.selectedTrack.external;
                    me.subtitleTracks = [embedded arrayByAddingObjectsFromArray:me.subtitleTracks];
                    if (!sidecar) [me selectTrack:preferred];
                    else [me updateSubtitleControls];
                }
                for (NSUInteger t = 0; t < embedded.count && t < found.size(); ++t) {
                    if (found[t].empty()) continue;
                    auto merged = std::make_shared<std::vector<SubtitleCue>>(*embedded[t].cues);
                    merged->insert(merged->end(), found[t].begin(), found[t].end());
                    std::stable_sort(merged->begin(), merged->end(),
                                     [](const SubtitleCue& a, const SubtitleCue& b) { return a.start < b.start; });
                    embedded[t].cues = merged;
                    if (embedded[t] == me.selectedTrack && me->_subtitlesShown) me->_externalCues = merged;
                }
            });
        }];
    });
}

- (void)addExternalSubtitle:(const std::string&)file
{
    try {
        auto cues = std::make_shared<std::vector<SubtitleCue>>(loadSubtitleFile(file));
        MVistaSubtitleTrack* track = [[MVistaSubtitleTrack alloc] init];
        track.title = ns(fileName(file));
        track.external = YES;
        track.cues = cues;
        self.subtitleTracks = [self.subtitleTracks arrayByAddingObject:track];
        [self selectTrack:track];
    } catch (const std::exception& error) {
        [self setStatus:[@"Could not load subtitles: " stringByAppendingString:ns(error.what())]];
    }
}

- (void)selectTrack:(MVistaSubtitleTrack*)track
{
    self.selectedTrack = track;
    AVPlayerItem* item = self.player.currentItem;
    AVMediaSelectionGroup* group = [self.videoAsset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible];
    if (group && item) [item selectMediaOption:_subtitlesShown && track.option ? track.option : nil inMediaSelectionGroup:group];
    _externalCues = _subtitlesShown && !track.option ? track.cues : nullptr;
    if (!_externalCues) self.subtitleText.hidden = YES;
    [self updateSubtitleControls];
}

- (void)updateSubtitleControls
{
    const bool available = self.subtitleTracks.count > 0 && !_mediaFailed;
    const bool visible = available && _subtitlesShown;
    self.subtitlesButton.enabled = available;
    self.subtitleTracksButton.enabled = available;
    self.subtitlesButton.toolTip = !available ? @"No subtitles available" : visible ? @"Turn subtitles off" : @"Turn subtitles on";
    self.subtitlesButton.contentTintColor = visible ? accentTextColor() : NSColor.secondaryLabelColor;
    setSymbol(self.subtitlesButton, visible ? @"captions.bubble.fill" : @"captions.bubble", @"Subtitles");
    NSMenu* menu = [[NSMenu alloc] init];
    [menu addItemWithTitle:@"" action:nil keyEquivalent:@""].image =
        [NSImage imageWithSystemSymbolName:@"chevron.down" accessibilityDescription:@"Select subtitle track"];
    NSInteger index = 0;
    for (MVistaSubtitleTrack* track in self.subtitleTracks) {
        NSString* title = track.title.length ? track.title : [NSString stringWithFormat:@"Subtitle %ld", static_cast<long>(index + 1)];
        if (track.language.length) title = [title stringByAppendingFormat:@" (%@)", track.language];
        if (track.external) title = [title stringByAppendingString:@" [external]"];
        NSMenuItem* item = menuItem(menu, title, @selector(subtitleTrackChosen:));
        item.target = self;
        item.tag = index++;
        item.state = visible && track == self.selectedTrack ? NSControlStateValueOn : NSControlStateValueOff;
    }
    self.subtitleTracksButton.menu = menu;
}

- (void)subtitleTrackChosen:(NSMenuItem*)sender
{
    if (sender.tag < 0 || sender.tag >= static_cast<NSInteger>(self.subtitleTracks.count)) return;
    _subtitlesShown = true;
    [self selectTrack:self.subtitleTracks[static_cast<NSUInteger>(sender.tag)]];
}

- (void)toggleSubtitles:(id)sender
{
    (void)sender;
    _subtitlesShown = !_subtitlesShown;
    if (self.subtitleTracks.count) [self selectTrack:self.selectedTrack ?: self.subtitleTracks.firstObject];
    else [self updateSubtitleControls];
}

- (void)loadSubtitles:(id)sender
{
    (void)sender;
    if (![self videoLoaded]) {
        [self setStatus:@"Open a video before loading subtitles."];
        return;
    }
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    panel.title = @"Load subtitles";
    panel.allowedContentTypes = @[[UTType typeWithFilenameExtension:@"srt"] ?: UTTypeText, [UTType typeWithFilenameExtension:@"ass"] ?: UTTypeText];
    panel.directoryURL = [NSURL fileURLWithPath:ns(fs::path(*_currentPath).parent_path().string())];
    const auto video = *_currentPath;
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSModalResponseOK || !panel.URL || self->_currentPath != video || ![self videoLoaded]) return;
        self->_subtitlesShown = true;
        [self addExternalSubtitle:str(panel.URL.path)];
        [self setStatus:[@"Loading subtitles: " stringByAppendingString:panel.URL.lastPathComponent]];
    }];
}

#pragma mark - Playback

- (void)poll
{
    if (_closing) return;
    const auto now = std::chrono::steady_clock::now();
    const NSSize size = self.viewArea.bounds.size;
    if (!NSEqualSizes(size, _viewSize)) {
        _viewSize = size;
        _resizeDue = now + std::chrono::milliseconds(250);
    }
    // WVista resizeTimer: Fit previews are decoded again for the new view size.
    if (_resizeDue && now >= *_resizeDue) {
        _resizeDue.reset();
        if (_currentPath && _currentImage && _settings.sizing != ImageSizing::Actual && !_zoom && [self previewSize] != _loadedSize) {
            const auto path = *_currentPath;
            [self run:^{ [self openMedia:path paused:NO position:0]; }];
        }
    }
    if (_mediaFailed) return;
    if (_slideShow && now >= _slideDue) {
        _slideDue = now + std::chrono::seconds(3);
        [self run:^{ [self navigate:YES ended:YES]; }];
    }
    if (![self isVideo] || ![self hasVideoPlayer] || _videoPath != *_currentPath) return;
    if (self.ffPlayer) {
        [self describeFFmpegVideo];
    } else {
        AVPlayerItem* item = self.player.currentItem;
        if (item.status == AVPlayerItemStatusFailed) {
            [self videoFailed:_videoPath error:item.error];
            return;
        }
        if (item.status != AVPlayerItemStatusReadyToPlay) return;
    }
    [self ensureMetadata];
    self.viewMessage.hidden = YES;
    const bool paused = [self videoPaused];
    [self setPlaybackState:_videoEnded ? @"Finished" : paused ? @"Paused" : @"Playing"];
    [self setPlayIcon:!paused && !_videoEnded];
    const double duration = [self videoDuration];
    const double position = [self videoTime];
    if (!_seeking) {
        self.position.maxValue = std::max(duration, 0.1);
        self.position.doubleValue = std::clamp(position, 0.0, std::max(duration, 0.1));
    }
    self.position.enabled = duration > 0;
    self.clock.stringValue = [NSString stringWithFormat:@"%@ / %@", ns(timeText(_seeking ? self.position.doubleValue : position)),
                              ns(timeText(duration))];
    [self setInfoLines:ns(_videoInfo.format) color:[ns(_videoInfo.color) stringByAppendingString:@" -> SDR sRGB"]
                 audio:ns(_videoInfo.audio)];
    if (_externalCues) {
        NSString* text = ns(subtitleAt(*_externalCues, position));
        self.subtitleText.stringValue = text;
        self.subtitleText.hidden = text.length == 0;
    }
    if (_videoEnded && !_eofHandled) {
        _eofHandled = true;
        [self run:^{ [self navigate:YES ended:YES]; }];
    }
}

- (void)navigate:(BOOL)next ended:(BOOL)ended
{
    if (!_folder || _closing) return;
    if (_currentPath && fs::path(*_currentPath).parent_path().string() != _folder->path) {
        // Kept on screen after going up: navigate the file's own folder, which the list returns to.
        [self browse:fs::path(*_currentPath).parent_path().string() kind:_folder->kind autoSelect:NO
                then:^{ [self navigate:next ended:ended]; } fromChild:*_currentPath];
        return;
    }
    const auto current = _currentPath.value_or("");
    const auto target = next ? _order.next(_folder->files, current, _settings.mode, ended)
                             : _order.previous(_folder->files, current, _settings.mode);
    if (!target) {
        _slideShow = false;
        [self setPlaybackState:_currentImage ? @"Image" : @"Finished"];
        [self setPlayIcon:false];
        [self setStatus:@"End of folder."];
        return;
    }
    [self openMedia:*target paused:NO position:0];
}

- (void)previous:(id)sender { (void)sender; _slideShow = false; [self run:^{ [self navigate:NO ended:NO]; }]; }
- (void)next:(id)sender { (void)sender; _slideShow = false; [self run:^{ [self navigate:YES ended:NO]; }]; }

- (void)seekTo:(double)seconds
{
    if (![self videoLoaded]) return;
    _eofHandled = false;
    _videoEnded = false;
    double duration = [self videoDuration];
    if (duration <= 0) duration = seconds;
    const double target = std::clamp(seconds, 0.0, std::max(0.0, duration));
    if (self.ffPlayer) self.ffPlayer.currentTime = target;
    else [self.player seekToTime:CMTimeMakeWithSeconds(target, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
}

- (void)seekBy:(double)seconds
{
    if (![self videoLoaded]) return;
    [self seekTo:[self videoTime] + seconds];
}

- (void)playPause:(id)sender
{
    (void)sender;
    if (!_currentPath) return;
    if ([self isImage]) {
        _slideShow = !_slideShow;
        _slideDue = std::chrono::steady_clock::now() + std::chrono::seconds(3);
        [self setPlaybackState:_slideShow ? @"Slideshow" : @"Image"];
        [self setPlayIcon:_slideShow];
    } else if ([self videoLoaded]) {
        if (_videoEnded) {
            [self seekTo:0];
            [self videoPlay];
        } else if ([self videoPaused]) {
            [self videoPlay];
        } else {
            [self videoPause];
        }
    } else if (![self hasVideoPlayer] || _mediaFailed) {
        [self openMedia:*_currentPath paused:NO position:0];
    }
}

- (void)stop:(id)sender
{
    (void)sender;
    _seeking = false;
    _slideShow = false;
    _mediaCancel->cancel();
    if ([self hasVideoPlayer]) {
        [self videoPause];
        [self seekTo:0];
    }
    const bool video = [self isVideo];
    [self stopVideo];
    if (!_currentImage) {
        self.videoView.hidden = YES;
        [self setMessage:@"Stopped"];
    }
    [self setPlaybackState:_currentImage ? @"Image" : @"Stopped"];
    [self setPlayIcon:false];
    self.position.enabled = NO;
    self.position.doubleValue = 0;
    if (!_currentImage) self.clock.stringValue = @"0:00 / 0:00";
    // A stopped video is reopened by Play.
    if (video) _mediaFailed = false;
}

- (void)stepFrame:(bool)backwards
{
    if (![self videoLoaded]) return;
    _videoEnded = false;
    _eofHandled = false;
    if (self.ffPlayer) {
        [self.ffPlayer stepFrame:backwards];
        return;
    }
    [self.player pause];
    [self.player.currentItem stepByCount:backwards ? -1 : 1];
}

- (void)moveVideo:(bool)backwards
{
    if ([self videoLoaded] && [self videoPaused]) [self stepFrame:backwards];
    else [self seekBy:backwards ? -5 : 5];
}

- (void)rewind:(id)sender { (void)sender; [self seekBy:-5]; }
- (void)fastForward:(id)sender { (void)sender; [self seekBy:5]; }
- (void)frameNext:(id)sender { (void)sender; [self stepFrame:false]; }
- (void)framePrevious:(id)sender { (void)sender; [self stepFrame:true]; }

- (void)positionChanged:(id)sender
{
    (void)sender;
    NSEvent* event = NSApp.currentEvent;
    const bool dragging = event.type == NSEventTypeLeftMouseDragged || event.type == NSEventTypeLeftMouseDown;
    _seeking = true;
    if (![self videoLoaded]) return;
    self.clock.stringValue = [NSString stringWithFormat:@"%@ / %@", ns(timeText(self.position.doubleValue)),
                              ns(timeText([self videoDuration]))];
    if (dragging) {
        if (self.ffPlayer) self.ffPlayer.currentTime = self.position.doubleValue;
        else [self.player seekToTime:CMTimeMakeWithSeconds(self.position.doubleValue, 600)];
        return;
    }
    // Mouse up or a keyboard change: exact seek, then focus returns to Play (WVista FinishSeek).
    _seeking = false;
    [self seekTo:self.position.doubleValue];
    if (event.type == NSEventTypeLeftMouseUp) [self.window makeFirstResponder:self.playButton];
}

// Choosing a mode drops the zoom and reloads the image at the size the mode needs.
- (void)setSizing:(ImageSizing)sizing
{
    _settings.sizing = sizing;
    _zoom.reset();
    if (![self isImage]) {
        [self updateImageButtons];
        return;
    }
    [self openMedia:*_currentPath paused:NO position:0];
}

- (void)autoSize:(id)sender { (void)sender; [self setSizing:ImageSizing::Auto]; }
- (void)fit:(id)sender { (void)sender; [self setSizing:ImageSizing::Fit]; }
- (void)actualSize:(id)sender { (void)sender; [self setSizing:ImageSizing::Actual]; }
- (void)zoomIn:(id)sender { (void)sender; [self zoomImageBy:1.25 at:NSMakePoint(NAN, NAN) snap:YES]; }
- (void)zoomOut:(id)sender { (void)sender; [self zoomImageBy:1 / 1.25 at:NSMakePoint(NAN, NAN) snap:YES]; }

- (void)refresh:(id)sender
{
    (void)sender;
    if (!_folder) return;
    const auto current = _currentPath;
    const auto kind = _folder->kind;
    const auto folder = _folder->path;
    const bool video = [self isVideo];
    double position = 0;
    if (video && [self videoLoaded] && !_videoEnded) position = [self videoTime];
    _images.clear();
    if (!current) {
        [self browse:folder kind:kind autoSelect:YES then:nil fromChild:std::nullopt];
        return;
    }
    [self browse:folder kind:kind autoSelect:NO then:^{
        std::error_code error;
        if (fs::exists(*current, error)) [self openMedia:*current paused:video position:std::isfinite(position) ? position : 0];
        else [self resumeFolder];
    } fromChild:std::nullopt];
}

#pragma mark - Window placement and fullscreen

- (void)rememberPlacement
{
    if (!self.window) return;
    WindowPlacement placement;
    const bool maximized = _fullscreen ? self.window.zoomed : self.window.isZoomed;
    NSRect frame = self.window.frame;
    NSScreen* screen = NSScreen.screens.firstObject;
    if (!_fullscreen) {
        placement.width = frame.size.width;
        placement.height = frame.size.height;
        placement.left = frame.origin.x - screen.frame.origin.x;
        placement.top = NSMaxY(screen.frame) - NSMaxY(frame);
    } else if (const auto& stored = _windowKind == MediaKind::Image ? _settings.imageWindow : _settings.videoWindow) {
        placement = *stored;
    }
    placement.maximized = maximized;
    (_windowKind == MediaKind::Image ? _settings.imageWindow : _settings.videoWindow) = placement;
    _changedWindows.insert(_windowKind);
}

- (void)restorePlacement
{
    if (_fullscreen) return;
    const auto& stored = _windowKind == MediaKind::Image ? _settings.imageWindow : _settings.videoWindow;
    const WindowPlacement placement = stored && stored->valid() ? *stored : WindowPlacement{};
    NSScreen* screen = NSScreen.screens.firstObject;
    const NSRect visible = (self.window.screen ?: screen).visibleFrame;
    if (placement.maximized) {
        [self.window setFrame:visible display:YES];
        return;
    }
    NSRect frame = NSMakeRect(screen.frame.origin.x + placement.left, NSMaxY(screen.frame) - placement.top - placement.height,
                              std::min<CGFloat>(placement.width, visible.size.width), std::min<CGFloat>(placement.height, visible.size.height));
    // Off-screen placements (a disconnected display) are centered on the main screen instead.
    bool onScreen = false;
    for (NSScreen* candidate in NSScreen.screens) onScreen = onScreen || NSIntersectsRect(NSInsetRect(frame, 40, 40), candidate.visibleFrame);
    if (!onScreen) frame.origin = NSMakePoint(NSMidX(visible) - frame.size.width / 2, NSMidY(visible) - frame.size.height / 2);
    [self.window setFrame:frame display:YES];
}

- (void)toggleFullscreen:(id)sender
{
    (void)sender;
    [self.window toggleFullScreen:nil];
}

- (void)windowWillEnterFullScreen:(NSNotification*)notification
{
    (void)notification;
    [self rememberPlacement];
    _settings.sidebarWidth = self.sidebar.frame.size.width;
    _fullscreen = true;
    self.sidebar.hidden = YES;
    self.statusBar.hidden = YES;
    [self.splitView adjustSubviews];
    // Controls become an overlay at the bottom of the view, shown and hidden by clicking the view.
    [self.mainColumn removeArrangedSubview:self.controls];
    [self.controls removeFromSuperview];
    self.controls.material = NSVisualEffectMaterialHUDWindow;
    self.controls.blendingMode = NSVisualEffectBlendingModeWithinWindow;
    self.controls.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    [self.viewArea addSubview:self.controls];
    self.overlayConstraints = @[
        [self.controls.leadingAnchor constraintEqualToAnchor:self.viewArea.leadingAnchor],
        [self.controls.trailingAnchor constraintEqualToAnchor:self.viewArea.trailingAnchor],
        [self.controls.bottomAnchor constraintEqualToAnchor:self.viewArea.bottomAnchor],
    ];
    [NSLayoutConstraint activateConstraints:self.overlayConstraints];
    self.controls.hidden = YES;
    [self.window makeFirstResponder:self.viewArea];
}

- (void)windowDidExitFullScreen:(NSNotification*)notification
{
    (void)notification;
    _fullscreen = false;
    [NSLayoutConstraint deactivateConstraints:self.overlayConstraints];
    [self.controls removeFromSuperview];
    self.controls.material = NSVisualEffectMaterialContentBackground;
    self.controls.appearance = nil;
    self.controls.hidden = NO;
    [self.mainColumn addArrangedSubview:self.controls];
    [self.controls.widthAnchor constraintEqualToAnchor:self.mainColumn.widthAnchor].active = YES;
    self.sidebar.hidden = NO;
    self.statusBar.hidden = NO;
    [self.splitView adjustSubviews];
    [self.splitView setPosition:std::clamp(_settings.sidebarWidth, 170.0, 480.0) ofDividerAtIndex:0];
    [self.window makeFirstResponder:self.playButton];
}

- (void)windowDidResize:(NSNotification*)notification
{
    (void)notification;
    [self updateTransportLayout];
    if (!_fullscreen && !self.window.inLiveResize) [self rememberPlacementQuietly];
}

- (void)windowDidMove:(NSNotification*)notification
{
    (void)notification;
    if (!_fullscreen) [self rememberPlacementQuietly];
}

- (void)rememberPlacementQuietly
{
    if (_ready) [self rememberPlacement];
}

// A click on a video toggles pause. A double-click delivers clicks 1 and 2,
// so it also toggles pause twice and switches fullscreen without changing
// the playback state. In fullscreen the controls show while paused.
- (void)viewAreaClicked:(NSInteger)clicks
{
    if ([self isVideo] && (clicks == 1 || clicks == 2)) {
        const bool pausing = [self videoLoaded] && ![self videoPaused] && !_videoEnded;
        [self playPause:nil];
        if (_fullscreen) self.controls.hidden = !pausing;
    }
    if (clicks == 2) {
        [self toggleFullscreen:nil];
    } else if (clicks == 1 && _fullscreen && ![self isVideo]) {
        self.controls.hidden = !self.controls.hidden;
    }
}

- (void)viewAreaRightClicked
{
    if ([self isVideo]) [self playPause:nil];
}

- (void)openDroppedPath:(NSString*)path { [self openPath:str(path)]; }

#pragma mark - Keys

- (BOOL)handleKey:(NSEvent*)event
{
    if (event.window != self.window) return NO;
    const NSEventModifierFlags modifiers = event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                                                                  NSEventModifierFlagControl | NSEventModifierFlagShift);
    NSString* characters = event.charactersIgnoringModifiers;
    const unichar key = characters.length ? [characters characterAtIndex:0] : 0;
    if (key == 27 && _fullscreen) {
        [self.window toggleFullScreen:nil];
        return YES;
    }
    NSResponder* responder = self.window.firstResponder;
    // Text editing (the metadata field editor) keeps its keys.
    if ([responder isKindOfClass:NSTextView.class]) return NO;
    if (modifiers == NSEventModifierFlagCommand && (key == NSRightArrowFunctionKey || key == NSLeftArrowFunctionKey)) {
        key == NSRightArrowFunctionKey ? [self next:nil] : [self previous:nil];
        return YES;
    }
    // Control-arrows move a large image like W/A/S/D, as in WVista and XVista. macOS normally keeps Control-arrows
    // for Mission Control, so Option-arrows do the same.
    const bool arrow = key == NSLeftArrowFunctionKey || key == NSRightArrowFunctionKey || key == NSUpArrowFunctionKey ||
                       key == NSDownArrowFunctionKey;
    if (arrow && [self isImage] && (modifiers == NSEventModifierFlagControl || modifiers == NSEventModifierFlagOption) &&
        ![responder isKindOfClass:NSSlider.class]) {
        if ([self imagePannable])
            [self panImageX:key == NSLeftArrowFunctionKey ? -1 : key == NSRightArrowFunctionKey ? 1 : 0
                          y:key == NSUpArrowFunctionKey ? -1 : key == NSDownArrowFunctionKey ? 1 : 0];
        return YES;
    }
    // Ctrl + Return / 0 / + / - like WVista and XVista, and \u2318+ typed with Shift; \u23180, \u2318= and \u2318- are menu shortcuts.
    const NSEventModifierFlags unshifted = modifiers & ~NSEventModifierFlagShift;
    if ([self isImage] && (unshifted == NSEventModifierFlagControl || (unshifted == NSEventModifierFlagCommand && key == '+'))) {
        switch (key) {
        case '0': case '\r': case 3: [self autoSize:nil]; return YES;
        case '+': case '=': [self zoomIn:nil]; return YES;
        case '-': [self zoomOut:nil]; return YES;
        default: break;
        }
    }
    if (modifiers != 0) return NO;
    // Sliders keep their arrows; the list keeps Up/Down.
    const bool slider = [responder isKindOfClass:NSSlider.class];
    if (key == NSRightArrowFunctionKey || key == NSLeftArrowFunctionKey) {
        if (slider) return NO;
        const bool backwards = key == NSLeftArrowFunctionKey;
        if ([self isVideo]) [self moveVideo:backwards];
        else backwards ? [self previous:nil] : [self next:nil];
        return YES;
    }
    if ((key == '\r' || key == 3) && responder == self.entries) {
        [self entryActivated:nil];
        return YES;
    }
    if ([responder isKindOfClass:NSButton.class] || [responder isKindOfClass:NSPopUpButton.class] ||
        [responder isKindOfClass:NSSegmentedControl.class]) {
        if (key == ' ' && responder != self.playButton) return NO;
    }
    if ((key == 'w' || key == 'a' || key == 's' || key == 'd') && [self imagePannable]) {
        [self panImageX:key == 'a' ? -1 : key == 'd' ? 1 : 0 y:key == 'w' ? -1 : key == 's' ? 1 : 0];
        return YES;
    }
    switch (key) {
    case ' ': [self playPause:nil]; return YES;
    case 'i': case 'I': [self toggleInfo:nil]; return YES;
    case '0': [self fit:nil]; return YES;
    case '1': [self actualSize:nil]; return YES;
    case '.': [self stepFrame:false]; return YES;
    case ',': [self stepFrame:true]; return YES;
    default: return NO;
    }
}

#pragma mark - Commands

- (void)openFileDialog:(id)sender
{
    (void)sender;
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    const Product& product = Product::current();
    panel.title = product.bothKinds() ? @"Open file" : product.images ? @"Open image" : @"Open video";
    NSMutableArray<UTType*>* types = [NSMutableArray array];
    for (const auto& extension : product.extensions())
        if (UTType* type = [UTType typeWithFilenameExtension:ns(extension.substr(extension[0] == '.' ? 1 : 0))]) [types addObject:type];
    panel.allowedContentTypes = types;
    if (_folder) panel.directoryURL = [NSURL fileURLWithPath:ns(_folder->path)];
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response == NSModalResponseOK && panel.URL) [self openPath:str(panel.URL.path)];
    }];
}

- (void)openFolderDialog:(id)sender
{
    (void)sender;
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    panel.title = @"Open folder";
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    if (_folder) panel.directoryURL = [NSURL fileURLWithPath:ns(_folder->path)];
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response == NSModalResponseOK && panel.URL)
            [self browse:str(panel.URL.path) kind:self->_settings.kind autoSelect:YES then:nil fromChild:std::nullopt];
    }];
}

// Another process of this product sharing its settings directory, like WVista's New window.
- (void)newWindow:(id)sender
{
    (void)sender;
    [self saveSettings];
    NSWorkspaceOpenConfiguration* configuration = [NSWorkspaceOpenConfiguration configuration];
    configuration.createsNewApplicationInstance = YES;
    configuration.arguments = @[@"--settings-dir", ns(_store->directory().string())];
    [NSWorkspace.sharedWorkspace openApplicationAtURL:NSBundle.mainBundle.bundleURL configuration:configuration
                                    completionHandler:^(NSRunningApplication*, NSError* error) {
        if (error) dispatch_async(dispatch_get_main_queue(), ^{ [self setStatus:error.localizedDescription]; });
    }];
}

- (void)showInFinder:(id)sender
{
    (void)sender;
    std::optional<std::string> path = _currentPath;
    const NSInteger row = self.entries.clickedRow >= 0 ? self.entries.clickedRow : -1;
    if (row >= 0 && _folder && row < static_cast<NSInteger>(_folder->entries.size())) path = _folder->entries[static_cast<std::size_t>(row)].path;
    if (!path && _folder) path = _folder->path;
    if (path) [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:ns(*path)]]];
}

- (void)registerAssociations:(id)sender
{
    (void)sender;
    const OSStatus status = LSRegisterURL((__bridge CFURLRef)NSBundle.mainBundle.bundleURL, true);
    const Product& product = Product::current();
    NSString* name = ns(product.name);
    NSString* kinds = product.bothKinds() ? @"Images and videos" : product.images ? @"Images" : @"Videos";
    NSAlert* alert = [[NSAlert alloc] init];
    alert.messageText = status == noErr ? [name stringByAppendingString:@" is registered for Open With"]
                                        : [@"Could not register " stringByAppendingString:name];
    alert.informativeText = status == noErr
        ? [NSString stringWithFormat:@"%@ list %@ in Finder's Open With menu. Default apps are not changed; choose Get Info > Open with > "
                                      "Change All in Finder to make %@ the default.", kinds, name, name]
        : [NSString stringWithFormat:@"Launch Services returned error %d.", static_cast<int>(status)];
    [alert beginSheetModalForWindow:self.window completionHandler:nil];
}

- (void)applyTheme
{
    currentAccent = static_cast<int>(_settings.accent);
    NSApp.appearance = _settings.theme == AppTheme::Light ? [NSAppearance appearanceNamed:NSAppearanceNameAqua]
                     : _settings.theme == AppTheme::Dark ? [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua] : nil;
    for (NSView* view in [self.transportButtons.arrangedSubviews arrayByAddingObjectsFromArray:self.playbackOptions.arrangedSubviews])
        if ([view isKindOfClass:NSButton.class] && ![view isKindOfClass:NSPopUpButton.class] && view != self.subtitlesButton)
        {
            NSButton* button = static_cast<NSButton*>(view);
            button.contentTintColor = accentTextColor();
            button.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPaletteColors:@[accentTextColor()]];
        }
    for (NSSegmentedControl* control in @[self.tabs, self.kindSwitch]) control.selectedSegmentBezelColor = accentColor();
    [self.entries reloadData];
    if (_currentPath) [self selectEntry:*_currentPath];
    [self updateSubtitleControls];
    self.position.needsDisplay = YES;
    self.volume.needsDisplay = YES;
}

- (void)setTheme:(NSMenuItem*)sender
{
    _settings.theme = static_cast<AppTheme>(std::clamp<NSInteger>(sender.tag, 0, 2));
    [self applyTheme];
}

- (void)setAccent:(NSMenuItem*)sender
{
    _settings.accent = static_cast<AccentScheme>(std::clamp<NSInteger>(sender.tag, 0, 4));
    [self applyTheme];
}

- (void)toggleHardwareDecoding:(id)sender
{
    (void)sender;
    _settings.hardwareDecoding = !_settings.hardwareDecoding;
    [self setStatus:@"AVFoundation chooses VideoToolbox hardware decoding automatically; the setting applies to the next video."];
}

// Options > Detect Supported Formats: detects again, saves and applies the lists, then shows them.
- (void)detectSupportedFormats:(id)sender
{
    (void)sender;
    const Product& product = Product::current();
    _settings.formatCapabilities = detectFormats(MVISTA_VERSION, product.images, product.videos);
    applyFormats(*_settings.formatCapabilities);
    [self saveSettings];
    if (_folder) [self refresh:nil];
    NSMutableArray<NSString*>* lines = [NSMutableArray array];
    for (const auto kind : {MediaKind::Image, MediaKind::Video}) {
        if (!product.supports(kind)) continue;
        const auto extensions = acceptedExtensions(kind);
        std::string list;
        for (const auto& extension : extensions) list += (list.empty() ? "" : " ") + extension;
        [lines addObject:[NSString stringWithFormat:@"%@ (%lu): %@", kind == MediaKind::Image ? @"Images" : @"Videos",
                                                    static_cast<unsigned long>(extensions.size()), ns(list)]];
    }
    NSAlert* alert = [[NSAlert alloc] init];
    alert.messageText = @"Supported formats detected";
    alert.informativeText = [lines componentsJoinedByString:@"\n\n"];
    [alert beginSheetModalForWindow:self.window completionHandler:nil];
}

/*****************************************************************************
 * helpMarkup
 *
 * WVista's Help Topics, one page per product: MacIPV leaves out video,
 * MacVMP leaves out image sizing and zoom. Keys, menus and folders are the
 * Mac's.
 *
 *****************************************************************************/
- (NSString*)helpMarkup
{
    const Product& product = Product::current();
    const bool images = product.images, videos = product.videos;
    NSString* name = ns(product.name);
    NSString* kinds = images && videos ? @"pictures and videos" : images ? @"pictures" : @"videos";
    NSMutableString* text = [NSMutableString stringWithFormat:
        @"# %@ Help\n%@ shows the %@ of a folder one at a time. Pick a file on the left, or step through the "
        @"folder with the arrow keys.\n", name, name, kinds];
    [text appendFormat:
        @"## Folders and tabs\n"
        @"- The list on the left shows the current folder's subfolders and %@, sorted by name as the Finder "
        @"does. Double-click a folder, or select it and press Return, to open it; **..** goes up.\n", kinds];
    if (images && videos)
        [text appendString:@"- The **Images / Videos** switch chooses what is shown. Each has its own three folder tabs "
                           @"below the list, starting in Pictures and Movies.\n"];
    else
        [text appendFormat:@"- The three folder tabs below the list each keep their own folder, starting in %@.\n",
                           images ? @"Pictures" : @"Movies"];
    [text appendFormat:
        @"- Each folder remembers its selected file (the last 200 folders)%@.\n"
        @"- Open a file or folder with **File ▸ Open file** or **Open folder**, or drag it from the Finder onto "
        @"the window. **File ▸ Show in Finder** shows the current file.\n"
        @"The chevron at the top right folds the file information; expand **EXIF / media metadata** there for "
        @"the full details.\n",
        videos ? @", and videos remember where they were paused" : @""];
    if (images)
        [text appendString:
            @"## Picture size and zoom\n"
            @"The three buttons beside the zoom percentage choose how a picture fits; the pressed one is in use:\n"
            @"Auto\tActual size when the picture fits, otherwise fit it to the window (the default)\n"
            @"1:1\tOne picture pixel on one screen pixel\n"
            @"Fit\tScale the whole picture to the window, small pictures too\n"
            @"Pinch on the trackpad, or hold ⌘ or Control and scroll, to zoom around the pointer, from a quarter "
            @"of the fitted size up to 3200%. While zoomed, no button is pressed; click one to go back.\n"
            @"When a picture is larger than the window, drag it, scroll it with two fingers or the mouse wheel "
            @"(Shift and the wheel scrolls sideways), or use W, A, S, D or Option-arrow keys.\n"
            @"**Space** starts and stops a slideshow, three seconds a picture.\n"];
    if (videos)
        [text appendString:
            @"## Playing videos\n"
            @"The controls have previous and next file, five seconds back or forward, stop, play and pause, the "
            @"position bar, subtitles, fullscreen, mute and volume (up to 125%), and the playing order. Click a "
            @"video to pause or resume it, double-click for fullscreen.\n"
            @"- ← and → seek five seconds while playing, and step one frame while paused.\n"
            @"- Subtitles with the video's name (.srt or .ass) load by themselves. **Playback ▸ Load subtitles** "
            @"picks another file, and the subtitles button and its arrow turn subtitles on and off and choose a "
            @"track.\n"
            @"- Videos use the Mac's hardware decoder where it has one; the bundled FFmpeg plays MKV, WebM, AVI, "
            @"WMV and the other formats macOS cannot.\n"];
    [text appendFormat:
        @"## Playing order\n"
        @"The mode button decides what follows the current %@:\n"
        @"One file only\tStop after this file\n"
        @"In order\tThe next file; stop at the end of the folder\n"
        @"List loop\tThe next file; start again at the end\n"
        @"Shuffle\tEvery file once per cycle, then reshuffle\n"
        @"Random\tA fresh random choice each time\n"
        @"One file loop\tRepeat this file\n", videos ? @"video" : @"picture"];
    [text appendFormat:
        @"## Shortcut keys\n### Files and window\n"
        @"⌘O\tOpen a file\n"
        @"⇧⌘O\tOpen a folder\n"
        @"⌘N\tAnother window\n"
        @"⌘W\tClose the window\n"
        @"Return\tOpen the selected folder\n"
        @"F5\tRefresh the folder\n"
        @"I\tFold or unfold the file information\n"
        @"F11 or double-click\tFullscreen\n"
        @"Esc\tLeave fullscreen\n"
        @"⌘?\tThis page\n"
        @"⌘Q\tQuit %@\n", name];
    if (images)
        [text appendString:
            @"### Pictures\n"
            @"← / →\tPrevious or next picture\n"
            @"⌘← / ⌘→\tPrevious or next file\n"
            @"Space\tStart or stop the slideshow\n"
            @"⌘0 or Control-Return\tAuto size\n"
            @"0\tFit\n"
            @"1\tActual size (1:1)\n"
            @"⌘= / ⌘−\tZoom in or out\n"
            @"Pinch, or ⌘ + scroll\tZoom around the pointer\n"
            @"W A S D or Option-arrows\tMove a large picture (Control-arrows too, if Mission Control does not use them)\n"];
    if (videos)
        [text appendString:
            @"### Videos\n"
            @"Space\tPlay or pause\n"
            @"← / →\tSeek five seconds, or one frame while paused\n"
            @"⌘← / ⌘→\tPrevious or next video\n"
            @". / ,\tNext or previous frame\n"
            @"Right-click\tPause or resume\n"];
    [text appendFormat:
        @"> On a Mac laptop keyboard, hold fn for F5 and F11, or turn on “Use F1, F2, etc. keys as standard "
        @"function keys” in System Settings ▸ Keyboard; F11 otherwise shows the desktop. Letter keys work while "
        @"the picture or video has the focus.\n"
        @"## Settings and file types\n"
        @"Settings, folder tabs and remembered files are saved in %@/settings.json. **File ▸ Register Open With "
        @"associations** adds %@ to the Finder's **Open With** menu without changing your default apps. "
        @"**Options ▸ Appearance** chooses Follow system, Light or Dark, and the accent colour, and **Options ▸ "
        @"Detect Supported Formats** checks again what this Mac can open.\n",
        [ns(_store->directory().string()) stringByAbbreviatingWithTildeInPath], name];
    return text;
}

// The help page follows the appearance, with the accent for its headings.
- (void)showHelp:(id)sender
{
    (void)sender;
    wavedsp::HelpTheme theme;
    theme.title = accentTextColor();
    theme.heading = accentTextColor();
    wavedsp::ShowHelp(self.window, [ns(Product::current().name) stringByAppendingString:@" Help"], [self helpMarkup], theme);
}

- (void)about:(id)sender
{
    (void)sender;
    const Product& product = Product::current();
    [NSApp orderFrontStandardAboutPanelWithOptions:@{
        NSAboutPanelOptionApplicationName: ns(product.name),
        NSAboutPanelOptionApplicationVersion: @MVISTA_VERSION,
        NSAboutPanelOptionVersion: ns(product.description),
        NSAboutPanelOptionCredits:
            [[NSAttributedString alloc] initWithString:
                [NSString stringWithFormat:@"%@\n\nSettings: %@", aboutDetails(), ns(_store->directory().string())]]
    }];
}

#pragma mark - Close

- (void)saveSettings
{
    [self rememberCurrent];
    _settings.lastFile = _currentPath;
    if (_folder) _settings.lastFolder = _folder->path;
    if (!_fullscreen && !self.sidebar.hidden) _settings.sidebarWidth = std::clamp<double>(self.sidebar.frame.size.width, 170, 480);
    _settings.position = 0;
    if ([self isVideo] && [self videoLoaded] && !_videoEnded) {
        _settings.position = [self videoTime];
    }
    [self rememberPlacement];
    try {
        _store->save(_settings, &_changedWindows);
    } catch (const std::exception& error) {
        std::cerr << "mvista: could not save settings: " << error.what() << '\n';
    }
}

- (void)saveAndClose
{
    if (_closing) return;
    [self saveSettings];
    _closing = true;
    [self.timer invalidate];
    for (const auto& cancel : {_folderCancel, _mediaCancel, _prefetchCancel, _metadataCancel}) cancel->cancel();
    [self stopVideo];
    _images.clear();
}

- (BOOL)windowShouldClose:(NSWindow*)sender
{
    (void)sender;
    [self saveAndClose];
    return YES;
}

#pragma mark - Self test

// --self-test: opens generated images in a temporary folder, checks navigation and settings, then exits with 0 or 1.
- (void)runSelfTest
{
    const auto folder = fs::temp_directory_path() / ("mvista-ui-" + std::to_string(getpid()));
    std::error_code error;
    fs::remove_all(folder, error);
    fs::create_directories(folder / "sub");
    for (int i = 1; i <= 3; ++i) {
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef context = CGBitmapContextCreate(nullptr, 64 * i, 48, 8, 0, space, kCGImageAlphaPremultipliedLast);
        CGContextSetRGBFillColor(context, i == 1, i == 2, i == 3, 1);
        CGContextFillRect(context, CGRectMake(0, 0, 64 * i, 48));
        CGImageRef image = CGBitmapContextCreateImage(context);
        NSURL* url = [NSURL fileURLWithPath:ns((folder / ("image " + std::to_string(i * 5) + ".png")).string())];
        CGImageDestinationRef destination = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, nullptr);
        CGImageDestinationAddImage(destination, image, nullptr);
        CGImageDestinationFinalize(destination);
        CFRelease(destination);
        CGImageRelease(image);
        CGContextRelease(context);
        CGColorSpaceRelease(space);
    }
    __block int step = 0;
    __block int failures = 0;
    __block int waited = 0;
    __weak MVistaAppDelegate* weakSelf = self;
    void (^check)(bool, const char*) = ^(bool condition, const char* what) {
        if (!condition) {
            std::cerr << "mvista self-test failed: " << what << " (status: " << str(weakSelf.statusLabel.stringValue)
                      << ", view: " << str(weakSelf.viewMessage.stringValue) << ", clock: " << str(weakSelf.clock.stringValue) << ", row: " << weakSelf.entries.selectedRow << ")\n";
            ++failures;
        } else {
            std::cout << "ok: " << what << '\n';
        }
    };
    const auto first = (folder / "image 5.png").string();
    const auto second = (folder / "image 10.png").string();
    {
        NSMenuItem* helpItem = NSApp.helpMenu.itemArray.firstObject;
        [NSApp sendAction:helpItem.action to:self from:helpItem];
        NSWindow* help = wavedsp::OpenHelpWindow();
        NSString* page = ((NSTextView*)help.firstResponder).string;
        const Product& product = Product::current();
        check(help.visible && [helpItem.keyEquivalent isEqualToString:@"?"] &&
              [page hasPrefix:[ns(product.name) stringByAppendingString:@" Help"]], "help menu opens the product's help");
        check([page containsString:@"Picture size and zoom"] == product.images &&
              [page containsString:@"Playing videos"] == product.videos && ![page containsString:@"Ctrl"] &&
              [page containsString:ns(_store->directory().filename().string())], "help describes this product on the Mac");
        [help close];
    }
    if (!Product::current().images) {
        [self runRefusalSelfTest:folder.string() image:first];
        return;
    }
    [self openPath:first];
    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer* timer) {
        MVistaAppDelegate* me = weakSelf;
        if (!me) return;
        const bool imageShown = me->_currentImage && me->_currentPath && me->_currentImage->path == *me->_currentPath;
        if (!imageShown && ++waited < 100) return;
        waited = 0;
        if (step == 0) {
            check(me->_folder && me->_folder->files.size() == 3, "folder lists three images");
            check(me->_folder && me->_folder->entries.size() == 5 && me->_folder->entries[0].parent, "parent and subfolder entries");
            check(imageShown && me->_currentPath == first, "first image opened");
            check([me.clock.stringValue isEqualToString:@"1 / 3"], "image clock shows 1 / 3");
            check([me.window.title isEqualToString:ns(Product::current().title(first))], "window title");
            check(me.entries.selectedRow == 2, "list selects the open file");
            check(me->_currentImage && me->_currentImage->width == 64, "decoded size");
            [me next:nil];
        } else if (step == 1) {
            check(me->_currentPath == second, "next opens the naturally ordered second image");
            check([me.clock.stringValue isEqualToString:@"2 / 3"], "clock follows navigation");
            [me actualSize:nil];
        } else if (step == 2) {
            check(me->_settings.sizing == ImageSizing::Actual && me.imageView.frame.size.width > 0 &&
                  me.actualSizeButton.state == NSControlStateValueOn && me.autoSizeButton.state == NSControlStateValueOff, "1:1 sizing");
            const double before = [me displayScale];
            [me zoomIn:nil];
            check(me->_zoom && *me->_zoom > before && me.actualSizeButton.state == NSControlStateValueOff &&
                  [me.zoomLabel.stringValue isEqualToString:[NSString stringWithFormat:@"%ld %%", std::lround(*me->_zoom * 100)]],
                  "zooming releases the sizing buttons and shows the zoom");
            [me fit:nil];
            me->_settings.volume = 42;
            [me saveSettings];
        } else {
            check(me->_settings.sizing == ImageSizing::Fit && !me->_zoom && me.fitButton.state == NSControlStateValueOn,
                  "fit restores fit mode");
            const auto stored = me->_store->load();
            check(stored.sizing == ImageSizing::Fit, "settings save the image sizing");
            check(stored.lastFile == second, "settings remember the last file");
            check(stored.lastFolder == folder.string(), "settings remember the last folder");
            check(std::lround(stored.volume) == 42, "settings save the volume");
            if (!Product::current().videos) {
                // Refused by extension before any decoding, so an empty file is enough.
                const auto clip = (folder / "clip.mkv").string();
                std::ofstream(clip).close();
                [me openPath:clip];
                check([me.statusLabel.stringValue isEqualToString:ns(Product::current().otherKindMessage)], "videos are refused");
                check(me->_currentPath == second, "a refused video leaves the image open");
            }
            [timer invalidate];
            std::error_code ignored;
            fs::remove_all(folder, ignored);
            [me finishSelfTest:failures];
            return;
        }
        ++step;
    }];
}

// MacVMP: an image is refused, and opened at launch its folder is still listed - for videos only.
- (void)runRefusalSelfTest:(const std::string&)requestedFolder image:(const std::string&)image
{
    // Blocks keep references to reference parameters rather than copies.
    const std::string folder = requestedFolder;
    __block int failures = 0;
    __block int ticks = 0;
    __weak MVistaAppDelegate* weakSelf = self;
    void (^check)(bool, const char*) = ^(bool condition, const char* what) {
        if (!condition) {
            std::cerr << "mvista self-test failed: " << what << " (status: " << str(weakSelf.statusLabel.stringValue) << ")\n";
            ++failures;
        } else {
            std::cout << "ok: " << what << '\n';
        }
    };
    [self openPath:image];
    check([self.statusLabel.stringValue isEqualToString:ns(Product::current().otherKindMessage)], "images are refused");
    check(!_currentPath, "a refused image is not opened");
    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer* timer) {
        MVistaAppDelegate* me = weakSelf;
        if (!me) return;
        if (!me->_folder && ++ticks < 100) return;
        [timer invalidate];
        check(me->_folder && me->_folder->path == folder, "the refused image's folder is listed");
        check(me->_folder && me->_folder->kind == MediaKind::Video && me->_folder->files.empty(), "the folder lists videos only");
        check(!me->_currentPath, "no file is opened");
        std::error_code ignored;
        fs::remove_all(folder, ignored);
        [me finishSelfTest:failures];
    }];
}

// The optional video self-tests named by the environment, then the result.
- (void)finishSelfTest:(int)failures
{
    if (Product::current().videos) {
        // MVISTA_TEST_UNSUPPORTED_VIDEO names a video no Mac decoder handles (such as 4:4:4 AV1) to check it is reported.
        if (const char* unsupported = getenv("MVISTA_TEST_UNSUPPORTED_VIDEO"); unsupported && *unsupported) {
            [self runUnsupportedVideoSelfTest:unsupported failures:failures];
            return;
        }
        // MVISTA_TEST_AV_VIDEO names a video AVFoundation plays (such as MP4) to check that its picture is drawn.
        if (const char* avVideo = getenv("MVISTA_TEST_AV_VIDEO"); avVideo && *avVideo) {
            [self runAVVideoSelfTest:avVideo failures:failures];
            return;
        }
        // MVISTA_TEST_VIDEO names a video AVFoundation cannot play (such as MKV) to exercise the FFmpeg path.
        const char* video = getenv("MVISTA_TEST_VIDEO");
        if (video && *video) {
            [self runVideoSelfTest:video failures:failures];
            return;
        }
    }
    std::cout << (failures ? "MVista UI self-test failed." : "MVista UI self-test passed.") << std::endl;
    _closing = true;
    exit(failures ? 1 : 0);
}

- (void)runAVVideoSelfTest:(const std::string&)requested failures:(int)previousFailures
{
    const std::string video = requested;
    __block int failures = previousFailures;
    __block int step = 0;
    __block int ticks = 0;
    __weak MVistaAppDelegate* weakSelf = self;
    void (^check)(bool, const char*) = ^(bool condition, const char* what) {
        if (!condition) {
            std::cerr << "mvista self-test failed: " << what << " (status: " << str(weakSelf.statusLabel.stringValue) << ")\n";
            ++failures;
        } else {
            std::cout << "ok: " << what << '\n';
        }
    };
    _settings.volume = 0;
    [self openPath:video];
    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer* timer) {
        MVistaAppDelegate* me = weakSelf;
        if (!me) return;
        ++ticks;
        AVPlayerLayer* layer = me.videoView.playerLayer;
        if (step == 0 || step == 2) {
            if (!(me.player && layer.readyForDisplay) && ticks < 100) return;
            check(me.player && !me.ffPlayer, "AVFoundation opens the video");
            // AVPlayerLayer draws into its own sublayer; removing it leaves audio playing over a black view.
            check(layer.readyForDisplay && layer.sublayers.count > 0, step == 0 ? "AVFoundation video is drawn" : "AVFoundation video is drawn after reopening");
            ticks = 0;
            if (step == 0) {
                // Reopening stops the first player; that must not remove the layer AVFoundation draws into.
                [me openMedia:video paused:NO position:0];
                step = 2;
                return;
            }
            [timer invalidate];
            const char* next = getenv("MVISTA_TEST_VIDEO");
            if (next && *next) {
                [me runVideoSelfTest:next failures:failures];
                return;
            }
            std::cout << (failures ? "MVista UI self-test failed." : "MVista UI self-test passed.") << std::endl;
            me->_closing = true;
            exit(failures ? 1 : 0);
        }
    }];
}

- (void)runUnsupportedVideoSelfTest:(const std::string&)video failures:(int)previousFailures
{
    __block int failures = previousFailures;
    __block int ticks = 0;
    __weak MVistaAppDelegate* weakSelf = self;
    _settings.volume = 0;
    [self openPath:video];
    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer* timer) {
        MVistaAppDelegate* me = weakSelf;
        if (!me) return;
        if (!me->_mediaFailed && ++ticks < 100) return;
        [timer invalidate];
        const bool reported = me->_mediaFailed && [me.statusLabel.stringValue containsString:@"not supported"];
        if (reported) {
            std::cout << "ok: unsupported video is reported\n";
        } else {
            std::cerr << "mvista self-test failed: unsupported video is reported (status: " << str(me.statusLabel.stringValue) << ")\n";
            ++failures;
        }
        std::cout << (failures ? "MVista UI self-test failed." : "MVista UI self-test passed.") << std::endl;
        me->_closing = true;
        exit(failures ? 1 : 0);
    }];
}

- (void)runVideoSelfTest:(const std::string&)video failures:(int)previousFailures
{
    __block int failures = previousFailures;
    __block int step = 0;
    __block int ticks = 0;
    __weak MVistaAppDelegate* weakSelf = self;
    void (^check)(bool, const char*) = ^(bool condition, const char* what) {
        if (!condition) {
            std::cerr << "mvista self-test failed: " << what << " (status: " << str(weakSelf.statusLabel.stringValue)
                      << ", view: " << str(weakSelf.viewMessage.stringValue) << ", audio: " << str(weakSelf.infoAudio.stringValue) << ")\n";
            ++failures;
        } else {
            std::cout << "ok: " << what << '\n';
        }
    };
    _settings.volume = 0;
    [self openPath:video];
    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer* timer) {
        MVistaAppDelegate* me = weakSelf;
        if (!me) return;
        ++ticks;
        if (step == 0) {
            if (![me videoLoaded] && ticks < 100) return;
            check([me videoLoaded] && me.ffPlayer, "FFmpeg opens the video");
            check(me.ffPlayer.hasVideo && [me videoDuration] > 1, "FFmpeg video has a duration");
            ticks = 0;
            step = 1;
        } else if (step == 1) {
            if (ticks < 20) return;
            [me poll];
            check([me videoTime] > 0.5 && ![me videoPaused], "FFmpeg video plays");
            check([me.infoAudio.stringValue containsString:@"Decoder: FFmpeg"], "info names the FFmpeg decoder");
            [me seekTo:[me videoDuration] / 2];
            [me playPause:nil];
            ticks = 0;
            step = 2;
        } else if (step == 2) {
            if (ticks < 10) return;
            const double half = [me videoDuration] / 2;
            check([me videoPaused] && std::fabs([me videoTime] - half) < 1.0, "FFmpeg seek and pause");
            // MVISTA_TEST_SUBTITLE is the embedded subtitle text expected at the middle of the video.
            if (const char* subtitle = getenv("MVISTA_TEST_SUBTITLE"); subtitle && *subtitle) {
                [me poll];
                check(me.subtitleTracks.count > 0 && !me.selectedTrack.external, "embedded subtitle tracks are listed");
                check(!me.subtitleText.hidden && [me.subtitleText.stringValue isEqualToString:@(subtitle)], "embedded subtitle is shown");
            }
            const double before = [me videoTime];
            [me stepFrame:false];
            check([me videoTime] > before, "FFmpeg frame step");
            [timer invalidate];
            std::cout << (failures ? "MVista UI self-test failed." : "MVista UI self-test passed.") << std::endl;
            me->_closing = true;
            exit(failures ? 1 : 0);
        }
    }];
}

@end
