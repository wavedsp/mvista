#import "FFPlayer.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstring>
#include <mutex>
#include <pthread.h>
#include <sys/sysctl.h>
#include <string>
#include <thread>
#include <vector>

// AVFoundation already declares AVMediaType (an NSString typedef); FFmpeg's enum is renamed in this file.
#define AVMediaType FFMediaType
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/channel_layout.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libavutil/pixdesc.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
}
#undef AVMediaType

namespace {
NSString* str(const char* text) { return text ? ([NSString stringWithUTF8String:text] ?: @"") : @""; }

NSString* errorText(int code)
{
    char buffer[AV_ERROR_MAX_STRING_SIZE] = {};
    av_strerror(code, buffer, sizeof(buffer));
    return str(buffer);
}

double seconds(int64_t value, AVRational base) { return value == AV_NOPTS_VALUE ? NAN : value * av_q2d(base); }

AVPixelFormat chooseFormat(AVCodecContext*, const AVPixelFormat* formats)
{
    for (const AVPixelFormat* format = formats; *format != AV_PIX_FMT_NONE; ++format)
        if (*format == AV_PIX_FMT_VIDEOTOOLBOX) return *format;
    for (const AVPixelFormat* format = formats; *format != AV_PIX_FMT_NONE; ++format) {
        const AVPixFmtDescriptor* descriptor = av_pix_fmt_desc_get(*format);
        if (descriptor && !(descriptor->flags & AV_PIX_FMT_FLAG_HWACCEL)) return *format;
    }
    return formats[0];
}

// VideoToolbox is only used where it decodes in hardware. Without a hardware decoder (VP9 on Intel Macs) its
// supplemental software VP9 decoder can block forever, and FFmpeg's own software decoders are fast enough.
bool hasHardwareDecoder(AVCodecID codec)
{
    CMVideoCodecType type = 0;
    switch (codec) {
    case AV_CODEC_ID_H264: type = kCMVideoCodecType_H264; break;
    case AV_CODEC_ID_HEVC: type = kCMVideoCodecType_HEVC; break;
    case AV_CODEC_ID_VP9: type = kCMVideoCodecType_VP9; break;
    case AV_CODEC_ID_AV1: type = kCMVideoCodecType_AV1; break;
    case AV_CODEC_ID_PRORES: type = kCMVideoCodecType_AppleProRes422; break;
    default: return false;
    }
    if (type == kCMVideoCodecType_VP9) {
        // Apple's VP9 decoder must be registered before it is reported; Intel Macs only have it in software.
        int arm = 0;
        size_t size = sizeof(arm);
        if (sysctlbyname("hw.optional.arm64", &arm, &size, nullptr, 0) != 0 || !arm) return false;
        VTRegisterSupplementalVideoDecoderIfAvailable(type);
    }
    return VTIsHardwareDecodeSupported(type);
}

// FFmpeg's own AV1 decoder only drives hardware, and Apple hardware decodes only AV1 Main profile (4:2:0, 8/10-bit),
// so other AV1 video would open but never produce a picture.
NSString* unsupportedVideo(const AVCodecParameters* parameters)
{
    if (parameters->codec_id != AV_CODEC_ID_AV1) return nil;
    void* iterator = nullptr;
    while (const AVCodec* codec = av_codec_iterate(&iterator))
        if (av_codec_is_decoder(codec) && codec->id == AV_CODEC_ID_AV1 && std::strcmp(codec->name, "av1") != 0) return nil;
    if (!hasHardwareDecoder(AV_CODEC_ID_AV1)) return @"AV1 video is not supported on this Mac (it has no hardware AV1 decoder).";
    if (parameters->profile > AV_PROFILE_AV1_MAIN) {
        const char* profile = avcodec_profile_name(AV_CODEC_ID_AV1, parameters->profile);
        const char* pixels = av_get_pix_fmt_name(static_cast<AVPixelFormat>(parameters->format));
        return [NSString stringWithFormat:@"AV1 %s profile video%@ is not supported (Mac hardware decodes only AV1 Main profile).",
                                          profile ?: "non-Main", pixels ? [NSString stringWithFormat:@" (%s)", pixels] : @""];
    }
    return nil;
}

bool isHdrTransfer(AVColorTransferCharacteristic transfer)
{
    return transfer == AVCOL_TRC_SMPTE2084 || transfer == AVCOL_TRC_ARIB_STD_B67;
}

AVStream* bestVideoStream(AVFormatContext* format)
{
    AVStream* best = nullptr;
    for (unsigned i = 0; i < format->nb_streams; ++i) {
        AVStream* stream = format->streams[i];
        if (stream->codecpar->codec_type != AVMEDIA_TYPE_VIDEO || (stream->disposition & AV_DISPOSITION_ATTACHED_PIC)) continue;
        if (!best || (stream->disposition & AV_DISPOSITION_DEFAULT && !(best->disposition & AV_DISPOSITION_DEFAULT)) ||
            static_cast<int64_t>(stream->codecpar->width) * stream->codecpar->height >
                static_cast<int64_t>(best->codecpar->width) * best->codecpar->height)
            best = stream;
    }
    return best;
}

AVFormatContext* openFormat(NSString* path, NSError** error)
{
    // Recoverable decoder notices (such as falling back from VideoToolbox) are not worth printing.
    static dispatch_once_t quiet;
    dispatch_once(&quiet, ^{ av_log_set_level(AV_LOG_FATAL); });
    AVFormatContext* format = nullptr;
    int result = avformat_open_input(&format, path.fileSystemRepresentation, nullptr, nullptr);
    if (result >= 0) {
        result = avformat_find_stream_info(format, nullptr);
        if (result < 0) avformat_close_input(&format);
    }
    if (result < 0 && error)
        *error = [NSError errorWithDomain:@"FFmpeg" code:result
                                 userInfo:@{NSLocalizedDescriptionKey: [@"FFmpeg could not open the file: " stringByAppendingString:errorText(result)]}];
    return result < 0 ? nullptr : format;
}

double formatDuration(AVFormatContext* format)
{
    if (format->duration != AV_NOPTS_VALUE && format->duration > 0) return format->duration / static_cast<double>(AV_TIME_BASE);
    double longest = 0;
    for (unsigned i = 0; i < format->nb_streams; ++i) {
        const double value = seconds(format->streams[i]->duration, format->streams[i]->time_base);
        if (std::isfinite(value)) longest = std::max(longest, value);
    }
    return longest;
}

int bitsOf(const AVCodecParameters* parameters)
{
    if (parameters->bits_per_raw_sample > 0) return parameters->bits_per_raw_sample;
    if (parameters->bits_per_coded_sample > 0) return parameters->bits_per_coded_sample;
    const int bytes = av_get_bytes_per_sample(static_cast<AVSampleFormat>(parameters->format));
    return bytes > 0 ? bytes * 8 : 0;
}
} // namespace

@interface FFPlayer () {
    AVFormatContext* _format;
    AVCodecContext* _video;
    AVCodecContext* _audio;
    AVBufferRef* _device;
    SwsContext* _scaler;
    SwrContext* _resampler;
    AVChannelLayout _resamplerInput;
    int _resamplerFormat;
    int _resamplerRate;
    int _outputChannels;
    int _videoIndex;
    int _audioIndex;
    double _start;
    double _frameDuration;

    std::thread _worker;
    std::mutex _mutex;
    std::condition_variable _wake;
    bool _quit;
    std::atomic<double> _seekRequest; // pending seek target, or < 0
    std::atomic<double> _shownTarget; // reported while a seek is in progress, or < 0
    std::atomic<bool> _wantPlay;
    std::atomic<bool> _ended;
    std::atomic<bool> _hardware;
    std::atomic<float> _gain; // above 1: digital amplification of decoded samples (the renderer caps volume at 1)

    // Worker-only state.
    bool _eof;
    bool _prerolled;
    double _dropBefore;
    double _endTime;
    double _audioQueued;
    double _audioEnd; // end of the last queued audio
    int _videoQueued;
    int64_t _nextSample;
    bool _sampleClock;
    CMVideoFormatDescriptionRef _videoDescription;
    CMAudioFormatDescriptionRef _audioDescription;
    CVPixelBufferPoolRef _pool;
    int _poolWidth;
    int _poolHeight;
}
@property(nonatomic, strong) AVSampleBufferRenderSynchronizer* synchronizer;
@property(nonatomic, strong) AVSampleBufferAudioRenderer* audioRenderer;
@property(nonatomic, strong) AVSampleBufferDisplayLayer* displayLayer;
@property(nonatomic, strong) id<AVQueuedSampleBufferRendering> videoRenderer;
@end

@implementation FFPlayer

+ (NSString*)version { return str(av_version_info()); }

+ (NSDictionary<NSString*, id>*)probe:(NSString*)path
{
    AVFormatContext* format = openFormat(path, nullptr);
    if (!format) return nil;
    NSMutableDictionary* result = [NSMutableDictionary dictionary];
    result[@"duration"] = @(formatDuration(format));
    result[@"format"] = str(format->iformat->name);
    const int index = av_find_best_stream(format, AVMEDIA_TYPE_AUDIO, -1, -1, nullptr, 0);
    if (index >= 0) {
        const AVCodecParameters* parameters = format->streams[index]->codecpar;
        result[@"sampleRate"] = @(parameters->sample_rate);
        result[@"channels"] = @(parameters->ch_layout.nb_channels);
        result[@"bits"] = @(bitsOf(parameters));
        result[@"codec"] = str(avcodec_get_name(parameters->codec_id));
    }
    avformat_close_input(&format);
    return index >= 0 ? result : nil;
}

+ (void)scanSubtitles:(NSString*)path
            cancelled:(BOOL (^)(void))cancelled
             progress:(void (^)(NSArray<NSDictionary<NSString*, id>*>*, NSArray<NSArray<NSArray*>*>*, BOOL))progress
{
    AVFormatContext* format = openFormat(path, nullptr);
    if (!format) return;
    const double start = format->start_time == AV_NOPTS_VALUE ? 0 : format->start_time / static_cast<double>(AV_TIME_BASE);
    NSMutableArray<NSDictionary<NSString*, id>*>* tracks = [NSMutableArray array];
    std::vector<AVCodecContext*> decoders(format->nb_streams, nullptr);
    std::vector<int> trackOf(format->nb_streams, -1);
    for (unsigned i = 0; i < format->nb_streams; ++i) {
        AVStream* stream = format->streams[i];
        stream->discard = AVDISCARD_ALL;
        if (stream->codecpar->codec_type != AVMEDIA_TYPE_SUBTITLE) continue;
        const AVCodecDescriptor* descriptor = avcodec_descriptor_get(stream->codecpar->codec_id);
        const AVCodec* codec = avcodec_find_decoder(stream->codecpar->codec_id);
        if (!descriptor || !(descriptor->props & AV_CODEC_PROP_TEXT_SUB) || !codec) continue;
        AVCodecContext* context = avcodec_alloc_context3(codec);
        if (!context || avcodec_parameters_to_context(context, stream->codecpar) < 0) {
            avcodec_free_context(&context);
            continue;
        }
        context->pkt_timebase = stream->time_base;
        if (avcodec_open2(context, codec, nullptr) < 0) {
            avcodec_free_context(&context);
            continue;
        }
        stream->discard = AVDISCARD_DEFAULT;
        decoders[i] = context;
        trackOf[i] = static_cast<int>(tracks.count);
        const AVDictionaryEntry* title = av_dict_get(stream->metadata, "title", nullptr, 0);
        const AVDictionaryEntry* language = av_dict_get(stream->metadata, "language", nullptr, 0);
        [tracks addObject:@{@"title": str(title ? title->value : nullptr),
                            @"language": str(language && strcmp(language->value, "und") ? language->value : nullptr),
                            @"codec": str(descriptor->name),
                            @"default": @((stream->disposition & AV_DISPOSITION_DEFAULT) != 0)}];
    }
    auto fresh = [&] {
        NSMutableArray<NSMutableArray<NSArray*>*>* cues = [NSMutableArray array];
        for (NSUInteger i = 0; i < tracks.count; ++i) [cues addObject:[NSMutableArray array]];
        return cues;
    };
    NSMutableArray<NSMutableArray<NSArray*>*>* found = fresh();
    if (tracks.count) {
        AVPacket* packet = av_packet_alloc();
        auto due = std::chrono::steady_clock::now() + std::chrono::milliseconds(200);
        while (!cancelled() && av_read_frame(format, packet) >= 0) {
            const int index = packet->stream_index;
            if (index >= 0 && index < static_cast<int>(decoders.size()) && decoders[index]) @autoreleasepool {
                AVSubtitle subtitle = {};
                int got = 0;
                const AVRational base = format->streams[index]->time_base;
                const double time = seconds(packet->pts != AV_NOPTS_VALUE ? packet->pts : packet->dts, base) - start;
                if (avcodec_decode_subtitle2(decoders[index], &subtitle, &got, packet) >= 0 && got) {
                    if (std::isfinite(time)) {
                        const double begin = time + subtitle.start_display_time / 1000.0;
                        double end = -1;
                        if (subtitle.end_display_time > subtitle.start_display_time && subtitle.end_display_time != UINT32_MAX)
                            end = time + subtitle.end_display_time / 1000.0;
                        else if (packet->duration > 0)
                            end = time + packet->duration * av_q2d(base);
                        for (unsigned r = 0; r < subtitle.num_rects; ++r) {
                            const AVSubtitleRect* rect = subtitle.rects[r];
                            NSString* text = rect->type == SUBTITLE_ASS ? str(rect->ass)
                                           : rect->type == SUBTITLE_TEXT ? [@",,,,,,,," stringByAppendingString:str(rect->text)] : @"";
                            if (text.length) [found[trackOf[index]] addObject:@[@(begin), @(end), text]];
                        }
                    }
                    avsubtitle_free(&subtitle);
                }
            }
            av_packet_unref(packet);
            if (std::chrono::steady_clock::now() >= due) {
                progress(tracks, found, NO);
                found = fresh();
                due = std::chrono::steady_clock::now() + std::chrono::milliseconds(500);
            }
        }
        av_packet_free(&packet);
    }
    for (auto& decoder : decoders) avcodec_free_context(&decoder);
    avformat_close_input(&format);
    if (!cancelled()) progress(tracks, found, YES);
}

- (instancetype)initWithPath:(NSString*)path video:(BOOL)video error:(NSError**)error
{
    if (!(self = [super init])) return nil;
    _videoIndex = _audioIndex = -1;
    _seekRequest = -1;
    _shownTarget = -1;
    _volume = 1;
    _gain = 1;
    _format = openFormat(path, error);
    if (!_format) return nil;
    _start = _format->start_time != AV_NOPTS_VALUE ? _format->start_time / static_cast<double>(AV_TIME_BASE) : 0;
    _duration = formatDuration(_format);
    _formatName = str(_format->iformat->long_name ?: _format->iformat->name);
    _videoCodec = @"";
    _audioCodec = @"";
    _colorPrimaries = _colorTransfer = _colorMatrix = @"unknown";

    if (video) {
        if (AVStream* stream = bestVideoStream(_format)) {
            if (NSString* reason = unsupportedVideo(stream->codecpar)) {
                if (error)
                    *error = [NSError errorWithDomain:@"FFmpeg" code:AVERROR_DECODER_NOT_FOUND userInfo:@{NSLocalizedDescriptionKey: reason}];
                [self close];
                return nil;
            }
            [self openVideo:stream];
        }
    }
    const int audio = av_find_best_stream(_format, AVMEDIA_TYPE_AUDIO, -1, -1, nullptr, 0);
    if (audio >= 0) [self openAudio:_format->streams[audio]];
    if (!_video && !_audio) {
        if (error)
            *error = [NSError errorWithDomain:@"FFmpeg" code:AVERROR_DECODER_NOT_FOUND
                                     userInfo:@{NSLocalizedDescriptionKey: @"FFmpeg found no playable audio or video stream."}];
        [self close];
        return nil;
    }
    for (unsigned i = 0; i < _format->nb_streams; ++i)
        if (static_cast<int>(i) != _videoIndex && static_cast<int>(i) != _audioIndex) _format->streams[i]->discard = AVDISCARD_ALL;
    _metadata = [self readMetadata];

    _synchronizer = [[AVSampleBufferRenderSynchronizer alloc] init];
    if (_audio) {
        _audioRenderer = [[AVSampleBufferAudioRenderer alloc] init];
        [_synchronizer addRenderer:_audioRenderer];
    }
    if (_video) {
        _displayLayer = [AVSampleBufferDisplayLayer layer];
        _displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        _displayLayer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        if (@available(macOS 14.0, *)) _videoRenderer = _displayLayer.sampleBufferRenderer;
        else _videoRenderer = _displayLayer;
        [_synchronizer addRenderer:_videoRenderer];
    }
    [_synchronizer setRate:0 time:kCMTimeZero];
    // The worker keeps the player alive until -stop joins it.
    _worker = std::thread([self] { [self run]; });
    return self;
}

- (void)openVideo:(AVStream*)stream
{
    const AVCodec* codec = avcodec_find_decoder(stream->codecpar->codec_id);
    if (!codec) return;
    AVCodecContext* context = avcodec_alloc_context3(codec);
    if (!context || avcodec_parameters_to_context(context, stream->codecpar) < 0) {
        avcodec_free_context(&context);
        return;
    }
    context->pkt_timebase = stream->time_base;
    context->thread_count = 0;
    if (hasHardwareDecoder(codec->id) && av_hwdevice_ctx_create(&_device, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nullptr, nullptr, 0) >= 0) {
        context->hw_device_ctx = av_buffer_ref(_device);
        context->get_format = chooseFormat;
    }
    if (avcodec_open2(context, codec, nullptr) < 0) {
        avcodec_free_context(&context);
        return;
    }
    _video = context;
    _videoIndex = stream->index;
    _hasVideo = YES;
    const AVCodecParameters* parameters = stream->codecpar;
    _videoCodec = str(avcodec_get_name(parameters->codec_id));
    double width = parameters->width;
    const AVRational aspect = av_guess_sample_aspect_ratio(_format, stream, nullptr);
    if (aspect.num > 0 && aspect.den > 0) width *= av_q2d(aspect);
    _videoSize = NSMakeSize(std::round(width), parameters->height);
    const AVRational rate = av_guess_frame_rate(_format, stream, nullptr);
    _frameRate = rate.num > 0 && rate.den > 0 ? av_q2d(rate) : 0;
    _frameDuration = _frameRate > 0 ? 1.0 / _frameRate : 1.0 / 30;
    _colorPrimaries = str(av_color_primaries_name(parameters->color_primaries));
    _colorTransfer = str(av_color_transfer_name(parameters->color_trc));
    _colorMatrix = str(av_color_space_name(parameters->color_space));
    _hdr = isHdrTransfer(parameters->color_trc);
}

- (void)openAudio:(AVStream*)stream
{
    const AVCodec* codec = avcodec_find_decoder(stream->codecpar->codec_id);
    if (!codec) return;
    AVCodecContext* context = avcodec_alloc_context3(codec);
    if (!context || avcodec_parameters_to_context(context, stream->codecpar) < 0 || avcodec_open2(context, codec, nullptr) < 0) {
        avcodec_free_context(&context);
        return;
    }
    context->pkt_timebase = stream->time_base;
    _audio = context;
    _audioIndex = stream->index;
    _hasAudio = YES;
    _audioCodec = str(avcodec_get_name(stream->codecpar->codec_id));
    _sampleRate = stream->codecpar->sample_rate;
    _channels = stream->codecpar->ch_layout.nb_channels;
    _bitsPerSample = bitsOf(stream->codecpar);
}

- (NSArray<NSArray<NSString*>*>*)readMetadata
{
    NSMutableArray* rows = [NSMutableArray array];
    auto add = [&](NSString* name, NSString* value) { if (value.length) [rows addObject:@[name, value]]; };
    add(@"container", _formatName);
    add(@"duration", [NSString stringWithFormat:@"%.3f", _duration]);
    if (_format->bit_rate > 0) add(@"bitrate", [NSString stringWithFormat:@"%lld", static_cast<long long>(_format->bit_rate)]);
    const AVDictionaryEntry* entry = nullptr;
    while ((entry = av_dict_iterate(_format->metadata, entry)))
        add([@"metadata / " stringByAppendingString:str(entry->key)], str(entry->value));
    int counts[3] = {0, 0, 0};
    for (unsigned i = 0; i < _format->nb_streams; ++i) {
        const AVStream* stream = _format->streams[i];
        const AVCodecParameters* parameters = stream->codecpar;
        const int kind = parameters->codec_type == AVMEDIA_TYPE_VIDEO ? 0 : parameters->codec_type == AVMEDIA_TYPE_AUDIO ? 1
                       : parameters->codec_type == AVMEDIA_TYPE_SUBTITLE ? 2 : -1;
        if (kind < 0) continue;
        NSString* prefix = [NSString stringWithFormat:@"track-list / %@ %d / ", @[@"video", @"audio", @"subtitle"][kind], counts[kind]++];
        add([prefix stringByAppendingString:@"codec"], str(avcodec_get_name(parameters->codec_id)));
        if (parameters->bit_rate > 0)
            add([prefix stringByAppendingString:@"bitrate"], [NSString stringWithFormat:@"%lld", static_cast<long long>(parameters->bit_rate)]);
        if (kind == 0) {
            add([prefix stringByAppendingString:@"params / width"], [NSString stringWithFormat:@"%d", parameters->width]);
            add([prefix stringByAppendingString:@"params / height"], [NSString stringWithFormat:@"%d", parameters->height]);
            const AVRational rate = av_guess_frame_rate(_format, const_cast<AVStream*>(stream), nullptr);
            if (rate.num > 0 && rate.den > 0) add([prefix stringByAppendingString:@"params / framerate"], [NSString stringWithFormat:@"%.3f", av_q2d(rate)]);
            add([prefix stringByAppendingString:@"params / pixel-format"], str(av_get_pix_fmt_name(static_cast<AVPixelFormat>(parameters->format))));
            add([prefix stringByAppendingString:@"params / color-primaries"], str(av_color_primaries_name(parameters->color_primaries)));
            add([prefix stringByAppendingString:@"params / transfer-function"], str(av_color_transfer_name(parameters->color_trc)));
            add([prefix stringByAppendingString:@"params / matrix"], str(av_color_space_name(parameters->color_space)));
        } else if (kind == 1) {
            add([prefix stringByAppendingString:@"params / rate"], [NSString stringWithFormat:@"%d", parameters->sample_rate]);
            add([prefix stringByAppendingString:@"params / channels"], [NSString stringWithFormat:@"%d", parameters->ch_layout.nb_channels]);
        }
        entry = nullptr;
        while ((entry = av_dict_iterate(stream->metadata, entry)))
            add([prefix stringByAppendingFormat:@"metadata / %@", str(entry->key)], str(entry->value));
    }
    return rows;
}

- (void)dealloc { [self stop]; }

- (void)close
{
    if (_scaler) sws_freeContext(_scaler);
    _scaler = nullptr;
    if (_resampler) swr_free(&_resampler);
    av_channel_layout_uninit(&_resamplerInput);
    avcodec_free_context(&_video);
    avcodec_free_context(&_audio);
    av_buffer_unref(&_device);
    if (_format) avformat_close_input(&_format);
    if (_videoDescription) CFRelease(_videoDescription);
    _videoDescription = nullptr;
    if (_audioDescription) CFRelease(_audioDescription);
    _audioDescription = nullptr;
    if (_pool) CVPixelBufferPoolRelease(_pool);
    _pool = nullptr;
}

#pragma mark - Controls

- (CALayer*)videoLayer { return _displayLayer; }
- (BOOL)isPlaying { return _wantPlay && !_ended; }
- (BOOL)ended { return _ended; }
- (BOOL)hardwareDecoding { return _hardware; }

- (NSTimeInterval)currentTime
{
    const double target = _shownTarget;
    if (target >= 0) return target;
    const double time = CMTimeGetSeconds(_synchronizer.currentTime);
    return std::isfinite(time) ? std::clamp(time, 0.0, _duration > 0 ? _duration : time) : 0;
}

- (void)setCurrentTime:(NSTimeInterval)time
{
    if (!_worker.joinable()) return;
    const double target = std::clamp(time, 0.0, _duration > 0 ? _duration : std::max(0.0, time));
    {
        std::lock_guard<std::mutex> lock(_mutex);
        _seekRequest = target;
        _shownTarget = target;
        _ended = false;
    }
    _wake.notify_all();
}

- (void)setVolume:(float)volume
{
    _volume = volume;
    _audioRenderer.volume = std::min(volume, 1.0f);
    _gain = std::max(volume, 1.0f);
}

- (void)setMuted:(BOOL)muted
{
    _muted = muted;
    _audioRenderer.muted = muted;
}

- (BOOL)prepareToPlay { return _worker.joinable(); }

- (BOOL)play
{
    if (!_worker.joinable()) return NO;
    if (_ended) self.currentTime = 0;
    std::lock_guard<std::mutex> lock(_mutex);
    _wantPlay = true;
    if (_prerolled && _shownTarget < 0) _synchronizer.rate = 1;
    return YES;
}

- (void)pause
{
    std::lock_guard<std::mutex> lock(_mutex);
    _wantPlay = false;
    _synchronizer.rate = 0;
}

- (void)stop
{
    if (_worker.joinable()) {
        {
            std::lock_guard<std::mutex> lock(_mutex);
            _quit = true;
        }
        _wake.notify_all();
        _worker.join();
        _synchronizer.rate = 0;
        [_videoRenderer flush];
        [_audioRenderer flush];
    }
    _wantPlay = false;
    [self close];
}

- (void)stepFrame:(BOOL)backwards
{
    if (!_hasVideo) return;
    [self pause];
    const double now = self.currentTime;
    if (backwards) {
        self.currentTime = std::max(0.0, now - _frameDuration);
        return;
    }
    std::lock_guard<std::mutex> lock(_mutex);
    _ended = false;
    [_synchronizer setRate:0 time:CMTimeMakeWithSeconds(std::min(now + _frameDuration, std::max(_duration, now)), 90000)];
}

#pragma mark - Worker

// Sleeps briefly; returns NO when a seek or quit should interrupt the current work.
- (BOOL)idle:(int)milliseconds
{
    std::unique_lock<std::mutex> lock(_mutex);
    _wake.wait_for(lock, std::chrono::milliseconds(milliseconds), [self] { return _quit || _seekRequest >= 0; });
    return !_quit && _seekRequest < 0;
}

- (void)markPrerolled
{
    std::lock_guard<std::mutex> lock(_mutex);
    if (_prerolled) return;
    _prerolled = true;
    if (_seekRequest < 0) _shownTarget = -1;
    if (_wantPlay && !_ended) _synchronizer.rate = 1;
}

- (void)checkPreroll
{
    if (!_prerolled && (!_audio || _audioQueued >= 0.3) && (!_video || _videoQueued >= 2)) [self markPrerolled];
}

// Waits until the renderer accepts more data; a full queue also means enough has been prerolled.
- (BOOL)waitFor:(id<AVQueuedSampleBufferRendering>)renderer
{
    while (!renderer.readyForMoreMediaData) {
        [self markPrerolled];
        // A hidden or minimized window stops taking frames; drop video rather than let the audio run dry.
        if (renderer == _videoRenderer && _audio && _synchronizer.rate > 0 &&
            _audioEnd - CMTimeGetSeconds(_synchronizer.currentTime) < 0.5)
            return NO;
        if (![self idle:5]) return NO;
    }
    return YES;
}

- (void)seekTo:(double)target
{
    const int64_t timestamp = static_cast<int64_t>((target + _start) * AV_TIME_BASE);
    avformat_seek_file(_format, -1, INT64_MIN, timestamp, timestamp, 0);
    if (_video) avcodec_flush_buffers(_video);
    if (_audio) avcodec_flush_buffers(_audio);
    if (_resampler) swr_free(&_resampler);
    [_videoRenderer flush];
    [_audioRenderer flush];
    _eof = false;
    _dropBefore = target;
    _endTime = target;
    _audioQueued = 0;
    _audioEnd = target;
    _videoQueued = 0;
    _sampleClock = false;
    std::lock_guard<std::mutex> lock(_mutex);
    _prerolled = false;
    [_synchronizer setRate:0 time:CMTimeMakeWithSeconds(target, 90000)];
}

- (void)run
{
    pthread_setname_np("FFPlayer");
    AVPacket* packet = av_packet_alloc();
    AVFrame* frame = av_frame_alloc();
    _dropBefore = 0;
    while (true) {
        double seek = -1;
        {
            std::lock_guard<std::mutex> lock(_mutex);
            if (_quit) break;
            seek = _seekRequest.exchange(-1);
        }
        if (seek >= 0) {
            @autoreleasepool { [self seekTo:seek]; }
            continue;
        }
        if (_eof) {
            [self checkEnd];
            [self idle:20];
            continue;
        }
        const int result = av_read_frame(_format, packet);
        if (result == AVERROR(EAGAIN)) continue;
        @autoreleasepool {
            if (result < 0) {
                // End of file (or an unrecoverable read error): drain the decoders.
                if (_video && avcodec_send_packet(_video, nullptr) >= 0) [self receiveVideo:frame];
                if (_audio && avcodec_send_packet(_audio, nullptr) >= 0) [self receiveAudio:frame];
                _eof = true;
                [self markPrerolled];
                continue;
            }
            if (packet->stream_index == _videoIndex) {
                if (avcodec_send_packet(_video, packet) >= 0) [self receiveVideo:frame];
            } else if (packet->stream_index == _audioIndex) {
                if (avcodec_send_packet(_audio, packet) >= 0) [self receiveAudio:frame];
            }
            av_packet_unref(packet);
        }
    }
    av_packet_free(&packet);
    av_frame_free(&frame);
}

- (void)checkEnd
{
    if (_ended || !_prerolled) return;
    const double now = CMTimeGetSeconds(_synchronizer.currentTime);
    if (!_wantPlay || !(now >= _endTime - 0.01)) return;
    {
        std::lock_guard<std::mutex> lock(_mutex);
        if (_seekRequest >= 0) return;
        _ended = true;
        _synchronizer.rate = 0;
    }
    __weak FFPlayer* weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        FFPlayer* strongSelf = weakSelf;
        if (strongSelf && strongSelf->_ended && strongSelf.onEnd) strongSelf.onEnd();
    });
}

#pragma mark - Video

- (void)receiveVideo:(AVFrame*)frame
{
    while (avcodec_receive_frame(_video, frame) >= 0) {
        [self emitVideo:frame];
        av_frame_unref(frame);
        if (_seekRequest >= 0 || _quit) {
            while (avcodec_receive_frame(_video, frame) >= 0) av_frame_unref(frame);
            return;
        }
    }
}

- (CVPixelBufferRef)convert:(AVFrame*)frame CF_RETURNS_RETAINED
{
    if (frame->format == AV_PIX_FMT_VIDEOTOOLBOX) {
        _hardware = true;
        return CVPixelBufferRetain(reinterpret_cast<CVPixelBufferRef>(frame->data[3]));
    }
    if (!_pool || _poolWidth != frame->width || _poolHeight != frame->height) {
        if (_pool) CVPixelBufferPoolRelease(_pool);
        _pool = nullptr;
        NSDictionary* attributes = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferWidthKey: @(frame->width),
            (id)kCVPixelBufferHeightKey: @(frame->height),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };
        if (CVPixelBufferPoolCreate(nullptr, nullptr, (__bridge CFDictionaryRef)attributes, &_pool) != kCVReturnSuccess) return nullptr;
        _poolWidth = frame->width;
        _poolHeight = frame->height;
    }
    _scaler = sws_getCachedContext(_scaler, frame->width, frame->height, static_cast<AVPixelFormat>(frame->format),
                                   frame->width, frame->height, AV_PIX_FMT_BGRA, SWS_BILINEAR, nullptr, nullptr, nullptr);
    if (!_scaler) return nullptr;
    const bool hd = frame->colorspace == AVCOL_SPC_BT709 || (frame->colorspace == AVCOL_SPC_UNSPECIFIED && frame->height >= 720);
    const int* coefficients = sws_getCoefficients(hd ? SWS_CS_ITU709 : SWS_CS_DEFAULT);
    sws_setColorspaceDetails(_scaler, coefficients, frame->color_range == AVCOL_RANGE_JPEG, coefficients, 1, 0, 1 << 16, 1 << 16);
    CVPixelBufferRef buffer = nullptr;
    if (CVPixelBufferPoolCreatePixelBuffer(nullptr, _pool, &buffer) != kCVReturnSuccess) return nullptr;
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t* planes[4] = {static_cast<uint8_t*>(CVPixelBufferGetBaseAddress(buffer)), nullptr, nullptr, nullptr};
    const int strides[4] = {static_cast<int>(CVPixelBufferGetBytesPerRow(buffer)), 0, 0, 0};
    sws_scale(_scaler, frame->data, frame->linesize, 0, frame->height, planes, strides);
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    return buffer;
}

- (void)emitVideo:(AVFrame*)frame
{
    const AVRational base = _format->streams[_videoIndex]->time_base;
    double time = seconds(frame->best_effort_timestamp, base) - _start;
    if (!std::isfinite(time)) time = _endTime;
    double duration = frame->duration > 0 ? frame->duration * av_q2d(base) : _frameDuration;
    if (!(duration > 0) || duration > 1) duration = _frameDuration;
    // Frames that end before the seek target are decoded only to reach it.
    if (time + duration <= _dropBefore + 1e-6) return;
    if (_videoQueued == 0 && time > _dropBefore) {
        // Stretch the first frame back to the seek target so a paused view is never empty.
        duration += time - _dropBefore;
        time = _dropBefore;
    }
    CVPixelBufferRef buffer = [self convert:frame];
    if (!buffer) return;
    if (frame->sample_aspect_ratio.num > 0 && frame->sample_aspect_ratio.den > 0 &&
        frame->sample_aspect_ratio.num != frame->sample_aspect_ratio.den) {
        NSDictionary* aspect = @{(id)kCVImageBufferPixelAspectRatioHorizontalSpacingKey: @(frame->sample_aspect_ratio.num),
                                 (id)kCVImageBufferPixelAspectRatioVerticalSpacingKey: @(frame->sample_aspect_ratio.den)};
        CVBufferSetAttachment(buffer, kCVImageBufferPixelAspectRatioKey, (__bridge CFDictionaryRef)aspect, kCVAttachmentMode_ShouldPropagate);
    }
    if (!_videoDescription || !CMVideoFormatDescriptionMatchesImageBuffer(_videoDescription, buffer)) {
        if (_videoDescription) CFRelease(_videoDescription);
        _videoDescription = nullptr;
        CMVideoFormatDescriptionCreateForImageBuffer(nullptr, buffer, &_videoDescription);
    }
    CMSampleTimingInfo timing = {CMTimeMakeWithSeconds(duration, 90000), CMTimeMakeWithSeconds(time, 90000), kCMTimeInvalid};
    CMSampleBufferRef sample = nullptr;
    if (_videoDescription)
        CMSampleBufferCreateReadyWithImageBuffer(nullptr, buffer, _videoDescription, &timing, &sample);
    CVPixelBufferRelease(buffer);
    if (!sample) return;
    if ([self waitFor:_videoRenderer]) {
        [_videoRenderer enqueueSampleBuffer:sample];
        _endTime = std::max(_endTime, time + duration);
        ++_videoQueued;
        [self checkPreroll];
    }
    CFRelease(sample);
}

#pragma mark - Audio

- (BOOL)prepareResampler:(AVFrame*)frame
{
    if (_resampler && _resamplerFormat == frame->format && _resamplerRate == frame->sample_rate &&
        av_channel_layout_compare(&_resamplerInput, &frame->ch_layout) == 0)
        return YES;
    if (_resampler) swr_free(&_resampler);
    AVChannelLayout output = {};
    _outputChannels = frame->ch_layout.nb_channels <= 2 ? std::max(1, frame->ch_layout.nb_channels) : 2;
    av_channel_layout_default(&output, _outputChannels);
    const int result = swr_alloc_set_opts2(&_resampler, &output, AV_SAMPLE_FMT_FLT, frame->sample_rate, &frame->ch_layout,
                                           static_cast<AVSampleFormat>(frame->format), frame->sample_rate, 0, nullptr);
    av_channel_layout_uninit(&output);
    if (result < 0 || swr_init(_resampler) < 0) {
        swr_free(&_resampler);
        return NO;
    }
    av_channel_layout_uninit(&_resamplerInput);
    av_channel_layout_copy(&_resamplerInput, &frame->ch_layout);
    _resamplerFormat = frame->format;
    _resamplerRate = frame->sample_rate;
    if (_audioDescription) CFRelease(_audioDescription);
    _audioDescription = nullptr;
    AudioStreamBasicDescription format = {};
    format.mSampleRate = frame->sample_rate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    format.mBytesPerPacket = format.mBytesPerFrame = 4 * _outputChannels;
    format.mFramesPerPacket = 1;
    format.mChannelsPerFrame = _outputChannels;
    format.mBitsPerChannel = 32;
    AudioChannelLayout layout = {};
    layout.mChannelLayoutTag = _outputChannels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo;
    CMAudioFormatDescriptionCreate(nullptr, &format, sizeof(layout), &layout, 0, nullptr, nullptr, &_audioDescription);
    return _audioDescription != nullptr;
}

- (void)receiveAudio:(AVFrame*)frame
{
    while (avcodec_receive_frame(_audio, frame) >= 0) {
        [self emitAudio:frame];
        av_frame_unref(frame);
        if (_seekRequest >= 0 || _quit) {
            while (avcodec_receive_frame(_audio, frame) >= 0) av_frame_unref(frame);
            return;
        }
    }
}

- (void)emitAudio:(AVFrame*)frame
{
    if (frame->sample_rate <= 0 || ![self prepareResampler:frame]) return;
    const int rate = frame->sample_rate;
    const int capacity = swr_get_out_samples(_resampler, frame->nb_samples);
    if (capacity <= 0) return;
    std::vector<float> samples(static_cast<size_t>(capacity) * _outputChannels);
    uint8_t* output = reinterpret_cast<uint8_t*>(samples.data());
    int count = swr_convert(_resampler, &output, capacity, const_cast<const uint8_t**>(frame->extended_data), frame->nb_samples);
    if (count <= 0) return;
    const float gain = _gain.load(std::memory_order_relaxed);
    if (gain > 1) {
        for (size_t i = 0, n = static_cast<size_t>(count) * _outputChannels; i < n; ++i) samples[i] = std::clamp(samples[i] * gain, -1.0f, 1.0f);
    }
    // A running sample clock keeps buffers contiguous; it is anchored on the first frame after open or seek.
    if (!_sampleClock) {
        double time = seconds(frame->best_effort_timestamp, _format->streams[_audioIndex]->time_base) - _start;
        if (!std::isfinite(time)) time = _dropBefore;
        _nextSample = std::llround(time * rate);
        _sampleClock = true;
    }
    int64_t first = _nextSample;
    _nextSample += count;
    int offset = 0;
    const int64_t dropSample = std::llround(_dropBefore * rate);
    if (_nextSample <= dropSample) return;
    if (first < dropSample) {
        offset = static_cast<int>(dropSample - first);
        first = dropSample;
        count -= offset;
    }
    const size_t bytes = static_cast<size_t>(count) * _outputChannels * sizeof(float);
    CMBlockBufferRef block = nullptr;
    if (CMBlockBufferCreateWithMemoryBlock(nullptr, nullptr, bytes, nullptr, nullptr, 0, bytes, kCMBlockBufferAssureMemoryNowFlag, &block) != noErr)
        return;
    CMBlockBufferReplaceDataBytes(samples.data() + static_cast<size_t>(offset) * _outputChannels, block, 0, bytes);
    CMSampleBufferRef sample = nullptr;
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(nullptr, block, _audioDescription, count, CMTimeMake(first, rate), nullptr, &sample);
    CFRelease(block);
    if (!sample) return;
    if ([self waitFor:_audioRenderer]) {
        [_audioRenderer enqueueSampleBuffer:sample];
        const double end = static_cast<double>(first + count) / rate;
        _endTime = std::max(_endTime, end);
        _audioQueued += static_cast<double>(count) / rate;
        _audioEnd = end;
        [self checkPreroll];
    }
    CFRelease(sample);
}

@end
