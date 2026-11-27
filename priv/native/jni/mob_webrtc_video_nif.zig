//! mob_webrtc_video_nif — Android half of the H264 decode-and-render NIF.
//!
//! A thin JNI forwarder to the Kotlin bridge `io.mob.webrtc.MobWebrtcVideoBridge`
//! (priv/native/android/MobWebrtcVideoBridge.kt), which owns one MediaCodec
//! decoder per view id. `video_frame/3` copies the access unit into a fresh
//! Java byte[] and hands it over; the bridge only counts it and posts it to the
//! decoder's own thread, so no scheduler waits on MediaCodec. `video_stats/1`
//! reads the bridge's counters back as a packed byte[] (layout below) and
//! builds the contract's map.
//!
//! Semantics and the stats keys: src/mob_webrtc_video_nif.erl.
//!
//! Build path: compiled via `-Dplugin_zig_nifs`; `erts`/`jni` are mob-core
//! module imports, `get_jenv`/`g_jvm` are mob-core exports in the same .so.
const std = @import("std");
const erts = @import("erts");
const jni = @import("jni");

extern fn get_jenv(attached: *c_int) ?*jni.JNIEnv;
extern var g_jvm: ?*jni.JavaVM;

// 64-bit targets have enif_get_long only (enif_get_int64 is a C macro there);
// 32-bit ones export enif_get_int64.
extern fn enif_get_long(env: ?*erts.ErlNifEnv, term: erts.ERL_NIF_TERM, ip: *c_long) c_int;
extern fn enif_get_int64(env: ?*erts.ErlNifEnv, term: erts.ERL_NIF_TERM, ip: *i64) c_int;

// ── Bridge class + method-id cache (filled by nativeRegister) ──────────────
var g_cls: jni.JClass = null;
var g_frame: jni.JMethodID = null;
var g_stats: jni.JMethodID = null;
var g_reset: jni.JMethodID = null;

export fn Java_io_mob_webrtc_MobWebrtcVideoBridge_nativeRegister(jenv: *jni.JNIEnv, cls: jni.JClass) callconv(.c) void {
    g_cls = jni.newGlobalRef(jenv, cls);
    if (g_cls == null) return;
    g_frame = jni.getStaticMethodID(jenv, cls, "videoFrame", "([B[BJ)I");
    g_stats = jni.getStaticMethodID(jenv, cls, "videoStats", "([B)[B");
    g_reset = jni.getStaticMethodID(jenv, cls, "videoReset", "([B)V");
}

// videoFrame's return codes (MobWebrtcVideoBridge.FRAME_*). 0 is what a
// thrown exception leaves behind, so it never means success.
const frame_queued: jni.JInt = 1;
const frame_queue_full: jni.JInt = 2;

// videoStats's byte[]: empty = no decoder for the id; otherwise six
// little-endian i64 (frames_in, frames_decoded, frames_dropped,
// decode_errors, width, height), one flags byte (bit 0 needs_keyframe,
// bit 1 last_error present), then last_error's UTF-8 bytes.
const stats_ints = 6;
const stats_header = stats_ints * 8 + 1;

// ── Marshalling helpers ────────────────────────────────────────────────────

inline fn detachIfAttached(attached: c_int) void {
    if (attached != 0) {
        if (g_jvm) |jvm| jni.detachCurrentThread(jvm);
    }
}

/// Erlang binary/iolist term -> fresh Java byte[] (local ref).
fn termToByteArray(env: ?*erts.ErlNifEnv, jenv: *jni.JNIEnv, term: erts.ERL_NIF_TERM) ?jni.JByteArray {
    var bin: erts.ErlNifBinary = undefined;
    if (erts.enif_inspect_binary(env, term, &bin) == 0 and
        erts.enif_inspect_iolist_as_binary(env, term, &bin) == 0) return null;
    const arr = jni.newByteArray(jenv, @intCast(bin.size)) orelse return null;
    if (bin.size > 0) {
        jni.setByteArrayRegion(jenv, arr, 0, @intCast(bin.size), @ptrCast(bin.data));
    }
    return arr;
}

fn getInt64(env: ?*erts.ErlNifEnv, term: erts.ERL_NIF_TERM) ?i64 {
    if (@sizeOf(c_long) == 8) {
        var v: c_long = 0;
        if (enif_get_long(env, term, &v) == 0) return null;
        return v;
    }
    var v: i64 = 0;
    if (enif_get_int64(env, term, &v) == 0) return null;
    return v;
}

fn errorAtom(env: ?*erts.ErlNifEnv, comptime reason: [:0]const u8) erts.ERL_NIF_TERM {
    return erts.errorTuple(env, erts.atom(env, reason));
}

// ── NIFs ───────────────────────────────────────────────────────────────────

fn nif_video_frame(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    var au: erts.ErlNifBinary = undefined;
    if (erts.enif_inspect_binary(env, argv[1], &au) == 0 or au.size == 0) return erts.badarg(env);
    const pts = getInt64(env, argv[2]) orelse return erts.badarg(env);
    if (g_cls == null) return errorAtom(env, "bridge_unregistered");

    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return errorAtom(env, "bridge_call_failed");
    defer detachIfAttached(attached);

    const vid = termToByteArray(env, jenv, argv[0]) orelse return erts.badarg(env);
    defer jni.deleteLocalRef(jenv, vid);
    const data = jni.newByteArray(jenv, @intCast(au.size)) orelse return errorAtom(env, "bridge_call_failed");
    defer jni.deleteLocalRef(jenv, data);
    jni.setByteArrayRegion(jenv, data, 0, @intCast(au.size), @ptrCast(au.data));

    const rc = jenv.*.CallStaticIntMethod.?(jenv, g_cls, g_frame, vid, data, @as(jni.JLong, pts));
    jni.exceptionClear(jenv);
    return switch (rc) {
        frame_queued => erts.ok(env),
        frame_queue_full => errorAtom(env, "queue_full"),
        else => errorAtom(env, "bridge_call_failed"),
    };
}

fn readI64(bytes: []const u8, i: usize) i64 {
    return std.mem.readInt(i64, bytes[i * 8 ..][0..8], .little);
}

fn nif_video_stats(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (g_cls == null) return errorAtom(env, "bridge_unregistered");
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return errorAtom(env, "bridge_call_failed");
    defer detachIfAttached(attached);

    const vid = termToByteArray(env, jenv, argv[0]) orelse return erts.badarg(env);
    defer jni.deleteLocalRef(jenv, vid);

    const result = jenv.*.CallStaticObjectMethod.?(jenv, g_cls, g_stats, vid);
    jni.exceptionClear(jenv);
    if (result == null) return errorAtom(env, "bridge_call_failed");
    defer jni.deleteLocalRef(jenv, result);

    const len_j = jni.getArrayLength(jenv, result);
    if (len_j == 0) return errorAtom(env, "no_view");
    if (len_j < stats_header) return errorAtom(env, "bridge_call_failed");
    const len: usize = @intCast(len_j);

    const mem = erts.enif_alloc(len) orelse return errorAtom(env, "bridge_call_failed");
    defer erts.enif_free(mem);
    const buf: [*]u8 = @ptrCast(mem);
    jni.getByteArrayRegion(jenv, result, 0, len_j, @ptrCast(buf));
    const bytes = buf[0..len];

    const flags = bytes[stats_ints * 8];
    const last_error = if (flags & 2 != 0) blk: {
        const msg = bytes[stats_header..];
        var bin: erts.ErlNifBinary = undefined;
        if (erts.enif_alloc_binary(msg.len, &bin) == 0) return errorAtom(env, "bridge_call_failed");
        @memcpy(bin.data[0..msg.len], msg);
        break :blk erts.enif_make_binary(env, &bin);
    } else erts.atom(env, "undefined");

    const keys = [_]erts.ERL_NIF_TERM{
        erts.atom(env, "frames_in"),
        erts.atom(env, "frames_decoded"),
        erts.atom(env, "frames_dropped"),
        erts.atom(env, "decode_errors"),
        erts.atom(env, "width"),
        erts.atom(env, "height"),
        erts.atom(env, "needs_keyframe"),
        erts.atom(env, "last_error"),
    };
    const values = [_]erts.ERL_NIF_TERM{
        erts.enif_make_int64(env, readI64(bytes, 0)),
        erts.enif_make_int64(env, readI64(bytes, 1)),
        erts.enif_make_int64(env, readI64(bytes, 2)),
        erts.enif_make_int64(env, readI64(bytes, 3)),
        erts.enif_make_int64(env, readI64(bytes, 4)),
        erts.enif_make_int64(env, readI64(bytes, 5)),
        if (flags & 1 != 0) erts.atom(env, "true") else erts.atom(env, "false"),
        last_error,
    };
    return erts.makeMap(env, &keys, &values) orelse erts.badarg(env);
}

fn nif_video_reset(env: ?*erts.ErlNifEnv, argc: c_int, argv: [*]const erts.ERL_NIF_TERM) callconv(.c) erts.ERL_NIF_TERM {
    _ = argc;
    if (g_cls == null) return errorAtom(env, "bridge_unregistered");
    var attached: c_int = 0;
    const jenv = get_jenv(&attached) orelse return errorAtom(env, "bridge_call_failed");
    defer detachIfAttached(attached);

    const vid = termToByteArray(env, jenv, argv[0]) orelse return erts.badarg(env);
    defer jni.deleteLocalRef(jenv, vid);

    jenv.*.CallStaticVoidMethod.?(jenv, g_cls, g_reset, vid);
    jni.exceptionClear(jenv);
    return erts.ok(env);
}

// ── NIF table + init entry point ───────────────────────────────────────────

fn nifLoad(env: ?*erts.ErlNifEnv, priv: *?*anyopaque, info: erts.ERL_NIF_TERM) callconv(.c) c_int {
    _ = env;
    _ = priv;
    _ = info;
    return 0;
}

const nif_funcs = [_]erts.ErlNifFunc{
    .{ .name = "video_frame", .arity = 3, .fptr = nif_video_frame, .flags = 0 },
    .{ .name = "video_stats", .arity = 1, .fptr = nif_video_stats, .flags = 0 },
    .{ .name = "video_reset", .arity = 1, .fptr = nif_video_reset, .flags = 0 },
};

var nif_entry: erts.ErlNifEntry = .{
    .major = erts.ERL_NIF_MAJOR_VERSION,
    .minor = erts.ERL_NIF_MINOR_VERSION,
    .name = "mob_webrtc_video_nif",
    .num_of_funcs = nif_funcs.len,
    .funcs = &nif_funcs,
    .load = nifLoad,
    .reload = null,
    .upgrade = null,
    .unload = null,
    .vm_variant = erts.ERL_NIF_VM_VARIANT,
    .options = 1,
    .sizeof_ErlNifResourceTypeInit = erts.SIZEOF_ErlNifResourceTypeInit,
    .min_erts = erts.ERL_NIF_MIN_ERTS_VERSION,
};

pub export fn mob_webrtc_video_nif_nif_init() callconv(.c) *erts.ErlNifEntry {
    return &nif_entry;
}
