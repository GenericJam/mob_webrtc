%% mob_webrtc_audio_nif: Opus audio between a mob_audio_io stream and RTP.
%%
%% One C core on both platforms (libopus from the prebuilt bundle). At load it
%% registers the mob_audio_io processor "mob_webrtc_audio"; the Elixir side
%% opens a duplex mob_audio_io stream on that processor. Audio never crosses
%% into the BEAM as PCM: the capture side leaves as Opus packets, the play
%% side arrives as Opus packets. Off the device on_load tolerates the failed
%% load and every call raises nif_not_loaded.
%%
%%   audio_start(Owner, Opts) -> ok | {error, Reason}
%%       Owner: pid that receives {mob_webrtc_audio, opus, Packet, Samples}
%%       per 20 ms of captured audio (Samples at 48 kHz, i.e. 960).
%%       Opts: #{source => mic | {tone, Hz}, bitrate => Bps}.
%%       {tone, Hz} replaces the microphone with a sine of Hz, so a receiver
%%       can prove what it heard.
%%   audio_play(Packet, RtpTimestamp) -> ok | {error, Reason}
%%       Decodes one Opus packet into the playout buffer the stream renders.
%%       RtpTimestamp (48 kHz) times the packet for the jitter estimate.
%%   audio_stop() -> ok
%%       Stops sending; the playout buffer drains.
%%   audio_reset() -> ok
%%       Starts a call from zero: counters cleared, decoder reset, and the
%%       playout buffer emptied of what it holds now (decoded later is kept).
%%   audio_stats() -> #{...}
%%       device_rate, captured_frames, encoded_packets, decoded_packets,
%%       played_frames, underruns, overruns, drained_frames (integers, since
%%       the last audio_reset); playout_ms (the playout buffer's depth now),
%%       playout_min_ms (its smallest over the last second played),
%%       playout_target_ms (the depth it is held at: the arrival jitter over
%%       the last 30 s plus 10 ms, 20-200 ms; 60 for a call's first 2 s and
%%       at least 60 until 30 s of history), jitter_ms (that jitter, -1 for
%%       the first 2 s); rx_peak_db, rx_rms_db,
%%       rx_freq_hz (floats, over the last second of decoded audio; rx_freq_hz
%%       is the dominant frequency); source; last_error (binary or undefined).
-module(mob_webrtc_audio_nif).

-export([audio_start/2, audio_play/2, audio_stop/0, audio_reset/0, audio_stats/0]).

-nifs([audio_start/2, audio_play/2, audio_stop/0, audio_reset/0, audio_stats/0]).

-on_load(init/0).

init() ->
    case erlang:load_nif("mob_webrtc_audio_nif", 0) of
        ok -> ok;
        {error, _} -> ok
    end.

audio_start(_Owner, _Opts) -> erlang:nif_error(nif_not_loaded).
audio_play(_Packet, _RtpTimestamp) -> erlang:nif_error(nif_not_loaded).
audio_stop() -> erlang:nif_error(nif_not_loaded).
audio_reset() -> erlang:nif_error(nif_not_loaded).
audio_stats() -> erlang:nif_error(nif_not_loaded).
