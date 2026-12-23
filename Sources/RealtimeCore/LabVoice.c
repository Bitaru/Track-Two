#include "LabVoiceInternal.h"
#include "LabMacAudioInternal.h"
#include "include/LabListening.h"
#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define VOICE_MAX_FRAMES 65536u
#define VOICE_ACTIVE 1u
#define VOICE_INVALID 2u
#define VOICE_SHIFTED 4u
#define VOICE_EPOCH 8u

typedef struct {
    uint64_t state;
    float sample;
    uint32_t marker;
} VoiceSlot;

typedef struct {
    uint32_t marker[2];
    double weight[2];
} VoiceTimingFrame;

typedef struct {
    uint32_t marker, offset;
    double weight;
} VoiceTimingStage;

typedef struct {
    float left, right;
    uint64_t epoch;
} StreamSlot;

// One IOProc publishes slots and one render callback consumes them. Release/acquire
// on write and read respectively publishes samples and prevents premature reuse.
// The lane owns this allocation until its final release, after callbacks have stopped.
typedef struct {
    _Atomic uint64_t write, read, overflows, dropped, consumed, signal, underflows, ducked, generation;
    _Atomic uint64_t duck_observed, duck_enabled, partner_threshold, duck_trigger;
    _Atomic uint32_t stopped;
    uint32_t capacity, target;
    double rate, fraction;
    uint64_t cursor, epoch, observed_overflows;
    int primed;
    StreamSlot slots[];
} VoiceStream;

struct LabVoice {
    _Atomic uint32_t references, output_claimed, callbacks;
    _Atomic uint64_t state, write_position, read_position;
    _Atomic uint64_t accepted, rendered, nonzero, underflows, overflows, dropped, discontinuities;
    _Atomic uint32_t high_water, peak_bits, correction_bits;
    _Atomic(float *) delay;
    _Atomic(float *) media;
    _Atomic(VoiceStream *) stream;
    _Atomic uint64_t mix;
    _Atomic uint32_t media_consumed;
    _Atomic uint32_t used;
    double input_rate, output_rate;
    uint64_t budget;
    uint32_t capacity, target, delay_frames;
    uint32_t media_length, duck_hold;
    double media_rate, media_position;
    float duck_gain;
    // Consumer-only fields.
    uint32_t delay_position, delay_filled;
    uint64_t cursor, observed_state, observed_overflows, remaining;
    double fraction;
    int primed;
    // The producer alone appends records before publishing their slot markers.
    // The consumer alone stages and commits published markers. Control consumes
    // records only after disabling and observing quiescence, before re-enabling;
    // a later muted callback cannot access or reuse the consumed records.
    LabVoiceTiming *timing;
    VoiceTimingFrame *timing_delay;
    VoiceTimingStage *timing_stage;
    uint8_t *timing_pending;
    uint32_t timing_capacity, timing_count, timing_staged;
    uint64_t timing_lost, timing_render_state, timing_render_overflows;
    VoiceSlot slots[];
};

static uint32_t float_bits(float value) {
    uint32_t bits;
    memcpy(&bits, &value, sizeof bits);
    return bits;
}
static float bits_float(uint32_t bits) {
    float value;
    memcpy(&value, &bits, sizeof value);
    return value;
}
static int valid_rate(double rate) {
    return rate == 16000 || rate == 24000 || rate == 44100 || rate == 48000;
}

LabVoice *lab_voice_create(double input_rate, double output_rate, double limit_seconds) {
    if (!valid_rate(input_rate) || !valid_rate(output_rate) || !isfinite(limit_seconds) || limit_seconds <= 0 ||
        limit_seconds > 10807 || limit_seconds * output_rate < 1)
        return NULL;
    uint32_t capacity = (uint32_t)ceil(input_rate * 0.12) + 2;
    LabVoice *v = calloc(1, sizeof(*v) + (size_t)capacity * sizeof(VoiceSlot));
    if (!v)
        return NULL;
    atomic_init(&v->references, 1);
    atomic_init(&v->output_claimed, 0);
    atomic_init(&v->callbacks, 0);
    atomic_init(&v->state, VOICE_EPOCH);
    atomic_init(&v->write_position, 0);
    atomic_init(&v->read_position, 0);
    atomic_init(&v->accepted, 0);
    atomic_init(&v->rendered, 0);
    atomic_init(&v->nonzero, 0);
    atomic_init(&v->underflows, 0);
    atomic_init(&v->overflows, 0);
    atomic_init(&v->dropped, 0);
    atomic_init(&v->discontinuities, 0);
    atomic_init(&v->high_water, 0);
    atomic_init(&v->peak_bits, 0);
    atomic_init(&v->correction_bits, 0);
    atomic_init(&v->delay, NULL);
    atomic_init(&v->media, NULL);
    atomic_init(&v->stream, NULL);
    atomic_init(&v->mix, 0);
    atomic_init(&v->media_consumed, 0);
    atomic_init(&v->used, 0);
    v->delay_frames = (uint32_t)(output_rate / 10);
    v->input_rate = input_rate;
    v->output_rate = output_rate;
    v->capacity = capacity;
    v->target = (uint32_t)ceil(input_rate * 0.04);
    v->budget = (uint64_t)(limit_seconds * output_rate);
    v->remaining = v->budget;
    v->duck_gain = 1;
    return v;
}
void lab_voice_retain(LabVoice *v) {
    if (v)
        atomic_fetch_add_explicit(&v->references, 1, memory_order_relaxed);
}
int32_t lab_voice_claim_output(LabVoice *v) {
    if (!v)
        return 0;
    uint32_t expected = 0;
    return atomic_compare_exchange_strong_explicit(&v->output_claimed, &expected, 1, memory_order_acq_rel,
                                                   memory_order_relaxed);
}
void lab_voice_release(LabVoice *v) {
    if (v && atomic_fetch_sub_explicit(&v->references, 1, memory_order_acq_rel) == 1) {
        free(atomic_load_explicit(&v->delay, memory_order_relaxed));
        free(atomic_load_explicit(&v->media, memory_order_relaxed));
        free(atomic_load_explicit(&v->stream, memory_order_relaxed));
        free(v->timing);
        free(v->timing_delay);
        free(v->timing_stage);
        free(v->timing_pending);
        free(v);
    }
}
#define MIX_DUCK (UINT64_C(1) << 32)
#define MIX_MUTE (UINT64_C(1) << 33)
#define MIX_REVISION (UINT64_C(1) << 34)

int32_t lab_voice_prepare_media(LabVoice *v, const float *stereo, uint32_t frames, double sample_rate) {
    if (!v || !stereo || !frames || !isfinite(sample_rate) || sample_rate < 8000 || sample_rate > 192000 ||
        (double)frames > sample_rate * 30 || atomic_load_explicit(&v->state, memory_order_seq_cst) != VOICE_EPOCH ||
        atomic_load_explicit(&v->output_claimed, memory_order_acquire) ||
        atomic_load_explicit(&v->used, memory_order_acquire) || atomic_load_explicit(&v->media, memory_order_acquire) ||
        atomic_load_explicit(&v->stream, memory_order_acquire))
        return 0;
    for (size_t i = 0; i < (size_t)frames * 2; ++i)
        if (!isfinite(stereo[i]))
            return 0;
    float *copy = malloc((size_t)frames * 2 * sizeof(float));
    if (!copy)
        return 0;
    memcpy(copy, stereo, (size_t)frames * 2 * sizeof(float));
    v->media_length = frames;
    v->media_rate = sample_rate;
    atomic_store_explicit(&v->media, copy, memory_order_release);
    return 1;
}

static VoiceStream *stream_create(double rate) {
    uint32_t capacity = (uint32_t)ceil(rate * 0.2) + 2;
    VoiceStream *stream = calloc(1, sizeof(*stream) + (size_t)capacity * sizeof(StreamSlot));
    if (!stream)
        return NULL;
    atomic_init(&stream->write, 0);
    atomic_init(&stream->read, 0);
    atomic_init(&stream->overflows, 0);
    atomic_init(&stream->dropped, 0);
    atomic_init(&stream->consumed, 0);
    atomic_init(&stream->signal, 0);
    atomic_init(&stream->underflows, 0);
    atomic_init(&stream->ducked, 0);
    atomic_init(&stream->duck_observed, 0);
    atomic_init(&stream->duck_enabled, 0);
    atomic_init(&stream->partner_threshold, 0);
    atomic_init(&stream->duck_trigger, 0);
    atomic_init(&stream->generation, 1);
    atomic_init(&stream->stopped, 0);
    stream->capacity = capacity;
    stream->target = (uint32_t)ceil(rate * 0.035);
    stream->rate = rate;
    return stream;
}

static int stream_pristine(const LabVoice *v) {
    return v && atomic_load_explicit(&v->state, memory_order_seq_cst) == VOICE_EPOCH &&
           !atomic_load_explicit(&v->output_claimed, memory_order_acquire) &&
           !atomic_load_explicit(&v->used, memory_order_acquire) &&
           !atomic_load_explicit(&v->media, memory_order_acquire) &&
           !atomic_load_explicit(&v->stream, memory_order_acquire);
}

int32_t lab_voice_stream_prepare_pair(LabVoice *a, LabVoice *b, double rate) {
    if (a == b || !isfinite(rate) || rate < 8000 || rate > 192000 || !stream_pristine(a) || !stream_pristine(b))
        return 0;
    VoiceStream *first = stream_create(rate);
    VoiceStream *second = stream_create(rate);
    if (!first || !second) {
        free(first);
        free(second);
        return 0;
    }
    atomic_store_explicit(&a->stream, first, memory_order_release);
    atomic_store_explicit(&b->stream, second, memory_order_release);
    return 1;
}

int32_t lab_voice_stream_active(const LabVoice *v) {
    if (!v)
        return 0;
    VoiceStream *stream = atomic_load_explicit(&v->stream, memory_order_acquire);
    uint64_t state = atomic_load_explicit(&v->state, memory_order_seq_cst);
    return stream && !atomic_load_explicit(&stream->stopped, memory_order_acquire) && (state & VOICE_ACTIVE) &&
           !(state & VOICE_INVALID);
}

void lab_voice_stream_stop(LabVoice *v) {
    if (!v)
        return;
    VoiceStream *stream = atomic_load_explicit(&v->stream, memory_order_acquire);
    if (stream)
        atomic_store_explicit(&stream->stopped, 1, memory_order_seq_cst);
}

void lab_voice_stream_push(LabVoice *v, const float *left, const float *right, uint32_t stride, uint32_t frames) {
    if (!v || !left || !right || (stride != 1 && stride != 2) || frames > VOICE_MAX_FRAMES)
        return;
    VoiceStream *stream = atomic_load_explicit(&v->stream, memory_order_acquire);
    if (!stream)
        return;
    uint64_t epoch = atomic_load_explicit(&stream->generation, memory_order_seq_cst);
    if (!lab_voice_stream_active(v))
        return;
    uint64_t write = atomic_load_explicit(&stream->write, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&stream->read, memory_order_acquire);
    if (frames > stream->capacity - (write - read)) {
        atomic_fetch_add_explicit(&stream->dropped, frames, memory_order_relaxed);
        atomic_fetch_add_explicit(&stream->overflows, 1, memory_order_release);
        return;
    }
    for (uint32_t i = 0; i < frames; ++i) {
        float l = left[(size_t)i * stride], r = right[(size_t)i * stride];
        StreamSlot *slot = &stream->slots[(write + i) % stream->capacity];
        slot->left = isfinite(l) ? l : 0;
        slot->right = isfinite(r) ? r : 0;
        slot->epoch = epoch;
    }
    if (atomic_load_explicit(&stream->generation, memory_order_seq_cst) != epoch || !lab_voice_stream_active(v))
        return;
    atomic_store_explicit(&stream->write, write + frames, memory_order_release);
}

LabMacLaneStats lab_voice_stream_stats(const LabVoice *v) {
    LabMacLaneStats stats = {0};
    VoiceStream *stream = v ? atomic_load_explicit(&v->stream, memory_order_acquire) : NULL;
    if (stream) {
        stats.consumed_frames = atomic_load_explicit(&stream->consumed, memory_order_relaxed);
        stats.signal_frames = atomic_load_explicit(&stream->signal, memory_order_relaxed);
        stats.underflows = atomic_load_explicit(&stream->underflows, memory_order_relaxed);
        stats.overflows = atomic_load_explicit(&stream->overflows, memory_order_relaxed);
        stats.dropped_frames = atomic_load_explicit(&stream->dropped, memory_order_relaxed);
        stats.ducked_frames = atomic_load_explicit(&stream->ducked, memory_order_relaxed);
        stats.duck_observed_frames = atomic_load_explicit(&stream->duck_observed, memory_order_relaxed);
        stats.duck_enabled_frames = atomic_load_explicit(&stream->duck_enabled, memory_order_relaxed);
        stats.partner_threshold_frames = atomic_load_explicit(&stream->partner_threshold, memory_order_relaxed);
        stats.duck_trigger_frames = atomic_load_explicit(&stream->duck_trigger, memory_order_relaxed);
    }
    return stats;
}

// A fresh voice epoch prevents queued or delayed private speech from surviving
// either edge of a software mute. Serialized control calls order these edges.
static void listening_new_epoch(LabVoice *v) {
    uint64_t old = atomic_load_explicit(&v->state, memory_order_seq_cst), next;
    do {
        if (old & VOICE_INVALID)
            return;
        next = old + VOICE_EPOCH;
    } while (!atomic_compare_exchange_weak_explicit(&v->state, &old, next, memory_order_seq_cst, memory_order_seq_cst));
}

void lab_voice_set_mix(LabVoice *v, float movie, float partner, int32_t ducking, int32_t muted) {
    if (!v)
        return;
    if (!isfinite(movie) || movie < 0)
        movie = 0;
    if (movie > 1)
        movie = 1;
    if (!isfinite(partner) || partner < 0)
        partner = 0;
    if (partner > 1)
        partner = 1;
    uint64_t old = atomic_load_explicit(&v->mix, memory_order_seq_cst);
    uint64_t next = ((old + MIX_REVISION) & ~(MIX_REVISION - 1)) | (uint64_t)(movie * 65535.0f + 0.5f) |
                    ((uint64_t)(partner * 65535.0f + 0.5f) << 16) | (ducking ? MIX_DUCK : 0) | (muted ? MIX_MUTE : 0);
    int changed_mute = !!(old & MIX_MUTE) != !!muted;
    if (changed_mute && !muted)
        listening_new_epoch(v);
    atomic_store_explicit(&v->mix, next, memory_order_seq_cst);
    if (changed_mute && muted)
        listening_new_epoch(v);
}

uint32_t lab_voice_media_frames(const LabVoice *v) {
    return v ? atomic_load_explicit(&v->media_consumed, memory_order_acquire) : 0;
}

static void change_state(LabVoice *v, int active, int invalidate) {
    if (!v)
        return;
    uint64_t old = atomic_load_explicit(&v->state, memory_order_seq_cst), next;
    do {
        if (old & VOICE_INVALID)
            return;
        if (!invalidate && !!(old & VOICE_ACTIVE) == !!active)
            return;
        next = (old + VOICE_EPOCH) & ~(uint64_t)(VOICE_ACTIVE | VOICE_INVALID | VOICE_SHIFTED);
        if (invalidate)
            next |= VOICE_INVALID;
        else if (active)
            next |= VOICE_ACTIVE;
    } while (!atomic_compare_exchange_weak_explicit(&v->state, &old, next, memory_order_seq_cst, memory_order_seq_cst));
    // Serialized route control advances media independently of speech mute epochs.
    if (invalidate || !active) {
        VoiceStream *stream = atomic_load_explicit(&v->stream, memory_order_acquire);
        if (stream)
            atomic_fetch_add_explicit(&stream->generation, 1, memory_order_seq_cst);
    }
}
void lab_voice_enable(LabVoice *v, int32_t active) {
    change_state(v, active != 0, 0);
}
uint32_t lab_voice_enable_shifted(LabVoice *v) {
    if (!v)
        return 0;
    uint64_t state = atomic_load_explicit(&v->state, memory_order_seq_cst);
    if (state & (VOICE_ACTIVE | VOICE_INVALID))
        return 0;
    float *delay = atomic_load_explicit(&v->delay, memory_order_acquire);
    if (!delay) {
        float *allocated = malloc((size_t)v->delay_frames * sizeof(float));
        if (!allocated)
            return 0;
        if (!atomic_compare_exchange_strong_explicit(&v->delay, &delay, allocated, memory_order_acq_rel,
                                                     memory_order_acquire))
            free(allocated);
    }
    uint64_t next = (state + VOICE_EPOCH) | VOICE_ACTIVE | VOICE_SHIFTED;
    if (!atomic_compare_exchange_strong_explicit(&v->state, &state, next, memory_order_seq_cst, memory_order_seq_cst))
        return 0;
    return v->delay_frames;
}
void lab_voice_invalidate(LabVoice *v) {
    change_state(v, 0, 1);
}
double lab_voice_output_rate(const LabVoice *v) {
    return v ? v->output_rate : 0;
}

// Sequential consistency orders callback entry, the state transition and this
// observation: an entry after a zero observation must see the muted state.
// Callback exit publishes its preceding statistics to this acquire observation.
int32_t lab_voice_quiescent(const LabVoice *v) {
    if (!v)
        return 0;
    uint64_t state = atomic_load_explicit(&v->state, memory_order_seq_cst);
    if (state & VOICE_ACTIVE)
        return 0;
    if (atomic_load_explicit(&v->callbacks, memory_order_seq_cst) != 0)
        return 0;
    return atomic_load_explicit(&v->state, memory_order_seq_cst) == state;
}

int32_t lab_voice_prepare_timing(LabVoice *v, uint32_t capacity) {
    if (!v || !capacity || capacity > VOICE_MAX_FRAMES || v->timing ||
        (atomic_load_explicit(&v->state, memory_order_seq_cst) & (VOICE_ACTIVE | VOICE_INVALID)) ||
        atomic_load_explicit(&v->callbacks, memory_order_seq_cst))
        return 0;
    LabVoiceTiming *records = calloc(capacity, sizeof(*records));
    VoiceTimingFrame *delay = calloc(v->delay_frames, sizeof(*delay));
    VoiceTimingStage *stage = calloc(capacity, sizeof(*stage));
    uint8_t *pending = calloc(capacity, sizeof(*pending));
    if (!records || !delay || !stage || !pending) {
        free(records);
        free(delay);
        free(stage);
        free(pending);
        return 0;
    }
    v->timing = records;
    v->timing_delay = delay;
    v->timing_stage = stage;
    v->timing_pending = pending;
    v->timing_capacity = capacity;
    return 1;
}

const LabVoiceTiming *lab_voice_take_timing(LabVoice *v, uint32_t *count, uint64_t *lost) {
    if (count)
        *count = 0;
    if (lost)
        *lost = 0;
    if (!v || !v->timing || (atomic_load_explicit(&v->state, memory_order_seq_cst) & VOICE_ACTIVE))
        return NULL;
    // The caller has already observed quiescence and must not re-enable until
    // it has copied the borrowed records. Later muted callbacks do not touch them.
    if (count)
        *count = v->timing_count;
    if (lost)
        *lost = v->timing_lost;
    v->timing_count = 0;
    v->timing_lost = 0;
    return v->timing;
}

static int32_t voice_push(LabVoice *v, const void *data, uint32_t frames, int32_t float32, uint64_t capture,
                          uint64_t delivery, uint64_t enqueue) {
    if (!v || frames > VOICE_MAX_FRAMES || (frames && !data) || (float32 != 0 && float32 != 1))
        return -1;
    uint64_t state = atomic_load_explicit(&v->state, memory_order_seq_cst);
    uint64_t mix = atomic_load_explicit(&v->mix, memory_order_seq_cst);
    if (!(state & VOICE_ACTIVE) || (state & VOICE_INVALID) || (mix & MIX_MUTE))
        return 0;
    uint64_t write = atomic_load_explicit(&v->write_position, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&v->read_position, memory_order_acquire);
    if ((uint64_t)frames > v->capacity - (write - read)) {
        atomic_fetch_add_explicit(&v->dropped, frames, memory_order_relaxed);
        atomic_fetch_add_explicit(&v->overflows, 1, memory_order_release);
        return 0;
    }
    uint32_t marker = 0;
    if (frames && v->timing) {
        if (v->timing_count < v->timing_capacity) {
            marker = ++v->timing_count;
            v->timing[marker - 1] = (LabVoiceTiming){.position = write,
                                                     .epoch = state,
                                                     .capture = capture,
                                                     .delivery = delivery,
                                                     .enqueue = enqueue,
                                                     .delay_frames = (state & VOICE_SHIFTED) ? v->delay_frames : 0};
        } else {
            ++v->timing_lost;
        }
    }
    for (uint32_t i = 0; i < frames; ++i) {
        float sample;
        if (float32)
            memcpy(&sample, (const char *)data + (size_t)i * sizeof(float), sizeof sample);
        else {
            int16_t value;
            memcpy(&value, (const char *)data + (size_t)i * sizeof value, sizeof value);
            sample = (float)value / 32768.0f;
        }
        if (!isfinite(sample))
            sample = 0;
        VoiceSlot *slot = &v->slots[write % v->capacity];
        slot->sample = sample;
        slot->state = state;
        slot->marker = i == 0 ? marker : 0;
        ++write;
    }
    if (atomic_load_explicit(&v->state, memory_order_seq_cst) != state ||
        atomic_load_explicit(&v->mix, memory_order_seq_cst) != mix)
        return 0;
    if (marker && !enqueue)
        v->timing[marker - 1].enqueue = mach_absolute_time();
    atomic_store_explicit(&v->write_position, write, memory_order_release);
    atomic_fetch_add_explicit(&v->accepted, frames, memory_order_relaxed);
    uint64_t queued = write - atomic_load_explicit(&v->read_position, memory_order_acquire);
    uint32_t depth = queued > v->capacity ? v->capacity : (uint32_t)queued;
    uint32_t high = atomic_load_explicit(&v->high_water, memory_order_relaxed);
    if (depth > high)
        atomic_store_explicit(&v->high_water, depth, memory_order_relaxed);
    return 1;
}

int32_t lab_voice_push(LabVoice *v, const void *data, uint32_t frames, int32_t float32) {
    return lab_voice_push_timed(v, data, frames, float32, 0, 0, 0);
}

int32_t lab_voice_push_timed(LabVoice *v, const void *data, uint32_t frames, int32_t float32, uint64_t capture,
                             uint64_t delivery, uint64_t enqueue) {
    if (!v)
        return -1;
    atomic_store_explicit(&v->used, 1, memory_order_release);
    atomic_fetch_add_explicit(&v->callbacks, 1, memory_order_seq_cst);
    int32_t result = voice_push(v, data, frames, float32, capture, delivery, enqueue);
    atomic_fetch_sub_explicit(&v->callbacks, 1, memory_order_seq_cst);
    return result;
}

static void stage_timing(LabVoice *v, VoiceTimingFrame frame, uint32_t offset) {
    for (unsigned j = 0; j < 2; ++j) {
        uint32_t marker = frame.marker[j];
        if (!marker || frame.weight[j] <= 0)
            continue;
        uint32_t index = marker - 1;
        if (!v->timing[index].commit && !v->timing_pending[index]) {
            v->timing_pending[index] = 1;
            v->timing_stage[v->timing_staged++] = (VoiceTimingStage){marker, offset, frame.weight[j]};
        }
    }
}

// The producer never overwrites unread slots. Its release of write_position
// publishes both fields; the consumer releases read_position only after use.
static int read_sample(LabVoice *v, uint64_t position, uint64_t state, float *sample) {
    const VoiceSlot *slot = &v->slots[position % v->capacity];
    if (slot->state != state)
        return 0;
    *sample = slot->sample;
    return 1;
}

static int32_t voice_render(LabVoice *v, float *output, uint32_t frames, uint32_t channels) {
    if (!v || frames > VOICE_MAX_FRAMES || (frames && !output) || (channels != 1 && channels != 2))
        return -1;
    if (frames)
        memset(output, 0, (size_t)frames * channels * sizeof(float));
    if (!frames) {
        v->timing_render_state = 0;
        return 0;
    }
    uint64_t state = atomic_load_explicit(&v->state, memory_order_seq_cst);
    uint64_t write = atomic_load_explicit(&v->write_position, memory_order_acquire);
    v->timing_render_state = state;
    v->timing_render_overflows = atomic_load_explicit(&v->overflows, memory_order_acquire);
    if (state != v->observed_state) {
        v->fraction = 0;
        v->primed = 0;
        v->delay_position = 0;
        v->delay_filled = 0;
        v->observed_state = state;
    }
    atomic_fetch_add_explicit(&v->rendered, frames, memory_order_relaxed);
    if (!(state & VOICE_ACTIVE) || (state & VOICE_INVALID))
        return 0;
    uint32_t allowed = frames < v->remaining ? frames : (uint32_t)v->remaining;
    v->remaining -= allowed;
    if (!allowed)
        return 0;
    uint64_t overflows = atomic_load_explicit(&v->overflows, memory_order_acquire);
    if (overflows != v->observed_overflows) {
        v->observed_overflows = overflows;
        v->delay_filled = 0;
        v->delay_position = 0;
        write = atomic_load_explicit(&v->write_position, memory_order_acquire);
        atomic_fetch_add_explicit(&v->dropped, write - v->cursor, memory_order_relaxed);
        v->cursor = write;
        v->fraction = 0;
        v->primed = 0;
        atomic_fetch_add_explicit(&v->discontinuities, 1, memory_order_relaxed);
        atomic_store_explicit(&v->read_position, v->cursor, memory_order_release);
        return 0;
    }
    if (!v->primed) {
        while (v->cursor < write) {
            float ignored;
            if (read_sample(v, v->cursor, state, &ignored))
                break;
            ++v->cursor;
        }
        atomic_store_explicit(&v->read_position, v->cursor, memory_order_release);
        uint64_t depth = write - v->cursor;
        if (depth < v->target + 1)
            return 0;
        v->primed = 1;
    }
    double ppm = ((double)(write - v->cursor) - v->target) * 2000.0 / v->target;
    if (ppm > 2000)
        ppm = 2000;
    if (ppm < -2000)
        ppm = -2000;
    atomic_store_explicit(&v->correction_bits, float_bits((float)ppm), memory_order_relaxed);
    double step = v->input_rate / v->output_rate * (1.0 + ppm / 1000000.0);
    uint64_t nonzero = 0;
    float peak = 0;
    int underflow = 0;
    float *delay = (state & VOICE_SHIFTED) ? atomic_load_explicit(&v->delay, memory_order_acquire) : NULL;
    for (uint32_t i = 0; i < allowed; ++i) {
        float first, second;
        if (v->cursor + 1 >= write || !read_sample(v, v->cursor, state, &first) ||
            !read_sample(v, v->cursor + 1, state, &second)) {
            underflow = 1;
            break;
        }
        float value = (float)((first + (second - first) * v->fraction) * 0.25);
        if (!isfinite(value))
            value = 0;
        if (value > 0.08f)
            value = 0.08f;
        if (value < -0.08f)
            value = -0.08f;
        VoiceTimingFrame timing_frame = {{0, 0}, {0, 0}};
        if (v->timing) {
            timing_frame.marker[0] = v->slots[v->cursor % v->capacity].marker;
            timing_frame.marker[1] = v->slots[(v->cursor + 1) % v->capacity].marker;
            timing_frame.weight[0] = 1.0 - v->fraction;
            timing_frame.weight[1] = v->fraction;
        }
        if (delay) {
            if (v->timing) {
                VoiceTimingFrame delayed = v->delay_filled == v->delay_frames ? v->timing_delay[v->delay_position]
                                                                              : (VoiceTimingFrame){{0, 0}, {0, 0}};
                v->timing_delay[v->delay_position] = timing_frame;
                timing_frame = delayed;
            }
            float delayed = v->delay_filled == v->delay_frames ? delay[v->delay_position] : 0;
            delay[v->delay_position] = value;
            if (++v->delay_position == v->delay_frames)
                v->delay_position = 0;
            if (v->delay_filled < v->delay_frames)
                ++v->delay_filled;
            value = delayed;
        }
        if (v->timing)
            stage_timing(v, timing_frame, i);
        for (uint32_t channel = 0; channel < channels; ++channel)
            output[(size_t)i * channels + channel] = value;
        if (value != 0)
            ++nonzero;
        if (fabsf(value) > peak)
            peak = fabsf(value);
        v->fraction += step;
        uint64_t advance = (uint64_t)v->fraction;
        v->cursor += advance;
        v->fraction -= advance;
        if (v->cursor > write) {
            v->cursor = write;
            v->fraction = 0;
        }
    }
    if (underflow) {
        v->delay_filled = 0;
        v->delay_position = 0;
        atomic_fetch_add_explicit(&v->dropped, write - v->cursor, memory_order_relaxed);
        v->cursor = write;
        v->primed = 0;
        v->fraction = 0;
        atomic_fetch_add_explicit(&v->underflows, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&v->discontinuities, 1, memory_order_relaxed);
    }
    overflows = atomic_load_explicit(&v->overflows, memory_order_acquire);
    if (overflows != v->observed_overflows) {
        v->observed_overflows = overflows;
        v->delay_filled = 0;
        v->delay_position = 0;
        uint64_t latest = atomic_load_explicit(&v->write_position, memory_order_acquire);
        atomic_fetch_add_explicit(&v->dropped, latest - v->cursor, memory_order_relaxed);
        v->cursor = latest;
        v->fraction = 0;
        v->primed = 0;
        atomic_fetch_add_explicit(&v->discontinuities, 1, memory_order_relaxed);
        atomic_store_explicit(&v->read_position, v->cursor, memory_order_release);
        memset(output, 0, (size_t)frames * channels * sizeof(float));
        return 0;
    }
    atomic_store_explicit(&v->read_position, v->cursor, memory_order_release);
    if (atomic_load_explicit(&v->state, memory_order_seq_cst) != state) {
        memset(output, 0, (size_t)frames * channels * sizeof(float));
        return 0;
    }
    atomic_fetch_add_explicit(&v->nonzero, nonzero, memory_order_relaxed);
    float old_peak = bits_float(atomic_load_explicit(&v->peak_bits, memory_order_relaxed));
    if (peak > old_peak)
        atomic_store_explicit(&v->peak_bits, float_bits(peak), memory_order_relaxed);
    return nonzero ? 1 : 0;
}

static void stream_flush(VoiceStream *stream, uint64_t write) {
    atomic_fetch_add_explicit(&stream->dropped, write - stream->cursor, memory_order_relaxed);
    stream->cursor = write;
    stream->fraction = 0;
    stream->primed = 0;
    atomic_store_explicit(&stream->read, write, memory_order_release);
}

int32_t lab_voice_render_begin(LabVoice *v, float *output, uint32_t frames, uint32_t channels) {
    if (!v)
        return -1;
    atomic_store_explicit(&v->used, 1, memory_order_release);
    atomic_fetch_add_explicit(&v->callbacks, 1, memory_order_seq_cst);
    uint64_t state = atomic_load_explicit(&v->state, memory_order_seq_cst);
    uint64_t mix = atomic_load_explicit(&v->mix, memory_order_seq_cst);
    uint64_t remaining = v->remaining;
    int32_t result = voice_render(v, output, frames, channels);
    if (result < 0 || !frames)
        return result;
    float *media = atomic_load_explicit(&v->media, memory_order_acquire);
    VoiceStream *stream = atomic_load_explicit(&v->stream, memory_order_acquire);
    if (!media && !stream && !mix)
        return result;
    if (!(state & VOICE_ACTIVE) || (state & VOICE_INVALID) || state != v->timing_render_state ||
        atomic_load_explicit(&v->state, memory_order_seq_cst) != state ||
        ((atomic_load_explicit(&v->mix, memory_order_seq_cst) ^ mix) & MIX_MUTE) ||
        atomic_load_explicit(&v->state, memory_order_seq_cst) != state ||
        atomic_load_explicit(&v->overflows, memory_order_acquire) != v->timing_render_overflows) {
        memset(output, 0, (size_t)frames * channels * sizeof(float));
        v->timing_render_state = 0;
        return 0;
    }
    uint32_t allowed = remaining < frames ? (uint32_t)remaining : frames;
    uint64_t stream_write = 0, stream_overflows = 0, stream_epoch = 0;
    uint64_t stream_consumed = 0, stream_signal = 0, stream_ducked = 0;
    uint64_t stream_observed = 0, stream_enabled = 0, stream_threshold = 0, stream_trigger = 0;
    if (stream && atomic_load_explicit(&stream->stopped, memory_order_seq_cst))
        stream = NULL;
    if (stream) {
        stream_epoch = atomic_load_explicit(&stream->generation, memory_order_seq_cst);
        stream_write = atomic_load_explicit(&stream->write, memory_order_acquire);
        stream_overflows = atomic_load_explicit(&stream->overflows, memory_order_acquire);
        if (stream->observed_overflows != stream_overflows) {
            stream_flush(stream, stream_write);
            stream->observed_overflows = stream_overflows;
        }
        if (stream->epoch != stream_epoch) {
            stream->fraction = 0;
            stream->primed = 0;
            uint64_t start = stream->cursor;
            while (stream->cursor < stream_write &&
                   stream->slots[stream->cursor % stream->capacity].epoch != stream_epoch)
                ++stream->cursor;
            atomic_fetch_add_explicit(&stream->dropped, stream->cursor - start, memory_order_relaxed);
            atomic_store_explicit(&stream->read, stream->cursor, memory_order_release);
            stream->epoch = stream_epoch;
        }
        if (!stream->primed && stream_write - stream->cursor >= stream->target + 1)
            stream->primed = 1;
    }
    float movie_gain = (float)(mix & 0xffffu) / 65535.0f;
    float partner_gain = (float)((mix >> 16) & 0xffffu) / 65535.0f;
    if (mix & MIX_MUTE) {
        partner_gain = 0;
        v->timing_render_state = 0;
    }
    int nonzero = 0;
    for (uint32_t i = 0; i < allowed; ++i) {
        if (media && v->media_position >= v->media_length) {
            memset(output + (size_t)i * channels, 0, (size_t)(frames - i) * channels * sizeof(float));
            break;
        }
        float voice = output[(size_t)i * channels];
        int above_threshold = fabsf(voice) >= 0.006f;
        int trigger = (mix & MIX_DUCK) && partner_gain > 0 && above_threshold;
        if (stream) {
            ++stream_observed;
            stream_enabled += !!(mix & MIX_DUCK);
            stream_threshold += above_threshold;
            stream_trigger += trigger;
        }
        if (trigger)
            v->duck_hold = (uint32_t)(v->output_rate * 0.12);
        else if (v->duck_hold)
            --v->duck_hold;
        float target = (mix & MIX_DUCK) && v->duck_hold ? 0.25f : 1.0f;
        float step =
            target < v->duck_gain ? (float)(1.0 / (v->output_rate * 0.01)) : (float)(1.0 / (v->output_rate * 0.25));
        if (v->duck_gain < target)
            v->duck_gain = fminf(target, v->duck_gain + step);
        else
            v->duck_gain = fmaxf(target, v->duck_gain - step);
        float left = 0, right = 0;
        if (media && v->media_position < v->media_length) {
            uint32_t index = (uint32_t)v->media_position;
            uint32_t next = index + 1 < v->media_length ? index + 1 : index;
            float fraction = (float)(v->media_position - index);
            float l0 = fmaxf(-1, fminf(1, media[(size_t)index * 2]));
            float l1 = fmaxf(-1, fminf(1, media[(size_t)next * 2]));
            float r0 = fmaxf(-1, fminf(1, media[(size_t)index * 2 + 1]));
            float r1 = fmaxf(-1, fminf(1, media[(size_t)next * 2 + 1]));
            left = l0 + (l1 - l0) * fraction;
            right = r0 + (r1 - r0) * fraction;
            v->media_position += v->media_rate / v->output_rate;
            if (v->media_position > v->media_length)
                v->media_position = v->media_length;
        }
        if (stream && stream->primed) {
            if (stream->cursor + 1 >= stream_write) {
                atomic_fetch_add_explicit(&stream->underflows, 1, memory_order_relaxed);
                stream_flush(stream, stream_write);
            } else {
                StreamSlot *first = &stream->slots[stream->cursor % stream->capacity];
                StreamSlot *second = &stream->slots[(stream->cursor + 1) % stream->capacity];
                if (first->epoch != stream_epoch || second->epoch != stream_epoch) {
                    stream_flush(stream, stream_write);
                } else {
                    left = first->left + (second->left - first->left) * (float)stream->fraction;
                    right = first->right + (second->right - first->right) * (float)stream->fraction;
                    left = fmaxf(-1, fminf(1, left));
                    right = fmaxf(-1, fminf(1, right));
                    double ppm = ((double)(stream_write - stream->cursor) - stream->target) * 2000 / stream->target;
                    ppm = fmax(-2000, fmin(2000, ppm));
                    stream->fraction += stream->rate / v->output_rate * (1 + ppm / 1000000);
                    uint64_t advance = (uint64_t)stream->fraction;
                    stream->fraction -= advance;
                    if (advance > stream_write - stream->cursor) {
                        advance = stream_write - stream->cursor;
                        stream->fraction = 0;
                    }
                    stream->cursor += advance;
                    stream_consumed += advance;
                    int audible = channels == 1 ? left + right != 0 : left != 0 || right != 0;
                    if (movie_gain > 0 && audible)
                        ++stream_signal;
                    if (movie_gain > 0 && v->duck_gain < 1 && audible)
                        ++stream_ducked;
                }
            }
        }
        float scale = 0.08f * movie_gain * v->duck_gain;
        float partner = voice * partner_gain;
        if (channels == 1) {
            float value = partner + scale * (left + right) * 0.5f;
            output[i] = fmaxf(-0.08f, fminf(0.08f, value));
            nonzero |= output[i] != 0;
        } else {
            output[(size_t)i * 2] = fmaxf(-0.08f, fminf(0.08f, partner + scale * left));
            output[(size_t)i * 2 + 1] = fmaxf(-0.08f, fminf(0.08f, partner + scale * right));
            nonzero |= output[(size_t)i * 2] != 0 || output[(size_t)i * 2 + 1] != 0;
        }
    }
    if (stream) {
        uint64_t latest_overflows = atomic_load_explicit(&stream->overflows, memory_order_acquire);
        if (latest_overflows != stream_overflows) {
            stream->observed_overflows = latest_overflows;
            stream_flush(stream, atomic_load_explicit(&stream->write, memory_order_acquire));
            memset(output, 0, (size_t)frames * channels * sizeof(float));
            return 0;
        }
        atomic_store_explicit(&stream->read, stream->cursor, memory_order_release);
        if (atomic_load_explicit(&stream->stopped, memory_order_seq_cst) ||
            atomic_load_explicit(&stream->generation, memory_order_seq_cst) != stream_epoch ||
            atomic_load_explicit(&v->state, memory_order_seq_cst) != state) {
            memset(output, 0, (size_t)frames * channels * sizeof(float));
            return 0;
        }
    }
    atomic_store_explicit(&v->media_consumed, (uint32_t)v->media_position, memory_order_release);
    if (atomic_load_explicit(&v->state, memory_order_seq_cst) != state ||
        ((atomic_load_explicit(&v->mix, memory_order_seq_cst) ^ mix) & MIX_MUTE) ||
        atomic_load_explicit(&v->state, memory_order_seq_cst) != state ||
        atomic_load_explicit(&v->overflows, memory_order_acquire) != v->timing_render_overflows) {
        memset(output, 0, (size_t)frames * channels * sizeof(float));
        v->timing_render_state = 0;
        return 0;
    }
    if (stream) {
        atomic_fetch_add_explicit(&stream->consumed, stream_consumed, memory_order_relaxed);
        atomic_fetch_add_explicit(&stream->signal, stream_signal, memory_order_relaxed);
        atomic_fetch_add_explicit(&stream->ducked, stream_ducked, memory_order_relaxed);
        atomic_fetch_add_explicit(&stream->duck_observed, stream_observed, memory_order_relaxed);
        atomic_fetch_add_explicit(&stream->duck_enabled, stream_enabled, memory_order_relaxed);
        atomic_fetch_add_explicit(&stream->partner_threshold, stream_threshold, memory_order_relaxed);
        atomic_fetch_add_explicit(&stream->duck_trigger, stream_trigger, memory_order_relaxed);
    }
    return nonzero ? 1 : 0;
}

void lab_voice_render_finish(LabVoice *v, int keep, uint64_t unit, double rate_scalar, uint64_t commit) {
    if (!v)
        return;
    if (!(v->timing_render_state & VOICE_ACTIVE) ||
        atomic_load_explicit(&v->state, memory_order_seq_cst) != v->timing_render_state ||
        atomic_load_explicit(&v->overflows, memory_order_acquire) != v->timing_render_overflows)
        keep = 0;
    if (keep && v->timing_staged && !commit)
        commit = mach_absolute_time();
    for (uint32_t i = 0; i < v->timing_staged; ++i) {
        VoiceTimingStage stage = v->timing_stage[i];
        uint32_t index = stage.marker - 1;
        if (keep) {
            LabVoiceTiming *record = &v->timing[index];
            record->commit = commit;
            record->unit = unit;
            record->rate_scalar = rate_scalar;
            record->offset = stage.offset;
            record->weight = stage.weight;
        }
        v->timing_pending[index] = 0;
    }
    v->timing_staged = 0;
    atomic_fetch_sub_explicit(&v->callbacks, 1, memory_order_seq_cst);
}

int32_t lab_voice_render(LabVoice *v, float *output, uint32_t frames, uint32_t channels) {
    if (!v)
        return -1;
    int32_t result = lab_voice_render_begin(v, output, frames, channels);
    lab_voice_render_finish(v, result > 0, 0, 0, 0);
    return result;
}

void lab_voice_snapshot(const LabVoice *v, LabVoiceSnapshot *s) {
    if (!v || !s)
        return;
    memset(s, 0, sizeof *s);
    s->input_rate = v->input_rate;
    s->output_rate = v->output_rate;
    s->correction_ppm = bits_float(atomic_load_explicit(&v->correction_bits, memory_order_relaxed));
    s->peak = bits_float(atomic_load_explicit(&v->peak_bits, memory_order_relaxed));
#define LOAD(field, source) s->field = atomic_load_explicit(&v->source, memory_order_relaxed)
    LOAD(accepted_frames, accepted);
    LOAD(rendered_frames, rendered);
    LOAD(nonzero_frames, nonzero);
    LOAD(underflows, underflows);
    LOAD(overflows, overflows);
    LOAD(dropped_frames, dropped);
    LOAD(discontinuities, discontinuities);
    LOAD(high_water_frames, high_water);
#undef LOAD
    uint64_t read = atomic_load_explicit(&v->read_position, memory_order_acquire);
    uint64_t write = atomic_load_explicit(&v->write_position, memory_order_acquire);
    uint64_t depth = write >= read ? write - read : 0;
    s->queued_frames = depth > v->capacity ? v->capacity : (uint32_t)depth;
    s->capacity_frames = v->capacity;
    s->invalidated = !!(atomic_load_explicit(&v->state, memory_order_acquire) & VOICE_INVALID);
}
