defmodule MobWebrtcTest do
  use ExUnit.Case, async: true

  alias MobWebrtc.Engine.Fake

  defp fake_peer(opts \\ []), do: MobWebrtc.start_peer(Keyword.put(opts, :engine, Fake))

  defp negotiate(offerer, answerer) do
    {:ok, offer} = MobWebrtc.create_offer(offerer)
    :ok = MobWebrtc.set_local_description(offerer, offer)
    :ok = MobWebrtc.set_remote_description(answerer, offer)
    {:ok, answer} = MobWebrtc.create_answer(answerer)
    :ok = MobWebrtc.set_local_description(answerer, answer)
    :ok = MobWebrtc.set_remote_description(offerer, answer)
  end

  describe "peers on the fake engine" do
    test "offer/answer reaches :connected on both sides, delivered to the owner" do
      {:ok, a} = fake_peer()
      {:ok, b} = fake_peer()
      {:ok, _track} = MobWebrtc.add_track(a, :video)

      negotiate(a, b)

      assert_receive {:mob_webrtc, ^a, {:connection_state, :connected}}
      assert_receive {:mob_webrtc, ^b, {:connection_state, :connected}}
      assert %{connection_state: :connected} = MobWebrtc.Peer.info(a)
    end

    test "an answer needs a remote offer" do
      {:ok, peer} = fake_peer()
      assert MobWebrtc.create_answer(peer) == {:error, :no_remote_offer}
    end

    test "the descriptions are JSON-shaped and carry the tracks" do
      {:ok, peer} = fake_peer()
      {:ok, track} = MobWebrtc.add_track(peer, :audio)

      assert {:ok, %{"type" => "offer", "sdp" => sdp}} = MobWebrtc.create_offer(peer)
      assert sdp =~ "m=audio"
      assert sdp =~ "a=mid:#{track}"
    end

    test "events from the remote side reach the owner and the counters" do
      {:ok, peer} = fake_peer()
      {:ok, track} = MobWebrtc.add_track(peer, :video)

      Fake.emit(peer, {:keyframe_request, track})
      Fake.emit(peer, {:track, %{id: 9, kind: :audio}})
      Fake.emit(peer, {:rtp, 9, nil, ExRTP.Packet.new(<<1, 2, 3>>)})
      Fake.emit(peer, {:rtp, 9, nil, ExRTP.Packet.new(<<4, 5>>, marker: true)})

      assert_receive {:mob_webrtc, ^peer, {:keyframe_request, ^track}}
      assert_receive {:mob_webrtc, ^peer, {:rtp, 9, nil, %ExRTP.Packet{payload: <<1, 2, 3>>}}}

      assert %{
               keyframe_requests: 1,
               tracks: %{9 => %{direction: :receive, packets: 2, bytes: 5, frames: 1}}
             } = MobWebrtc.Peer.info(peer)
    end

    test "send_rtp counts packets and payload bytes per local track" do
      {:ok, peer} = fake_peer()
      {:ok, track} = MobWebrtc.add_track(peer, :video)

      for _ <- 1..3, do: MobWebrtc.send_rtp(peer, track, ExRTP.Packet.new(<<0::size(80)>>))

      assert %{tracks: %{^track => %{direction: :send, packets: 3, bytes: 30}}} =
               MobWebrtc.Peer.info(peer)
    end

    test "a peer closes when its owner exits" do
      test = self()

      owner =
        spawn(fn ->
          {:ok, peer} = fake_peer()
          send(test, {:peer, peer})
          receive do: (:stop -> :ok)
        end)

      assert_receive {:peer, peer}
      %{pc: pc} = :sys.get_state(peer)
      peer_ref = Process.monitor(peer)
      pc_ref = Process.monitor(pc)
      send(owner, :stop)
      assert_receive {:DOWN, ^peer_ref, :process, ^peer, :normal}
      assert_receive {:DOWN, ^pc_ref, :process, ^pc, _}
    end

    test "a peer exits when its engine connection dies" do
      {:ok, peer} = fake_peer()
      %{pc: pc} = :sys.get_state(peer)
      ref = Process.monitor(peer)

      Process.exit(pc, :kill)

      assert_receive {:DOWN, ^ref, :process, ^peer, :killed}
    end

    test "malformed descriptions and candidates from signaling are errors, not crashes" do
      {:ok, peer} = fake_peer()

      assert MobWebrtc.set_remote_description(peer, %{"type" => "bogus", "sdp" => "v=0"}) ==
               {:error, :invalid_description}

      assert MobWebrtc.set_local_description(peer, %{"type" => "offer"}) ==
               {:error, :invalid_description}

      assert MobWebrtc.add_ice_candidate(peer, %{"candidate" => "candidate:1"}) ==
               {:error, :invalid_candidate}

      assert Process.alive?(peer)
    end

    test "status/0 reports every open peer with its state and counters" do
      {:ok, peer} = fake_peer()
      {:ok, track} = MobWebrtc.add_track(peer, :audio)
      MobWebrtc.send_rtp(peer, track, ExRTP.Packet.new("x"))

      status = MobWebrtc.status()

      assert %{peer: ^peer, engine: Fake, tracks: %{^track => %{packets: 1}}} =
               Enum.find(status.peers, &(&1.peer == peer))
    end
  end

  describe "routing a track" do
    test "its RTP goes to the sink, other events still to the owner" do
      {:ok, peer} = fake_peer()
      sink = self()
      owner_side = spawn_link(fn -> receive do: (:never -> :ok) end)
      :sys.replace_state(peer, &%{&1 | owner: owner_side})

      :ok = MobWebrtc.route(peer, 7, sink)
      Fake.emit(peer, {:track, %{id: 7, kind: :video}})
      Fake.emit(peer, {:rtp, 7, nil, ExRTP.Packet.new(<<9>>, marker: true)})

      assert_receive {:mob_webrtc, ^peer, {:rtp, 7, nil, %ExRTP.Packet{payload: <<9>>}}}
      refute_received {:mob_webrtc, ^peer, {:track, _}}
      assert %{tracks: %{7 => %{packets: 1, frames: 1}}} = MobWebrtc.Peer.info(peer)
    end

    test "a sink that exits is dropped, and RTP falls back to the owner" do
      {:ok, peer} = fake_peer()
      sink = spawn(fn -> receive do: (:stop -> :ok) end)
      :ok = MobWebrtc.route(peer, 7, sink)
      ref = Process.monitor(sink)
      send(sink, :stop)
      assert_receive {:DOWN, ^ref, :process, ^sink, _}
      Fake.emit(peer, {:rtp, 7, nil, ExRTP.Packet.new(<<1>>)})

      assert_receive {:mob_webrtc, ^peer, {:rtp, 7, nil, _}}
    end

    test "request_keyframe reaches the engine" do
      {:ok, peer} = fake_peer()
      :ok = MobWebrtc.request_keyframe(peer, 3)
      assert %{keyframe_requests_sent: %{3 => 1}} = MobWebrtc.get_stats(peer)
    end
  end

  describe "send_h264 sequence numbers" do
    test "wrap from 65535 to 0 within and across frames" do
      {:ok, peer} = fake_peer()
      {:ok, track} = MobWebrtc.add_track(peer, :video)
      :sys.replace_state(peer, &put_in(&1.sequence[track], 0xFFFE))

      # Three single-NAL payloads.
      MobWebrtc.send_h264(
        peer,
        track,
        <<0, 0, 1, 0x67, 1, 0, 0, 1, 0x68, 2, 0, 0, 1, 0x65, 3>>,
        0
      )

      %{recent_rtp: %{^track => packets}} = MobWebrtc.get_stats(peer)
      assert Enum.map(packets, & &1.sequence_number) == [0xFFFE, 0xFFFF, 0]
      assert %{sequence: %{^track => 1}} = :sys.get_state(peer)
    end
  end

  describe "ex_webrtc engine events" do
    alias ExRTCP.Packet.PayloadFeedback.PLI
    alias MobWebrtc.Engine.ExWebRTC, as: Engine

    test "a local ICE candidate becomes a JSON-shaped map" do
      candidate = %ExWebRTC.ICECandidate{
        candidate: "candidate:1 1 UDP 2130706431 10.0.0.2 5000 typ host",
        sdp_mid: "0",
        sdp_m_line_index: 0,
        username_fragment: "abcd"
      }

      assert {:ok,
              [
                {:ice_candidate,
                 %{"candidate" => "candidate:1" <> _, "sdpMid" => "0", "sdpMLineIndex" => 0}}
              ]} =
               Engine.event({:ex_webrtc, self(), {:ice_candidate, candidate}})
    end

    test "a PLI on a local track becomes one keyframe request per track" do
      pli = %PLI{sender_ssrc: 1, media_ssrc: 2}
      rtcp = {:rtcp, [{7, pli}, {7, pli}, {nil, pli}]}
      assert Engine.event({:ex_webrtc, self(), rtcp}) == {:ok, [{:keyframe_request, 7}]}
    end

    test "RTCP without a PLI, and other messages, are ignored" do
      assert Engine.event({:ex_webrtc, self(), {:rtcp, []}}) == :ignore
      assert Engine.event({:ex_webrtc, self(), :negotiation_needed}) == :ignore
      assert Engine.event({:something, :else}) == :ignore
    end
  end

  describe "native loading" do
    @tag :tmp_dir
    test "an app with no lib dir gets one under the given root", %{tmp_dir: dir} do
      app = :mob_webrtc_test_app_without_lib_dir
      assert :code.priv_dir(app) == {:error, :bad_name}

      :ok = MobWebrtc.Native.register_lib_dirs(dir, [app])

      on_exit(fn ->
        :code.del_path(String.to_charlist(Path.join([dir, "lib", "#{app}", "ebin"])))
      end)

      assert to_string(:code.priv_dir(app)) == Path.join([dir, "lib", "#{app}", "priv"])
    end
  end

  # These need the ex_dtls / ex_libsrtp NIFs built for the host (Bundlex does
  # that at `mix compile`, given OpenSSL and libsrtp on the host).
  describe "on the host NIFs" do
    @describetag :host_native

    test "every peer shares one DTLS key and certificate" do
      {:ok, {_pkey, cert} = key_cert} = MobWebrtc.KeyCert.get()
      assert MobWebrtc.KeyCert.get() == {:ok, key_cert}
      assert {:OTPCertificate, _, _, _} = :public_key.pkix_decode_cert(cert, :otp)
    end

    test "the self-test passes" do
      assert MobWebrtc.SelfTest.run(%{platform: :android, device: :emulator}) == :pass
    end

    test "closing a peer stops the ex_webrtc connection process" do
      {:ok, peer} = MobWebrtc.start_peer(engine: MobWebrtc.Engine.ExWebRTC)
      %{pc: pc} = :sys.get_state(peer)
      ref = Process.monitor(pc)

      MobWebrtc.close(peer)

      assert_receive {:DOWN, ^ref, :process, ^pc, _}
    end

    test "video_codec: :h264 offers H264 and no other video codec" do
      {:ok, peer} = MobWebrtc.start_peer(engine: MobWebrtc.Engine.ExWebRTC, video_codec: :h264)
      {:ok, _track} = MobWebrtc.add_track(peer, :video)
      {:ok, %{"sdp" => sdp}} = MobWebrtc.create_offer(peer)

      codecs =
        for [_, name] <- Regex.scan(Regex.compile!("a=rtpmap:\\d+ ([A-Za-z0-9]+)/"), sdp),
            do: name

      assert "H264" in codecs
      assert Enum.all?(codecs, &(&1 in ["H264", "rtx"]))
    end
  end
end
