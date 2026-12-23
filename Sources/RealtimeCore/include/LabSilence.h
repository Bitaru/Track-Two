#pragma once
#include <CoreAudio/CoreAudio.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LabSilence LabSilence;
typedef struct LabVoice LabVoice;
typedef struct {
    uint64_t callbacks, frames;
    double rate;
    uint32_t channels;
    int32_t status;
} LabSilenceSnapshot;

// Control calls are serialized by the caller. Totals cover the lifetime of the sink.
typedef enum {
    LabSilenceStageSetup,
    LabSilenceStageBinding,
    LabSilenceStageReadback,
    LabSilenceStageFormat,
    LabSilenceStageCallback,
    LabSilenceStageInitialization,
    LabSilenceStageValidation,
    LabSilenceStageStart
} LabSilenceStage;
LabSilence *lab_silence_create(uint32_t device, int32_t *status);
LabSilence *lab_silence_create_direct(uint32_t device, int32_t *status, LabSilenceStage *stage,
                                      int32_t *cleanup_status);
int32_t lab_silence_start(LabSilence *sink);
int32_t lab_silence_start_direct(LabSilence *sink, LabSilenceStage *stage, int32_t *cleanup_status);
// Attach once to a running sink. The sink retains the lane until stop or destroy.
int32_t lab_silence_attach_voice(LabSilence *sink, LabVoice *voice);
int32_t lab_silence_snapshot(LabSilence *sink, LabSilenceSnapshot *snapshot);
int32_t lab_silence_stop(LabSilence *sink);
void lab_silence_destroy(LabSilence *sink);
// Consumes the pointer only when callbacks can no longer access it.
int32_t lab_silence_dispose_checked(LabSilence **sink);

// Device-free entry points use the same render path. The caller owns all buffers.
LabSilence *lab_silence_test_create(uint32_t channels, uint32_t max_frames, uint32_t noninterleaved);
LabSilence *lab_silence_test_create_with_rate(uint32_t channels, uint32_t max_frames, uint32_t noninterleaved,
                                              double rate);
int32_t lab_silence_test_render(LabSilence *sink, AudioBufferList *buffers, size_t list_bytes, uint32_t frames,
                                uint32_t *flags);
// Inject host ticks and an optional route change just before the final output decision.
int32_t lab_silence_test_render_timed(LabSilence *sink, AudioBufferList *buffers, size_t list_bytes, uint32_t frames,
                                      uint32_t *flags, const AudioTimeStamp *time, uint64_t commit, int32_t close);
void lab_silence_test_device_changed(LabSilence *sink);
#ifdef __cplusplus
}
#endif
