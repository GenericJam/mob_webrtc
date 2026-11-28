// Playout depth controller (beads webrtc-a9t.24).
//
//     make -C test/native run
//
// Compiles priv/native/audio/mob_webrtc_playout.h itself, the code the audio
// thread runs, and drives it the way a call does: renders of 240 frames (5 ms)
// or 4096 (a locked iPhone) at 48 kHz, and 20 ms Opus packets on time, late
// or in a burst.
#include "../../priv/native/audio/mob_webrtc_playout.h"

#include <stdio.h>

static int failures = 0;

#define CHECK(cond, ...)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                                   \
            fprintf(stderr, __VA_ARGS__);                                                          \
            fprintf(stderr, "\n");                                                                 \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

#define RATE 48000
#define PACKET 960 // 20 ms
#define STEP 16    // divides 240, 960 and 4096
#define FRAMES(ms) ((size_t)RATE * (ms) / 1000)
#define MS(f) ((size_t)(f) * 1000 / RATE)

typedef struct {
    playout_ctl ctl;
    size_t render; // frames per render callback
    size_t fill, dropped, underruns;
    long t;        // frames of stream time
} sim;

static void sim_init(sim *s, size_t render, size_t fill) {
    playout_ctl_init(&s->ctl, RATE);
    s->render = render;
    s->fill = fill;
    s->dropped = s->underruns = 0;
    s->t = 0;
}

// One render, reading the ring the way on_render does.
static void render(sim *s) {
    size_t drop = playout_ctl_step(&s->ctl, s->fill, s->render);
    s->fill -= drop;
    s->dropped += drop;
    if (s->fill < s->render) {
        s->underruns++;
        s->fill = 0;
    } else {
        s->fill -= s->render;
    }
}

// `ms` of stream time; packets arrive every 20 ms unless `gap` holds them.
static void run(sim *s, int ms, int gap_from_ms, int gap_ms) {
    long end = s->t + (long)FRAMES(ms), held = 0;
    for (; s->t < end; s->t += STEP) {
        long now_ms = s->t * 1000 / RATE;
        if (s->t % PACKET == 0) {
            if (now_ms >= gap_from_ms && now_ms < gap_from_ms + gap_ms) held++;
            else {
                s->fill += (size_t)(held + 1) * PACKET;
                held = 0;
            }
        }
        if (s->t % (long)s->render == 0) render(s);
    }
}

static void steady(sim *s, int ms) { run(s, ms, -1, 0); }

// Packets on time near the target depth: nothing is ever dropped.
static void test_on_time_keeps_everything(void) {
    sim s;
    sim_init(&s, 240, FRAMES(PLAYOUT_TARGET_MS));
    steady(&s, 10000);
    CHECK(s.dropped == 0, "dropped %zu frames from an on-time stream", s.dropped);
    CHECK(s.underruns == 0, "%zu underruns", s.underruns);
}

// The measured failure: a call that starts with 160 ms queued kept it for
// good. With control, the depth is back near target within two windows and
// stays there, without underruns.
static void test_standing_backlog_drains(void) {
    sim s;
    sim_init(&s, 240, FRAMES(160));
    steady(&s, 2 * PLAYOUT_WINDOW_MS + 100);
    size_t settled = s.ctl.last_min;
    steady(&s, 5000);
    CHECK(s.dropped > 0, "never drained the backlog");
    CHECK(MS(settled) <= PLAYOUT_TARGET_MS + PLAYOUT_SLACK_MS + 5,
          "window minimum still %zu ms after two windows", MS(settled));
    CHECK(MS(s.ctl.last_min) >= PLAYOUT_TARGET_MS - 20, "drained too far: minimum %zu ms",
          MS(s.ctl.last_min));
    CHECK(s.underruns == 0, "%zu underruns while draining", s.underruns);
}

// A locked iPhone renders 4096 frames (85 ms) at a time. Draining must leave
// a whole block plus target, or the drain itself causes the underrun.
static void test_large_render_blocks_survive_a_drain(void) {
    sim s;
    sim_init(&s, 4096, FRAMES(300));
    steady(&s, 10000);
    CHECK(s.dropped > 0, "never drained the backlog");
    CHECK(s.underruns == 0, "%zu underruns with 4096-frame renders", s.underruns);
}

// A packet 100 ms late, then the held packets in one burst: the ring empties
// to near nothing during the gap, so that window's minimum is low and the
// burst is not cut. Whatever it leaves standing goes in later windows.
static void test_late_burst_is_not_cut_short(void) {
    sim s;
    sim_init(&s, 240, FRAMES(PLAYOUT_TARGET_MS));
    steady(&s, 500);
    size_t before = s.dropped;
    run(&s, 500, (int)(s.t * 1000 / RATE), 100);
    CHECK(s.dropped == before, "dropped %zu frames inside the burst's window", s.dropped - before);
    steady(&s, 3000);
    CHECK(MS(s.ctl.last_min) <= PLAYOUT_TARGET_MS + PLAYOUT_SLACK_MS + 5,
          "burst left %zu ms standing", MS(s.ctl.last_min));
}

// Just under keep + slack is jitter headroom, not backlog.
static void test_slack_is_kept(void) {
    sim s;
    sim_init(&s, 240, FRAMES(PLAYOUT_TARGET_MS + PLAYOUT_SLACK_MS));
    steady(&s, 5000);
    CHECK(s.dropped == 0, "dropped %zu frames inside the slack", s.dropped);
}

int main(void) {
    test_on_time_keeps_everything();
    test_standing_backlog_drains();
    test_large_render_blocks_survive_a_drain();
    test_late_burst_is_not_cut_short();
    test_slack_is_kept();
    if (failures) {
        fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    printf("playout_test: ok\n");
    return 0;
}
