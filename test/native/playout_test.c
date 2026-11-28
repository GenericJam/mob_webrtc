// Playout depth: the jitter-driven target and the ring controller (beads webrtc-a9t.24).
//
//     make -C test/native run
//
// Compiles priv/native/audio/mob_webrtc_playout.h itself, the code the NIF
// runs, and drives it the way a call does: renders of 240 frames (5 ms) or
// 4096 (a locked iPhone) at 48 kHz, and 20 ms Opus packets on time, late or
// in a burst. With `adaptive` set the target follows jitter_est as audio_play
// and on_render do on the device; otherwise it stays at the default.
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
#define US(frames) ((int64_t)(frames) * 1000000 / RATE)

typedef struct {
    playout_ctl ctl;
    jitter_est jit;
    int adaptive, playing;
    size_t render; // frames per render callback
    size_t fill, dropped, underruns;
    long t;        // frames of stream time
    long held;     // packets held back by a gap
    uint32_t ts;   // RTP timestamp of the next packet
} sim;

static void sim_init(sim *s, size_t render, size_t fill, int adaptive) {
    playout_ctl_init(&s->ctl, RATE);
    jitter_init(&s->jit);
    s->adaptive = adaptive;
    s->playing = fill > 0;
    s->render = render;
    s->fill = fill;
    s->dropped = s->underruns = 0;
    s->t = 0;
    s->held = 0;
    s->ts = 0;
}

static int32_t target_ms(const sim *s) {
    return s->adaptive ? jitter_target_ms(&s->jit) : PLAYOUT_DEFAULT_TARGET_MS;
}

// One render, as on_render: wait for the target, step the controller, read.
static void render(sim *s) {
    playout_ctl_set_target_ms(&s->ctl, RATE, target_ms(s));
    if (!s->playing) {
        if (s->fill < FRAMES(target_ms(s))) return;
        s->playing = 1;
        playout_ctl_restart(&s->ctl);
    }
    size_t drop = playout_ctl_step(&s->ctl, s->fill, s->render);
    s->fill -= drop;
    s->dropped += drop;
    if (s->fill < s->render) {
        s->underruns++;
        s->fill = 0;
        s->playing = 0;
    } else {
        s->fill -= s->render;
    }
}

static void arrive(sim *s, long packets) {
    for (long i = 0; i < packets; i++, s->ts += PACKET) jitter_packet(&s->jit, US(s->t), s->ts);
    s->fill += (size_t)packets * PACKET;
}

// `ms` of stream time; packets due every 20 ms, but those due inside
// [gap_from_ms, gap_from_ms + gap_ms) are held and arrive together after it.
static void run(sim *s, int ms, int gap_from_ms, int gap_ms) {
    long end = s->t + (long)FRAMES(ms);
    for (; s->t < end; s->t += STEP) {
        long now_ms = s->t * 1000 / RATE;
        if (s->t % PACKET == 0) {
            if (now_ms >= gap_from_ms && now_ms < gap_from_ms + gap_ms) {
                s->held++;
            } else {
                arrive(s, s->held + 1);
                s->held = 0;
            }
        }
        if (s->t % (long)s->render == 0) render(s);
    }
}

static void steady(sim *s, int ms) { run(s, ms, -1, 0); }
static int now_ms(const sim *s) { return (int)(s->t * 1000 / RATE); }

// ── Controller at the default target ──────────────────────────────────────

// Packets on time near the target depth: nothing is ever dropped.
static void test_on_time_keeps_everything(void) {
    sim s;
    sim_init(&s, 240, FRAMES(PLAYOUT_DEFAULT_TARGET_MS), 0);
    steady(&s, 10000);
    CHECK(s.dropped == 0, "dropped %zu frames from an on-time stream", s.dropped);
    CHECK(s.underruns == 0, "%zu underruns", s.underruns);
}

// The measured failure: a call that starts with 160 ms queued kept it for
// good. With control, the depth is back near target within two windows and
// stays there, without underruns.
static void test_standing_backlog_drains(void) {
    sim s;
    sim_init(&s, 240, FRAMES(160), 0);
    steady(&s, 2 * PLAYOUT_WINDOW_MS + 100);
    size_t settled = s.ctl.last_min;
    steady(&s, 5000);
    CHECK(s.dropped > 0, "never drained the backlog");
    CHECK(MS(settled) <= PLAYOUT_DEFAULT_TARGET_MS + PLAYOUT_SLACK_MS + 5,
          "window minimum still %zu ms after two windows", MS(settled));
    CHECK(MS(s.ctl.last_min) >= PLAYOUT_DEFAULT_TARGET_MS - 20, "drained too far: minimum %zu ms",
          MS(s.ctl.last_min));
    CHECK(s.underruns == 0, "%zu underruns while draining", s.underruns);
}

// A locked iPhone renders 4096 frames (85 ms) at a time. Draining must leave
// a whole block plus target, or the drain itself causes the underrun.
static void test_large_render_blocks_survive_a_drain(void) {
    sim s;
    sim_init(&s, 4096, FRAMES(300), 0);
    steady(&s, 10000);
    CHECK(s.dropped > 0, "never drained the backlog");
    CHECK(s.underruns == 0, "%zu underruns with 4096-frame renders", s.underruns);
}

// A packet 100 ms late, then the held packets in one burst: the ring empties
// to near nothing during the gap, so that window's minimum is low and the
// burst is not cut. Whatever it leaves standing goes in later windows.
static void test_late_burst_is_not_cut_short(void) {
    sim s;
    sim_init(&s, 240, FRAMES(PLAYOUT_DEFAULT_TARGET_MS), 0);
    steady(&s, 500);
    size_t before = s.dropped;
    run(&s, 500, now_ms(&s), 100);
    CHECK(s.dropped == before, "dropped %zu frames inside the burst's window", s.dropped - before);
    steady(&s, 3000);
    CHECK(MS(s.ctl.last_min) <= PLAYOUT_DEFAULT_TARGET_MS + PLAYOUT_SLACK_MS + 5,
          "burst left %zu ms standing", MS(s.ctl.last_min));
}

// Just under keep + slack is jitter headroom, not backlog.
static void test_slack_is_kept(void) {
    sim s;
    sim_init(&s, 240, FRAMES(PLAYOUT_DEFAULT_TARGET_MS + PLAYOUT_SLACK_MS), 0);
    steady(&s, 5000);
    CHECK(s.dropped == 0, "dropped %zu frames inside the slack", s.dropped);
}

// ── Target from jitter ────────────────────────────────────────────────────

// Packet k is due at k * 20 ms with RTP timestamp k * 960.
static void on_time(jitter_est *j, int from, int to) {
    for (int k = from; k < to; k++) jitter_packet(j, (int64_t)k * 20000, (uint32_t)k * PACKET);
}

static void late(jitter_est *j, int k, int64_t late_us) {
    jitter_packet(j, (int64_t)k * 20000 + late_us, (uint32_t)k * PACKET);
}

// The warmup, then a second of history, before the target moves; and it
// stays at or above the default until the window has filled.
static void test_target_holds_the_default_until_the_window_fills(void) {
    jitter_est j;
    jitter_init(&j);
    CHECK(jitter_target_ms(&j) == PLAYOUT_DEFAULT_TARGET_MS, "empty: %d", jitter_target_ms(&j));
    on_time(&j, 0, 50 + 60);
    CHECK(jitter_target_ms(&j) == PLAYOUT_DEFAULT_TARGET_MS, "on time at 2.2 s: %d",
          jitter_target_ms(&j));
    on_time(&j, 50 + 60, 50 + 50 * (JITTER_WINDOW_S + 1));
    CHECK(jitter_target_ms(&j) == PLAYOUT_MIN_TARGET_MS, "on time after the window: %d",
          jitter_target_ms(&j));
}

// A call's first packets come as one burst ~120-190 ms late (measured). The
// warmup keeps that out of the window, or the target would sit near the
// ceiling for 30 s.
static void test_call_start_burst_is_ignored(void) {
    jitter_est j;
    jitter_init(&j);
    for (int k = 0; k < 6; k++) late(&j, k, 190000 - (int64_t)k * 20000); // 0-5 at once
    for (int k = 6; k < 150; k++) late(&j, k, 190000 - 6 * 20000);
    CHECK(jitter_target_ms(&j) == PLAYOUT_DEFAULT_TARGET_MS, "start burst counted: %d",
          jitter_target_ms(&j));
}

// One packet 60 ms late (the Wi-Fi spike measured Moto G → iPhone) raises the
// target past 60 ms; it holds for the window and comes down after it.
static void test_late_packet_holds_target_for_the_window(void) {
    jitter_est j;
    jitter_init(&j);
    on_time(&j, 0, 200);
    late(&j, 200, 60000);
    int32_t raised = jitter_target_ms(&j);
    CHECK(raised >= 60 + PLAYOUT_JITTER_MARGIN_MS, "after a 60 ms late packet: %d", raised);
    on_time(&j, 201, 200 + 50 * (JITTER_WINDOW_S - 2));
    CHECK(jitter_target_ms(&j) == raised, "dropped inside the window: %d", jitter_target_ms(&j));
    on_time(&j, 200 + 50 * (JITTER_WINDOW_S - 2), 200 + 50 * (JITTER_WINDOW_S + 2));
    CHECK(jitter_target_ms(&j) == PLAYOUT_MIN_TARGET_MS, "still %d after the window",
          jitter_target_ms(&j));
}

// A spike in the last moment of a one-second bucket still counts 29.9 s
// later: the window keeps a bucket more than its length.
static void test_spike_at_a_bucket_end_lasts_the_window(void) {
    jitter_est j;
    jitter_init(&j);
    // Post-warmup time is arrival - 1 s; packet 50 + 2046, 60 ms late,
    // arrives at 40.98 s, the end of bucket 40.
    int spike = 50 + 2046;
    on_time(&j, 0, spike);
    late(&j, spike, 60000);
    on_time(&j, spike + 1, spike + 1 + 50 * JITTER_WINDOW_S - 5); // to 29.9 s after it
    CHECK(jitter_target_ms(&j) >= 60 + PLAYOUT_JITTER_MARGIN_MS,
          "a spike %d ms old already forgotten: %d", 20 * (50 * JITTER_WINDOW_S - 5),
          jitter_target_ms(&j));
}

// Lost packets are not late ones: with RTP timestamps the packets after a
// loss are on time, and one loss a second leaves the target at the floor.
static void test_lost_packets_are_not_jitter(void) {
    jitter_est j;
    jitter_init(&j);
    for (int k = 0; k < 50 + 50 * (JITTER_WINDOW_S + 2); k++)
        if (k % 50 != 25) on_time(&j, k, k + 1);
    CHECK(jitter_target_ms(&j) == PLAYOUT_MIN_TARGET_MS, "losses read as jitter: %d",
          jitter_target_ms(&j));
}

static void test_target_is_clamped(void) {
    jitter_est j;
    jitter_init(&j);
    on_time(&j, 0, 50 + 60);
    late(&j, 50 + 60, 900000);
    CHECK(jitter_target_ms(&j) == PLAYOUT_MAX_TARGET_MS, "900 ms late: %d", jitter_target_ms(&j));
}

// ── Together ──────────────────────────────────────────────────────────────

// A calm network: once the window has filled the ring comes down to the
// floor, far below the old fixed 60 ms, with no underruns.
static void test_calm_network_runs_shallow(void) {
    sim s;
    sim_init(&s, 240, 0, 1);
    steady(&s, (JITTER_WINDOW_S + 5) * 1000);
    CHECK(s.underruns == 0, "%zu underruns on time", s.underruns);
    CHECK(MS(s.ctl.last_min) <= PLAYOUT_MIN_TARGET_MS + PLAYOUT_SLACK_MS + 25,
          "settled at %zu ms", MS(s.ctl.last_min));
}

static size_t underruns_with_spikes(int spike_ms) {
    sim s;
    sim_init(&s, 240, 0, 1);
    for (int i = 0; i < 6; i++) {
        steady(&s, 10000 - spike_ms);
        run(&s, spike_ms, now_ms(&s), spike_ms);
    }
    steady(&s, 1000);
    CHECK(target_ms(&s) >= spike_ms, "target %d under the %d ms spikes", target_ms(&s), spike_ms);
    return s.underruns;
}

// Spikes every 10 s from a calm start. The default floor covers spikes
// smaller than itself from the first; one as large as the floor can underrun
// once, after which the target it set covers the rest.
static void test_recurring_spikes(void) {
    size_t u40 = underruns_with_spikes(40), u60 = underruns_with_spikes(60);
    CHECK(u40 == 0, "%zu underruns from recurring 40 ms spikes", u40);
    CHECK(u60 <= 1, "%zu underruns from recurring 60 ms spikes", u60);
}

int main(void) {
    test_on_time_keeps_everything();
    test_standing_backlog_drains();
    test_large_render_blocks_survive_a_drain();
    test_late_burst_is_not_cut_short();
    test_slack_is_kept();
    test_target_holds_the_default_until_the_window_fills();
    test_call_start_burst_is_ignored();
    test_late_packet_holds_target_for_the_window();
    test_target_is_clamped();
    test_spike_at_a_bucket_end_lasts_the_window();
    test_lost_packets_are_not_jitter();
    test_calm_network_runs_shallow();
    test_recurring_spikes();
    if (failures) {
        fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    printf("playout_test: ok\n");
    return 0;
}
