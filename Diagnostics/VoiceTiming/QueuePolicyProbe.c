/* Offline only: cc -std=c11 -O2 -Wall -Wextra -Werror -I Sources/RealtimeCore/include
 * Diagnostics/VoiceTiming/QueuePolicyProbe.c -lm -o /tmp/queue-policy-probe */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "../../Sources/RealtimeCore/LabVoice.c"
#include "QueueSchedules.h"
#include "QueueResults.h"
#include "QueuePrediction.h"

static int cases, stable_controls, fixed_control, stall_control;
static int forecast_controls[4];
static uint32_t irregular_controls;
static QPHealth forecast_feedback, forecast_crossing, forecast_distant, forecast_level;

enum {
    POLICY_LIVE40,
    POLICY_FIXED30,
    POLICY_FIXED39,
    POLICY_PREFIX5,
    POLICY_GUARDED5,
    POLICY_FEEDBACK,
    POLICY_PREDICTIVE,
    POLICY_COUNT
};

static int run_case(const QPCase *c, const QPEvent *events) {
    static const char *const names[POLICY_COUNT] = {"live40",   "fixed30",  "fixed39",   "prefix5",
                                                    "guarded5", "feedback", "predictive"};
    QPReference baseline = {0};
    for (int policy = 0; policy < POLICY_COUNT; ++policy) {
        LabVoice *v = lab_voice_create(QP_RATE, QP_RATE, 3600);
        if (!v) {
            fprintf(stderr, "Invalid measurement: profile=%s scenario=%s ppm=%d policy=%s (voice allocation failed)\n",
                    c->profile, c->scenario, c->ppm, names[policy]);
            return 0;
        }
        const char *failure = "invalid measurement";
        int ok = 0, healthy = 0, started = 0, partial = 0;
        int input = 0, output = 0;
        uint64_t accepted = 0, rendered = 0, nonzero = 0, accepted_blocks = 0, previous_blocks = 0;
        uint32_t prefix_frames = 0;
        QPHealth health = {0};
        QPPrediction prediction = {0};
        float samples[481], out[QP_FRAMES];
        for (int i = 0; i < 481; ++i)
            samples[i] = 0.2f;
        if (v->target != 960 || !lab_voice_claim_output(v) || !lab_voice_prepare_timing(v, (uint32_t)c->blocks))
            goto done;
        if (policy == POLICY_FIXED30)
            v->target = 720;
        else if (policy == POLICY_FIXED39)
            v->target = 936;
        else if (policy >= POLICY_PREFIX5)
            v->target = 720;
        lab_voice_enable(v, 1);
        while (input < c->blocks || output < c->blocks) {
            int push = output == c->blocks ||
                       (input < c->blocks &&
                        (events[input].enqueue_us < events[output].commit_us ||
                         (events[input].enqueue_us == events[output].commit_us && !events[output].render_first)));
            if (push) {
                const QPEvent *e = &events[input++];
                int result =
                    lab_voice_push_timed(v, samples, e->frames, 1, e->enqueue_us - 20000, e->enqueue_us, e->enqueue_us);
                if (result < 0)
                    goto done;
                if (result == 1) {
                    accepted += e->frames;
                    ++accepted_blocks;
                    if (policy == POLICY_PREDICTIVE)
                        qp_prediction_input(&prediction, e->enqueue_us);
                }
            } else {
                const QPEvent *e = &events[output++];
                uint64_t write = atomic_load_explicit(&v->write_position, memory_order_acquire);
                uint64_t depth = write - v->cursor;
                if (started && !health.first_empty_render && accepted_blocks == previous_blocks) {
                    health.first_empty_render = (uint32_t)output;
                    health.reserve_at_empty_frames = (uint32_t)depth;
                }
                previous_blocks = accepted_blocks;
                uint32_t prefix = 0;
                if (policy >= POLICY_PREFIX5 && !partial && !started && !v->primed && depth >= 721 &&
                    atomic_load_explicit(&v->overflows, memory_order_acquire) == v->observed_overflows) {
                    if (policy <= POLICY_GUARDED5)
                        prefix = 120;
                    else if (depth < 961)
                        prefix = 240;
                    else
                        v->target = 960;
                    if (prefix) {
                        partial = 1;
                        prefix_frames = prefix;
                    }
                }
                if (policy >= POLICY_PREFIX5 && policy <= POLICY_GUARDED5 && partial && !prefix) {
                    if (policy == POLICY_PREFIX5) {
                        v->target = 960;
                    } else {
                        int64_t target = 1080 + 4 * (1080 - (int64_t)depth);
                        if (target < 840)
                            target = 840;
                        if (target > 1440)
                            target = 1440;
                        v->target = (uint32_t)target;
                    }
                } else if (policy >= POLICY_FEEDBACK) {
                    int forecast = 0;
                    uint32_t target = qp_prediction_target(&prediction, e->commit_us, depth, started, &forecast);
                    if (started)
                        v->target = target;
                    if (forecast) {
                        ++health.forecast_renders;
                        if (!health.first_forecast_render)
                            health.first_forecast_render = (uint32_t)output;
                    }
                }
                uint64_t before = v->cursor;
                if (prefix)
                    memset(out, 0, prefix * sizeof *out);
                uint32_t frames = QP_FRAMES - prefix;
                int result = lab_voice_render_begin(v, out + prefix, frames, 1);
                lab_voice_render_finish(v, result > 0, e->unit_us + (uint64_t)prefix * 1000000 / QP_RATE, 1.0,
                                        e->commit_us);
                if (result < 0)
                    goto done;
                rendered += frames;
                uint64_t step = v->cursor - before;
                if (step > health.peak_step_frames)
                    health.peak_step_frames = (uint32_t)step;
                double correction =
                    fabs((double)bits_float(atomic_load_explicit(&v->correction_bits, memory_order_relaxed)));
                if (correction > health.max_abs_ppm)
                    health.max_abs_ppm = correction;
                for (uint32_t i = 0; i < QP_FRAMES; ++i) {
                    if (out[i] != 0) {
                        started = 1;
                        ++nonzero;
                    } else if (started) {
                        ++health.zeros;
                    }
                }
            }
        }
        lab_voice_enable(v, 0);
        if (!lab_voice_quiescent(v))
            goto done;
        lab_voice_snapshot(v, &health.stats);
        uint32_t count = 0;
        uint64_t lost = 0;
        const LabVoiceTiming *records = lab_voice_take_timing(v, &count, &lost);
        if (!records || input != c->blocks || output != c->blocks || health.stats.accepted_frames != accepted ||
            health.stats.rendered_frames != rendered || health.stats.nonzero_frames != nonzero ||
            count != accepted_blocks || rendered + prefix_frames != (uint64_t)c->blocks * QP_FRAMES ||
            (policy >= POLICY_PREFIX5 && policy <= POLICY_GUARDED5 && !partial) || rendered > v->budget ||
            v->remaining != v->budget - rendered)
            goto done;
        if (!qp_report(c, events, names[policy], records, count, lost, &health, &baseline, &healthy))
            goto done;
        if (policy == POLICY_LIVE40 && !strcmp(c->scenario, "stable") && c->ppm == 0 &&
            (!strcmp(c->profile, "first_ab") || !strcmp(c->profile, "first_ba") || !strcmp(c->profile, "second_ab") ||
             !strcmp(c->profile, "second_ba"))) {
            if (!healthy) {
                failure = "baseline control failed";
                goto done;
            }
            ++stable_controls;
        }
        if (policy == POLICY_FIXED30 && health.stats.underflows && health.zeros &&
            (!strcmp(c->scenario, "reverse_once") || !strcmp(c->scenario, "late_5s") ||
             !strcmp(c->scenario, "late_14s") || !strcmp(c->scenario, "late_44s") ||
             !strcmp(c->scenario, "cadence_late")))
            fixed_control = 1;
        if (policy == POLICY_LIVE40 && health.stats.underflows && health.zeros && !strcmp(c->scenario, "stall_40ms"))
            stall_control = 1;
        if (!strcmp(c->profile, "second_ba") && !strcmp(c->scenario, "cadence") && c->ppm == -500) {
            if (policy == POLICY_FEEDBACK) {
                forecast_feedback = health;
                ++forecast_controls[3];
            }
            if (policy == POLICY_PREDICTIVE) {
                forecast_crossing = health;
                ++forecast_controls[0];
            }
        } else if (policy == POLICY_PREDICTIVE && !strcmp(c->profile, "second_ab") && !strcmp(c->scenario, "cadence") &&
                   c->ppm == -500) {
            forecast_distant = health;
            ++forecast_controls[1];
        } else if (policy == POLICY_PREDICTIVE && !strcmp(c->profile, "second_ba") && !strcmp(c->scenario, "stable") &&
                   c->ppm == 0) {
            forecast_level = health;
            ++forecast_controls[2];
        }
        ok = 1;
    done:
        lab_voice_enable(v, 0);
        lab_voice_release(v);
        if (!ok) {
            fprintf(stderr, "%s: profile=%s scenario=%s ppm=%d policy=%s\n", failure, c->profile, c->scenario, c->ppm,
                    names[policy]);
            return 0;
        }
    }
    static const char *const irregular_profiles[] = {"age2", "age6", "age10", "age14"};
    for (int p = 0; p < 4; ++p) {
        if (!strcmp(c->profile, irregular_profiles[p]) && c->blocks == 750 &&
            (c->ppm == -500 || c->ppm == 0 || c->ppm == 500)) {
            int s = !strcmp(c->scenario, "regular") ? 0 : !strcmp(c->scenario, "delayed") ? 1 : -1;
            if (s >= 0)
                irregular_controls |= UINT32_C(1) << (p * 6 + (c->ppm / 500 + 1) * 2 + s);
        }
    }
    ++cases;
    return 1;
}

int main(void) {
    qp_header();
    if (!qp_each_case(run_case)) {
        fprintf(stderr, "Queue policy experiment stopped before completing the schedule.\n");
        return 1;
    }
    if (cases != 112 || stable_controls != 4 || irregular_controls != UINT32_C(0xffffff)) {
        fprintf(stderr, "Missing schedule controls: cases=%d/112 stable=%d/4 irregular=%06x/ffffff\n", cases,
                stable_controls, (unsigned)irregular_controls);
        return 1;
    }
    if (!fixed_control || !stall_control) {
        fprintf(stderr, "Missing starvation sensitivity controls: fixed30=%d live40_stall=%d\n", fixed_control,
                stall_control);
        return 1;
    }
    if (forecast_controls[0] != 1 || forecast_controls[1] != 1 || forecast_controls[2] != 1 ||
        forecast_controls[3] != 1) {
        fprintf(stderr, "Missing forecast controls: crossing=%d distant=%d level=%d feedback=%d\n",
                forecast_controls[0], forecast_controls[1], forecast_controls[2], forecast_controls[3]);
        return 1;
    }
    if (!forecast_crossing.first_forecast_render || !forecast_crossing.first_empty_render ||
        forecast_crossing.first_forecast_render >= forecast_crossing.first_empty_render ||
        !forecast_feedback.first_empty_render ||
        forecast_crossing.reserve_at_empty_frames <= forecast_feedback.reserve_at_empty_frames) {
        fprintf(stderr,
                "Forecast crossing control failed: forecast=%u empty=%u reserve=%u feedback_empty=%u "
                "feedback_reserve=%u\n",
                forecast_crossing.first_forecast_render, forecast_crossing.first_empty_render,
                forecast_crossing.reserve_at_empty_frames, forecast_feedback.first_empty_render,
                forecast_feedback.reserve_at_empty_frames);
        return 1;
    }
    if (forecast_distant.forecast_renders || forecast_level.forecast_renders) {
        fprintf(stderr, "Unexpected forecast: distant=%u level=%u\n", forecast_distant.forecast_renders,
                forecast_level.forecast_renders);
        return 1;
    }
    return 0;
}
