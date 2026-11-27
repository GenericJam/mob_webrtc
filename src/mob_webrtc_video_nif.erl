%% mob_webrtc_video_nif: H264 decode and render into a native view.
%%
%% The native half ships per platform (iOS: VideoToolbox decode into an
%% AVSampleBufferDisplayLayer; Android: MediaCodec decode into a SurfaceView)
%% and is linked statically into the host app. Off the device there is no
%% native half: on_load tolerates the failed load and every call raises
%% nif_not_loaded, which MobWebrtc.Video turns into {error, nif_not_loaded}.
%%
%% A view is named by its id (the MobWebrtc.VideoView :id prop, as a binary).
%% Its decoder exists from the first frame or the first view mount, whichever
%% comes first; frames for an id with no mounted view are decoded and counted
%% but not shown.
%%
%%   video_frame(ViewId, AccessUnit, PtsUs) -> ok | {error, Reason}
%%       AccessUnit: one Annex-B H264 access unit (start codes, SPS/PPS
%%       ahead of a keyframe's slices). Copied and queued; never blocks on
%%       decoding. Frames before the first keyframe are dropped and counted.
%%   video_stats(ViewId) -> #{...} | {error, no_view}
%%       frames_in, frames_decoded, frames_dropped, decode_errors (integers),
%%       width, height (0 until a keyframe decoded), needs_keyframe (boolean:
%%       the decoder wants an IDR, e.g. after an error), last_error (binary
%%       or undefined).
%%   video_reset(ViewId) -> ok
%%       Drops the decoder for ViewId and its counters.
-module(mob_webrtc_video_nif).

-export([video_frame/3, video_stats/1, video_reset/1]).

-nifs([video_frame/3, video_stats/1, video_reset/1]).

-on_load(init/0).

init() ->
    case erlang:load_nif("mob_webrtc_video_nif", 0) of
        ok -> ok;
        {error, _} -> ok
    end.

video_frame(_ViewId, _AccessUnit, _PtsUs) -> erlang:nif_error(nif_not_loaded).
video_stats(_ViewId) -> erlang:nif_error(nif_not_loaded).
video_reset(_ViewId) -> erlang:nif_error(nif_not_loaded).
