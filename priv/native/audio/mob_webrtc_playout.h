/*
 * mob_webrtc_playout.h: how deep the playout ring may stand (beads webrtc-a9t.24).
 *
 * Header-only and free of erl_nif/mob_audio_io so test/native/playout_test.c
 * runs this exact code on the host. Used by the audio thread only.
 *
 * Packets arrive in 20 ms steps and in bursts, and nothing used to take the
 * ring back down: whatever depth the start of a call left (measured 125-160
 * ms on an iPhone, against a 60 ms prebuffer) stayed for the whole call. The
 * controller watches the smallest fill the ring reaches over each window of
 * rendered audio, measured before each render reads its block. A minimum
 * above keep + slack, where keep = target + the render size, is audio that
 * is never needed to ride out jitter, so the excess over keep is dropped
 * once, at the window's end: after that render the ring still holds target.
 * Counting the render size keeps a large callback (4096 frames on a locked
 * iPhone) from being drained into an underrun. A burst that the window's
 * minimum doesn't see (the ring dipped low at some point) is left alone.
 */
#ifndef MOB_WEBRTC_PLAYOUT_H
#define MOB_WEBRTC_PLAYOUT_H

#include <stddef.h>
#include <stdint.h>

/* 40 ms underran on Moto G → iPhone Wi-Fi, where single packets ran up to
 * 60 ms late a few times a minute; 60 ms rides those out. */
#define PLAYOUT_TARGET_MS 60
#define PLAYOUT_SLACK_MS 20
#define PLAYOUT_WINDOW_MS 1000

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
    c->target = (size_t)rate * PLAYOUT_TARGET_MS / 1000;
    c->slack = (size_t)rate * PLAYOUT_SLACK_MS / 1000;
    c->window = (size_t)rate * PLAYOUT_WINDOW_MS / 1000;
    c->last_min = 0;
    playout_ctl_restart(c);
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
