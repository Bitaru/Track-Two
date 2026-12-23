#include "LabMacAudioInternal.h"
#include "include/LabListening.h"
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

#define LAB_MAC_MAX_FRAMES 65536u
#define LAB_MAC_GATE_CLOSED (UINT64_C(1) << 63)
#define LAB_MAC_GATE_GENERATION (UINT64_C(1) << 32)
#define LAB_MAC_GATE_READERS (LAB_MAC_GATE_GENERATION - 1)

struct LabMacAudio {
    LabVoice *to_a, *to_b;
    _Atomic bool bound, stopped;
    // The high bit closes admission, the low bits count readers, and the
    // middle bits prevent a delayed admission from crossing a rebind.
    _Atomic uint64_t gate;
    _Atomic uint64_t callbacks, frames, signal_frames, invalid_blocks;
};

LabMacAudio *lab_mac_audio_create(void) {
    LabMacAudio *capture = calloc(1, sizeof *capture);
    if (!capture)
        return NULL;
    atomic_init(&capture->bound, false);
    atomic_init(&capture->stopped, false);
    atomic_init(&capture->gate, LAB_MAC_GATE_CLOSED);
    atomic_init(&capture->callbacks, 0);
    atomic_init(&capture->frames, 0);
    atomic_init(&capture->signal_frames, 0);
    atomic_init(&capture->invalid_blocks, 0);
    return capture;
}

int32_t lab_mac_audio_bind(LabMacAudio *capture, LabVoice *to_a, LabVoice *to_b, double rate) {
    if (!capture || !to_a || !to_b || to_a == to_b || atomic_load_explicit(&capture->stopped, memory_order_acquire) ||
        atomic_load_explicit(&capture->bound, memory_order_acquire))
        return 0;
    if (!lab_voice_stream_prepare_pair(to_a, to_b, rate))
        return 0;
    lab_voice_retain(to_a);
    lab_voice_retain(to_b);
    capture->to_a = to_a;
    capture->to_b = to_b;
    atomic_store_explicit(&capture->bound, true, memory_order_release);
    uint64_t gate = atomic_load_explicit(&capture->gate, memory_order_relaxed);
    atomic_store_explicit(&capture->gate, (gate + LAB_MAC_GATE_GENERATION) & ~LAB_MAC_GATE_CLOSED,
                          memory_order_release);
    return 1;
}

void lab_mac_audio_stop(LabMacAudio *capture) {
    if (!capture || atomic_exchange_explicit(&capture->stopped, true, memory_order_acq_rel))
        return;
    atomic_fetch_or_explicit(&capture->gate, LAB_MAC_GATE_CLOSED, memory_order_acq_rel);
    if (atomic_load_explicit(&capture->bound, memory_order_acquire)) {
        lab_voice_stream_stop(capture->to_a);
        lab_voice_stream_stop(capture->to_b);
    }
}

int32_t lab_mac_audio_rearm(LabMacAudio *capture) {
    if (!capture || !atomic_load_explicit(&capture->stopped, memory_order_acquire) ||
        !atomic_load_explicit(&capture->bound, memory_order_acquire))
        return 0;
    uint64_t gate = atomic_load_explicit(&capture->gate, memory_order_acquire);
    if (!(gate & LAB_MAC_GATE_CLOSED) || (gate & LAB_MAC_GATE_READERS))
        return 0;
    LabVoice *to_a = capture->to_a, *to_b = capture->to_b;
    capture->to_a = NULL;
    capture->to_b = NULL;
    atomic_store_explicit(&capture->bound, false, memory_order_release);
    lab_voice_release(to_a);
    lab_voice_release(to_b);
    atomic_store_explicit(&capture->stopped, false, memory_order_release);
    return 1;
}

void lab_mac_audio_destroy(LabMacAudio *capture) {
    if (!capture)
        return;
    lab_mac_audio_stop(capture);
    if (atomic_load_explicit(&capture->bound, memory_order_acquire)) {
        lab_voice_release(capture->to_a);
        lab_voice_release(capture->to_b);
    }
    free(capture);
}

typedef struct {
    const float *left, *right;
    uint32_t stride, frames;
    uint64_t signal_frames;
} StereoBlock;

static bool aligned_float(const void *data) {
    return ((uintptr_t)data % _Alignof(float)) == 0;
}

static bool stereo_block(const AudioBufferList *input, StereoBlock *block) {
    if (!input || (input->mNumberBuffers != 1 && input->mNumberBuffers != 2))
        return false;
    const AudioBuffer *first = &input->mBuffers[0];
    const AudioBuffer *second = input->mNumberBuffers == 2 ? &input->mBuffers[1] : NULL;
    uint32_t bytes_per_frame = second ? sizeof(float) : 2 * sizeof(float);
    if (first->mNumberChannels != (second ? 1u : 2u) || first->mDataByteSize % bytes_per_frame ||
        (second && (second->mNumberChannels != 1 || second->mDataByteSize != first->mDataByteSize)))
        return false;
    uint32_t frames = first->mDataByteSize / bytes_per_frame;
    if (frames > LAB_MAC_MAX_FRAMES)
        return false;
    if (frames && (!first->mData || !aligned_float(first->mData) ||
                   (second && (!second->mData || !aligned_float(second->mData)))))
        return false;
    block->frames = frames;
    block->stride = second ? 1 : 2;
    block->left = first->mData;
    block->right = second ? second->mData : (frames ? block->left + 1 : NULL);
    block->signal_frames = 0;
    for (uint32_t index = 0; index < frames; ++index) {
        float left = block->left[index * block->stride];
        float right = block->right[index * block->stride];
        if (!isfinite(left) || !isfinite(right))
            return false;
        if (left != 0 || right != 0)
            ++block->signal_frames;
    }
    return true;
}

OSStatus lab_mac_audio_io(AudioObjectID device, const AudioTimeStamp *now, const AudioBufferList *input,
                          const AudioTimeStamp *input_time, AudioBufferList *output, const AudioTimeStamp *output_time,
                          void *context) {
    (void)device;
    (void)now;
    (void)input_time;
    (void)output;
    (void)output_time;
    LabMacAudio *capture = context;
    if (!capture)
        return noErr;
    // Admit before examining the block. A single CAS is bounded and fails if
    // stop or a new generation intervenes, even if admission was delayed.
    uint64_t gate = atomic_load_explicit(&capture->gate, memory_order_acquire);
    bool admitted = !(gate & LAB_MAC_GATE_CLOSED) && (gate & LAB_MAC_GATE_READERS) != LAB_MAC_GATE_READERS &&
        atomic_compare_exchange_strong_explicit(&capture->gate, &gate, gate + 1,
                                                memory_order_acquire, memory_order_relaxed);
    atomic_fetch_add_explicit(&capture->callbacks, 1, memory_order_relaxed);
    StereoBlock block;
    if (!stereo_block(input, &block)) {
        atomic_fetch_add_explicit(&capture->invalid_blocks, 1, memory_order_relaxed);
    } else if (admitted && block.frames && !atomic_load_explicit(&capture->stopped, memory_order_acquire)) {
        LabVoice *to_a = capture->to_a, *to_b = capture->to_b;
        if (lab_voice_stream_active(to_a) && lab_voice_stream_active(to_b) &&
            !atomic_load_explicit(&capture->stopped, memory_order_acquire)) {
            lab_voice_stream_push(to_a, block.left, block.right, block.stride, block.frames);
            lab_voice_stream_push(to_b, block.left, block.right, block.stride, block.frames);
            atomic_fetch_add_explicit(&capture->frames, block.frames, memory_order_relaxed);
            atomic_fetch_add_explicit(&capture->signal_frames, block.signal_frames, memory_order_relaxed);
        }
    }
    if (admitted)
        atomic_fetch_sub_explicit(&capture->gate, 1, memory_order_release);
    return noErr;
}

AudioDeviceIOProc lab_mac_audio_callback(void) {
    return lab_mac_audio_io;
}

LabMacAudioStats lab_mac_audio_stats(const LabMacAudio *capture) {
    LabMacAudioStats stats = {0};
    if (!capture)
        return stats;
    stats.callbacks = atomic_load_explicit(&capture->callbacks, memory_order_relaxed);
    stats.frames = atomic_load_explicit(&capture->frames, memory_order_relaxed);
    stats.signal_frames = atomic_load_explicit(&capture->signal_frames, memory_order_relaxed);
    stats.invalid_blocks = atomic_load_explicit(&capture->invalid_blocks, memory_order_relaxed);
    return stats;
}
