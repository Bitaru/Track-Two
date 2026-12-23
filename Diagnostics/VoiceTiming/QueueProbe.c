/* Standalone: cc -std=c11 -O2 -I Sources/RealtimeCore/include Diagnostics/VoiceTiming/QueueProbe.c -lm -o
 * /tmp/queue-probe */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include "../../Sources/RealtimeCore/LabVoice.c"

enum {
    RATE = 24000,
    TICK_MS = 5,
    DURATION_MS = 10000,
    BLOCK_MS = 20,
    MAX_BLOCK = 481,
    MARKERS = 20,
    MARKER_FRAMES = 240
};

typedef enum { INPUT_FIRST, RENDER_FIRST_ONCE, VARYING_ORDER, DELAYED_INPUT } Schedule;
static const char *schedule_names[] = {"input_first", "render_first_5s", "varying_order", "delayed_input_20ms"};

typedef struct {
    float samples[MAX_BLOCK];
    uint64_t first;
    uint32_t count;
    int present;
} Block;

typedef struct {
    double delay_ms[MARKERS];
    int seen[MARKERS], last_id, candidate, candidate_count, run_id;
    uint64_t zeros, duplicate_or_out_of_order;
    int started;
} Measurements;

/* Source time is the marker's captured frame, not the later callback/push time.
   Compared with push-to-render timing, this includes capture accumulation:
   one block for its first frame, less for a marker later in that block. */
static double marker_source_ms(int id, int ppm) {
    return (6000.0 + id * 12000.0) * 1000.0 / (RATE * (1.0 + ppm / 1000000.0));
}

static void make_block(Block *b, uint64_t first, uint32_t count) {
    b->first = first;
    b->count = count;
    b->present = 1;
    for (uint32_t i = 0; i < count; ++i) {
        uint64_t frame = first + i;
        b->samples[i] = 0.04f;
        if (frame >= 6000) {
            uint64_t relative = frame - 6000;
            uint64_t id = relative / 12000;
            if (id < MARKERS && relative % 12000 < MARKER_FRAMES)
                b->samples[i] = 0.08f + (float)id * 0.006f;
        }
    }
}

static int deliver(LabVoice *voice, Block *b, uint64_t *delivered_frames) {
    if (!b->present)
        return 1;
    if (b->first != *delivered_frames)
        return 0;
    int result = lab_voice_push(voice, b->samples, b->count, 1);
    if (result < 0)
        return 0;
    *delivered_frames += b->count;
    b->present = 0;
    return 1;
}

static void observe(Measurements *m, const float *out, uint32_t count, int time_ms, int ppm) {
    for (uint32_t i = 0; i < count; ++i) {
        float value = out[i];
        if (value != 0)
            m->started = 1;
        else if (m->started)
            ++m->zeros;
        int id = (int)lroundf((value * 4.0f - 0.08f) / 0.006f);
        if (id < 0 || id >= MARKERS || fabsf(value * 4.0f - (0.08f + id * 0.006f)) > 0.0006f)
            id = -1;
        if (id != m->candidate) {
            m->candidate = id;
            m->candidate_count = 1;
        } else {
            ++m->candidate_count;
        }
        if (id < 0)
            m->run_id = -1;
        if (id >= 0 && m->candidate_count == 8 && id != m->run_id) {
            m->run_id = id;
            if (m->seen[id] || id <= m->last_id) {
                ++m->duplicate_or_out_of_order;
            } else {
                m->seen[id] = 1;
                m->last_id = id;
                double output_ms = time_ms + ((double)i - 7.0) * 1000.0 / RATE;
                m->delay_ms[id] = output_ms - marker_source_ms(id, ppm);
            }
        }
    }
}

static int compare_double(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static int run_case(int target_ms, int output_ms, int ppm, Schedule schedule, int *sensitive) {
    LabVoice *v = lab_voice_create(RATE, RATE, 11.0);
    if (!v)
        return 0;
    /* The default remains untouched; alternatives are local to this experiment. */
    if (target_ms != 40)
        v->target = (uint32_t)(RATE * target_ms / 1000);
    if (v->target != (uint32_t)(RATE * target_ms / 1000)) {
        lab_voice_release(v);
        return 0;
    }
    lab_voice_enable(v, 1);
    Measurements m = {.last_id = -1, .candidate = -1, .run_id = -1};
    Block current = {0}, held = {0};
    uint64_t input_frames = 0, delivered_frames = 0, remainder = 0;
    float output[RATE * 20 / 1000];
    int ok = 1, captures = 0, held_at = -1, released_at = -1;
    /* The final capture completes at the duration boundary; no future render is made. */
    for (int t = 0; t <= DURATION_MS; t += TICK_MS) {
        int input_due = t > 0 && t % BLOCK_MS == 0;
        int output_due = t < DURATION_MS && t % output_ms == 0;
        if (input_due) {
            remainder += (uint64_t)(RATE * BLOCK_MS / 1000) * (1000000 + ppm);
            uint32_t count = (uint32_t)(remainder / 1000000);
            remainder %= 1000000;
            if (count > MAX_BLOCK) {
                ok = 0;
                break;
            }
            if (current.present) {
                ok = 0;
                break;
            }
            make_block(&current, input_frames, count);
            input_frames += count;
            ++captures;
        }
        int render_first = schedule == RENDER_FIRST_ONCE && t == 5000;
        if (schedule == VARYING_ORDER && input_due && output_due)
            render_first = ((t / BLOCK_MS) % 4 == 1 || (t / BLOCK_MS) % 7 == 0);
        if (schedule == DELAYED_INPUT && t == 5000 && input_due) {
            if (held.present) {
                ok = 0;
                break;
            }
            held = current;
            current.present = 0;
            held_at = t;
        }
        if (input_due && held.present && t != 5000) {
            if (t != 5020 || !current.present || render_first || !deliver(v, &held, &delivered_frames)) {
                ok = 0;
                break;
            }
            released_at = t;
        }
        if (!render_first && input_due && !deliver(v, &current, &delivered_frames)) {
            ok = 0;
            break;
        }
        if (output_due) {
            uint32_t n = (uint32_t)(RATE * output_ms / 1000);
            if (lab_voice_render(v, output, n, 1) < 0) {
                ok = 0;
                break;
            }
            observe(&m, output, n, t, ppm);
        }
        if (render_first && input_due && !deliver(v, &current, &delivered_frames)) {
            ok = 0;
            break;
        }
    }
    LabVoiceSnapshot s;
    lab_voice_snapshot(v, &s);
    lab_voice_release(v);
    if (!ok || held.present || current.present || captures != DURATION_MS / BLOCK_MS ||
        delivered_frames != input_frames ||
        input_frames != (uint64_t)(RATE * DURATION_MS / 1000) * (1000000 + ppm) / 1000000 ||
        (schedule == DELAYED_INPUT ? (held_at != 5000 || released_at != 5020) : (held_at != -1 || released_at != -1)))
        return 0;
    int missing = 0;
    double sorted[MARKERS];
    for (int i = 0; i < MARKERS; ++i) {
        if (!m.seen[i])
            ++missing;
        else if (!isfinite(m.delay_ms[i]) || m.delay_ms[i] < 0 || m.delay_ms[i] > DURATION_MS)
            return 0;
        sorted[i] = m.delay_ms[i];
    }
    if (target_ms == 40 && schedule == INPUT_FIRST &&
        (missing || m.duplicate_or_out_of_order || m.zeros || s.underflows || s.overflows || s.dropped_frames ||
         s.discontinuities))
        return 0;
    if (target_ms == 20 && output_ms == 20 && schedule == DELAYED_INPUT &&
        (m.zeros || missing || s.underflows || s.overflows || s.dropped_frames || s.discontinuities))
        *sensitive = 1;
    printf("%d,%d,%d,%d,%s,%d,%d,%d,%d,", RATE, BLOCK_MS, output_ms, target_ms, schedule_names[schedule], ppm,
           DURATION_MS, MARKERS, missing);
    /* Missing markers invalidate every summary, rather than silently improving it. */
    if (missing || m.duplicate_or_out_of_order)
        printf(",,,");
    else {
        qsort(sorted, MARKERS, sizeof sorted[0], compare_double);
        printf("%.3f,%.3f,%.3f,", m.delay_ms[0], (sorted[9] + sorted[10]) / 2.0, sorted[18]);
    }
    printf("%llu,%llu,%llu,%llu,%llu,%llu\n", (unsigned long long)m.zeros, (unsigned long long)s.underflows,
           (unsigned long long)s.overflows, (unsigned long long)s.dropped_frames, (unsigned long long)s.discontinuities,
           (unsigned long long)m.duplicate_or_out_of_order);
    return 1;
}

int main(void) {
    static const int targets[] = {40, 30, 20}, outputs[] = {20, 10, 5}, ppms[] = {-500, 0, 500};
    int sensitive = 0;
    puts(
        "rate_hz,input_ms,output_ms,target_ms,schedule,input_ppm,duration_ms,markers,missing_markers,initial_ms,median_"
        "ms,p95_ms,post_priming_zero_frames,underflows,overflows,dropped_frames,discontinuities,misassociated_markers");
    for (unsigned a = 0; a < sizeof targets / sizeof *targets; ++a)
        for (unsigned b = 0; b < sizeof outputs / sizeof *outputs; ++b)
            for (unsigned c = 0; c < sizeof ppms / sizeof *ppms; ++c)
                for (int d = INPUT_FIRST; d <= DELAYED_INPUT; ++d)
                    if (!run_case(targets[a], outputs[b], ppms[c], (Schedule)d, &sensitive)) {
                        fprintf(stderr,
                                "invalid measurement or stable control: target=%d output=%d ppm=%d schedule=%s\n",
                                targets[a], outputs[b], ppms[c], schedule_names[d]);
                        return 1;
                    }
    if (!sensitive) {
        fprintf(stderr, "delayed-input sensitivity control did not expose a gap\n");
        return 1;
    }
    return 0;
}
