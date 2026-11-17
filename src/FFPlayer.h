#pragma once
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>

NS_ASSUME_NONNULL_BEGIN

// FFmpeg playback for containers and codecs AVFoundation cannot open (MKV, WebM, AVI, WMV/WMA, Ogg...).
// Demuxing and decoding run on a worker thread (VideoToolbox decoding when available); frames are rendered by
// AVSampleBufferDisplayLayer and AVSampleBufferAudioRenderer under one AVSampleBufferRenderSynchronizer.
// The control surface mirrors AVAudioPlayer. All methods are called on the main thread; call -stop before
// releasing the player, since the worker thread keeps it alive.
@interface FFPlayer : NSObject
// Opens the file and prerolls paused at the start. With video:NO only the audio stream is decoded.
- (nullable instancetype)initWithPath:(NSString*)path video:(BOOL)video error:(NSError**)error;
// Stream details without starting playback: duration, sampleRate, channels, bits, codec, format (or nil).
+ (nullable NSDictionary<NSString*, id>*)probe:(NSString*)path;
+ (NSString*)version;
// Reads every text subtitle stream (SubRip, ASS, WebVTT, mov_text...) of the file; call it off the main thread.
// progress runs on the calling thread about twice a second, then once with done:YES. Each call passes all tracks
// ({title, language, codec, default}) and the cues found since the previous call, per track, as {start, end, text}
// arrays: text is an ASS event ("ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text") and end is -1 when
// the file leaves it open. Bitmap subtitles (PGS, VobSub) are not read. Returns early when cancelled returns YES.
+ (void)scanSubtitles:(NSString*)path
            cancelled:(BOOL (^)(void))cancelled
             progress:(void (^)(NSArray<NSDictionary<NSString*, id>*>* tracks, NSArray<NSArray<NSArray*>*>* cues,
                                BOOL done))progress;

@property(nonatomic, readonly, nullable) CALayer* videoLayer;
@property(nonatomic, readonly) BOOL hasVideo;
@property(nonatomic, readonly) BOOL hasAudio;
@property(nonatomic, readonly) NSTimeInterval duration;
// Setting seeks exactly; the frame showing at that time is displayed even while paused.
@property(nonatomic) NSTimeInterval currentTime;
@property(nonatomic, readonly, getter=isPlaying) BOOL playing;
@property(nonatomic, readonly) BOOL ended;
// Linear gain. Above 1 the decoded samples are amplified digitally (clipped at full scale).
@property(nonatomic) float volume;
@property(nonatomic, getter=isMuted) BOOL muted;
// Called on the main thread when playback reaches the end.
@property(nonatomic, copy, nullable) void (^onEnd)(void);

@property(nonatomic, readonly) NSString* formatName;
@property(nonatomic, readonly) NSString* videoCodec;
@property(nonatomic, readonly) NSSize videoSize;
@property(nonatomic, readonly) double frameRate;
@property(nonatomic, readonly) NSString* colorPrimaries;
@property(nonatomic, readonly) NSString* colorTransfer;
@property(nonatomic, readonly) NSString* colorMatrix;
@property(nonatomic, readonly) BOOL hdr;
// Becomes YES once VideoToolbox has produced a frame.
@property(nonatomic, readonly) BOOL hardwareDecoding;
@property(nonatomic, readonly) NSString* audioCodec;
@property(nonatomic, readonly) int sampleRate;
@property(nonatomic, readonly) int channels;
@property(nonatomic, readonly) int bitsPerSample;
// Container and stream fields as {name, value} pairs, e.g. "track-list / video 0 / codec".
@property(nonatomic, readonly) NSArray<NSArray<NSString*>*>* metadata;

- (BOOL)prepareToPlay;
- (BOOL)play;
- (void)pause;
- (void)stop;
- (void)stepFrame:(BOOL)backwards;
@end

NS_ASSUME_NONNULL_END
