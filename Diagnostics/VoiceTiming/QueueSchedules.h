#pragma once

#include <stdint.h>
#include <string.h>

enum { QP_RATE = 24000, QP_FRAMES = 480, QP_MAX_BLOCKS = 2250 };
typedef struct {
    const char *profile, *scenario;
    int ppm, blocks;
} QPCase;
typedef struct {
    uint64_t enqueue_us, commit_us, unit_us;
    uint32_t frames;
    int render_first;
} QPEvent;

static inline int qp_schedule_case(int (*run)(const QPCase *, const QPEvent *), const char *profile,
                                   const char *scenario, int ppm, int blocks, int offset, int lead) {
    QPEvent events[QP_MAX_BLOCKS];
    const int cadence = strcmp(scenario, "cadence") == 0 || strcmp(scenario, "cadence_late") == 0;
    const int jitter = strcmp(scenario, "jitter") == 0;
    const int stall = strcmp(scenario, "stall_40ms") == 0;
    int delayed = -1;
    if (strcmp(scenario, "late_5s") == 0)
        delayed = 249;
    if (strcmp(scenario, "late_14s") == 0 || strcmp(scenario, "cadence_late") == 0)
        delayed = 699;
    if (strcmp(scenario, "late_44s") == 0)
        delayed = 2199;
    const int interval = 20000 - (cadence ? ppm / 50 : 0);
    uint64_t remainder = 0, total = 0;
    if (!run || (ppm != -500 && ppm != 0 && ppm != 500) || (blocks != 750 && blocks != 2250) || interval <= 0 ||
        lead <= 0 || offset <= -1020000 || delayed >= blocks - 1 || (stall && blocks <= 251))
        return 0;
    for (int i = 0; i < blocks; ++i) {
        const int64_t nominal = INT64_C(1020000) + (int64_t)i * 20000;
        int64_t input = INT64_C(1020000) + (int64_t)i * interval;
        int64_t commit = nominal + offset + (jitter ? (i % 2 ? -500 : 500) : 0);
        int64_t unit = nominal + offset + lead;
        if (i == delayed)
            input += interval;
        if (stall && (i == 249 || i == 250))
            input = INT64_C(1020000) + INT64_C(251) * interval;
        if (cadence) {
            events[i].frames = QP_FRAMES;
        } else {
            remainder += (uint64_t)QP_FRAMES * (uint64_t)(1000000 + ppm);
            events[i].frames = (uint32_t)(remainder / 1000000);
            remainder %= 1000000;
        }
        if (input <= 0 || commit <= 0 || unit <= commit || events[i].frames < 479 || events[i].frames > 481)
            return 0;
        events[i].enqueue_us = (uint64_t)input;
        events[i].commit_us = (uint64_t)commit;
        events[i].unit_us = (uint64_t)unit;
        events[i].render_first =
            strcmp(scenario, "render_first") == 0 || (strcmp(scenario, "reverse_once") == 0 && i == 249);
        total += events[i].frames;
        if (i && (events[i].enqueue_us < events[i - 1].enqueue_us || events[i].commit_us <= events[i - 1].commit_us ||
                  events[i].unit_us <= events[i - 1].unit_us))
            return 0;
    }
    uint64_t expected =
        cadence ? (uint64_t)blocks * QP_FRAMES : (uint64_t)blocks * QP_FRAMES * (uint64_t)(1000000 + ppm) / 1000000;
    if (total != expected || (delayed >= 0 && events[delayed].enqueue_us != events[delayed + 1].enqueue_us) ||
        (stall &&
         (events[249].enqueue_us != events[251].enqueue_us || events[250].enqueue_us != events[251].enqueue_us)) ||
        (jitter && !(events[0].commit_us > events[0].enqueue_us && events[1].commit_us < events[1].enqueue_us &&
                     events[1].unit_us - events[0].unit_us == 20000)))
        return 0;
    QPCase c = {profile, scenario, ppm, blocks};
    return run(&c, events) != 0;
}

static inline int qp_holdout_case(int (*run)(const QPCase *, const QPEvent *), const char *profile,
                                  const char *scenario, int ppm, int offset, int noise, int delayed) {
    QPEvent events[750];
    const int interval = 20000 - ppm / 50;
    if (!run || (ppm != -650 && ppm != -750 && ppm != -850 && ppm != 0) || interval <= 0 || offset <= -1020000 ||
        (noise != 0 && noise != 1) || (delayed != 0 && delayed != 1))
        return 0;
    for (int i = 0; i < 750; ++i) {
        const int input_index = delayed && i == 699 ? 700 : i;
        const int jitter = noise ? (input_index % 2 ? -200 : 200) : 0;
        const int64_t nominal = INT64_C(1020000) + (int64_t)i * 20000;
        const int64_t input = INT64_C(1020000) + (int64_t)input_index * interval + jitter;
        const int64_t commit = nominal + offset;
        const int64_t unit = commit + 20000;
        if (input <= 0 || commit <= 0 || unit <= commit || (ppm == 0 && input <= commit))
            return 0;
        events[i].enqueue_us = (uint64_t)input;
        events[i].commit_us = (uint64_t)commit;
        events[i].unit_us = (uint64_t)unit;
        events[i].frames = QP_FRAMES;
        events[i].render_first = 0;
        if (i && (events[i].enqueue_us < events[i - 1].enqueue_us ||
                  (events[i].enqueue_us == events[i - 1].enqueue_us && !(delayed && i == 700)) ||
                  events[i].commit_us <= events[i - 1].commit_us || events[i].unit_us <= events[i - 1].unit_us))
            return 0;
    }
    if (delayed && events[699].enqueue_us != events[700].enqueue_us)
        return 0;
    /* Input i meets its deadline when it arrives by commit i+1, including ties. */
    int crossings = 0;
    int previous_late = events[0].enqueue_us > events[1].commit_us;
    if (ppm < 0 && !noise && !delayed && previous_late)
        return 0;
    for (int i = 0; i < 749; ++i) {
        const int late = events[i].enqueue_us > events[i + 1].commit_us;
        if (ppm == 0 && late && !(delayed && i == 699))
            return 0;
        if (i && late != previous_late)
            ++crossings;
        previous_late = late;
    }
    if (ppm < 0 && !noise && !delayed && (crossings != 1 || !previous_late))
        return 0;
    QPCase c = {profile, scenario, ppm, 750};
    return run(&c, events) != 0;
}

static inline int qp_irregular_case(int (*run)(const QPCase *, const QPEvent *), const char *profile,
                                    const char *scenario, int ppm, int p, int delayed) {
    QPEvent events[750];
    uint32_t seed = 1;
    if (!run || p < 0 || p >= 4 || (ppm != -500 && ppm != 0 && ppm != 500) || (delayed != 0 && delayed != 1))
        return 0;
    for (int i = 0; i < 750; ++i) {
        seed = 1664525u * seed + 1013904223u;
        int noise = (int)((seed >> 16) % 401) - 200;
        int commit = 1020000 + i * 20000 - 18000 + p * 4000;
        events[i] = (QPEvent){1020000 + i * (20000 - ppm / 50) + noise, commit, commit + 20000, 480, 0};
    }
    if (delayed)
        events[699].enqueue_us = events[700].enqueue_us;
    for (int i = 1; i < 750; ++i)
        if (events[i].enqueue_us < events[i - 1].enqueue_us ||
            (events[i].enqueue_us == events[i - 1].enqueue_us && !(delayed && i == 700)) ||
            events[i].commit_us <= events[i - 1].commit_us || events[i].unit_us <= events[i - 1].unit_us)
            return 0;
    if (delayed && events[699].enqueue_us != events[700].enqueue_us)
        return 0;
    QPCase c = {profile, scenario, ppm, 750};
    return run(&c, events) != 0;
}

static inline int qp_each_case(int (*run)(const QPCase *, const QPEvent *)) {
    static const char *const profiles[] = {"first_ab", "first_ba", "second_ab", "second_ba"};
    static const int offsets[] = {-4083, -11232, -5736, -14203};
    static const int leads[] = {20000, 20000, 19920, 19926};
    static const char *const scenarios[] = {"stable", "late_5s", "late_14s", "late_44s"};
    static const char *const tie_scenarios[] = {"stable", "render_first", "reverse_once", "jitter", "late_5s"};
    for (int p = 0; p < 4; ++p) {
        for (int ppm = -500; ppm <= 500; ppm += 500) {
            for (int s = 0; s < 4; ++s)
                if (!qp_schedule_case(run, profiles[p], scenarios[s], ppm, s == 3 ? 2250 : 750, offsets[p], leads[p]))
                    return 0;
            if (p >= 2 && ppm != 0) {
                if (!qp_schedule_case(run, profiles[p], "cadence", ppm, 750, offsets[p], leads[p]) ||
                    !qp_schedule_case(run, profiles[p], "cadence_late", ppm, 750, offsets[p], leads[p]))
                    return 0;
            }
        }
    }
    for (int ppm = -500; ppm <= 500; ppm += 500)
        for (int s = 0; s < 5; ++s)
            if (!qp_schedule_case(run, "tie", tie_scenarios[s], ppm, 750, 0, 20000))
                return 0;
    if (!qp_schedule_case(run, "tie", "stall_40ms", 0, 750, 0, 20000))
        return 0;
    static const char *const hold_profiles[] = {"hold_early", "hold_mid", "hold_late", "hold_level"};
    static const int hold_ppm[] = {-650, -750, -850, 0};
    static const int hold_offsets[] = {-18050, -13250, -8950, -10000};
    static const char *const hold_scenarios[] = {"clean", "late", "noise", "noise_late"};
    for (int p = 0; p < 4; ++p)
        for (int s = 0; s < 4; ++s)
            if (!qp_holdout_case(run, hold_profiles[p], hold_scenarios[s], hold_ppm[p], hold_offsets[p], s >= 2, s % 2))
                return 0;
    static const char *const irregular_profiles[] = {"age2", "age6", "age10", "age14"};
    static const char *const irregular_scenarios[] = {"regular", "delayed"};
    for (int p = 0; p < 4; ++p)
        for (int ppm = -500; ppm <= 500; ppm += 500)
            for (int s = 0; s < 2; ++s)
                if (!qp_irregular_case(run, irregular_profiles[p], irregular_scenarios[s], ppm, p, s))
                    return 0;
    return 1;
}
