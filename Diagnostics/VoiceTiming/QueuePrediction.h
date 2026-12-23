#pragma once
#include <stdint.h>

/* The only clock observations are accepted enqueue times and render commits.
 * A least-squares slope of arrival phase over 64 good intervals estimates
 * input drift against the 20 ms output period. Discard a stall and its
 * following catch-up interval, rather than letting a transient stand in for
 * sustained drift. A positive slope means arrivals move later relative to
 * renders. The age of the latest arrival is the slack before that arrival
 * moves past the current render; project its first-order decrease using the
 * slope over 650 renders. This horizon gives the
 * bounded 0.2% correction time to add roughly one block, not a prediction of
 * an individual delayed input. After a render without a new arrival, keep
 * building until eight consecutive renders each see one arrival and at least
 * 1008 frames before rendering. An empty render, catch-up burst, or low
 * reserve resets that confirmation. Limit the entire forecast to 800 renders
 * and then cool down for 64 renders, including after confirmed recovery. */
typedef struct {
    uint64_t latest_us, inputs, render_inputs;
    int32_t errors[64];
    unsigned count, next, skip, active, recovering, recovery_confirm, active_renders, cooldown;
} QPPrediction;

static inline void qp_prediction_input(QPPrediction *p, uint64_t enqueue_us) {
    if (p->latest_us) {
        uint64_t interval = enqueue_us - p->latest_us;
        if (interval < 18000 || interval > 22000) {
            p->skip = 1;
        } else if (p->skip) {
            p->skip = 0;
        } else {
            int32_t error = (int32_t)interval - 20000;
            if (p->count < 64)
                ++p->count;
            p->errors[p->next] = error;
            p->next = (p->next + 1) % 64;
        }
    }
    p->latest_us = enqueue_us;
    ++p->inputs;
}

static inline uint32_t qp_prediction_target(QPPrediction *p, uint64_t render_us, uint64_t depth, int started,
                                            int *forecast) {
    uint64_t arrivals = p->inputs - p->render_inputs;
    int new_input = arrivals != 0;
    p->render_inputs = p->inputs;
    if (p->cooldown)
        --p->cooldown;
    if (p->active && !new_input)
        p->recovering = 1;
    if (p->active && p->recovering) {
        if (arrivals == 1 && depth >= 1008)
            ++p->recovery_confirm;
        else
            p->recovery_confirm = 0;
    }
    if (p->active && (p->active_renders >= 800 || p->recovery_confirm >= 8)) {
        p->active = 0;
        p->recovering = 0;
        p->recovery_confirm = 0;
        p->active_renders = 0;
        p->cooldown = 64;
    }
    if (!p->active && !p->cooldown && started && new_input && p->count == 64 && render_us >= p->latest_us) {
        uint64_t age = render_us - p->latest_us;
        if (age < 20000) {
            /* The phase slope weights each interval by j * (65 - j).
             * The weights sum to 64 * 65 * 66 / 6 = 45760. */
            int64_t weighted_error = 0;
            for (unsigned j = 1; j <= 64; ++j)
                weighted_error += (int64_t)p->errors[(p->next + j - 1) % 64] * j * (65 - j);
            if (weighted_error >= 2 * 45760 && age * 45760 <= (uint64_t)weighted_error * 650)
                p->active = 1;
        }
    }
    *forecast = p->active != 0;
    if (p->active)
        ++p->active_renders;
    int64_t desired = p->active ? 1460 : 1008;
    int64_t bounded_depth = (int64_t)(depth > 2880 ? 2880 : depth);
    int64_t target = desired + 12 * (desired - bounded_depth);
    if (target < 600)
        target = 600;
    if (target > (p->active ? 2880 : 1440))
        target = p->active ? 2880 : 1440;
    return (uint32_t)target;
}
