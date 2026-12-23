#include "LabCapture.h"
#include <AudioUnit/AudioUnit.h>
#include <CoreServices/CoreServices.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <sched.h>
#include <Block.h>
#include <dispatch/dispatch.h>

typedef dispatch_data_t ListenerOwner __attribute__((NSObject));

typedef struct {
    _Atomic uint32_t changed;
} ListenerState;

struct StreamListener {
    AudioStreamID stream;
    AudioObjectPropertyAddress address;
};

struct LabCapture {
    AudioUnit unit;
    AudioDeviceID device;
    AudioStreamBasicDescription hardware, client;
    AudioBufferList *buffers;
    void *storage;
    uint32_t max_frames, channels, noninterleaved, listeners;
    bool started, test_only;
    uint64_t generation;
    _Atomic uint32_t active, changed;
    dispatch_queue_t listener_queue;
    AudioObjectPropertyListenerBlock listener_block;
    ListenerOwner listener_owner;
    ListenerState *listener_state;
    struct StreamListener *stream_listeners;
    uint32_t stream_listener_count;
    _Atomic uint64_t callbacks, successes, frames, zeros, errors, oversized, malformed;
    _Atomic uint64_t host, gap, sample_bits, peak_bits, sum_bits, sample_count;
    _Atomic uint32_t has_host, has_sample;
    _Atomic int32_t last_error;
    _Atomic uint64_t pair_sequence, pair_frames, pair_buffers;
    _Atomic uint64_t pair_first_nonzero, pair_second_nonzero;
    _Atomic uint64_t pair_first_sum, pair_second_sum;
};

static _Atomic uint64_t next_generation = 1;
static _Thread_local const char *create_operation = "none";
static const AudioObjectPropertyAddress listener_addresses[] = {
    { kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
    { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
    { kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput, kAudioObjectPropertyElementMain },
    { kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
};
static uint64_t bits(double x) { uint64_t v; memcpy(&v, &x, sizeof v); return v; }
static double number(uint64_t v) { double x; memcpy(&x, &v, sizeof x); return x; }
static void maximum(_Atomic uint64_t *p, uint64_t value) {
    uint64_t old = atomic_load_explicit(p, memory_order_relaxed);
    while (old < value && !atomic_compare_exchange_weak_explicit(p, &old, value, memory_order_relaxed, memory_order_relaxed)) {}
}
// A copied listener owns the dispatch data, which in turn owns its state. This
// remains true even if Core Audio has already copied a notification when the
// listener is removed and the queue is drained.
static bool setup_listener(LabCapture *c) {
    ListenerState *state = calloc(1, sizeof *state);
    if (!state) return false;
    c->listener_queue = dispatch_queue_create("intercom.capture.listeners", DISPATCH_QUEUE_SERIAL);
    if (!c->listener_queue) { free(state); return false; }
    c->listener_owner = dispatch_data_create(state, sizeof *state, c->listener_queue, ^{
        free(state);
    });
    if (!c->listener_owner) { free(state); return false; }
    c->listener_state = state;
    ListenerOwner owner = c->listener_owner;
    c->listener_block = Block_copy(^(UInt32 count, const AudioObjectPropertyAddress *addresses) {
        (void)count; (void)addresses; (void)owner;
        atomic_store_explicit(&state->changed, 1, memory_order_release);
    });
    return c->listener_block != NULL;
}

static bool same_format(const AudioStreamBasicDescription *a, const AudioStreamBasicDescription *b) {
    return a->mSampleRate == b->mSampleRate && a->mFormatID == b->mFormatID &&
        a->mFormatFlags == b->mFormatFlags && a->mBytesPerPacket == b->mBytesPerPacket &&
        a->mFramesPerPacket == b->mFramesPerPacket && a->mBytesPerFrame == b->mBytesPerFrame &&
        a->mChannelsPerFrame == b->mChannelsPerFrame && a->mBitsPerChannel == b->mBitsPerChannel;
}
static int32_t ingest(LabCapture *c, const AudioBufferList *list, size_t list_bytes, uint32_t frames) {
    if (frames > c->max_frames) { atomic_fetch_add(&c->oversized, 1); return kAudio_ParamError; }
    size_t base = offsetof(AudioBufferList, mBuffers);
    if (!list || list_bytes < base || list->mNumberBuffers != (c->noninterleaved ? c->channels : 1) ||
        list->mNumberBuffers > (list_bytes - base) / sizeof(AudioBuffer)) {
        atomic_fetch_add(&c->malformed, 1); return kAudio_ParamError;
    }
    double sum = 0, peak = 0, pair_sum[2] = {0, 0};
    uint64_t count = 0, pair_nonzero[2] = {0, 0};
    for (uint32_t i = 0; i < list->mNumberBuffers; ++i) {
        const AudioBuffer *b = &list->mBuffers[i];
        uint32_t channels = c->noninterleaved ? 1 : c->channels;
        size_t samples = (size_t)frames * channels;
        if (b->mNumberChannels != channels || samples > UINT32_MAX / sizeof(float) ||
            b->mDataByteSize < samples * sizeof(float) || (samples && !b->mData)) {
            atomic_fetch_add(&c->malformed, 1); return kAudio_ParamError;
        }
        const float *data = b->mData;
        for (size_t j = 0; j < samples; ++j) {
            double x = data[j];
            if (!isfinite(x)) { atomic_fetch_add(&c->malformed, 1); return kAudio_ParamError; }
            double a = fabs(x); if (a > peak) peak = a;
            sum += x * x;
            if (c->channels == 2) {
                uint32_t channel = c->noninterleaved ? i : (uint32_t)(j % 2);
                pair_sum[channel] += x * x;
                pair_nonzero[channel] += x != 0;
            }
        }
        count += samples;
    }
    if (c->channels == 2) {
        // One render writer publishes only complete validated blocks. Readers
        // reject an in-progress or changed sequence rather than waiting.
        atomic_fetch_add(&c->pair_sequence, 1);
        atomic_fetch_add(&c->pair_frames, frames);
        atomic_fetch_add(&c->pair_buffers, 1);
        atomic_fetch_add(&c->pair_first_nonzero, pair_nonzero[0]);
        atomic_fetch_add(&c->pair_second_nonzero, pair_nonzero[1]);
        atomic_store(&c->pair_first_sum, bits(number(atomic_load(&c->pair_first_sum)) + pair_sum[0]));
        atomic_store(&c->pair_second_sum, bits(number(atomic_load(&c->pair_second_sum)) + pair_sum[1]));
        atomic_fetch_add(&c->pair_sequence, 1);
    }
    atomic_fetch_add(&c->successes, 1);
    atomic_fetch_add(&c->frames, frames);
    if (!frames) atomic_fetch_add(&c->zeros, 1);
    double old_peak = number(atomic_load(&c->peak_bits));
    if (peak > old_peak) atomic_store(&c->peak_bits, bits(peak));
    atomic_store(&c->sum_bits, bits(number(atomic_load(&c->sum_bits)) + sum));
    atomic_fetch_add(&c->sample_count, count);
    return noErr;
}
static void timestamp(LabCapture *c, const AudioTimeStamp *ts) {
    if (ts->mFlags & kAudioTimeStampHostTimeValid) {
        uint64_t previous = atomic_exchange(&c->host, ts->mHostTime);
        if (atomic_exchange(&c->has_host, 1) && ts->mHostTime >= previous)
            maximum(&c->gap, ts->mHostTime - previous);
    }
    if (ts->mFlags & kAudioTimeStampSampleTimeValid) {
        atomic_store(&c->sample_bits, bits(ts->mSampleTime));
        atomic_store(&c->has_sample, 1);
    }
}
static OSStatus callback(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                         UInt32 bus, UInt32 frames, AudioBufferList *ignored) {
    (void)bus; (void)ignored;
    LabCapture *c = ref;
    atomic_fetch_add(&c->active, 1);
    atomic_fetch_add(&c->callbacks, 1);
    timestamp(c, ts);
    OSStatus status = noErr;
    if (frames > c->max_frames) {
        atomic_fetch_add(&c->oversized, 1); status = kAudio_ParamError;
    } else {
        uint32_t n = c->noninterleaved ? c->channels : 1;
        for (uint32_t i = 0; i < n; ++i)
            c->buffers->mBuffers[i].mDataByteSize = frames * (c->noninterleaved ? 1 : c->channels) * sizeof(float);
        status = AudioUnitRender(c->unit, flags, ts, 1, frames, c->buffers);
        if (status == noErr)
            status = ingest(c, c->buffers, offsetof(AudioBufferList, mBuffers) + n * sizeof(AudioBuffer), frames);
    }
    if (status != noErr) { atomic_fetch_add(&c->errors, 1); atomic_store(&c->last_error, status); }
    atomic_fetch_sub(&c->active, 1);
    return status;
}
static bool allocate_buffers(LabCapture *c) {
    uint32_t n = c->noninterleaved ? c->channels : 1;
    if (!n || !c->max_frames || (size_t)c->max_frames > UINT32_MAX / sizeof(float) / c->channels) return false;
    c->buffers = calloc(1, offsetof(AudioBufferList, mBuffers) + n * sizeof(AudioBuffer));
    size_t total = (size_t)c->max_frames * c->channels * sizeof(float);
    c->storage = calloc(1, total);
    if (!c->buffers || !c->storage) return false;
    c->buffers->mNumberBuffers = n;
    size_t per = total / n;
    for (uint32_t i = 0; i < n; ++i) {
        c->buffers->mBuffers[i].mNumberChannels = c->noninterleaved ? 1 : c->channels;
        c->buffers->mBuffers[i].mDataByteSize = (UInt32)per;
        c->buffers->mBuffers[i].mData = (char *)c->storage + i * per;
    }
    return true;
}
const char *lab_capture_last_create_operation(void) { return create_operation; }
LabCapture *lab_capture_create(uint32_t device_id, int32_t *status_out) {
    OSStatus status = noErr;
    if (device_id == kAudioObjectUnknown) {
        create_operation = "validate device";
        if (status_out) *status_out = kAudio_ParamError;
        return NULL;
    }
    LabCapture *c = calloc(1, sizeof *c);
    create_operation = "allocate capture";
    if (!c) { if (status_out) *status_out = memFullErr; return NULL; }
    c->device = device_id;
    c->generation = atomic_fetch_add(&next_generation, 1);
    AudioComponentDescription desc = { kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple, 0, 0 };
    AudioComponent component = AudioComponentFindNext(NULL, &desc);
    if (!component) { status = kAudio_ParamError; create_operation = "find AUHAL"; goto fail; }
#define TRY(op, expr) do { create_operation = op; status = (expr); if (status != noErr) goto fail; } while (0)
    TRY("create AUHAL", AudioComponentInstanceNew(component, &c->unit));
    UInt32 one = 1, zero = 0;
    TRY("enable input", AudioUnitSetProperty(c->unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, sizeof one));
    TRY("disable output", AudioUnitSetProperty(c->unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, sizeof zero));
    TRY("bind device", AudioUnitSetProperty(c->unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &c->device, sizeof c->device));
    UInt32 size = sizeof c->hardware;
    TRY("read hardware format", AudioUnitGetProperty(c->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &c->hardware, &size));
    c->channels = c->hardware.mChannelsPerFrame;
    if (!c->channels || c->channels > UINT32_MAX / sizeof(float) || c->hardware.mSampleRate <= 0) { status = kAudio_ParamError; create_operation = "validate hardware format"; goto fail; }
    c->client = (AudioStreamBasicDescription){ .mSampleRate = c->hardware.mSampleRate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = sizeof(float) * c->channels, .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(float) * c->channels, .mChannelsPerFrame = c->channels, .mBitsPerChannel = 32 };
    TRY("set client format", AudioUnitSetProperty(c->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &c->client, sizeof c->client));
    size = sizeof c->client;
    TRY("read client format", AudioUnitGetProperty(c->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &c->client, &size));
    c->noninterleaved = !!(c->client.mFormatFlags & kAudioFormatFlagIsNonInterleaved);
    if (c->client.mFormatID != kAudioFormatLinearPCM || !(c->client.mFormatFlags & kAudioFormatFlagIsFloat) ||
        c->client.mBitsPerChannel != 32 || c->client.mChannelsPerFrame != c->channels ||
        c->client.mBytesPerFrame != sizeof(float) * (c->noninterleaved ? 1 : c->channels)) {
        status = kAudio_ParamError; create_operation = "validate client format"; goto fail;
    }
    size = sizeof c->max_frames;
    TRY("read maximum frames", AudioUnitGetProperty(c->unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &c->max_frames, &size));
    create_operation = "allocate render buffers";
    if (!allocate_buffers(c)) { status = memFullErr; goto fail; }
    AURenderCallbackStruct cb = { callback, c };
    TRY("set input callback", AudioUnitSetProperty(c->unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &cb, sizeof cb));
    create_operation = "allocate listener";
    if (!setup_listener(c)) { status = memFullErr; goto fail; }
    for (size_t i = 0; i < sizeof listener_addresses / sizeof listener_addresses[0]; ++i) {
        TRY("add device listener", AudioObjectAddPropertyListenerBlock(c->device, &listener_addresses[i], c->listener_queue, c->listener_block));
        ++c->listeners;
    }
    AudioObjectPropertyAddress streams_address = { kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput, kAudioObjectPropertyElementMain };
    UInt32 stream_bytes = 0;
    TRY("read input streams", AudioObjectGetPropertyDataSize(c->device, &streams_address, 0, NULL, &stream_bytes));
    if (!stream_bytes || stream_bytes % sizeof(AudioStreamID)) { status = kAudio_ParamError; create_operation = "validate input streams"; goto fail; }
    AudioStreamID *streams = malloc(stream_bytes);
    if (!streams) { status = memFullErr; create_operation = "allocate input streams"; goto fail; }
    create_operation = "read input streams";
    UInt32 stream_capacity = stream_bytes;
    status = AudioObjectGetPropertyData(c->device, &streams_address, 0, NULL, &stream_bytes, streams);
    if (status != noErr || !stream_bytes || stream_bytes > stream_capacity || stream_bytes % sizeof(AudioStreamID)) {
        free(streams);
        if (status == noErr) status = kAudio_ParamError;
        goto fail;
    }
    uint32_t stream_count = stream_bytes / sizeof(AudioStreamID);
    c->stream_listeners = calloc((size_t)stream_count * 2, sizeof *c->stream_listeners);
    if (!c->stream_listeners) { free(streams); status = memFullErr; create_operation = "allocate stream listeners"; goto fail; }
    for (uint32_t i = 0; i < stream_count; ++i) {
        const AudioObjectPropertySelector selectors[] = { kAudioStreamPropertyVirtualFormat, kAudioStreamPropertyPhysicalFormat };
        for (size_t j = 0; j < 2; ++j) {
            struct StreamListener *entry = &c->stream_listeners[c->stream_listener_count];
            entry->stream = streams[i];
            entry->address = (AudioObjectPropertyAddress){ selectors[j], kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
            create_operation = "add stream format listener";
            status = AudioObjectAddPropertyListenerBlock(entry->stream, &entry->address, c->listener_queue, c->listener_block);
            if (status != noErr) { free(streams); goto fail; }
            ++c->stream_listener_count;
        }
    }
    free(streams);
    TRY("initialize AUHAL", AudioUnitInitialize(c->unit));
    create_operation = "none";
    if (status_out) *status_out = noErr;
    return c;
fail:
    if (status_out) *status_out = status;
    lab_capture_destroy(c);
    return NULL;
#undef TRY
}
int32_t lab_capture_start(LabCapture *c) {
    if (!c || c->test_only) return kAudio_ParamError;
    if (c->started) return noErr;
    OSStatus s = AudioOutputUnitStart(c->unit);
    if (s == noErr) c->started = true;
    return s;
}
int32_t lab_capture_stop(LabCapture *c) {
    if (!c) return kAudio_ParamError;
    if (!c->started) return noErr;
    OSStatus s = AudioOutputUnitStop(c->unit);
    if (s != noErr) return s;
    c->started = false;
    while (atomic_load(&c->active)) sched_yield();
    return noErr;
}
void lab_capture_destroy(LabCapture *c) {
    if (!c) return;
    if (c->unit) {
        (void)lab_capture_stop(c);
        AudioUnitUninitialize(c->unit);
        AudioComponentInstanceDispose(c->unit);
    }
    for (uint32_t i = 0; i < c->stream_listener_count; ++i)
        AudioObjectRemovePropertyListenerBlock(c->stream_listeners[i].stream, &c->stream_listeners[i].address, c->listener_queue, c->listener_block);
    for (uint32_t i = 0; i < c->listeners; ++i)
        AudioObjectRemovePropertyListenerBlock(c->device, &listener_addresses[i], c->listener_queue, c->listener_block);
    if (c->listener_queue) dispatch_sync(c->listener_queue, ^{});
    if (c->listener_block) Block_release(c->listener_block);
    if (c->listener_owner) dispatch_release(c->listener_owner);
    if (c->listener_queue) dispatch_release(c->listener_queue);
    while (atomic_load(&c->active)) sched_yield();
    free(c->stream_listeners); free(c->buffers); free(c->storage); free(c);
}
LabCaptureSnapshot lab_capture_snapshot(const LabCapture *c) {
    LabCaptureSnapshot s = {0};
    if (!c) return s;
    s.generation = c->generation; s.callbacks = atomic_load(&c->callbacks);
    s.render_successes = atomic_load(&c->successes); s.frames = atomic_load(&c->frames);
    s.zero_frames = atomic_load(&c->zeros); s.render_errors = atomic_load(&c->errors);
    s.oversized_buffers = atomic_load(&c->oversized); s.malformed_buffers = atomic_load(&c->malformed);
    s.last_host_time = atomic_load(&c->host); s.max_callback_gap = atomic_load(&c->gap);
    s.last_sample_time = number(atomic_load(&c->sample_bits)); s.peak = number(atomic_load(&c->peak_bits));
    uint64_t n = atomic_load(&c->sample_count);
    s.rms = n ? sqrt(number(atomic_load(&c->sum_bits)) / n) : 0;
    s.has_host_time = atomic_load(&c->has_host); s.has_sample_time = atomic_load(&c->has_sample);
    s.property_changed = atomic_load_explicit(&c->changed, memory_order_acquire);
    if (c->listener_state && atomic_load_explicit(&c->listener_state->changed, memory_order_acquire))
        s.property_changed = 1;
    if (c->unit) {
        AudioStreamBasicDescription hardware, client;
        UInt32 size = sizeof hardware;
        OSStatus hardware_status = AudioUnitGetProperty(c->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size);
        size = sizeof client;
        OSStatus client_status = AudioUnitGetProperty(c->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client, &size);
        if (hardware_status != noErr || client_status != noErr ||
            !same_format(&hardware, &c->hardware) || !same_format(&client, &c->client)) {
            atomic_store_explicit(&c->listener_state->changed, 1, memory_order_release);
            s.property_changed = 1;
        }
    }
    s.last_render_status = atomic_load(&c->last_error);
    return s;
}
LabCapturePairSnapshot lab_capture_pair_snapshot(const LabCapture *c) {
    LabCapturePairSnapshot s = {0};
    if (!c || c->channels != 2) return s;
    for (unsigned attempt = 0; attempt < 4; ++attempt) {
        uint64_t sequence = atomic_load(&c->pair_sequence);
        if (sequence & 1) continue;
        s.frames = atomic_load(&c->pair_frames);
        s.buffers = atomic_load(&c->pair_buffers);
        s.first_nonzero = atomic_load(&c->pair_first_nonzero);
        s.second_nonzero = atomic_load(&c->pair_second_nonzero);
        s.first_sum_squares = number(atomic_load(&c->pair_first_sum));
        s.second_sum_squares = number(atomic_load(&c->pair_second_sum));
        if (atomic_load(&c->pair_sequence) == sequence) {
            s.valid = 1;
            return s;
        }
    }
    return (LabCapturePairSnapshot){0};
}
static OSStatus property(AudioObjectID object, AudioObjectPropertySelector selector, AudioObjectPropertyScope scope, void *value, UInt32 size) {
    AudioObjectPropertyAddress a = { selector, scope, kAudioObjectPropertyElementMain };
    return AudioObjectGetPropertyData(object, &a, 0, NULL, &size, value);
}
LabCaptureHardwareSnapshot lab_capture_hardware_snapshot(const LabCapture *c) {
    LabCaptureHardwareSnapshot s = {0};
    if (!c || !c->unit) {
        s.hardware_format_status = s.client_format_status = s.nominal_rate_status = s.channels_status =
        s.buffer_frames_status = s.device_latency_status = s.stream_latency_status = s.safety_offset_status = kAudio_ParamError;
        return s;
    }
    UInt32 size = sizeof s.hardware_format;
    s.hardware_format_status = AudioUnitGetProperty(c->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &s.hardware_format, &size);
    size = sizeof s.client_format;
    s.client_format_status = AudioUnitGetProperty(c->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &s.client_format, &size);
    s.channels_status = s.hardware_format_status;
    if (!s.channels_status) s.channels = s.hardware_format.mChannelsPerFrame;
    s.nominal_rate_status = property(c->device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, &s.nominal_rate, sizeof s.nominal_rate);
    s.buffer_frames_status = property(c->device, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, &s.buffer_frames, sizeof s.buffer_frames);
    s.device_latency_status = property(c->device, kAudioDevicePropertyLatency, kAudioDevicePropertyScopeInput, &s.device_latency, sizeof s.device_latency);
    s.safety_offset_status = property(c->device, kAudioDevicePropertySafetyOffset, kAudioDevicePropertyScopeInput, &s.safety_offset, sizeof s.safety_offset);
    AudioObjectPropertyAddress a = { kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput, kAudioObjectPropertyElementMain };
    UInt32 bytes = 0;
    s.stream_latency_status = AudioObjectGetPropertyDataSize(c->device, &a, 0, NULL, &bytes);
    if (!s.stream_latency_status) {
        if (!bytes || bytes % sizeof(AudioStreamID)) s.stream_latency_status = kAudio_ParamError;
        else {
            AudioStreamID *streams = malloc(bytes);
            if (!streams) s.stream_latency_status = memFullErr;
            else {
                s.stream_latency_status = AudioObjectGetPropertyData(c->device, &a, 0, NULL, &bytes, streams);
                if (!s.stream_latency_status && (!bytes || bytes % sizeof(AudioStreamID))) s.stream_latency_status = kAudio_ParamError;
                for (UInt32 i = 0; !s.stream_latency_status && i < bytes / sizeof(AudioStreamID); ++i) {
                    UInt32 latency = 0;
                    s.stream_latency_status = property(streams[i], kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal, &latency, sizeof latency);
                    if (latency > s.stream_latency) s.stream_latency = latency;
                }
                free(streams);
            }
        }
    }
    return s;
}
LabCapture *lab_capture_test_create(uint32_t channels, uint32_t max_frames, uint32_t noninterleaved) {
    if (!channels || !max_frames) return NULL;
    LabCapture *c = calloc(1, sizeof *c);
    if (!c) return NULL;
    c->channels = channels; c->max_frames = max_frames; c->noninterleaved = !!noninterleaved;
    c->test_only = true; c->generation = atomic_fetch_add(&next_generation, 1);
    return c;
}
int32_t lab_capture_test_listener_teardown(void) {
    LabCapture *c = lab_capture_test_create(1, 1, 0);
    if (!c) return 0;
    if (!setup_listener(c)) { lab_capture_destroy(c); return 0; }
    ListenerState *state = c->listener_state;
    AudioObjectPropertyListenerBlock pending = Block_copy(c->listener_block);
    if (!pending) { lab_capture_destroy(c); return 0; }
    lab_capture_destroy(c);
    AudioObjectPropertyAddress address = listener_addresses[0];
    pending(1, &address);
    int32_t notified = atomic_load_explicit(&state->changed, memory_order_acquire);
    Block_release(pending);
    return notified;
}
int32_t lab_capture_test_ingest(LabCapture *c, const AudioBufferList *buffers, uint32_t list_bytes,
                                uint32_t frames, uint64_t host_time, double sample_time) {
    if (!c || !c->test_only) return kAudio_ParamError;
    AudioTimeStamp ts = { .mSampleTime = sample_time, .mHostTime = host_time,
        .mFlags = kAudioTimeStampHostTimeValid | kAudioTimeStampSampleTimeValid };
    atomic_fetch_add(&c->callbacks, 1);
    timestamp(c, &ts);
    int32_t status = ingest(c, buffers, list_bytes, frames);
    if (status) { atomic_fetch_add(&c->errors, 1); atomic_store(&c->last_error, status); }
    return status;
}
