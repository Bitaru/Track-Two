#include "LabSilence.h"
#include "LabVoiceInternal.h"
#include <AudioUnit/AudioUnit.h>
#include <CoreServices/CoreServices.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <sched.h>
#include <limits.h>

struct LabSilence {
    AudioUnit unit;
    AudioDeviceID device;
    AudioStreamBasicDescription hardware, client;
    uint32_t channels, max_frames, planar;
    bool started, attempted, test_only, listening, initialized;
    _Atomic uint32_t active, writing;
    _Atomic uint64_t sequence, callbacks, frames;
    _Atomic int32_t error, route_error;
    _Atomic(LabVoice *) voice;
    _Atomic bool voice_closed;
    bool voice_attached;
};

static bool same_format(const AudioStreamBasicDescription *a, const AudioStreamBasicDescription *b) {
    return a->mSampleRate == b->mSampleRate && a->mFormatID == b->mFormatID && a->mFormatFlags == b->mFormatFlags &&
           a->mBytesPerPacket == b->mBytesPerPacket && a->mFramesPerPacket == b->mFramesPerPacket &&
           a->mBytesPerFrame == b->mBytesPerFrame && a->mChannelsPerFrame == b->mChannelsPerFrame &&
           a->mBitsPerChannel == b->mBitsPerChannel;
}
static OSStatus validate(LabSilence *s) {
    AudioDeviceID device = 0;
    AudioStreamBasicDescription hardware, client;
    UInt32 size = sizeof device;
    OSStatus status = AudioUnitGetProperty(s->unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                           &device, &size);
    if (status)
        return status;
    if (size != sizeof device || device != s->device)
        return kAudio_ParamError;
    size = sizeof hardware;
    status =
        AudioUnitGetProperty(s->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &hardware, &size);
    if (status)
        return status;
    if (size != sizeof hardware || !same_format(&hardware, &s->hardware))
        return kAudio_ParamError;
    size = sizeof client;
    status = AudioUnitGetProperty(s->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &client, &size);
    if (status)
        return status;
    if (size != sizeof client || !same_format(&client, &s->client))
        return kAudio_ParamError;
    UInt32 max_frames = 0;
    size = sizeof max_frames;
    status = AudioUnitGetProperty(s->unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                  &max_frames, &size);
    if (status)
        return status;
    return size == sizeof max_frames && max_frames == s->max_frames ? noErr : kAudio_ParamError;
}
static void fault(LabSilence *s, OSStatus status) {
    int32_t expected = 0;
    atomic_compare_exchange_strong(&s->error, &expected, status);
    atomic_store(&s->voice_closed, true);
    LabVoice *voice = atomic_load(&s->voice);
    if (voice)
        lab_voice_invalidate(voice);
}

static void device_changed(LabSilence *s) {
    atomic_store(&s->voice_closed, true);
    atomic_store(&s->route_error, kAudio_ParamError);
}

static void device_listener(void *ref, AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope,
                            AudioUnitElement element) {
    (void)unit;
    (void)property;
    (void)scope;
    (void)element;
    device_changed(ref);
}

static OSStatus render(LabSilence *s, AudioUnitRenderActionFlags *flags, AudioBufferList *list, size_t bytes,
                       UInt32 frames, const AudioTimeStamp *time, uint64_t commit, int32_t close) {
    if (flags)
        *flags |= kAudioUnitRenderAction_OutputIsSilence;
    OSStatus status = noErr;
    uint32_t n = s->planar ? s->channels : 1;
    size_t base = offsetof(AudioBufferList, mBuffers);
    uint32_t per_channel = s->planar ? 1 : s->channels;
    size_t sample_bytes = (size_t)per_channel * sizeof(float);
    if (!flags || frames > s->max_frames || sample_bytes > UINT32_MAX || frames > UINT32_MAX / sample_bytes || !list ||
        bytes < base || list->mNumberBuffers != n || n > (bytes - base) / sizeof(AudioBuffer))
        status = kAudio_ParamError;
    size_t needed = status ? 0 : (size_t)frames * sample_bytes;
    if (!status) {
        for (uint32_t i = 0; i < n; ++i) {
            AudioBuffer *b = &list->mBuffers[i];
            if (b->mNumberChannels != per_channel || b->mDataByteSize < needed || (needed && !b->mData)) {
                status = kAudio_ParamError;
                break;
            }
        }
    }
    if (!status && !frames) {
        uint32_t expected = 0;
        if (!atomic_compare_exchange_strong(&s->writing, &expected, 1))
            status = kAudio_ParamError;
        else {
            LabVoice *voice = atomic_load(&s->voice);
            if (voice && !atomic_load(&s->voice_closed) && !atomic_load(&s->error) &&
                lab_voice_render(voice, list->mBuffers[0].mData, 0, s->channels) < 0)
                status = kAudio_ParamError;
            atomic_store(&s->writing, 0);
        }
    }
    if (!status && frames) {
        uint32_t expected = 0;
        if (!atomic_compare_exchange_strong(&s->writing, &expected, 1))
            status = kAudio_ParamError;
        else {
            uint64_t callbacks = atomic_load(&s->callbacks), total = atomic_load(&s->frames);
            if (callbacks == UINT64_MAX || total > UINT64_MAX - frames)
                status = kAudio_ParamError;
            else {
                LabVoice *voice = atomic_load(&s->voice);
                int32_t signal = 0;
                if (voice && !atomic_load(&s->voice_closed) && !atomic_load(&s->error)) {
                    signal = lab_voice_render_begin(voice, list->mBuffers[0].mData, frames, s->channels);
                    if (signal < 0)
                        status = kAudio_ParamError;
                    if (close)
                        device_changed(s);
                    int keep = !status && !atomic_load(&s->voice_closed) && !atomic_load(&s->error) &&
                               !atomic_load(&s->route_error);
                    if (!keep) {
                        lab_voice_invalidate(voice);
                        memset(list->mBuffers[0].mData, 0, needed);
                        signal = 0;
                    }
                    uint64_t unit = time && (time->mFlags & kAudioTimeStampHostTimeValid) ? time->mHostTime : 0;
                    double scalar = time && (time->mFlags & kAudioTimeStampRateScalarValid) &&
                                            isfinite(time->mRateScalar) && time->mRateScalar > 0
                                        ? time->mRateScalar
                                        : 0;
                    lab_voice_render_finish(voice, keep && signal > 0, unit, scalar, commit);
                } else {
                    if (voice && atomic_load(&s->voice_closed))
                        lab_voice_invalidate(voice);
                    for (uint32_t i = 0; i < n; ++i)
                        memset(list->mBuffers[i].mData, 0, needed);
                }
                if (signal > 0 && !status)
                    *flags &= ~kAudioUnitRenderAction_OutputIsSilence;
                if (!status) {
                    atomic_fetch_add(&s->sequence, 1);
                    atomic_store(&s->callbacks, callbacks + 1);
                    atomic_store(&s->frames, total + frames);
                    atomic_fetch_add(&s->sequence, 1);
                }
            }
            atomic_store(&s->writing, 0);
        }
        if (status)
            for (uint32_t i = 0; i < n; ++i)
                memset(list->mBuffers[i].mData, 0, needed);
    }
    if (status)
        fault(s, status);
    return status;
}
static OSStatus callback(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 bus,
                         UInt32 frames, AudioBufferList *list) {
    LabSilence *s = ref;
    atomic_fetch_add(&s->active, 1);
    // AUHAL supplies storage for its advertised buffer count. Never derive the
    // available size from the untrusted count itself.
    size_t bytes = offsetof(AudioBufferList, mBuffers) + (size_t)(s->planar ? s->channels : 1) * sizeof(AudioBuffer);
    OSStatus status;
    if (bus != 0) {
        if (flags)
            *flags |= kAudioUnitRenderAction_OutputIsSilence;
        status = kAudio_ParamError;
        fault(s, status);
    } else {
        status = render(s, flags, list, bytes, frames, time, 0, 0);
    }
    atomic_fetch_sub(&s->active, 1);
    return status;
}
static LabSilence *create(uint32_t device, int32_t *status_out, LabSilenceStage *stage_out, int32_t *cleanup_out,
                          bool direct) {
    OSStatus status = kAudio_ParamError;
    LabSilenceStage stage = LabSilenceStageSetup;
    if (cleanup_out)
        *cleanup_out = noErr;
    LabSilence *s = NULL;
    if (!device)
        goto fail;
    s = calloc(1, sizeof *s);
    if (!s) {
        status = memFullErr;
        goto fail;
    }
    s->device = device;
    AudioComponentDescription desc = {kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple,
                                      0, 0};
    AudioComponent component = AudioComponentFindNext(NULL, &desc);
    if (!component)
        goto fail;
#define TRY(x)                                                                                                         \
    do {                                                                                                               \
        status = (x);                                                                                                  \
        if (status != noErr)                                                                                           \
            goto fail;                                                                                                 \
    } while (0)
    TRY(AudioComponentInstanceNew(component, &s->unit));
    UInt32 zero = 0, one = 1;
    TRY(AudioUnitSetProperty(s->unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &zero, sizeof zero));
    TRY(AudioUnitSetProperty(s->unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &one, sizeof one));
    stage = LabSilenceStageBinding;
    TRY(AudioUnitSetProperty(s->unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &s->device,
                             sizeof s->device));
    TRY(AudioUnitAddPropertyListener(s->unit, kAudioOutputUnitProperty_CurrentDevice, device_listener, s));
    s->listening = true;
    stage = LabSilenceStageReadback;
    AudioDeviceID actual = 0;
    UInt32 size = sizeof actual;
    TRY(AudioUnitGetProperty(s->unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &actual,
                             &size));
    if (size != sizeof actual || actual != device) {
        status = kAudio_ParamError;
        goto fail;
    }
    stage = LabSilenceStageFormat;
    size = sizeof s->hardware;
    TRY(AudioUnitGetProperty(s->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &s->hardware, &size));
    s->channels = s->hardware.mChannelsPerFrame;
    if (size != sizeof s->hardware || (direct && s->hardware.mFormatID != kAudioFormatLinearPCM) || !s->channels ||
        s->channels > UINT32_MAX / sizeof(float) || !isfinite(s->hardware.mSampleRate) ||
        s->hardware.mSampleRate <= 0) {
        status = kAudio_ParamError;
        goto fail;
    }
    s->client = (AudioStreamBasicDescription){.mSampleRate = s->hardware.mSampleRate,
                                              .mFormatID = kAudioFormatLinearPCM,
                                              .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                              .mBytesPerPacket = sizeof(float) * s->channels,
                                              .mFramesPerPacket = 1,
                                              .mBytesPerFrame = sizeof(float) * s->channels,
                                              .mChannelsPerFrame = s->channels,
                                              .mBitsPerChannel = 32};
    AudioStreamBasicDescription requested = s->client;
    TRY(AudioUnitSetProperty(s->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &requested,
                             sizeof requested));
    size = sizeof s->client;
    TRY(AudioUnitGetProperty(s->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &s->client, &size));
    if (size != sizeof s->client || !same_format(&requested, &s->client)) {
        status = kAudio_ParamError;
        goto fail;
    }
    size = sizeof s->max_frames;
    TRY(AudioUnitGetProperty(s->unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                             &s->max_frames, &size));
    if (size != sizeof s->max_frames || !s->max_frames || s->max_frames > UINT32_MAX / s->client.mBytesPerFrame) {
        status = kAudio_ParamError;
        goto fail;
    }
    stage = LabSilenceStageCallback;
    AURenderCallbackStruct cb = {callback, s};
    TRY(AudioUnitSetProperty(s->unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb));
    stage = LabSilenceStageInitialization;
    TRY(AudioUnitInitialize(s->unit));
    s->initialized = true;
    stage = LabSilenceStageValidation;
    TRY(validate(s));
    status = atomic_load(&s->route_error);
    if (status)
        goto fail;
    if (status_out)
        *status_out = noErr;
    return s;
fail:
    if (status_out)
        *status_out = status;
    if (stage_out)
        *stage_out = stage;
    OSStatus cleanup = lab_silence_dispose_checked(&s);
    if (cleanup_out)
        *cleanup_out = cleanup;
    return NULL;
#undef TRY
}
LabSilence *lab_silence_create_direct(uint32_t device, int32_t *status, LabSilenceStage *stage,
                                      int32_t *cleanup_status) {
    return create(device, status, stage, cleanup_status, true);
}
LabSilence *lab_silence_create(uint32_t device, int32_t *status) {
    return create(device, status, NULL, NULL, false);
}
int32_t lab_silence_start_direct(LabSilence *s, LabSilenceStage *stage, int32_t *cleanup_status) {
    if (stage)
        *stage = LabSilenceStageValidation;
    if (cleanup_status)
        *cleanup_status = noErr;
    if (!s || s->test_only)
        return kAudio_ParamError;
    OSStatus status = validate(s);
    if (status) {
        OSStatus stop = lab_silence_stop(s);
        if (cleanup_status)
            *cleanup_status = stop;
        return status;
    }
    status = atomic_load(&s->error);
    if (!status)
        status = atomic_load(&s->route_error);
    if (status) {
        OSStatus stop = lab_silence_stop(s);
        if (cleanup_status)
            *cleanup_status = stop;
        return status;
    }
    if (s->started)
        return noErr;
    s->attempted = true;
    if (stage)
        *stage = LabSilenceStageStart;
    status = AudioOutputUnitStart(s->unit);
    if (!status) {
        s->started = true;
        if (stage)
            *stage = LabSilenceStageValidation;
        status = validate(s);
        if (!status)
            status = atomic_load(&s->route_error);
    }
    if (status) {
        OSStatus stop = lab_silence_stop(s);
        if (cleanup_status)
            *cleanup_status = stop;
    }
    return status;
}
int32_t lab_silence_start(LabSilence *s) {
    int32_t cleanup = noErr;
    int32_t status = lab_silence_start_direct(s, NULL, &cleanup);
    return cleanup ? cleanup : status;
}
int32_t lab_silence_attach_voice(LabSilence *s, LabVoice *voice) {
    if (!s || !voice || s->voice_attached || atomic_load(&s->voice_closed) || atomic_load(&s->error) ||
        (!s->test_only && !s->started) || s->planar || s->max_frames > 65536 ||
        (s->channels != 1 && s->channels != 2) || !isfinite(s->client.mSampleRate) ||
        s->client.mSampleRate != lab_voice_output_rate(voice))
        return kAudio_ParamError;
    if (!s->test_only) {
        OSStatus status = validate(s);
        if (status) {
            fault(s, status);
            return status;
        }
    }
    if (!lab_voice_claim_output(voice))
        return kAudio_ParamError;
    lab_voice_retain(voice);
    s->voice_attached = true;
    atomic_store(&s->voice, voice);
    if (atomic_load(&s->voice_closed) || atomic_load(&s->error)) {
        lab_voice_invalidate(voice);
        return kAudio_ParamError;
    }
    return noErr;
}
int32_t lab_silence_stop(LabSilence *s) {
    if (!s)
        return kAudio_ParamError;
    atomic_store(&s->voice_closed, true);
    LabVoice *voice = atomic_exchange(&s->voice, NULL);
    if (voice)
        lab_voice_invalidate(voice);
    OSStatus stop_status = noErr;
    if (!s->test_only && s->attempted) {
        stop_status = AudioOutputUnitStop(s->unit);
        if (!stop_status)
            s->attempted = s->started = false;
    }
    while (atomic_load(&s->active))
        sched_yield();
    if (voice)
        lab_voice_release(voice);
    return stop_status;
}
int32_t lab_silence_dispose_checked(LabSilence **pointer) {
    if (!pointer || !*pointer)
        return noErr;
    LabSilence *s = *pointer;
    OSStatus result = lab_silence_stop(s);
    if (s->unit) {
        if (s->listening) {
            OSStatus status = AudioUnitRemovePropertyListenerWithUserData(
                s->unit, kAudioOutputUnitProperty_CurrentDevice, device_listener, s);
            if (!status)
                s->listening = false;
            else {
                if (!result)
                    result = status;
                return result;
            }
        }
        if (s->initialized) {
            OSStatus status = AudioUnitUninitialize(s->unit);
            if (!status)
                s->initialized = false;
            else if (!result)
                result = status;
        }
        OSStatus status = AudioComponentInstanceDispose(s->unit);
        if (status) {
            if (!result)
                result = status;
            return result;
        }
        s->unit = NULL;
    }
    while (atomic_load(&s->active))
        sched_yield();
    free(s);
    *pointer = NULL;
    return result;
}
void lab_silence_destroy(LabSilence *s) {
    (void)lab_silence_dispose_checked(&s);
}
int32_t lab_silence_snapshot(LabSilence *s, LabSilenceSnapshot *out) {
    if (!s || !out)
        return kAudio_ParamError;
    if (!s->test_only) {
        OSStatus status = validate(s);
        if (status) {
            fault(s, status);
            return status;
        }
    }
    int32_t error = atomic_load(&s->error);
    if (!error)
        error = atomic_load(&s->route_error);
    if (error)
        return error;
    for (unsigned i = 0; i < 8; ++i) {
        uint64_t seq = atomic_load(&s->sequence);
        if (seq & 1)
            continue;
        uint64_t callbacks = atomic_load(&s->callbacks), frames = atomic_load(&s->frames);
        if (seq == atomic_load(&s->sequence)) {
            error = atomic_load(&s->error);
            if (!error)
                error = atomic_load(&s->route_error);
            if (error)
                return error;
            *out = (LabSilenceSnapshot){callbacks, frames, s->client.mSampleRate, s->channels, 0};
            return noErr;
        }
    }
    return kAudio_ParamError;
}
LabSilence *lab_silence_test_create(uint32_t channels, uint32_t max_frames, uint32_t planar) {
    if (!channels || !max_frames || channels > UINT32_MAX / sizeof(float) ||
        max_frames > UINT32_MAX / sizeof(float) / channels)
        return NULL;
    LabSilence *s = calloc(1, sizeof *s);
    if (s) {
        s->channels = channels;
        s->max_frames = max_frames;
        s->planar = !!planar;
        s->test_only = true;
        s->client.mSampleRate = 48000;
    }
    return s;
}
LabSilence *lab_silence_test_create_with_rate(uint32_t channels, uint32_t max_frames, uint32_t planar, double rate) {
    LabSilence *s = lab_silence_test_create(channels, max_frames, planar);
    if (s)
        s->client.mSampleRate = rate;
    return s;
}
void lab_silence_test_device_changed(LabSilence *s) {
    if (s && s->test_only)
        device_changed(s);
}
int32_t lab_silence_test_render(LabSilence *s, AudioBufferList *list, size_t bytes, uint32_t frames, uint32_t *flags) {
    if (!s || !s->test_only)
        return kAudio_ParamError;
    atomic_fetch_add(&s->active, 1);
    OSStatus status = render(s, flags, list, bytes, frames, NULL, 0, 0);
    atomic_fetch_sub(&s->active, 1);
    return status;
}
int32_t lab_silence_test_render_timed(LabSilence *s, AudioBufferList *list, size_t bytes, uint32_t frames,
                                      uint32_t *flags, const AudioTimeStamp *time, uint64_t commit, int32_t close) {
    if (!s || !s->test_only)
        return kAudio_ParamError;
    atomic_fetch_add(&s->active, 1);
    OSStatus status = render(s, flags, list, bytes, frames, time, commit, close);
    atomic_fetch_sub(&s->active, 1);
    return status;
}
