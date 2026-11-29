prebuilt_url =
  "https://github.com/GenericJam/mob_webrtc/releases/download/native-v0.2.0/mob_webrtc_native-0.2.0.tgz"

prebuilt_sha256 = "45ac3bb2a1e5232e924f3d0ee969bb71b9251ca498a353b413c3fa9796685892"

targets = [:android_arm64, :android_arm32, :android_x86_64, :ios_sim, :ios_device]

prebuilt = fn lib ->
  %{
    url: prebuilt_url,
    sha256: prebuilt_sha256,
    static_libs: Map.new(targets, &{&1, ["lib/#{&1}/#{lib}"]})
  }
end

# unifex's C runtime, compiled into each NIF: its globals (resource types
# among them) must be per NIF, which isolate_symbols makes so. payload.c
# includes shmex for shared-memory payloads, which bionic can't provide and
# neither NIF uses; priv/native/shmex_stub.c answers for it.
unifex_runtime = [
  {:dep, :unifex, "c_src/unifex/nif/unifex/unifex.c"},
  {:dep, :unifex, "c_src/unifex/nif/unifex/payload.c"},
  "priv/native/shmex_stub.c"
]

includes = [
  {:dep, :unifex, "c_src/unifex/nif"},
  {:dep, :shmex, "c_src/shmex/nif"},
  {:dep, :shmex, "c_src/shmex"},
  {:dep, :bunch_native, "c_src/bunch/nif"},
  {:dep, :bunch_native, "c_src/bunch"},
  {:prebuilt, "include"}
]

# BUNDLEX_NIF selects the NIF half of unifex's generated headers. -fno-common
# makes unifex's tentative STATE_RESOURCE_TYPE a real definition, which
# isolate_symbols can hide (it refuses common symbols, which would otherwise
# merge across the two NIFs).
cflags = fn module ->
  [
    "-O2",
    "-std=gnu11",
    "-w",
    "-fno-common",
    "-ffunction-sections",
    "-fdata-sections",
    "-DBUNDLEX_NIF",
    "-DSTATIC_ERLANG_NIF_LIBNAME=#{module}"
  ]
end

%{
  name: :mob_webrtc,
  mob_version: "~> 0.9",
  plugin_spec_version: 1,
  description: "WebRTC peers (ex_webrtc) with static ex_dtls / ex_libsrtp NIFs",
  selftest: MobWebrtc.SelfTest,
  nifs: [
    # ex_dtls: OpenSSL DTLS, against libssl from the bundle and the OTP
    # runtime's libcrypto (both OpenSSL 3.5.9, same Configure flags).
    %{
      module: :mob_webrtc_dtls,
      lang: :cpp_archive,
      isolate_symbols: true,
      sources:
        [
          {:dep, :ex_dtls, "c_src/ex_dtls/native.c"},
          {:dep, :ex_dtls, "c_src/ex_dtls/dtls.c"},
          {:dep, :ex_dtls, "c_src/ex_dtls/dyn_buff.c"},
          {:dep, :ex_dtls, "c_src/ex_dtls/bio_frag.c"},
          {:dep, :ex_dtls, "c_src/ex_dtls/_generated/nif/native.c"}
        ] ++ unifex_runtime,
      includes: includes,
      cflags: cflags.(:mob_webrtc_dtls),
      nm_symbol: "mob_webrtc_dtls_nif_init",
      prebuilt: prebuilt.("libssl.a")
    },
    # ex_libsrtp: libsrtp 2.7.0 with its OpenSSL crypto backend (AES-GCM).
    %{
      module: :mob_webrtc_srtp,
      lang: :cpp_archive,
      isolate_symbols: true,
      sources:
        [
          {:dep, :ex_libsrtp, "c_src/ex_libsrtp/srtp.c"},
          {:dep, :ex_libsrtp, "c_src/ex_libsrtp/srtp_util.c"},
          {:dep, :ex_libsrtp, "c_src/ex_libsrtp/unifex_util.c"},
          {:dep, :ex_libsrtp, "c_src/ex_libsrtp/_generated/nif/srtp.c"}
        ] ++ unifex_runtime,
      includes: includes,
      cflags: cflags.(:mob_webrtc_srtp),
      nm_symbol: "mob_webrtc_srtp_nif_init",
      prebuilt: prebuilt.("libsrtp2.a")
    },
    # H264 decode into MobWebrtc.VideoView (src/mob_webrtc_video_nif.erl).
    # iOS: the ObjC NIF (per-view-id VTDecompressionSession decoders) and the
    # UIView hosting their AVSampleBufferDisplayLayer, one archive.
    %{
      module: :mob_webrtc_video_nif,
      lang: :cpp_archive,
      platform: :ios,
      isolate_symbols: true,
      sources: [
        "priv/native/ios/mob_webrtc_video_nif.m",
        "priv/native/ios/MobWebrtcVideoLayerView.m"
      ],
      includes: ["priv/native/ios"],
      cflags: [
        "-fobjc-arc",
        "-O2",
        "-fno-common",
        "-ffunction-sections",
        "-fdata-sections",
        "-DSTATIC_ERLANG_NIF_LIBNAME=mob_webrtc_video_nif"
      ],
      nm_symbol: "mob_webrtc_video_nif_nif_init"
    },
    # Opus audio between a mob_audio_io stream and RTP (MobWebrtc.Audio):
    # one C file for both platforms, libopus 1.5.2 from the bundle. It calls
    # mob_audio_io's C ABI (mai_register), which the app links from that
    # plugin's own NIF.
    %{
      module: :mob_webrtc_audio_nif,
      lang: :cpp_archive,
      isolate_symbols: true,
      sources: ["priv/native/audio/mob_webrtc_audio_nif.c"],
      # priv/native/audio: mob_webrtc_playout.h, so the signature covers it.
      includes: [
        "priv/native/audio",
        {:dep, :mob_audio_io, "priv/include"},
        {:prebuilt, "include"}
      ],
      cflags: [
        "-O2",
        "-std=gnu11",
        "-fno-common",
        "-ffunction-sections",
        "-fdata-sections",
        "-DSTATIC_ERLANG_NIF_LIBNAME=mob_webrtc_audio_nif"
      ],
      nm_symbol: "mob_webrtc_audio_nif_nif_init",
      prebuilt: prebuilt.("libopus.a")
    },
    # H264 decode and render (mob_webrtc_video_nif), Android: a Zig JNI
    # forwarder to MediaCodec decoders in the Kotlin bridge below.
    %{
      module: :mob_webrtc_video_nif,
      native_dir: "priv/native/jni",
      lang: :zig,
      platform: :android
    }
  ],
  ui_components: [
    %{
      tag: "VideoView",
      atom: :video_view,
      props: [:id, :width, :height, :fit],
      # Registry key = Elixir module name, dots → underscores (the
      # Mob.Component convention). Android: factory opts into mob_dev's
      # generated registration, qualified with the bridge package.
      ios: %{view_module: "MobWebrtc_VideoView", swift_struct: "MobWebrtcVideoView"},
      android: %{composable: "MobWebrtc_VideoView", factory: "MobWebrtcVideoView"}
    }
  ],
  ios: %{
    frameworks: ["VideoToolbox", "CoreMedia", "CoreVideo", "AVFoundation"],
    swift_files: ["priv/native/ios/MobWebrtcVideoView.swift"]
  },
  android: %{
    bridge_kt: "priv/native/android/MobWebrtcVideoBridge.kt",
    bridge_class: "io.mob.webrtc.MobWebrtcVideoBridge"
  }
}
