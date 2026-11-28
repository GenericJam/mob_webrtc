/*
 * mob_webrtc_audio_nif: Opus audio between a mob_audio_io stream and RTP
 * (contract: src/mob_webrtc_audio_nif.erl). One C file for iOS and Android.
 *
 * load() registers the mob_audio_io processor "mob_webrtc_audio". The Elixir
 * side (MobWebrtc.Audio) opens a stream on it: :output when the source is a
 * tone or nothing is sent, :duplex (with the microphone) when it is :mic.
 *
 *   send   audio thread                 encoder thread             owner
 *          capture (mic) or render      20 ms at 48 kHz,           {mob_webrtc_audio, opus,
 *          (tone, paced by the stream)  opus_encode_float          Packet, 960}
 *          → capture ring (device rate) ← ring, resampled
 *
 *   play   audio_play/2 (the caller's scheduler)          audio thread
 *          opus_decode_float, 48 kHz → device rate        render pulls the playout
 *          → playout ring; last second kept for stats     ring (silence when empty),
 *          arrival jitter → target depth                  holding its depth at the
 *                                                         target (mob_webrtc_playout.h)
 *
 * Both rings are single-producer, single-consumer and lock-free. The audio
 * thread never locks, allocates or calls enif_*. The playout ring's producer
 * side is serialized by `play_lock` (audio_play may be called from several
 * processes); the capture ring's consumer is the encoder thread alone.
 *
 * Counters (zeroed by audio_reset/0, which MobWebrtc.Audio calls as it
 * opens): captured_frames (device-rate frames into the capture ring),
 * encoded_packets, decoded_packets, played_frames (device-rate frames of
 * decoded audio rendered), underruns (the playout ring ran dry while
 * playing; playback then waits for the target depth again), overruns (frames
 * dropped because a ring was full: the encoder fell behind the capture, or
 * the playout ring was over MAX_PLAYOUT_MS), drained_frames (frames the
 * playout controller dropped to take a standing backlog back to target).
 * playout_ms is the ring's depth now, playout_min_ms the smallest it reached
 * over the last controller window, playout_target_ms the depth it is held at
 * and jitter_ms the arrival jitter that target came from (-1 until a second
 * of packets has arrived). rx_* are over the last second of
 * decoded audio at 48 kHz: peak and RMS in dBFS (-120.0 for silence) and the
 * dominant frequency (Hann-windowed FFT peak, parabolic interpolation; 0.0
 * when there is too little audio or it is below -90 dBFS).
 */
#include <erl_nif.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#include <opus/opus.h>

#include "mob_audio_io.h"
#include "mob_webrtc_playout.h"

#define PROCESSOR "mob_webrtc_audio"
#define OPUS_RATE 48000
#define FRAME 960            /* 20 ms at 48 kHz */
#define MAX_DECODED 5760     /* 120 ms at 48 kHz, Opus's longest packet */
#define MAX_PACKET 1500
#define RING_CAP 65536       /* floats, a power of two: 1.3 s at 48 kHz */
#define ANALYSIS_LEN OPUS_RATE
#define FFT_N 65536
#define MIN_ANALYSIS 2048
#define MAX_PLAYOUT_MS 500
#define XFADE_FRAMES 96 /* 2 ms at 48 kHz: hides the seam where frames are dropped */
#define SILENCE_DB (-120.0)
#define TONE_AMPLITUDE 0.5f

enum { SRC_NONE = 0, SRC_MIC = 1, SRC_TONE = 2 };

/* ── Lock-free SPSC ring of floats ──────────────────────────────────────── */

typedef struct {
    float buf[RING_CAP];
    _Atomic uint64_t w; /* written by the producer only */
    _Atomic uint64_t r; /* written by the consumer only */
} ring;

static size_t ring_fill(ring *q) {
    return (size_t)(atomic_load_explicit(&q->w, memory_order_acquire) -
                    atomic_load_explicit(&q->r, memory_order_acquire));
}

static size_t ring_write(ring *q, const float *src, size_t n) {
    uint64_t w = atomic_load_explicit(&q->w, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&q->r, memory_order_acquire);
    size_t room = RING_CAP - (size_t)(w - r);
    if (n > room) n = room;
    for (size_t i = 0; i < n; i++) q->buf[(w + i) & (RING_CAP - 1)] = src[i];
    atomic_store_explicit(&q->w, w + n, memory_order_release);
    return n;
}

static size_t ring_read(ring *q, float *dst, size_t n) {
    uint64_t r = atomic_load_explicit(&q->r, memory_order_relaxed);
    uint64_t w = atomic_load_explicit(&q->w, memory_order_acquire);
    size_t have = (size_t)(w - r);
    if (n > have) n = have;
    for (size_t i = 0; i < n; i++) dst[i] = q->buf[(r + i) & (RING_CAP - 1)];
    atomic_store_explicit(&q->r, r + n, memory_order_release);
    return n;
}

/* ── Linear resampler, streaming ────────────────────────────────────────── */

/* `pos` is the next output's position in the input, relative to the block
 * about to be passed (-1 is the previous block's last sample, `prev`). With
 * step 1.0 the output is the input exactly. */
typedef struct {
    double pos;
    float prev;
} resampler;

static size_t resample(resampler *s, const float *in, size_t n, double step, float *out,
                       size_t cap) {
    size_t m = 0;
    double p = s->pos;
    if (n == 0) return 0;
    while (p <= (double)(n - 1) && m < cap) {
        long i = (long)floor(p);
        double f = p - (double)i;
        float a = i < 0 ? s->prev : in[i];
        float b = f == 0.0 ? a : in[i + 1];
        out[m++] = a + (float)f * (b - a);
        p += step;
    }
    s->pos = p - (double)n;
    s->prev = in[n - 1];
    return m;
}

/* ── State ──────────────────────────────────────────────────────────────── */

static ring capture_q;
static ring playout_q;

static _Atomic int32_t device_rate;
static _Atomic int32_t source_kind;
static _Atomic int64_t tone_mhz; /* tone frequency, millihertz */

static _Atomic uint64_t captured_frames, encoded_packets, decoded_packets, played_frames,
    underruns, overruns, drained_frames, playout_min_frames;

/* audio_reset/0 → audio thread: discard what the ring held at the reset. */
static _Atomic uint64_t flush_to;
static _Atomic uint32_t flush_gen;

/* audio_play → audio thread: the depth to hold, from the arrival jitter. */
static _Atomic int32_t target_ms = PLAYOUT_DEFAULT_TARGET_MS;
static _Atomic int32_t jitter_ms = -1;

/* Audio-thread-only. */
static double tone_phase;
static int playing;
static uint32_t seen_gen;
static playout_ctl ctl;
static int32_t ctl_rate;

/* Encoder thread. `start_lock` serializes audio_start/audio_stop. */
static ErlNifMutex *start_lock;
static ErlNifTid encoder_tid;
static int encoder_running; /* under start_lock */
static _Atomic int encoder_stop;
static OpusEncoder *encoder;
static ErlNifPid owner;
static double source_hz; /* under start_lock, for audio_stats */

/* Decoder, playout producer and the analysis window, under play_lock. */
static ErlNifMutex *play_lock;
static OpusDecoder *decoder;
static resampler play_rs;
static jitter_est jitter;
static float analysis[ANALYSIS_LEN];
static size_t analysis_pos, analysis_count;

/* last_error, under err_lock. */
static ErlNifMutex *err_lock;
static char last_error[160];

static void set_error(const char *what, const char *detail) {
    enif_mutex_lock(err_lock);
    snprintf(last_error, sizeof last_error, "%s: %s", what, detail);
    enif_mutex_unlock(err_lock);
}

static int32_t rate_or_48k(void) {
    int32_t r = atomic_load(&device_rate);
    return r > 0 ? r : OPUS_RATE;
}

/* ── Processor (audio thread) ───────────────────────────────────────────── */

static void push_capture_tone(int32_t frames, int32_t rate) {
    ring *q = &capture_q;
    uint64_t w = atomic_load_explicit(&q->w, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&q->r, memory_order_acquire);
    size_t room = RING_CAP - (size_t)(w - r), n = (size_t)frames;
    double inc = 2.0 * M_PI * ((double)atomic_load(&tone_mhz) / 1000.0) / (double)rate;
    if (n > room) n = room;
    for (size_t i = 0; i < n; i++) {
        q->buf[(w + i) & (RING_CAP - 1)] = TONE_AMPLITUDE * (float)sin(tone_phase);
        tone_phase += inc;
        if (tone_phase >= 2.0 * M_PI) tone_phase -= 2.0 * M_PI;
    }
    atomic_store_explicit(&q->w, w + n, memory_order_release);
    atomic_fetch_add(&captured_frames, n);
    if (n < (size_t)frames) atomic_fetch_add(&overruns, (uint64_t)frames - n);
}

static void on_capture(void *ctx, const float *in, int32_t frames, const mai_time *t) {
    (void)ctx;
    if (atomic_load(&source_kind) != SRC_MIC) return;
    ring *q = &capture_q;
    uint64_t w = atomic_load_explicit(&q->w, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&q->r, memory_order_acquire);
    size_t room = RING_CAP - (size_t)(w - r), n = (size_t)frames;
    int32_t ch = t->channels > 0 ? t->channels : 1;
    if (n > room) n = room;
    for (size_t i = 0; i < n; i++) {
        float s = 0.0f;
        for (int32_t c = 0; c < ch; c++) s += in[i * (size_t)ch + (size_t)c];
        q->buf[(w + i) & (RING_CAP - 1)] = s / (float)ch;
    }
    atomic_store_explicit(&q->w, w + n, memory_order_release);
    atomic_fetch_add(&captured_frames, n);
    if (n < (size_t)frames) atomic_fetch_add(&overruns, (uint64_t)frames - n);
}

static void on_render(void *ctx, float *out, int32_t frames, const mai_time *t) {
    (void)ctx;
    if (atomic_load(&source_kind) == SRC_TONE) push_capture_tone(frames, t->rate);

    ring *q = &playout_q;
    uint32_t gen = atomic_load_explicit(&flush_gen, memory_order_acquire);
    if (gen != seen_gen) {
        seen_gen = gen;
        uint64_t to = atomic_load_explicit(&flush_to, memory_order_relaxed);
        if (atomic_load_explicit(&q->r, memory_order_relaxed) < to)
            atomic_store_explicit(&q->r, to, memory_order_release);
        playing = 0;
        ctl.last_min = 0;
    }
    if (t->rate != ctl_rate) {
        playout_ctl_init(&ctl, t->rate);
        ctl_rate = t->rate;
    }

    int32_t tms = atomic_load_explicit(&target_ms, memory_order_relaxed);
    playout_ctl_set_target_ms(&ctl, t->rate, tms);

    size_t fill = ring_fill(q);
    if (!playing) {
        if (fill < (size_t)t->rate * (size_t)tms / 1000) return; /* `out` is zeroed */
        playing = 1;
        playout_ctl_restart(&ctl);
    }
    size_t drop = playout_ctl_step(&ctl, fill, (size_t)frames);
    atomic_store_explicit(&playout_min_frames, ctl.last_min, memory_order_relaxed);

    uint64_t r = atomic_load_explicit(&q->r, memory_order_relaxed);
    size_t avail = fill - drop;
    size_t n = avail < (size_t)frames ? avail : (size_t)frames;
    size_t xf = drop ? (n < XFADE_FRAMES ? n : XFADE_FRAMES) : 0;
    int32_t ch = t->channels > 0 ? t->channels : 1;
    for (size_t i = 0; i < n; i++) {
        float s = q->buf[(r + drop + i) & (RING_CAP - 1)];
        if (i < xf) {
            float a = (float)(i + 1) / (float)(xf + 1);
            s = q->buf[(r + i) & (RING_CAP - 1)] * (1.0f - a) + s * a;
        }
        for (int32_t c = 0; c < ch; c++) out[i * (size_t)ch + (size_t)c] = s;
    }
    atomic_store_explicit(&q->r, r + drop + n, memory_order_release);
    atomic_fetch_add(&played_frames, n);
    if (drop) atomic_fetch_add(&drained_frames, drop);
    if (n < (size_t)frames) {
        atomic_fetch_add(&underruns, 1);
        playing = 0;
    }
}

static void on_stream_event(void *ctx, int32_t stream, int32_t event, const mai_time *t) {
    (void)ctx;
    (void)stream;
    if (event == MAI_EVENT_STARTED && t->rate > 0) atomic_store(&device_rate, t->rate);
}

/* ── Encoder thread ─────────────────────────────────────────────────────── */

static void sleep_ms(long ms) {
    struct timespec ts = {0, ms * 1000000L};
    nanosleep(&ts, NULL);
}

static void send_packet(ErlNifEnv *env, const unsigned char *data, int n) {
    ERL_NIF_TERM bin;
    unsigned char *p = enif_make_new_binary(env, (size_t)n, &bin);
    memcpy(p, data, (size_t)n);
    ERL_NIF_TERM msg = enif_make_tuple4(env, enif_make_atom(env, "mob_webrtc_audio"),
                                        enif_make_atom(env, "opus"), bin,
                                        enif_make_int(env, FRAME));
    enif_send(NULL, &owner, env, msg);
    enif_clear_env(env);
}

static void *encoder_main(void *arg) {
    (void)arg;
    ErlNifEnv *env = enif_alloc_env();
    resampler rs = {0.0, 0.0f};
    float in[256], acc[FRAME + 1600];
    size_t acc_n = 0;
    unsigned char packet[MAX_PACKET];

    while (!atomic_load(&encoder_stop)) {
        int32_t rate = atomic_load(&device_rate);
        size_t n = rate > 0 ? ring_read(&capture_q, in, 256) : 0;
        if (n == 0) {
            sleep_ms(5);
            continue;
        }
        /* At 8 kHz, 256 frames resample to at most 1538: acc never overflows. */
        acc_n += resample(&rs, in, n, (double)rate / OPUS_RATE, acc + acc_n,
                          sizeof acc / sizeof acc[0] - acc_n);
        while (acc_n >= FRAME) {
            int len = opus_encode_float(encoder, acc, FRAME, packet, MAX_PACKET);
            if (len < 0) {
                set_error("opus_encode_float", opus_strerror(len));
            } else {
                atomic_fetch_add(&encoded_packets, 1);
                send_packet(env, packet, len);
            }
            acc_n -= FRAME;
            memmove(acc, acc + FRAME, acc_n * sizeof acc[0]);
        }
    }
    enif_free_env(env);
    return NULL;
}

/* Under start_lock. */
static void stop_encoder(void) {
    atomic_store(&source_kind, SRC_NONE);
    if (!encoder_running) return;
    atomic_store(&encoder_stop, 1);
    enif_thread_join(encoder_tid, NULL);
    encoder_running = 0;
    opus_encoder_destroy(encoder);
    encoder = NULL;
}

/* ── NIFs ───────────────────────────────────────────────────────────────── */

static ERL_NIF_TERM atom(ErlNifEnv *env, const char *name) { return enif_make_atom(env, name); }

static ERL_NIF_TERM error(ErlNifEnv *env, ERL_NIF_TERM reason) {
    return enif_make_tuple2(env, atom(env, "error"), reason);
}

static int get_number(ErlNifEnv *env, ERL_NIF_TERM t, double *out) {
    long i;
    if (enif_get_double(env, t, out)) return 1;
    if (enif_get_long(env, t, &i)) {
        *out = (double)i;
        return 1;
    }
    return 0;
}

/* Opts: #{source => mic | {tone, Hz}, bitrate => Bps}; source defaults to mic. */
static int parse_start_opts(ErlNifEnv *env, ERL_NIF_TERM opts, int *kind, double *hz,
                            int *bitrate) {
    ERL_NIF_TERM v;
    const ERL_NIF_TERM *tuple;
    int arity;
    char name[8];
    *kind = SRC_MIC;
    *hz = 0.0;
    *bitrate = 32000;
    if (!enif_is_map(env, opts)) return 0;
    if (enif_get_map_value(env, opts, atom(env, "source"), &v)) {
        if (enif_get_atom(env, v, name, sizeof name, ERL_NIF_LATIN1) && strcmp(name, "mic") == 0) {
            *kind = SRC_MIC;
        } else if (enif_get_tuple(env, v, &arity, &tuple) && arity == 2 &&
                   enif_get_atom(env, tuple[0], name, sizeof name, ERL_NIF_LATIN1) &&
                   strcmp(name, "tone") == 0 && get_number(env, tuple[1], hz) && *hz >= 20.0 &&
                   *hz <= 16000.0) {
            *kind = SRC_TONE;
        } else {
            return 0;
        }
    }
    if (enif_get_map_value(env, opts, atom(env, "bitrate"), &v) &&
        (!enif_get_int(env, v, bitrate) || *bitrate < 6000 || *bitrate > 510000))
        return 0;
    return 1;
}

static ERL_NIF_TERM nif_audio_start(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    ErlNifPid pid;
    int kind, bitrate, err;
    double hz;
    if (!enif_get_local_pid(env, argv[0], &pid) || !parse_start_opts(env, argv[1], &kind, &hz, &bitrate))
        return enif_make_badarg(env);

    enif_mutex_lock(start_lock);
    stop_encoder();
    OpusEncoder *enc = opus_encoder_create(OPUS_RATE, 1, OPUS_APPLICATION_VOIP, &err);
    if (!enc) {
        enif_mutex_unlock(start_lock);
        set_error("opus_encoder_create", opus_strerror(err));
        return error(env, enif_make_tuple2(env, atom(env, "opus"), atom(env, "encoder_create")));
    }
    opus_encoder_ctl(enc, OPUS_SET_BITRATE(bitrate));
    opus_encoder_ctl(enc, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));
    encoder = enc;
    owner = pid;
    source_hz = hz;
    /* The consumer owns `r`: drop whatever was captured before this start. */
    atomic_store(&capture_q.r, atomic_load(&capture_q.w));
    atomic_store(&encoder_stop, 0);
    /* libopus keeps its scratch on the stack (C99 arrays): give the thread
     * 256 Kwords rather than the BEAM's small default. */
    ErlNifThreadOpts *thread_opts = enif_thread_opts_create("mob_webrtc_audio_enc");
    if (thread_opts) thread_opts->suggested_stack_size = 256;
    int rc = enif_thread_create("mob_webrtc_audio_enc", &encoder_tid, encoder_main, NULL, thread_opts);
    if (thread_opts) enif_thread_opts_destroy(thread_opts);
    if (rc != 0) {
        opus_encoder_destroy(encoder);
        encoder = NULL;
        enif_mutex_unlock(start_lock);
        set_error("audio_start", "can't create the encoder thread");
        return error(env, atom(env, "thread"));
    }
    encoder_running = 1;
    atomic_store(&tone_mhz, (int64_t)llround(hz * 1000.0));
    atomic_store(&source_kind, kind);
    enif_mutex_unlock(start_lock);
    return atom(env, "ok");
}

static ERL_NIF_TERM nif_audio_stop(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    (void)argv;
    enif_mutex_lock(start_lock);
    stop_encoder();
    enif_mutex_unlock(start_lock);
    return atom(env, "ok");
}

/* A new call starts from zero: counters cleared, the decoder and the
 * analysis window reset, and the playout ring emptied of what it held now.
 * The audio thread does the emptying (it owns the read side), on its next
 * render; anything decoded after this call is kept. */
static ERL_NIF_TERM nif_audio_reset(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    (void)argv;
    enif_mutex_lock(play_lock);
    atomic_store_explicit(&flush_to, atomic_load(&playout_q.w), memory_order_relaxed);
    atomic_fetch_add_explicit(&flush_gen, 1, memory_order_release);
    if (decoder) opus_decoder_ctl(decoder, OPUS_RESET_STATE);
    play_rs = (resampler){0.0, 0.0f};
    jitter_init(&jitter);
    atomic_store(&target_ms, PLAYOUT_DEFAULT_TARGET_MS);
    atomic_store(&jitter_ms, -1);
    analysis_pos = 0;
    analysis_count = 0;
    _Atomic uint64_t *counters[] = {&captured_frames, &encoded_packets, &decoded_packets,
                                    &played_frames,   &underruns,       &overruns,
                                    &drained_frames,  &playout_min_frames};
    for (size_t i = 0; i < sizeof counters / sizeof counters[0]; i++) atomic_store(counters[i], 0);
    enif_mutex_unlock(play_lock);
    return atom(env, "ok");
}

static ERL_NIF_TERM nif_audio_play(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    ErlNifBinary packet;
    unsigned int rtp_ts;
    /* Both under play_lock. Resampling 48 kHz up to 192 kHz is at most 4x. */
    static float pcm[MAX_DECODED];
    static float resampled[MAX_DECODED * 4 + 8];
    int err;
    if (!enif_inspect_binary(env, argv[0], &packet) || !enif_get_uint(env, argv[1], &rtp_ts))
        return enif_make_badarg(env);

    enif_mutex_lock(play_lock);
    if (!decoder) {
        decoder = opus_decoder_create(OPUS_RATE, 1, &err);
        if (!decoder) {
            enif_mutex_unlock(play_lock);
            set_error("opus_decoder_create", opus_strerror(err));
            return error(env, enif_make_tuple2(env, atom(env, "opus"), atom(env, "decoder_create")));
        }
    }
    int n = opus_decode_float(decoder, packet.data, (opus_int32)packet.size, pcm, MAX_DECODED, 0);
    if (n < 0) {
        enif_mutex_unlock(play_lock);
        set_error("opus_decode_float", opus_strerror(n));
        return error(env, enif_make_tuple2(env, atom(env, "opus"), atom(env, "decode")));
    }
    atomic_fetch_add(&decoded_packets, 1);
    jitter_packet(&jitter, enif_monotonic_time(ERL_NIF_USEC), (uint32_t)rtp_ts);
    int64_t range_us = jitter_range_us(&jitter);
    atomic_store_explicit(&jitter_ms, range_us < 0 ? -1 : (int32_t)(range_us / 1000),
                          memory_order_relaxed);
    atomic_store_explicit(&target_ms, jitter_target_ms(&jitter), memory_order_relaxed);
    for (int i = 0; i < n; i++) {
        analysis[analysis_pos] = pcm[i];
        analysis_pos = (analysis_pos + 1) % ANALYSIS_LEN;
    }
    analysis_count = analysis_count + (size_t)n > ANALYSIS_LEN ? ANALYSIS_LEN : analysis_count + (size_t)n;

    int32_t rate = rate_or_48k();
    size_t m = resample(&play_rs, pcm, (size_t)n, (double)OPUS_RATE / rate, resampled,
                        sizeof resampled / sizeof resampled[0]);
    if (ring_fill(&playout_q) + m > (size_t)rate * MAX_PLAYOUT_MS / 1000) {
        atomic_fetch_add(&overruns, m);
    } else {
        size_t w = ring_write(&playout_q, resampled, m);
        if (w < m) atomic_fetch_add(&overruns, m - w);
    }
    enif_mutex_unlock(play_lock);
    return atom(env, "ok");
}

/* ── Analysis ───────────────────────────────────────────────────────────── */

static void fft(float *re, float *im, int n) {
    for (int i = 1, j = 0; i < n; i++) {
        int bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            float t = re[i];
            re[i] = re[j];
            re[j] = t;
            t = im[i];
            im[i] = im[j];
            im[j] = t;
        }
    }
    for (int len = 2; len <= n; len <<= 1) {
        double ang = -2.0 * M_PI / len, wr = cos(ang), wi = sin(ang);
        int half = len >> 1;
        for (int i = 0; i < n; i += len) {
            double cr = 1.0, ci = 0.0;
            for (int k = 0; k < half; k++) {
                float xr = re[i + k + half], xi = im[i + k + half];
                float vr = (float)(xr * cr - xi * ci), vi = (float)(xr * ci + xi * cr);
                float ur = re[i + k], ui = im[i + k];
                re[i + k] = ur + vr;
                im[i + k] = ui + vi;
                re[i + k + half] = ur - vr;
                im[i + k + half] = ui - vi;
                double t = cr * wr - ci * wi;
                ci = cr * wi + ci * wr;
                cr = t;
            }
        }
    }
}

static double to_db(double x) { return x > 1e-6 ? 20.0 * log10(x) : SILENCE_DB; }

/* Peak and RMS in dBFS and the dominant frequency of the last second of
 * decoded audio. `freq` is 0.0 when there is too little or it is too quiet. */
static int analyse(double *peak_db, double *rms_db, double *freq) {
    float *re = enif_alloc(sizeof(float) * FFT_N), *im = enif_alloc(sizeof(float) * FFT_N);
    if (!re || !im) {
        enif_free(re);
        enif_free(im);
        return 0;
    }
    memset(re, 0, sizeof(float) * FFT_N);
    memset(im, 0, sizeof(float) * FFT_N);
    enif_mutex_lock(play_lock);
    size_t len = analysis_count;
    size_t start = (analysis_pos + ANALYSIS_LEN - len) % ANALYSIS_LEN;
    for (size_t i = 0; i < len; i++) re[i] = analysis[(start + i) % ANALYSIS_LEN];
    enif_mutex_unlock(play_lock);

    double peak = 0.0, sum = 0.0;
    for (size_t i = 0; i < len; i++) {
        double a = fabs(re[i]);
        if (a > peak) peak = a;
        sum += (double)re[i] * re[i];
    }
    double rms = len ? sqrt(sum / (double)len) : 0.0;
    *peak_db = to_db(peak);
    *rms_db = to_db(rms);
    *freq = 0.0;

    if (len >= MIN_ANALYSIS && *rms_db > -90.0) {
        for (size_t i = 0; i < len; i++)
            re[i] *= (float)(0.5 - 0.5 * cos(2.0 * M_PI * (double)i / (double)(len - 1)));
        fft(re, im, FFT_N);
        int lo = (int)(20.0 * FFT_N / OPUS_RATE), best = lo;
        double best_mag = -1.0;
        for (int k = lo; k < FFT_N / 2 - 1; k++) {
            double mag = (double)re[k] * re[k] + (double)im[k] * im[k];
            if (mag > best_mag) {
                best_mag = mag;
                best = k;
            }
        }
        double a = log((double)re[best - 1] * re[best - 1] + (double)im[best - 1] * im[best - 1] + 1e-30),
               b = log(best_mag + 1e-30),
               c = log((double)re[best + 1] * re[best + 1] + (double)im[best + 1] * im[best + 1] + 1e-30);
        double den = a - 2.0 * b + c, delta = den != 0.0 ? 0.5 * (a - c) / den : 0.0;
        *freq = ((double)best + delta) * OPUS_RATE / FFT_N;
    }
    enif_free(re);
    enif_free(im);
    return 1;
}

static ERL_NIF_TERM nif_audio_stats(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    (void)argv;
    double peak_db = SILENCE_DB, rms_db = SILENCE_DB, freq = 0.0;
    if (!analyse(&peak_db, &rms_db, &freq)) return enif_raise_exception(env, atom(env, "enomem"));

    ERL_NIF_TERM source;
    enif_mutex_lock(start_lock);
    switch (atomic_load(&source_kind)) {
    case SRC_MIC: source = atom(env, "mic"); break;
    case SRC_TONE:
        source = enif_make_tuple2(env, atom(env, "tone"), enif_make_double(env, source_hz));
        break;
    default: source = atom(env, "none");
    }
    enif_mutex_unlock(start_lock);

    ERL_NIF_TERM err;
    enif_mutex_lock(err_lock);
    if (last_error[0]) {
        size_t n = strlen(last_error);
        memcpy(enif_make_new_binary(env, n, &err), last_error, n);
    } else {
        err = atom(env, "undefined");
    }
    enif_mutex_unlock(err_lock);

    int32_t rate = rate_or_48k();
    /* Under play_lock the producer's `w` holds still, so the reader's `r` is
     * at or behind it; outside, `w` read before a write and `r` read after
     * the render consumed it could wrap the subtraction. */
    enif_mutex_lock(play_lock);
    size_t playout_fill = ring_fill(&playout_q);
    enif_mutex_unlock(play_lock);
    double ms_per_frame = 1000.0 / (double)rate;
    ERL_NIF_TERM keys[] = {
        atom(env, "device_rate"),       atom(env, "captured_frames"),
        atom(env, "encoded_packets"),   atom(env, "decoded_packets"),
        atom(env, "played_frames"),     atom(env, "underruns"),
        atom(env, "overruns"),          atom(env, "drained_frames"),
        atom(env, "playout_ms"),        atom(env, "playout_min_ms"),
        atom(env, "playout_target_ms"), atom(env, "jitter_ms"),
        atom(env, "rx_peak_db"),        atom(env, "rx_rms_db"),
        atom(env, "rx_freq_hz"),        atom(env, "source"),
        atom(env, "last_error")};
    ERL_NIF_TERM values[] = {
        enif_make_int(env, atomic_load(&device_rate)),
        enif_make_uint64(env, atomic_load(&captured_frames)),
        enif_make_uint64(env, atomic_load(&encoded_packets)),
        enif_make_uint64(env, atomic_load(&decoded_packets)),
        enif_make_uint64(env, atomic_load(&played_frames)),
        enif_make_uint64(env, atomic_load(&underruns)),
        enif_make_uint64(env, atomic_load(&overruns)),
        enif_make_uint64(env, atomic_load(&drained_frames)),
        enif_make_double(env, (double)playout_fill * ms_per_frame),
        enif_make_double(env, (double)atomic_load(&playout_min_frames) * ms_per_frame),
        enif_make_int(env, atomic_load(&target_ms)),
        enif_make_int(env, atomic_load(&jitter_ms)),
        enif_make_double(env, peak_db),
        enif_make_double(env, rms_db),
        enif_make_double(env, freq),
        source,
        err};
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, values, sizeof keys / sizeof keys[0], &map);
    return map;
}

/* ── Load ───────────────────────────────────────────────────────────────── */

static int load(ErlNifEnv *env, void **priv, ERL_NIF_TERM info) {
    (void)env;
    (void)priv;
    (void)info;
    static const mai_processor processor = {on_render, on_capture, on_stream_event};
    start_lock = enif_mutex_create("mob_webrtc_audio_start");
    play_lock = enif_mutex_create("mob_webrtc_audio_play");
    err_lock = enif_mutex_create("mob_webrtc_audio_err");
    if (!start_lock || !play_lock || !err_lock) return 1;
    if (mai_abi_version() != MAI_ABI_VERSION) {
        char detail[64];
        snprintf(detail, sizeof detail, "mob_audio_io ABI %d, built against %d",
                 (int)mai_abi_version(), MAI_ABI_VERSION);
        set_error("load", detail);
        return 0;
    }
    int32_t rc = mai_register(PROCESSOR, &processor, NULL);
    if (rc != MAI_OK) {
        char detail[32];
        snprintf(detail, sizeof detail, "mai_register %d", (int)rc);
        set_error("load", detail);
    }
    return 0;
}

static ErlNifFunc funcs[] = {
    {"audio_start", 2, nif_audio_start, 0},
    {"audio_play", 2, nif_audio_play, 0},
    {"audio_stop", 0, nif_audio_stop, 0},
    {"audio_reset", 0, nif_audio_reset, 0},
    /* An FFT over the last second: a few milliseconds on a phone. */
    {"audio_stats", 0, nif_audio_stats, ERL_NIF_DIRTY_JOB_CPU_BOUND},
};

ERL_NIF_INIT(mob_webrtc_audio_nif, funcs, load, NULL, NULL, NULL)
