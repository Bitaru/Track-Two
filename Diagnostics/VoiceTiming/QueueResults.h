#pragma once
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "LabVoice.h"
#include "QueueSchedules.h"

typedef struct {
    LabVoiceSnapshot stats;
    uint64_t zeros;
    double max_abs_ppm;
    uint32_t peak_step_frames;
    uint32_t forecast_renders, first_forecast_render, first_empty_render, reserve_at_empty_frames;
} QPHealth;

typedef struct {
    double scheduled_ms[QP_MAX_BLOCKS];
    int healthy;
} QPReference;

static inline int qp_cmp_double(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static inline double qp_median(const double *v, int n) {
    return n % 2 ? v[n / 2] : (v[n / 2 - 1] + v[n / 2]) / 2.0;
}

static inline double qp_rank(const double *v, int n, int percent) {
    return v[(n * percent + 99) / 100 - 1];
}

static inline void qp_header(void) {
    puts("profile,scenario,ppm,blocks,policy,healthy,count,matched,tail,interior,lost,zeros,nonzero,underflows,"
         "overflows,dropped_frames,discontinuities,max_abs_ppm,peak_step_frames,valid,scheduled_median_ms,scheduled_"
         "p95_ms,commit_median_ms,comparable,paired_median_gain_ms,paired_p05_gain_ms,paired_p95_wait_gain_ms,late_"
         "median_gain_ms,first_gain_ms,early_median_gain_ms,forecast_renders,first_forecast_render,first_empty_render,"
         "reserve_at_empty_frames");
}

static inline int qp_report(const QPCase *c, const QPEvent *events, const char *policy, const LabVoiceTiming *records,
                            uint32_t count, uint64_t lost, const QPHealth *health, QPReference *baseline,
                            int *healthy) {
    if (!c || !events || !policy || !health || !baseline || !healthy || c->blocks <= 6 || c->blocks > QP_MAX_BLOCKS ||
        count > (uint32_t)c->blocks || (count && !records))
        return 0;

    double scheduled[QP_MAX_BLOCKS], commits[QP_MAX_BLOCKS];
    double by_index[QP_MAX_BLOCKS], gains[QP_MAX_BLOCKS], base_wait[QP_MAX_BLOCKS];
    double late[QP_MAX_BLOCKS];
    int valid = isfinite(health->max_abs_ppm) && health->max_abs_ppm >= 0 && health->max_abs_ppm <= 2000;
    if ((health->forecast_renders == 0) != (health->first_forecast_render == 0) ||
        health->first_forecast_render > (uint32_t)c->blocks ||
        (health->first_forecast_render &&
         health->forecast_renders > (uint32_t)c->blocks - health->first_forecast_render + 1) ||
        (strcmp(policy, "predictive") != 0 && health->forecast_renders) ||
        health->first_empty_render > (uint32_t)c->blocks ||
        (!health->first_empty_render && health->reserve_at_empty_frames) ||
        health->reserve_at_empty_frames > health->stats.capacity_frames)
        valid = 0;
    int matched = 0, interior = 0, tail = 0, next = 0, last_matched = -1;
    int no_loss = count == (uint32_t)c->blocks && !lost && !health->stats.overflows && !health->stats.dropped_frames;
    uint64_t expected_position = 0;
    double previous_time = 0;
    for (int i = 0; i < c->blocks; ++i) {
        by_index[i] = NAN;
        if (!events[i].enqueue_us || !events[i].frames || (i && events[i].enqueue_us < events[i - 1].enqueue_us))
            valid = 0;
    }
    for (uint32_t j = 0; j < count; ++j) {
        const LabVoiceTiming *r = &records[j];
        if (!no_loss) {
            while (next < c->blocks && events[next].enqueue_us < r->enqueue)
                ++next;
        }
        if (next == c->blocks || !r->enqueue || events[next].enqueue_us != r->enqueue) {
            valid = 0;
            continue;
        }
        int index = next++;
        if (no_loss) {
            if (r->position != expected_position)
                valid = 0;
            expected_position += events[index].frames;
        }
        if (!r->commit) {
            if (r->unit || r->offset || r->weight != 0 || r->rate_scalar != 0)
                valid = 0;
            continue;
        }
        double time = (double)r->unit + (double)r->offset * 1000000.0 / QP_RATE;
        if (!r->unit || r->offset >= QP_FRAMES || r->commit < r->enqueue || !isfinite(r->weight) || r->weight <= 0 ||
            !isfinite(r->rate_scalar) || r->rate_scalar != 1.0 || time < (double)r->enqueue ||
            (matched && time < previous_time)) {
            valid = 0;
            continue;
        }
        previous_time = time;
        by_index[index] = (time - (double)r->enqueue) / 1000.0;
        scheduled[matched] = by_index[index];
        commits[matched++] = (double)(r->commit - r->enqueue) / 1000.0;
        last_matched = index;
    }
    for (int i = 0; i < c->blocks; ++i) {
        if (isnan(by_index[i])) {
            if (i <= last_matched)
                ++interior;
            else
                ++tail;
        }
    }
    int ok = valid && count == (uint32_t)c->blocks && !lost && matched && !interior && tail <= 6 &&
             health->stats.nonzero_frames && !health->zeros && !health->stats.underflows && !health->stats.overflows &&
             !health->stats.dropped_frames && !health->stats.discontinuities && !health->stats.invalidated;
    int live = strcmp(policy, "live40") == 0;
    if (live) {
        baseline->healthy = ok;
        for (int i = 0; i < c->blocks; ++i)
            baseline->scheduled_ms[i] = by_index[i];
    }
    *healthy = ok;
    printf("%s,%s,%d,%d,%s,%d,%u,%d,%d,%d,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%.3f,%u,%d", c->profile, c->scenario,
           c->ppm, c->blocks, policy, ok, count, matched, tail, interior, (unsigned long long)lost,
           (unsigned long long)health->zeros, (unsigned long long)health->stats.nonzero_frames,
           (unsigned long long)health->stats.underflows, (unsigned long long)health->stats.overflows,
           (unsigned long long)health->stats.dropped_frames, (unsigned long long)health->stats.discontinuities,
           health->max_abs_ppm, health->peak_step_frames, valid);
    if (!ok) {
        printf(",,,,,,,,,,,%u,%u,%u,%u\n", health->forecast_renders, health->first_forecast_render,
               health->first_empty_render, health->reserve_at_empty_frames);
        return valid;
    }
    qsort(scheduled, (size_t)matched, sizeof(*scheduled), qp_cmp_double);
    qsort(commits, (size_t)matched, sizeof(*commits), qp_cmp_double);
    printf(",%.6f,%.6f,%.6f", qp_median(scheduled, matched), qp_rank(scheduled, matched, 95),
           qp_median(commits, matched));
    if (!baseline->healthy) {
        printf(",,,,,,,,%u,%u,%u,%u\n", health->forecast_renders, health->first_forecast_render,
               health->first_empty_render, health->reserve_at_empty_frames);
        return 1;
    }
    int n = c->blocks - 6, late_start = n * 4 / 5, late_n = 0;
    int early_n = n - late_start;
    for (int i = 0; i < n; ++i) {
        if (!isfinite(by_index[i]) || !isfinite(baseline->scheduled_ms[i])) {
            printf(",,,,,,,,%u,%u,%u,%u\n", health->forecast_renders, health->first_forecast_render,
                   health->first_empty_render, health->reserve_at_empty_frames);
            *healthy = 0;
            return 0;
        }
        base_wait[i] = baseline->scheduled_ms[i];
        scheduled[i] = by_index[i];
        gains[i] = base_wait[i] - scheduled[i];
        if (i < early_n)
            commits[i] = gains[i];
        if (i >= late_start)
            late[late_n++] = gains[i];
    }
    double first_gain = gains[0];
    qsort(commits, (size_t)early_n, sizeof(*commits), qp_cmp_double);
    qsort(gains, (size_t)n, sizeof(*gains), qp_cmp_double);
    qsort(base_wait, (size_t)n, sizeof(*base_wait), qp_cmp_double);
    qsort(scheduled, (size_t)n, sizeof(*scheduled), qp_cmp_double);
    qsort(late, (size_t)late_n, sizeof(*late), qp_cmp_double);
    printf(",%d,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%u,%u,%u,%u\n", n, qp_median(gains, n), qp_rank(gains, n, 5),
           qp_rank(base_wait, n, 95) - qp_rank(scheduled, n, 95), qp_median(late, late_n), first_gain,
           qp_median(commits, early_n), health->forecast_renders, health->first_forecast_render,
           health->first_empty_render, health->reserve_at_empty_frames);
    return 1;
}
