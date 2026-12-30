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

  describe "non-trickle signaling on the fake engine" do
    test "gathering completes after the local description, which then carries a candidate" do
      {:ok, peer} = fake_peer()
      {:ok, _track} = MobWebrtc.add_track(peer, :audio)
      assert MobWebrtc.local_description(peer) == {:error, :no_local_description}

      {:ok, offer} = MobWebrtc.create_offer(peer)
      :ok = MobWebrtc.set_local_description(peer, offer)

      assert_receive {:mob_webrtc, ^peer, {:ice_gathering_state, :gathering}}
      assert_receive {:mob_webrtc, ^peer, {:ice_gathering_state, :complete}}
      assert %{ice_gathering_state: :complete} = MobWebrtc.Peer.info(peer)

      assert {:ok, %{"type" => "offer", "sdp" => sdp}} = MobWebrtc.local_description(peer)
      assert sdp =~ offer["sdp"]
      assert sdp =~ "a=candidate:"
    end
  end

  describe "data channels on the fake engine" do
    test "a channel made before the offer opens on connect, and sends while open" do
      {:ok, a} = fake_peer()
      {:ok, b} = fake_peer()
      {:ok, ref} = MobWebrtc.create_data_channel(a, "chat")

      assert MobWebrtc.send_data(a, ref, "early") == {:error, :not_open}

      negotiate(a, b)

      assert_receive {:mob_webrtc, ^a, {:data_channel_state, ^ref, :open}}
      assert MobWebrtc.send_data(a, ref, ~s({"text":"hi"})) == :ok
      assert MobWebrtc.send_data(a, ref, <<0, 1>>, :binary) == :ok

      assert %{data_sent: %{^ref => [{:string, ~s({"text":"hi"})}, {:binary, <<0, 1>>}]}} =
               MobWebrtc.get_stats(a)

      assert %{data_channels: %{^ref => %{label: "chat", state: :open, sent: 2, sent_bytes: 15}}} =
               MobWebrtc.Peer.info(a)
    end

    test "a channel made once connected opens straight away" do
      {:ok, a} = fake_peer()
      {:ok, b} = fake_peer()
      negotiate(a, b)

      {:ok, ref} = MobWebrtc.create_data_channel(a, "late", ordered: false)

      assert_receive {:mob_webrtc, ^a, {:data_channel_state, ^ref, :open}}
    end

    test "a remote channel reaches the owner, then its state and messages" do
      {:ok, peer} = fake_peer()
      ref = make_ref()

      Fake.emit(peer, {:data_channel, %{ref: ref, label: "tp"}})
      Fake.emit(peer, {:data_channel_state, ref, :open})
      Fake.emit(peer, {:data, ref, "hello"})

      assert_receive {:mob_webrtc, ^peer, {:data_channel, %{ref: ^ref, label: "tp"}}}
      assert_receive {:mob_webrtc, ^peer, {:data_channel_state, ^ref, :open}}
      assert_receive {:mob_webrtc, ^peer, {:data, ^ref, "hello"}}

      assert MobWebrtc.send_data(peer, ref, "back") == :ok

      assert %{data_channels: %{^ref => %{state: :open, received: 1, received_bytes: 5, sent: 1}}} =
               MobWebrtc.Peer.info(peer)
    end

    test "a closed channel is forgotten; an unknown one can't send" do
      {:ok, peer} = fake_peer()
      ref = make_ref()
      Fake.emit(peer, {:data_channel, %{ref: ref, label: "tp"}})
      Fake.emit(peer, {:data_channel_state, ref, :open})
      Fake.emit(peer, {:data_channel_state, ref, :closed})
      assert_receive {:mob_webrtc, ^peer, {:data_channel_state, ^ref, :closed}}

      assert MobWebrtc.send_data(peer, ref, "x") == {:error, :unknown_channel}
      assert MobWebrtc.send_data(peer, make_ref(), "x") == {:error, :unknown_channel}
      assert %{data_channels: channels} = MobWebrtc.Peer.info(peer)
      assert channels == %{}
    end

    test "a message over 65,536 bytes is refused, one at the limit goes" do
      {:ok, a} = fake_peer()
      {:ok, b} = fake_peer()
      {:ok, ref} = MobWebrtc.create_data_channel(a, "tp")
      negotiate(a, b)
      assert_receive {:mob_webrtc, ^a, {:data_channel_state, ^ref, :open}}

      assert MobWebrtc.send_data(a, ref, :binary.copy("x", 65_537)) == {:error, :too_large}
      assert MobWebrtc.send_data(a, ref, :binary.copy("x", 65_536)) == :ok
      assert %{data_channels: %{^ref => %{sent: 1}}} = MobWebrtc.Peer.info(a)
    end

    test "once the connection fails or closes, an open channel can't send" do
      for failed <- [:failed, :closed] do
        {:ok, peer} = fake_peer()
        ref = make_ref()
        Fake.emit(peer, {:data_channel, %{ref: ref, label: "tp"}})
        Fake.emit(peer, {:data_channel_state, ref, :open})
        Fake.emit(peer, {:connection_state, failed})
        assert_receive {:mob_webrtc, ^peer, {:connection_state, ^failed}}

        assert MobWebrtc.send_data(peer, ref, "x") == {:error, :not_open}
      end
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

    test "gathering completes, and the local description then carries the candidates" do
      {:ok, peer} = MobWebrtc.start_peer(engine: MobWebrtc.Engine.ExWebRTC)
      {:ok, _track} = MobWebrtc.add_track(peer, :audio)
      {:ok, offer} = MobWebrtc.create_offer(peer)
      refute offer["sdp"] =~ "a=candidate:"
      :ok = MobWebrtc.set_local_description(peer, offer)

      assert_receive {:mob_webrtc, ^peer, {:ice_gathering_state, :complete}}, 5_000
      assert %{ice_gathering_state: :complete} = MobWebrtc.Peer.info(peer)
      assert {:ok, %{"type" => "offer", "sdp" => sdp}} = MobWebrtc.local_description(peer)
      assert sdp =~ "a=candidate:"
    end

    # The call shape contracts.md asks of mob_webrtc: one connection, audio
    # both ways, a "tp" channel the host makes before its offer, candidates
    # trickled.
    test "one connection carries audio both ways and a data channel both ways" do
      host = start_relayed_peer()
      guest = start_relayed_peer()
      pair(host, guest)

      {:ok, host_audio} = MobWebrtc.add_track(host, :audio)
      {:ok, host_tp} = MobWebrtc.create_data_channel(host, "tp")
      {:ok, offer} = MobWebrtc.create_offer(host)
      :ok = MobWebrtc.set_local_description(host, offer)

      :ok = MobWebrtc.set_remote_description(guest, offer)
      {:ok, guest_audio} = MobWebrtc.add_track(guest, :audio)
      {:ok, %{"sdp" => answer_sdp} = answer} = MobWebrtc.create_answer(guest)
      :ok = MobWebrtc.set_local_description(guest, answer)
      :ok = MobWebrtc.set_remote_description(host, answer)

      # The guest's track took the offered transceiver: one sendrecv m-line.
      assert [_one] = Regex.scan(~r/^m=audio/m, answer_sdp)
      [audio_mline] = Regex.run(~r/^m=audio.*?(?=^m=|\z)/ms, answer_sdp)
      assert audio_mline =~ "a=sendrecv"

      assert_receive {:mob_webrtc, ^guest, {:track, %{kind: :audio}}}, 5_000
      assert_receive {:mob_webrtc, ^host, {:track, %{kind: :audio}}}, 5_000
      assert_receive {:mob_webrtc, ^host, {:connection_state, :connected}}, 10_000
      assert_receive {:mob_webrtc, ^guest, {:connection_state, :connected}}, 10_000
      assert_receive {:mob_webrtc, ^host, {:data_channel_state, ^host_tp, :open}}, 10_000
      assert_receive {:mob_webrtc, ^guest, {:data_channel, %{ref: guest_tp, label: "tp"}}}
      assert_receive {:mob_webrtc, ^guest, {:data_channel_state, ^guest_tp, :open}}

      :ok = MobWebrtc.send_data(host, host_tp, ~s({"text":"from host"}))
      :ok = MobWebrtc.send_data(guest, guest_tp, ~s({"text":"from guest"}))

      assert_receive {:mob_webrtc, ^guest, {:data, ^guest_tp, ~s({"text":"from host"})}}, 5_000
      assert_receive {:mob_webrtc, ^host, {:data, ^host_tp, ~s({"text":"from guest"})}}, 5_000

      :ok = MobWebrtc.send_rtp(host, host_audio, ExRTP.Packet.new(<<1, 2, 3>>))
      :ok = MobWebrtc.send_rtp(guest, guest_audio, ExRTP.Packet.new(<<4, 5, 6>>))

      assert_receive {:mob_webrtc, ^guest, {:rtp, _, _, %ExRTP.Packet{payload: <<1, 2, 3>>}}},
                     5_000

      assert_receive {:mob_webrtc, ^host, {:rtp, _, _, %ExRTP.Packet{payload: <<4, 5, 6>>}}},
                     5_000
    end

    # Cloudflare's credentials list UDP TURN on :3478 and :443 of one host.
    # ex_ice allocates on both from each host socket; up to 0.16.1 it handed
    # every TURN packet on a socket to the first relay candidate there, whose
    # ExTURN.Client raised FunctionClauseError on the other server's packet
    # and took the peer down (fixed by elixir-webrtc/ex_ice#116).
    test "two UDP TURN servers on one host both relay, and a packet from either keeps the peer up" do
      turn_a = start_fake_turn(40_000)
      turn_b = start_fake_turn(41_000)

      ice_servers = [
        %{
          urls: for(turn <- [turn_a, turn_b], do: "turn:127.0.0.1:#{turn.port}?transport=udp"),
          username: "user",
          credential: "pass"
        }
      ]

      {:ok, peer} =
        MobWebrtc.start_peer(engine: MobWebrtc.Engine.ExWebRTC, ice_servers: ice_servers)

      peer_ref = Process.monitor(peer)
      {:ok, _track} = MobWebrtc.add_track(peer, :audio)
      {:ok, offer} = MobWebrtc.create_offer(peer)
      :ok = MobWebrtc.set_local_description(peer, offer)

      assert_receive {:mob_webrtc, ^peer, {:ice_gathering_state, :complete}}, 5_000
      {:ok, %{"sdp" => sdp}} = MobWebrtc.local_description(peer)

      relay_ports =
        for [_, port] <- Regex.scan(~r/ (\d+) typ relay/, sdp), do: String.to_integer(port)

      assert Enum.any?(relay_ports, &(&1 in 40_000..40_999))
      assert Enum.any?(relay_ports, &(&1 in 41_000..41_999))

      # A data indication from each server to every socket allocated on it.
      for turn <- [turn_a, turn_b], do: send(turn.pid, :indicate)

      refute_receive {:DOWN, ^peer_ref, :process, ^peer, _reason}, 1_000
    end
  end

  # A UDP TURN server on 127.0.0.1 that knows enough RFC 5766 for ex_turn's
  # client: a 401 with realm and nonce, then an allocation relayed at
  # `relay_base` + n. `:indicate` sends a Data indication to every client it
  # allocated for, as a server does when a peer sends to the relayed address.
  defp start_fake_turn(relay_base) do
    test = self()

    pid =
      spawn_link(fn ->
        {:ok, socket} = :gen_udp.open(0, [:binary, ip: {127, 0, 0, 1}, active: true])
        {:ok, port} = :inet.port(socket)
        send(test, {:fake_turn, self(), port})
        fake_turn_loop(socket, relay_base, [])
      end)

    assert_receive {:fake_turn, ^pid, port}
    %{pid: pid, port: port}
  end

  defp fake_turn_loop(socket, relay_base, clients) do
    receive do
      {:udp, ^socket, ip, port, packet} ->
        case ExSTUN.Message.decode(packet) do
          {:ok, %ExSTUN.Message{type: %ExSTUN.Message.Type{method: :allocate}} = req} ->
            {reply, clients} = fake_turn_allocate(req, {ip, port}, relay_base, clients)
            :ok = :gen_udp.send(socket, ip, port, ExSTUN.Message.encode(reply))
            fake_turn_loop(socket, relay_base, clients)

          _other ->
            fake_turn_loop(socket, relay_base, clients)
        end

      :indicate ->
        indication =
          %ExSTUN.Message.Type{class: :indication, method: :data}
          |> ExSTUN.Message.new([
            %ExTURN.Attribute.XORPeerAddress{address: {127, 0, 0, 1}, port: 9},
            %ExTURN.Attribute.Data{value: "hello"}
          ])
          |> ExSTUN.Message.encode()

        for {ip, port} <- clients, do: :ok = :gen_udp.send(socket, ip, port, indication)
        fake_turn_loop(socket, relay_base, clients)
    end
  end

  defp fake_turn_allocate(req, {ip, port} = client, relay_base, clients) do
    alias ExSTUN.Message
    alias ExSTUN.Message.Attribute.{ErrorCode, Nonce, Realm, Username, XORMappedAddress}
    alias ExSTUN.Message.Type
    alias ExTURN.Attribute.{Lifetime, XORRelayedAddress}

    case Message.get_attribute(req, Username) do
      nil ->
        {Message.new(req.transaction_id, %Type{class: :error_response, method: :allocate}, [
           %ErrorCode{code: 401},
           %Realm{value: "fake"},
           %Nonce{value: "nonce"}
         ]), clients}

      {:ok, _username} ->
        reply =
          req.transaction_id
          |> Message.new(%Type{class: :success_response, method: :allocate}, [
            %XORRelayedAddress{address: {127, 0, 0, 1}, port: relay_base + length(clients)},
            %Lifetime{value: 600},
            %XORMappedAddress{address: ip, port: port}
          ])
          |> Message.with_integrity(Message.lt_key("user", "pass", "fake"))

        {reply, [client | clients]}
    end
  end

  # A peer owned by a relay process, which hands its local candidates to the
  # paired peer and every other event on to the test, so candidates cross
  # while the test waits on other events.
  defp start_relayed_peer do
    test = self()
    relay = spawn_link(fn -> relay_loop(test, nil) end)
    {:ok, peer} = MobWebrtc.start_peer(engine: MobWebrtc.Engine.ExWebRTC, owner: relay)
    peer
  end

  defp pair(a, b) do
    for {peer, other} <- [{a, b}, {b, a}],
        do: send(:sys.get_state(peer).owner, {:other, other})

    :ok
  end

  defp relay_loop(test, other) do
    receive do
      {:other, other} ->
        relay_loop(test, other)

      {:mob_webrtc, _peer, {:ice_candidate, candidate}} ->
        :ok = MobWebrtc.add_ice_candidate(other, candidate)
        relay_loop(test, other)

      {:mob_webrtc, _peer, _event} = message ->
        send(test, message)
        relay_loop(test, other)
    end
  end
end
