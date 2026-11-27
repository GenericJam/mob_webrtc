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
- Android: `mob_webrtc_video_nif` decodes H264 access units with a
  `MediaCodec` decoder per view id (Zig JNI NIF, Kotlin
  `io.mob.webrtc.MobWebrtcVideoBridge`) into the `SurfaceView` of
  `MobWebrtc.VideoView` (`MobWebrtc_VideoView`), aspect-fit. Frames before an
  IDR, after a decode error, a surface change or an input-queue overflow are
  dropped, counted and flagged `needs_keyframe`.
