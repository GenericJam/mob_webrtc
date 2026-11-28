defmodule MobWebrtc.AudioTest do
  # MobAudioIo.Fake keeps its streams in one global Agent.
  use ExUnit.Case, async: false

  import Bitwise

  alias MobWebrtc.Audio
  alias MobWebrtc.Engine.Fake

  defmodule FakeNative do
    @moduledoc false
    # Stands in for mob_webrtc_audio_nif: reports each call to the test.
    def audio_start(owner, opts), do: report({:audio_start, owner, opts})
    def audio_play(packet, timestamp), do: report({:audio_play, packet, timestamp})
    def audio_stop, do: report(:audio_stop)
    def audio_reset, do: report(:audio_reset)
    def audio_stats, do: %{decoded_packets: 0, rx_freq_hz: 0.0}

    defp report(call) do
      send(:persistent_term.get({__MODULE__, :test}), {:native, call})
      :ok
    end
  end

  setup do
    Application.put_env(:mob_audio_io, :backend, MobAudioIo.Fake)
    MobAudioIo.Fake.reset()
    MobAudioIo.Fake.register_processor("mob_webrtc_audio")
    :persistent_term.put({FakeNative, :test}, self())

    on_exit(fn ->
      Application.delete_env(:mob_audio_io, :backend)
      # The previous test's Audio exits with that test's process: wait until
      # its name is free.
      if audio = Process.whereis(Audio) do
        ref = Process.monitor(audio)
        assert_receive {:DOWN, ^ref, :process, ^audio, _}
      end
    end)

    {:ok, peer} = MobWebrtc.start_peer(engine: Fake)
    %{peer: peer}
  end

  defp start(opts), do: Audio.start_link([native: FakeNative] ++ opts)

  test "off the device it answers :nif_not_loaded and the caller carries on", %{peer: peer} do
    {:ok, track} = MobWebrtc.add_track(peer, :audio)

    assert Audio.start_link(peer: peer, receive_track: 7) == {:error, :nif_not_loaded}

    assert Audio.start_link(peer: peer, send_track: track, source: {:tone, 440}) ==
             {:error, :nif_not_loaded}

    assert MobAudioIo.status().streams == []
  end

  test "a tone opens an output stream and each Opus packet goes out as RTP", %{peer: peer} do
    {:ok, track} = MobWebrtc.add_track(peer, :audio)
    {:ok, audio} = start(peer: peer, send_track: track, source: {:tone, 440})

    assert_receive {:native, {:audio_start, ^audio, %{source: {:tone, 440}}}}

    assert %{stream: %{direction: :output, channels: 1, processor: "mob_webrtc_audio"}} =
             Audio.stats(audio)

    for payload <- [<<1>>, <<2>>, <<3>>],
        do: send(audio, {:mob_webrtc_audio, :opus, payload, 960})

    assert %{rtp_sent: 3} = Audio.stats(audio)
    %{recent_rtp: %{^track => [p1, p2, p3]}} = MobWebrtc.get_stats(peer)

    assert Enum.map([p1, p2, p3], & &1.payload) == [<<1>>, <<2>>, <<3>>]
    assert p2.sequence_number == (p1.sequence_number + 1 &&& 0xFFFF)
    assert p3.sequence_number == (p2.sequence_number + 1 &&& 0xFFFF)
    assert p2.timestamp == (p1.timestamp + 960 &&& 0xFFFFFFFF)
    assert p3.timestamp == (p2.timestamp + 960 &&& 0xFFFFFFFF)
  end

  test "the microphone opens a duplex stream with echo cancellation", %{peer: peer} do
    {:ok, track} = MobWebrtc.add_track(peer, :audio)
    {:ok, audio} = start(peer: peer, send_track: track, source: :mic, bitrate: 24_000)

    assert_receive {:native, {:audio_start, ^audio, %{source: :mic, bitrate: 24_000}}}

    assert %{stream: %{direction: :duplex, preset: :voice, input_channels: 1}} =
             Audio.stats(audio)
  end

  test "the microphone can open with a lower-latency preset", %{peer: peer} do
    {:ok, track} = MobWebrtc.add_track(peer, :audio)
    {:ok, audio} = start(peer: peer, send_track: track, source: :mic, mic_preset: :performance)

    assert %{stream: %{direction: :duplex, preset: :performance}} = Audio.stats(audio)
  end

  test "without the microphone permission it answers :permission and stops sending",
       %{peer: peer} do
    {:ok, track} = MobWebrtc.add_track(peer, :audio)
    MobAudioIo.Fake.deny_permission()

    assert start(peer: peer, send_track: track, source: :mic) == {:error, :permission}
    assert_receive {:native, {:audio_start, _, _}}
    assert_receive {:native, :audio_stop}
    assert MobAudioIo.status().streams == []
  end

  test "receive-only: the track's RTP payloads are decoded, nothing is sent", %{peer: peer} do
    {:ok, audio} = start(peer: peer, receive_track: 9)

    Fake.emit(peer, {:rtp, 9, nil, ExRTP.Packet.new(<<7, 8>>, timestamp: 960)})
    Fake.emit(peer, {:rtp, 9, nil, ExRTP.Packet.new(<<9>>, timestamp: 1920)})

    assert_receive {:native, {:audio_play, <<7, 8>>, 960}}
    assert_receive {:native, {:audio_play, <<9>>, 1920}}
    refute_received {:native, {:audio_start, _, _}}
    assert %{rtp_received: 2, stream: %{direction: :output}} = Audio.stats(audio)
    refute_received {:mob_webrtc, ^peer, {:rtp, _, _, _}}
  end

  # A call: one Audio on one peer sends on the local track and plays the
  # remote one.
  test "both ways at once: sends a tone on its track and plays the remote track",
       %{peer: peer} do
    {:ok, track} = MobWebrtc.add_track(peer, :audio)
    Fake.emit(peer, {:track, %{id: 9, kind: :audio}})

    {:ok, audio} =
      start(peer: peer, send_track: track, receive_track: 9, source: {:tone, 1000})

    assert_receive {:native, {:audio_start, ^audio, %{source: {:tone, 1000}}}}

    send(audio, {:mob_webrtc_audio, :opus, <<1>>, 960})
    Fake.emit(peer, {:rtp, 9, nil, ExRTP.Packet.new(<<7>>, timestamp: 960)})

    assert_receive {:native, {:audio_play, <<7>>, 960}}
    assert %{rtp_sent: 1, rtp_received: 1, stream: %{direction: :output}} = Audio.stats(audio)
    assert %{recent_rtp: %{^track => [%{payload: <<1>>}]}} = MobWebrtc.get_stats(peer)
    refute_received {:mob_webrtc, ^peer, {:rtp, _, _, _}}
  end

  test "muted, each packet goes out as Opus silence with no gap in timestamps",
       %{peer: peer} do
    {:ok, track} = MobWebrtc.add_track(peer, :audio)
    {:ok, audio} = start(peer: peer, send_track: track, source: :mic)

    send(audio, {:mob_webrtc_audio, :opus, <<1>>, 960})
    :ok = Audio.set_muted(audio, true)
    send(audio, {:mob_webrtc_audio, :opus, <<2>>, 960})
    :ok = Audio.set_muted(audio, false)
    send(audio, {:mob_webrtc_audio, :opus, <<3>>, 960})

    assert %{rtp_sent: 3, muted: false} = Audio.stats(audio)
    %{recent_rtp: %{^track => [p1, p2, p3]}} = MobWebrtc.get_stats(peer)
    assert Enum.map([p1, p2, p3], & &1.payload) == [<<1>>, <<0xF8, 0xFF, 0xFE>>, <<3>>]
    assert p2.sequence_number == (p1.sequence_number + 1 &&& 0xFFFF)
    assert p3.timestamp == (p1.timestamp + 1920 &&& 0xFFFFFFFF)
  end

  test "RTP routed from another peer plays too, as in a loopback", %{peer: peer} do
    {:ok, other} = MobWebrtc.start_peer(engine: Fake)
    {:ok, audio} = start(peer: peer, receive_track: 9)
    :ok = MobWebrtc.route(other, 4, audio)

    Fake.emit(other, {:rtp, 4, nil, ExRTP.Packet.new(<<5>>)})

    assert_receive {:native, {:audio_play, <<5>>, _}}
  end

  test "there is one per device", %{peer: peer} do
    {:ok, audio} = start(peer: peer, receive_track: 9)
    assert start(peer: peer, receive_track: 10) == {:error, {:already_started, audio}}
  end

  test "it stops sending and closes its stream when the peer goes", %{peer: peer} do
    {:ok, track} = MobWebrtc.add_track(peer, :audio)
    Process.flag(:trap_exit, true)
    {:ok, audio} = start(peer: peer, send_track: track, source: {:tone, 1000})
    ref = Process.monitor(audio)

    MobWebrtc.close(peer)

    assert_receive {:DOWN, ^ref, :process, ^audio, :normal}
    assert_receive {:native, :audio_stop}
    assert MobAudioIo.status().streams == []
  end
end
