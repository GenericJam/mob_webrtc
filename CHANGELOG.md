# Changelog

## [Unreleased]

- `MobWebrtc`: peer connections on top of `ex_webrtc`, one API on iOS,
  Android and the host. Events reach the owner as `{:mob_webrtc, peer, event}`;
  descriptions and ICE candidates are JSON-shaped maps.
- `ex_dtls` and `ex_libsrtp` are statically linked as `cpp_archive` NIFs
  (`mob_webrtc_dtls`, `mob_webrtc_srtp`) against a prebuilt libssl / libsrtp2
  bundle and the OTP runtime's libcrypto.
- One DTLS key and certificate per app (`MobWebrtc.KeyCert`), made at start,
  instead of an RSA-2048 key per peer.
- `MobWebrtc.status/0` readback, `MobWebrtc.SelfTest`, and
  `MobWebrtc.Engine.Fake` for host tests.
- iOS: `mob_webrtc_video_nif` decodes H264 with VideoToolbox (one
  `VTDecompressionSession` per view id, rebuilt on new SPS/PPS or after a
  decode error) into the `MobWebrtc.VideoView` native view, an
  `AVSampleBufferDisplayLayer`, aspect-fit on black.
- `MobWebrtc.Audio`: Opus audio between a `mob_audio_io` stream and RTP
  (`mob_webrtc_audio_nif`, one C file for iOS and Android). The microphone
  or a test tone is encoded natively and sent as RTP; received RTP is decoded
  into the stream's playout buffer. `stats/1` reads back packet and frame
  counts and the level and dominant frequency of the audio received.
- Prebuilt bundle 0.2.0 adds libopus 1.5.2 for every target.
- Android: `mob_webrtc_video_nif` decodes H264 access units with a
  `MediaCodec` decoder per view id (Zig JNI NIF, Kotlin
  `io.mob.webrtc.MobWebrtcVideoBridge`) into the `SurfaceView` of
  `MobWebrtc.VideoView` (`MobWebrtc_VideoView`), aspect-fit. Frames before an
  IDR, after a decode error, a surface change or an input-queue overflow are
  dropped, counted and flagged `needs_keyframe`.
- `MobWebrtc.Audio` holds the playout buffer near 60 ms. A call used to keep
  whatever depth its first second of jitter left (125–160 ms measured on an
  iPhone); now, once the buffer's minimum over a second of playback stays
  more than 20 ms above 60 ms plus one render block, the excess is dropped
  with a 2 ms crossfade. Moto G → iPhone, the receiving half of the delay
  went from 156–192 ms to 121–151 ms with no underruns.
  `stats/1` adds `playout_ms`, `playout_min_ms`, `playout_target_ms` and
  `drained_frames`, and the native counters start from zero for each call
  (`mob_webrtc_audio_nif:audio_reset/0`); they used to run on across calls.
- The playout target follows the measured arrival jitter: its spread over
  the last 30 s plus 10 ms, between 20 and 200 ms. A call's first second
  isn't counted (its packets arrive as one burst up to ~190 ms late), and
  until 30 s of history the target doesn't go below 60 ms. A calm network
  then plays shallower than the fixed 60 ms; one that spikes keeps its
  headroom for 30 s after each spike. A raised target is reached at the
  next underrun. `stats/1` adds `jitter_ms`.
- `MobWebrtc.Audio` `:mic_preset` picks the microphone's input preset
  (default `:voice`).
- Data channels: `MobWebrtc.create_data_channel/3` (ordered and reliable
  unless asked otherwise) and `send_data/4`, with owner events
  `{:data_channel, %{ref: ref, label: label}}` (a channel the remote side
  opened), `{:data_channel_state, ref, state}` and `{:data, ref, binary}`.
  `send_data/4` answers `{:error, :not_open}` (channel not open yet, or the
  connection `:failed`/`:closed`), `{:error, :unknown_channel}` (never had,
  or closed and forgotten) and `{:error, :too_large}` (over 65,536 bytes,
  which would crash ex_webrtc's connection) where ex_webrtc would drop the
  message or crash; best effort, a send racing a remote close can still be
  dropped. `MobWebrtc.status/0` lists each peer's open channels with message
  and byte counts.
- Needs the new `ex_sctp` dependency, and every peer does, not only data
  channels: ex_webrtc sets up SCTP in each one. On a device its Rustler crate
  is cross-compiled and linked as a static NIF, which the host app enables in
  `mob.exs`: `config :mob_dev, static_nifs: [%{module: :ex_sctp, init:
  "nif_init", archs: [:all]}]`. Without it, `start_peer/1` answers
  `{:error, {:native, status}}`. ex_sctp's rustler 0.34 exports plain
  `nif_init`, so a second Rustler crate doing the same can't share the app
  (iOS: duplicate symbol; Android could link only one). A project that built
  ex_webrtc before adding ex_sctp needs `mix deps.compile ex_webrtc --force`.
- `{:ice_gathering_state, state}` owner event and
  `MobWebrtc.local_description/1` (the local description with the candidates
  gathered so far), for signaling without trickle.
- `MobWebrtc.Audio.set_muted/2` (and a `:muted` start option): muted, each
  20 ms packet goes out as an Opus silence frame with continuous sequence
  numbers and timestamps, so the receiver's jitter estimate isn't disturbed
  and unmuting is instant; the source stays open.
- Two-way audio on one connection is tested: the answerer's
  `add_track(peer, :audio)` after `set_remote_description/2` takes the
  offered transceiver, and the answer is `sendrecv`.
