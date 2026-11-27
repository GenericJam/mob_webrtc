defmodule MobWebrtc.SelfTest do
  @moduledoc """
  The plugin's on-device proof (`Mob.Plugin.SelfTest`), run by
  `mix mob.selftest`. Each step needs a real answer from native code:

    1. both static NIFs (`ex_dtls`, `ex_libsrtp`) loaded;
    2. a DTLS-SRTP handshake between two in-memory `ExDTLS` peers agrees on a
       profile and on the keying material;
    3. `ExLibSRTP` protects an RTP packet with those keys and the other side
       unprotects it to the same bytes;
    4. two `MobWebrtc` peers in this BEAM connect over real UDP on the
       device's interfaces, and an RTP packet sent on one arrives on the other.

  No hardware or user action is needed, so it never skips.
  """

  @behaviour Mob.Plugin.SelfTest

  @payload "mob_webrtc selftest"

  @impl true
  def run(_ctx) do
    with :ok <- natives(),
         {:ok, keys} <- dtls_handshake(),
         :ok <- srtp_roundtrip(keys),
         :ok <- loopback(10_000) do
      :pass
    end
  end

  defp natives do
    case MobWebrtc.Native.status() do
      %{ex_dtls: :loaded, ex_libsrtp: :loaded} -> :ok
      status -> {:fail, "NIFs not loaded: #{inspect(status)}"}
    end
  end

  defp dtls_handshake do
    {:ok, {pkey, cert}} = MobWebrtc.KeyCert.get()
    client = ExDTLS.init(mode: :client, dtls_srtp: true, pkey: pkey, cert: cert)
    server = ExDTLS.init(mode: :server, dtls_srtp: true, pkey: pkey, cert: cert)
    {:ok, packets, _timeout} = ExDTLS.do_handshake(client)

    case pump(%{client: client, server: server}, :server, packets, %{}, 20) do
      %{client: {c_local, c_remote, profile}, server: {s_local, s_remote, profile}}
      when c_local == s_remote and c_remote == s_local ->
        {:ok, {c_local, s_remote, profile}}

      done ->
        {:fail, "DTLS handshake disagreed or didn't finish: #{inspect(Map.keys(done))}"}
    end
  end

  defp pump(_peers, _to, _packets, done, _rounds) when map_size(done) == 2, do: done
  defp pump(_peers, _to, [], done, _rounds), do: done
  defp pump(_peers, _to, _packets, done, 0), do: done

  defp pump(peers, to, packets, done, rounds) do
    {out, done} =
      Enum.reduce(packets, {[], done}, fn packet, {out, done} ->
        case ExDTLS.handle_data(peers[to], packet) do
          {:handshake_packets, more, _timeout} ->
            {out ++ more, done}

          {:handshake_finished, l, r, profile, more} ->
            {out ++ more, Map.put(done, to, {l, r, profile})}

          {:handshake_finished, l, r, profile} ->
            {out, Map.put(done, to, {l, r, profile})}

          :handshake_want_read ->
            {out, done}
        end
      end)

    pump(peers, other(to), out, done, rounds - 1)
  end

  defp other(:client), do: :server
  defp other(:server), do: :client

  defp srtp_roundtrip({send_key, receive_key, profile}) do
    {:ok, crypto} = ExLibSRTP.Policy.crypto_profile_from_dtls_srtp_protection_profile(profile)
    sender = ExLibSRTP.new()
    receiver = ExLibSRTP.new()

    :ok =
      ExLibSRTP.add_stream(sender, %ExLibSRTP.Policy{
        ssrc: :any_outbound,
        key: send_key,
        rtp: crypto,
        rtcp: crypto
      })

    :ok =
      ExLibSRTP.add_stream(receiver, %ExLibSRTP.Policy{
        ssrc: :any_inbound,
        key: receive_key,
        rtp: crypto,
        rtcp: crypto
      })

    rtp = @payload |> packet(1) |> ExRTP.Packet.encode()
    {:ok, protected} = ExLibSRTP.protect(sender, rtp)

    cond do
      String.contains?(protected, @payload) ->
        {:fail, "SRTP left the payload in the clear"}

      ExLibSRTP.unprotect(receiver, protected) != {:ok, rtp} ->
        {:fail, "SRTP round trip changed the packet"}

      true ->
        :ok
    end
  end

  # The real engine whatever `config :mob_webrtc, :engine` says: the point is
  # the native path.
  defp loopback(timeout) do
    {:ok, sender} = MobWebrtc.start_peer(engine: MobWebrtc.Engine.ExWebRTC)
    {:ok, receiver} = MobWebrtc.start_peer(engine: MobWebrtc.Engine.ExWebRTC)

    try do
      {:ok, track} = MobWebrtc.add_track(sender, :audio)
      {:ok, offer} = MobWebrtc.create_offer(sender)
      :ok = MobWebrtc.set_local_description(sender, offer)
      :ok = MobWebrtc.set_remote_description(receiver, offer)
      {:ok, answer} = MobWebrtc.create_answer(receiver)
      :ok = MobWebrtc.set_local_description(receiver, answer)
      :ok = MobWebrtc.set_remote_description(sender, answer)

      deadline = System.monotonic_time(:millisecond) + timeout

      await(
        %{sender: sender, receiver: receiver, track: track, connected: MapSet.new()},
        deadline
      )
    after
      close_if_alive(sender)
      close_if_alive(receiver)
    end
  end

  # A peer that already died must not turn the real failure into a :noproc exit.
  defp close_if_alive(peer), do: if(Process.alive?(peer), do: MobWebrtc.close(peer))

  defp await(s, deadline) do
    %{sender: sender, receiver: receiver} = s
    wait = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:mob_webrtc, ^sender, {:ice_candidate, c}} ->
        :ok = MobWebrtc.add_ice_candidate(receiver, c)
        await(s, deadline)

      {:mob_webrtc, ^receiver, {:ice_candidate, c}} ->
        :ok = MobWebrtc.add_ice_candidate(sender, c)
        await(s, deadline)

      {:mob_webrtc, peer, {:connection_state, :connected}} ->
        connected = MapSet.put(s.connected, peer)
        if MapSet.size(connected) == 2, do: send_packets(s)
        await(%{s | connected: connected}, deadline)

      {:mob_webrtc, _peer, {:connection_state, :failed}} ->
        {:fail, "loopback peer connection failed"}

      {:mob_webrtc, ^receiver, {:rtp, _track, _rid, %ExRTP.Packet{payload: @payload}}} ->
        :ok
    after
      wait ->
        {:fail, "loopback didn't deliver RTP in time; connected: #{MapSet.size(s.connected)}/2"}
    end
  end

  # A few packets: the first can race the receiver's SRTP setup.
  defp send_packets(s),
    do: for(seq <- 1..5, do: MobWebrtc.send_rtp(s.sender, s.track, packet(@payload, seq)))

  defp packet(payload, seq),
    do:
      ExRTP.Packet.new(payload,
        payload_type: 111,
        sequence_number: seq,
        timestamp: seq * 960,
        ssrc: 1
      )
end
