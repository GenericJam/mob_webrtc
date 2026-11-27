prebuilt_url =
  "https://github.com/GenericJam/mob_webrtc/releases/download/native-v0.1.0/mob_webrtc_native-0.1.0.tgz"

prebuilt_sha256 = "a9a8250ad89df1b1ac75f72a7e6085f1db88dd0994dd6ae06a7055e7e715eb6b"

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
      props: [:id, :width, :height],
      # composable is the registry key (MobWebrtc.VideoView, dots →
      # underscores); factory opts into mob_dev's generated registration,
      # qualified with the bridge package.
      android: %{composable: "MobWebrtc_VideoView", factory: "MobWebrtcVideoView"}
    }
  ],
  android: %{
    bridge_kt: "priv/native/android/MobWebrtcVideoBridge.kt",
    bridge_class: "io.mob.webrtc.MobWebrtcVideoBridge"
  }
}
