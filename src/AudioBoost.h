#pragma once
#import <AVFoundation/AVFoundation.h>
#include <atomic>
#include <memory>

namespace mvista {
// AVPlayer caps volume at 1. This attaches an audio processing tap to every audio track of the item that multiplies
// the samples by the returned gain (clipped at full scale), so the volume slider can go above 100%. The gain is read
// on the audio thread and may be changed at any time; 1 leaves the audio untouched. Returns null when the asset has
// no audio track or the tap cannot be created; playback then simply stays capped at 100%.
std::shared_ptr<std::atomic<float>> attachAudioBoost(AVPlayerItem* item, AVAsset* asset);
}
