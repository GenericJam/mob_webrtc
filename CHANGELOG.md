# Changelog

## [Unreleased]

- Needs ex_ice with elixir-webrtc/ex_ice#116, which delivers each TURN packet
  to the relay candidate of the server that sent it. A peer now keeps every
  UDP TURN URL you pass, so with Cloudflare's credentials it allocates on both
  `:3478` and `:443` and still relays on networks that block `:3478`.
  0.1.2 kept only the first UDP TURN URL per host to avoid the crash.
- From the same ex_ice: a peer whose TURN allocation has failed drops packets
  sent through it instead of crashing (ex_ice#115), and a peer whose remote
  side moves to a new address after connecting (NAT rebinding) no longer
  crashes; as the answering side it follows a browser peer to the new address
  (ex_ice#117).

## [0.1.2] - 2026-11-29

- A peer keeps only the first UDP TURN URL for each host (Cloudflare's TURN
  credentials list `:3478` and `:443`). ex_ice 0.16.1 allocates on every UDP
  TURN server from the same socket but hands each TURN packet to the first
  relay candidate on that socket, so a packet from the second server crashed
  the first server's client (`ExTURN.Client` `FunctionClauseError`) and the
  peer connection with it.

## [0.1.1] - 2026-11-29

- `MobWebrtc.VideoView` and `MobWebrtc.video_view/1` take `:fit`: `:contain`
  (the default, aspect-fit as before) or `:cover` (aspect-fill: the picture
  fills the view, centred, the overflow cropped). A changed `:fit` applies
  without remounting the decoder. Any other value raises `ArgumentError`.

## [0.1.0] - 2026-11-28

First release. Needs mob_dev 0.7.33 or later in the host app (`cpp_archive`
`isolate_symbols`, and the iOS link check that accepts mob_audio_io's C
interface).

- `MobWebrtc`: peer connections on top of `ex_webrtc`, one API on iOS,
  Android and the host. Events reach the owner as `{:mob_webrtc, peer, event}`;
  descriptions and ICE candidates are JSON-shaped maps, the shapes a
  browser's `RTCPeerConnection` uses. `{:ice_gathering_state, state}` and
  `MobWebrtc.local_description/1` support signaling without trickle.
- `ex_dtls` and `ex_libsrtp` are statically linked as `cpp_archive` NIFs
  (`mob_webrtc_dtls`, `mob_webrtc_srtp`) against a prebuilt libssl / libsrtp2 /
  libopus bundle (0.2.0, a GitHub release asset pinned by SHA-256 in the
  manifest) and the OTP runtime's libcrypto.
- One DTLS key and certificate per app (`MobWebrtc.KeyCert`), made at start,
  instead of an RSA-2048 key per peer.
- Data channels: `MobWebrtc.create_data_channel/3` (ordered and reliable
  unless asked otherwise) and `send_data/4`, with owner events
  `{:data_channel, %{ref: ref, label: label}}` (a channel the remote side
  opened), `{:data_channel_state, ref, state}` and `{:data, ref, binary}`.
  `send_data/4` answers `{:error, :not_open}`, `{:error, :unknown_channel}`
  or `{:error, :too_large}` (over 65,536 bytes) where ex_webrtc would drop the
  message or crash. Every peer needs `ex_sctp`, linked as a static NIF the
  host enables in `mob.exs` (see the README).
- `MobWebrtc.Audio`: Opus audio between a `mob_audio_io` stream and RTP
  (`mob_webrtc_audio_nif`, one C file for iOS and Android). The microphone
  (`:mic_preset`, default `:voice`) or a test tone is encoded natively and
  sent; received RTP is decoded into a playout buffer whose target follows
  the measured arrival jitter (its spread over the last 30 s plus 10 ms,
  20–200 ms, not below 60 ms for the first 30 s), draining excess depth
  with a 2 ms crossfade. `set_muted/2` sends Opus silence frames with
  continuous timestamps, so unmuting is instant. `stats/1` reads back packet
  and frame counts, underruns, playout depth and target, jitter, and the
  level and dominant frequency of the audio received.
- H264 decode into the `MobWebrtc.VideoView` native view: VideoToolbox into
  an `AVSampleBufferDisplayLayer` on iOS, `MediaCodec` into a `SurfaceView`
  on Android, aspect-fit, with frames before an IDR or after a decode error
  dropped, counted and flagged `needs_keyframe`
  (`:mob_webrtc_video_nif.video_stats/1`).
- `MobWebrtc.status/0` readback, `MobWebrtc.SelfTest` (`mix mob.selftest`),
  and `MobWebrtc.Engine.Fake` for host tests.
