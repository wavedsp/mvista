#import "AudioBoost.h"

#import <MediaToolbox/MediaToolbox.h>

#include <algorithm>

namespace mvista {
namespace {

struct TapState {
    std::shared_ptr<std::atomic<float>> gain;
    std::atomic<bool> floatSamples{false};
};

void tapInit(MTAudioProcessingTapRef, void* clientInfo, void** tapStorageOut) { *tapStorageOut = clientInfo; }

void tapFinalize(MTAudioProcessingTapRef tap) { delete static_cast<TapState*>(MTAudioProcessingTapGetStorage(tap)); }

void tapPrepare(MTAudioProcessingTapRef tap, CMItemCount, const AudioStreamBasicDescription* format)
{
    // AVFoundation normally hands taps canonical 32-bit float PCM; anything else passes through unchanged.
    static_cast<TapState*>(MTAudioProcessingTapGetStorage(tap))->floatSamples =
        format && format->mFormatID == kAudioFormatLinearPCM && (format->mFormatFlags & kAudioFormatFlagIsFloat) &&
        format->mBitsPerChannel == 32;
}

void tapUnprepare(MTAudioProcessingTapRef) {}

void tapProcess(MTAudioProcessingTapRef tap, CMItemCount frames, MTAudioProcessingTapFlags, AudioBufferList* buffers,
                CMItemCount* framesOut, MTAudioProcessingTapFlags* flagsOut)
{
    if (MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, nullptr, framesOut) != noErr) return;
    const auto* state = static_cast<TapState*>(MTAudioProcessingTapGetStorage(tap));
    const float gain = state->gain->load(std::memory_order_relaxed);
    if (gain <= 1 || !state->floatSamples) return;
    for (UInt32 b = 0; b < buffers->mNumberBuffers; ++b) {
        auto* samples = static_cast<float*>(buffers->mBuffers[b].mData);
        const UInt32 count = buffers->mBuffers[b].mDataByteSize / sizeof(float);
        for (UInt32 i = 0; samples && i < count; ++i) samples[i] = std::clamp(samples[i] * gain, -1.0f, 1.0f);
    }
}

} // namespace

std::shared_ptr<std::atomic<float>> attachAudioBoost(AVPlayerItem* item, AVAsset* asset)
{
    NSArray<AVAssetTrack*>* tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    if (!item || tracks.count == 0) return nullptr;
    auto gain = std::make_shared<std::atomic<float>>(1.0f);
    NSMutableArray<AVAudioMixInputParameters*>* inputs = [NSMutableArray array];
    for (AVAssetTrack* track in tracks) {
        // The tap owns its state: tapFinalize deletes it when AVFoundation releases the tap.
        auto* state = new TapState{gain};
        MTAudioProcessingTapCallbacks callbacks{};
        callbacks.version = kMTAudioProcessingTapCallbacksVersion_0;
        callbacks.clientInfo = state;
        callbacks.init = tapInit;
        callbacks.finalize = tapFinalize;
        callbacks.prepare = tapPrepare;
        callbacks.unprepare = tapUnprepare;
        callbacks.process = tapProcess;
        MTAudioProcessingTapRef tap = nullptr;
        if (MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) != noErr ||
            !tap) {
            // A created tap frees the state in tapFinalize; without one the state is still ours.
            if (tap) CFRelease(tap);
            else delete state;
            continue;
        }
        AVMutableAudioMixInputParameters* input = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
        input.audioTapProcessor = tap;
        CFRelease(tap);
        [inputs addObject:input];
    }
    if (inputs.count == 0) return nullptr;
    AVMutableAudioMix* mix = [AVMutableAudioMix audioMix];
    mix.inputParameters = inputs;
    item.audioMix = mix;
    return gain;
}

} // namespace mvista
