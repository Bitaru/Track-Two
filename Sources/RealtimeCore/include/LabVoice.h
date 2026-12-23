#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LabVoice LabVoice;
typedef struct {
    double input_rate, output_rate, correction_ppm, peak;
    uint64_t accepted_frames, rendered_frames, nonzero_frames, underflows, overflows;
    uint64_t dropped_frames, discontinuities;
    uint32_t queued_frames, high_water_frames, capacity_frames;
    int32_t invalidated;
} LabVoiceSnapshot;

// One producer calls push and one consumer calls render for this immutable generation.
// Control calls may run concurrently with either callback. Disabling or invalidating
// discards old-generation samples; invalidation is permanent. A render already in
// progress is cleared if it observes a control change before returning.
// Push returns 1 for an accepted block, 0 when muted, invalidated, or full, and -1
// for malformed input. On a full queue the entire block is dropped; the consumer
// flushes the old queue and reprimes. Active render frames consume the finite
// budget, including priming silence; muted frames do not consume it.
// Each user holds a reference until its callbacks have stopped. Retain requires an
// existing live reference; release the last reference only after all users stop.
LabVoice *lab_voice_create(double input_rate, double output_rate, double limit_seconds);
void lab_voice_retain(LabVoice *voice);
// Permanently claims this generation for one output attachment. Returns 1 once,
// otherwise 0. Direct render callers must still honor the single-consumer rule.
int32_t lab_voice_claim_output(LabVoice *voice);
void lab_voice_release(LabVoice *voice);
void lab_voice_enable(LabVoice *voice, int32_t active);
// Activate a silent, valid lane with a 100 ms output delay. Allocates on the
// caller's thread on first use; returns output frames, or zero on rejection.
uint32_t lab_voice_enable_shifted(LabVoice *voice);
void lab_voice_invalidate(LabVoice *voice);
// Poll after disabling or invalidating, without concurrently re-enabling.
// True means callbacks from the active epoch cannot publish further signal stats.
// Muted callbacks can still publish silent rendered-frame counts.
int32_t lab_voice_quiescent(const LabVoice *voice);
int32_t lab_voice_push(LabVoice *voice, const void *data, uint32_t frames, int32_t float32);
int32_t lab_voice_render(LabVoice *voice, float *interleaved, uint32_t frames, uint32_t channels);
double lab_voice_output_rate(const LabVoice *voice);
void lab_voice_snapshot(const LabVoice *voice, LabVoiceSnapshot *snapshot);

// Optional, lane-local timing. Allocate once before attaching either callback.
// Tag the first input frame of each accepted block. Host times are mach absolute
// ticks; zero is unavailable. An unmatched tag has no commit time. The unit
// timestamp denotes frame zero of the render cycle, not acoustic playback.
typedef struct {
    uint64_t position, epoch;
    uint64_t capture, delivery, enqueue, commit, unit;
    double weight, rate_scalar;
    uint32_t offset, delay_frames;
} LabVoiceTiming;
int32_t lab_voice_prepare_timing(LabVoice *voice, uint32_t capacity);
// Pass enqueue=0 to sample the clock at publication; nonzero injects a test clock.
int32_t lab_voice_push_timed(LabVoice *voice, const void *data, uint32_t frames, int32_t float32,
                             uint64_t capture, uint64_t delivery, uint64_t enqueue);
// Control only, after disabling and settling. Consume this interval once. Borrow
// the returned records until reactivation or release. NULL when unavailable.
const LabVoiceTiming *lab_voice_take_timing(LabVoice *voice, uint32_t *count, uint64_t *lost);

#ifdef __cplusplus
}
#endif
