#pragma once
#include <stdint.h>
#include <CoreAudio/CoreAudio.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LabCapture LabCapture;

// Monotonic totals for one capture generation. Host times and gaps use mach host ticks;
// sample_time is the last valid Core Audio sample time. Peak and RMS cover all
// successful samples since creation. Timestamp validity is explicit.
typedef struct {
    uint64_t generation, callbacks, render_successes, frames, zero_frames;
    uint64_t render_errors, oversized_buffers, malformed_buffers;
    uint64_t last_host_time, max_callback_gap;
    double last_sample_time, peak, rms;
    uint32_t has_host_time, has_sample_time, property_changed;
    int32_t last_render_status;
} LabCaptureSnapshot;

// Coherent totals for exactly two Float32 channels; valid is zero if the
// format is not a pair or a concurrent publication prevented a bounded read.
typedef struct {
    uint64_t frames, buffers, first_nonzero, second_nonzero;
    double first_sum_squares, second_sum_squares;
    uint32_t valid;
} LabCapturePairSnapshot;

// Each optional property carries its own OSStatus; values are meaningful only on
// noErr. Stream latency is the maximum across input streams, or its read error.
typedef struct {
    AudioStreamBasicDescription hardware_format, client_format;
    int32_t hardware_format_status, client_format_status;
    double nominal_rate;
    int32_t nominal_rate_status;
    uint32_t channels, buffer_frames, device_latency, stream_latency, safety_offset;
    int32_t channels_status, buffer_frames_status, device_latency_status;
    int32_t stream_latency_status, safety_offset_status;
} LabCaptureHardwareSnapshot;

// Control calls must be serialized by the caller. Creation reports the failing
// OSStatus and operation through status and lab_capture_last_create_operation().
// A successful create owns a device-bound, initialized, stopped unit.
LabCapture *lab_capture_create(uint32_t device_id, int32_t *status);
const char *lab_capture_last_create_operation(void);
int32_t lab_capture_start(LabCapture *capture);
int32_t lab_capture_stop(LabCapture *capture);
void lab_capture_destroy(LabCapture *capture);
// On the control thread, also checks the current AUHAL formats against the
// formats fixed at creation. A notification, mismatch, or failed format query
// marks property_changed; callers must stop using the capture when it is set.
LabCaptureSnapshot lab_capture_snapshot(const LabCapture *capture);
LabCapturePairSnapshot lab_capture_pair_snapshot(const LabCapture *capture);
LabCaptureHardwareSnapshot lab_capture_hardware_snapshot(const LabCapture *capture);

// Pure bounded telemetry path for software tests; no device is opened. The
// buffer list and each payload remain owned by the caller during this call.
LabCapture *lab_capture_test_create(uint32_t channels, uint32_t max_frames, uint32_t noninterleaved);
// Exercises a notification copied before teardown and delivered afterward.
int32_t lab_capture_test_listener_teardown(void);
int32_t lab_capture_test_ingest(LabCapture *capture, const AudioBufferList *buffers,
                                uint32_t list_bytes, uint32_t frames,
                                uint64_t host_time, double sample_time);

#ifdef __cplusplus
}
#endif
