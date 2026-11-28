/*
 * mob_webrtc_playout.h: how deep the playout ring may stand (beads webrtc-a9t.24).
 *
 * Header-only and free of erl_nif/mob_audio_io so test/native/playout_test.c
 * runs this exact code on the host.
 *
 * Two parts:
 *
 * jitter_est (audio_play's side, under play_lock) learns how deep the ring
 * has to be. Each packet's delay variation is its arrival time minus the
 * media time its RTP timestamp says it starts at (48 kHz, unwrapped, so a
 * lost or reordered packet moves nothing else), both from the first packet
 * after a JITTER_WARMUP_MS warmup: a call's first packets arrive as one
 * burst up to ~190 ms late (measured Moto G → iPhone), which would hold the
 * target at the ceiling for the whole window. Over the last JITTER_WINDOW_S
 * seconds, kept as one-second buckets (one more than that, so a spike in a
 * bucket's last moment still counts 30 s later),
 * the spread between the earliest and the latest packet is how far behind
 * schedule a packet can be; the target is that plus a margin, clamped. A
 * late spike holds the target up for the whole window, so a network that
 * spikes every few seconds keeps its headroom; a calm one comes down to the
 * floor once the spike leaves the window. Until the window has filled the
 * target goes up but not below PLAYOUT_DEFAULT_TARGET_MS: a call that
 * started calm and dropped to the floor underran at its first spike (once a
 * call, iPhone → Moto G), because a raised target is only reached at an
 * underrun.
 *
 * playout_ctl (the audio thread's side) holds the ring at that target. Packets
 * arrive in 20 ms steps and in bursts, and nothing used to take the ring back
 * down: whatever depth the start of a call left (125-160 ms measured on an
 * iPhone, against a 60 ms prebuffer) stayed for the whole call. The
 * controller watches the smallest fill the ring reaches over each window of
 * rendered audio, measured before each render reads its block. A minimum
 * above keep + slack, where keep = target + the render size, is audio that
 * is never needed to ride out jitter, so the excess over keep is dropped
 * once, at the window's end. Counting the render size keeps a large callback
 * (4096 frames on a locked iPhone) from being drained into an underrun. A
 * raised target is reached after the next underrun, which re-prebuffers to it.
 */
#ifndef MOB_WEBRTC_PLAYOUT_H
#define MOB_WEBRTC_PLAYOUT_H

#include <stddef.h>
#include <stdint.h>

/* A fixed 40 ms underran on Moto G → iPhone Wi-Fi, where single packets ran
 * up to 60 ms late a few times a minute: 60 ms is the start, until jitter
 * has been measured. */
#define PLAYOUT_DEFAULT_TARGET_MS 60
#define PLAYOUT_MIN_TARGET_MS 20
#define PLAYOUT_MAX_TARGET_MS 200
#define PLAYOUT_JITTER_MARGIN_MS 10
#define PLAYOUT_SLACK_MS 20
#define PLAYOUT_WINDOW_MS 1000
#define JITTER_WINDOW_S 30
#define JITTER_WARMUP_MS 1000

/* ── Jitter → target ─────────────────────────────────────────────────────── */

#define JITTER_BUCKETS (JITTER_WINDOW_S + 1)

typedef struct {
    int64_t min_d[JITTER_BUCKETS], max_d[JITTER_BUCKETS]; /* per one-second bucket, us */
    int64_t first_us;   /* arrival of the first packet, then of the first after warmup */
    int64_t first_ts;   /* its unwrapped RTP timestamp */
    int64_t last_ts;    /* the last packet's unwrapped RTP timestamp */
    uint32_t last_raw;  /* and as it arrived, for unwrapping the next */
    int64_t bucket;     /* index of the current bucket since first_us */
    int started, warm;
} jitter_est;

static inline void jitter_init(jitter_est *j) {
    j->started = 0;
    j->warm = 0;
    j->bucket = 0;
    for (int i = 0; i < JITTER_BUCKETS; i++) {
        j->min_d[i] = INT64_MAX;
        j->max_d[i] = INT64_MIN;
    }
}

/* One packet with RTP timestamp `rtp_ts` (48 kHz) arrived at `arrival_us`. */
static inline void jitter_packet(jitter_est *j, int64_t arrival_us, uint32_t rtp_ts) {
    if (!j->started) {
        j->started = 1;
        j->first_us = arrival_us;
        j->last_ts = rtp_ts;
    } else {
        /* The signed 32-bit step unwraps the timestamp and takes a reordered
         * packet as the step back it is. */
        j->last_ts += (int32_t)(rtp_ts - j->last_raw);
    }
    j->last_raw = rtp_ts;
    if (!j->warm) {
        if (arrival_us - j->first_us < (int64_t)JITTER_WARMUP_MS * 1000) return;
        j->warm = 1;
        j->first_us = arrival_us;
        j->first_ts = j->last_ts;
    }
    int64_t since = arrival_us - j->first_us;
    int64_t d = since - (j->last_ts - j->first_ts) * 1000000 / 48000;
    int64_t bucket = since / 1000000;
    for (; j->bucket < bucket; j->bucket++) {
        int i = (int)((j->bucket + 1) % JITTER_BUCKETS);
        j->min_d[i] = INT64_MAX;
        j->max_d[i] = INT64_MIN;
    }
    int i = (int)(j->bucket % JITTER_BUCKETS);
    if (d < j->min_d[i]) j->min_d[i] = d;
    if (d > j->max_d[i]) j->max_d[i] = d;
}

/* Spread of the delay variation over the window, in us; -1 before a full
 * second of history. */
static inline int64_t jitter_range_us(const jitter_est *j) {
    if (!j->warm || j->bucket < 1) return -1;
    int64_t lo = INT64_MAX, hi = INT64_MIN;
    for (int i = 0; i < JITTER_BUCKETS; i++) {
        if (j->min_d[i] < lo) lo = j->min_d[i];
        if (j->max_d[i] > hi) hi = j->max_d[i];
    }
    return hi >= lo ? hi - lo : -1;
}

static inline int32_t jitter_target_ms(const jitter_est *j) {
    int64_t range = jitter_range_us(j);
    if (range < 0) return PLAYOUT_DEFAULT_TARGET_MS;
    int64_t t = range / 1000 + PLAYOUT_JITTER_MARGIN_MS;
    int64_t floor = j->bucket < JITTER_WINDOW_S ? PLAYOUT_DEFAULT_TARGET_MS : PLAYOUT_MIN_TARGET_MS;
    if (t < floor) t = floor;
    if (t > PLAYOUT_MAX_TARGET_MS) t = PLAYOUT_MAX_TARGET_MS;
    return (int32_t)t;
}

/* ── Ring depth control (audio thread) ───────────────────────────────────── */

typedef struct {
    size_t target, slack, window; /* frames at the device rate */
    size_t seen;                  /* frames rendered this window */
    size_t min_fill;              /* smallest fill seen this window */
    size_t last_min;              /* the previous window's minimum (readback) */
} playout_ctl;

static inline void playout_ctl_restart(playout_ctl *c) {
    c->seen = 0;
    c->min_fill = SIZE_MAX;
}

static inline void playout_ctl_init(playout_ctl *c, int32_t rate) {
    c->target = (size_t)rate * PLAYOUT_DEFAULT_TARGET_MS / 1000;
    c->slack = (size_t)rate * PLAYOUT_SLACK_MS / 1000;
    c->window = (size_t)rate * PLAYOUT_WINDOW_MS / 1000;
    c->last_min = 0;
    playout_ctl_restart(c);
}

static inline void playout_ctl_set_target_ms(playout_ctl *c, int32_t rate, int32_t ms) {
    c->target = (size_t)rate * (size_t)ms / 1000;
}

/* Called once per render with the ring's fill before `frames` are read.
 * Returns how many frames to drop before reading them (usually 0); it never
 * leaves less than target + frames. */
static inline size_t playout_ctl_step(playout_ctl *c, size_t fill, size_t frames) {
    if (fill < c->min_fill) c->min_fill = fill;
    c->seen += frames;
    if (c->seen < c->window) return 0;
    size_t min = c->min_fill, keep = c->target + frames;
    c->last_min = min;
    playout_ctl_restart(c);
    return min > keep + c->slack ? min - keep : 0;
}

#endif /* MOB_WEBRTC_PLAYOUT_H */
