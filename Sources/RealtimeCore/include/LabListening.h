#pragma once
#include "LabVoice.h"
#include <CoreAudio/CoreAudio.h>

#ifdef __cplusplus
extern "C" {
#endif

// Control calls are serialized. Install once on a pristine lane, before any
// callback or output attachment. Copies finite interleaved stereo samples;
// One frame through 30 seconds at source rates from 8 kHz through 192 kHz.
int32_t lab_voice_prepare_media(LabVoice *v, const float *stereo, uint32_t frames, double sample_rate);
// Finite gains are clamped to 0...1; nonfinite gains become zero. Mute drops
// partner speech rather than buffering it, but does not stop media playback.
void lab_voice_set_mix(LabVoice *v, float movie, float partner, int32_t ducking, int32_t muted);
// Source frames consumed, clamped to the installed clip length.
uint32_t lab_voice_media_frames(const LabVoice *v);

typedef struct LabMacAudio LabMacAudio;
typedef struct {
    uint64_t callbacks, frames, signal_frames, invalid_blocks;
} LabMacAudioStats;
typedef struct {
    uint64_t consumed_frames, signal_frames, underflows, overflows, dropped_frames, ducked_frames;
    // Output frames evaluated, including silent media. Enabled tracks the switch,
    // threshold counts pre-gain partner levels, and trigger counts hold refreshes.
    uint64_t duck_observed_frames, duck_enabled_frames, partner_threshold_frames, duck_trigger_frames;
} LabMacLaneStats;

// Control calls are serialized. Destroy only after the IOProc can no longer run.
LabMacAudio *lab_mac_audio_create(void);
void lab_mac_audio_destroy(LabMacAudio *capture);
int32_t lab_mac_audio_bind(LabMacAudio *capture, LabVoice *toA, LabVoice *toB, double rate);
void lab_mac_audio_stop(LabMacAudio *capture);
// After stop, detach the retired pair only if its callback readers are quiescent.
// Returns 1 once ready for a new bind; 0 means no stopped binding or still busy.
// Retry busy results on the control thread. Statistics remain cumulative.
int32_t lab_mac_audio_rearm(LabMacAudio *capture);
OSStatus lab_mac_audio_io(AudioObjectID device, const AudioTimeStamp *now, const AudioBufferList *input,
                          const AudioTimeStamp *input_time, AudioBufferList *output, const AudioTimeStamp *output_time,
                          void *context);
AudioDeviceIOProc lab_mac_audio_callback(void);
LabMacAudioStats lab_mac_audio_stats(const LabMacAudio *capture);
LabMacLaneStats lab_voice_stream_stats(const LabVoice *voice);

#ifdef __cplusplus
}
#endif
