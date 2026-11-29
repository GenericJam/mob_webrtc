defmodule MobWebrtc.Engine.ExWebRTC do
  @moduledoc """
  `ex_webrtc` as a `MobWebrtc.Engine`: the protocol stack in Elixir, with
  DTLS and SRTP in the static `ex_dtls` / `ex_libsrtp` NIFs. Every peer uses
  the app's one key and certificate from `MobWebrtc.KeyCert`.

  Options passed to `start_link/1`: `:ice_servers` (default `[]`, host
  candidates only; pass STUN/TURN servers for peers off the local network)
  and `:video_codec` (`:h264` pins H264 packetization mode 1).
  """

  @behaviour MobWebrtc.Engine

  alias ExRTCP.Packet.PayloadFeedback.PLI
  alias ExWebRTC.{DataChannel, ICECandidate, MediaStreamTrack, PeerConnection, SessionDescription}
  alias ExWebRTC.PeerConnection.Configuration

  @impl true
  def start_link(opts) do
    with {:ok, key_cert} <- MobWebrtc.KeyCert.get() do
      opts
      |> Keyword.take([:ice_servers])
      |> Keyword.update(:ice_servers, [], &one_udp_turn_per_host/1)
      |> Keyword.put(:key_cert, key_cert)
      |> put_video_codecs(opts[:video_codec])
      |> PeerConnection.start_link()
    end
  end

  @doc """
  Drops every UDP TURN URL after the first for the same host (Cloudflare lists
  `:3478` and `:443`). ex_ice allocates on each UDP TURN server from the same
  socket but hands every TURN packet arriving on that socket to the first
  relay candidate there, so a packet from the second server reaches the first
  server's `ExTURN.Client`, which raises `FunctionClauseError` and takes the
  peer connection down (ex_ice 0.16.1, ex_turn 0.2.3; fixed upstream by
  elixir-webrtc/ex_ice#116).

  A URL counts only when ex_turn would allocate on it: `ExSTUN.URI` parses it
  as `turn:` with `transport: :udp` (so `?transport=udp` spelled out). URLs it
  would skip, such as `turn:host:3478` with no transport, are kept and never
  take a host's place. Pure.
  """
  @spec one_udp_turn_per_host([map()]) :: [map()]
  def one_udp_turn_per_host(servers) do
    {servers, _seen} =
      Enum.flat_map_reduce(servers, MapSet.new(), fn server, seen ->
        {urls, seen} = Enum.flat_map_reduce(List.wrap(server.urls), seen, &keep_url/2)

        case {server.urls, urls} do
          {_, []} -> {[], seen}
          {single, [single]} when is_binary(single) -> {[server], seen}
          {_, urls} -> {[%{server | urls: urls}], seen}
        end
      end)

    servers
  end

  defp keep_url(url, seen) do
    case udp_turn_host(url) do
      nil -> {[url], seen}
      host -> if MapSet.member?(seen, host), do: {[], seen}, else: {[url], MapSet.put(seen, host)}
    end
  end

  # The same test ExTURN.Client.new/3 applies before allocating.
  defp udp_turn_host(url) do
    case ExSTUN.URI.parse(url) do
      {:ok, %ExSTUN.URI{scheme: :turn, transport: :udp, host: host}} -> String.downcase(host)
      _other -> nil
    end
  end

  # Mode 1 only: send_h264/4 emits FU-A, which a peer that picked mode 0 or
  # another codec would drop. The fmtp (profile-level-id) stays ex_webrtc's.
  defp put_video_codecs(config, :h264) do
    codecs =
      for %{mime_type: "video/H264", sdp_fmtp_line: %{packetization_mode: 1}} = codec <-
            Configuration.default_video_codecs(),
          do: codec

    Keyword.put(config, :video_codecs, codecs)
  end

  defp put_video_codecs(config, nil), do: config

  @impl true
  def add_track(pc, kind) do
    track = MediaStreamTrack.new(kind)

    with {:ok, _sender} <- PeerConnection.add_track(pc, track), do: {:ok, track.id}
  end

  @impl true
  def create_offer(pc), do: pc |> PeerConnection.create_offer() |> to_json()

  @impl true
  def create_answer(pc), do: pc |> PeerConnection.create_answer() |> to_json()

  @impl true
  def set_local_description(pc, description),
    do: PeerConnection.set_local_description(pc, SessionDescription.from_json(description))

  @impl true
  def set_remote_description(pc, description),
    do: PeerConnection.set_remote_description(pc, SessionDescription.from_json(description))

  @impl true
  def add_ice_candidate(pc, candidate),
    do: PeerConnection.add_ice_candidate(pc, ICECandidate.from_json(candidate))

  @impl true
  def send_rtp(pc, track_id, packet), do: PeerConnection.send_rtp(pc, track_id, packet)

  @impl true
  def get_stats(pc), do: PeerConnection.get_stats(pc)

  @impl true
  def request_keyframe(pc, track_id), do: PeerConnection.send_pli(pc, track_id)

  @impl true
  def local_description(pc) do
    case PeerConnection.get_local_description(pc) do
      nil -> nil
      description -> SessionDescription.to_json(description)
    end
  end

  @impl true
  def create_data_channel(pc, label, opts) do
    opts = Keyword.take(opts, [:ordered, :max_retransmits, :max_packet_life_time, :protocol])

    with {:ok, %DataChannel{ref: ref}} <- PeerConnection.create_data_channel(pc, label, opts),
         do: {:ok, ref}
  end

  @impl true
  def send_data(pc, ref, data, type), do: PeerConnection.send_data(pc, ref, data, type)

  # stop/1, not close/1: close/1 shuts the connection down but leaves its
  # process (and its transports and DTLS state) running.
  @impl true
  def close(pc), do: PeerConnection.stop(pc)

  @impl true
  def event({:ex_webrtc, _pc, message}), do: translate(message)
  def event(_message), do: :ignore

  defp translate({:ice_candidate, candidate}),
    do: {:ok, [{:ice_candidate, ICECandidate.to_json(candidate)}]}

  defp translate({:connection_state_change, state}), do: {:ok, [{:connection_state, state}]}

  defp translate({:ice_gathering_state_change, state}),
    do: {:ok, [{:ice_gathering_state, state}]}

  defp translate({:track, %MediaStreamTrack{id: id, kind: kind}}),
    do: {:ok, [{:track, %{id: id, kind: kind}}]}

  defp translate({:rtp, track_id, rid, packet}), do: {:ok, [{:rtp, track_id, rid, packet}]}

  defp translate({:data_channel, %DataChannel{ref: ref, label: label}}),
    do: {:ok, [{:data_channel, %{ref: ref, label: label}}]}

  defp translate({:data_channel_state_change, ref, state}),
    do: {:ok, [{:data_channel_state, ref, state}]}

  defp translate({:data, ref, data}), do: {:ok, [{:data, ref, data}]}

  defp translate({:rtcp, packets}) do
    case for(
           {track_id, %PLI{}} <- packets,
           track_id != nil,
           uniq: true,
           do: {:keyframe_request, track_id}
         ) do
      [] -> :ignore
      events -> {:ok, events}
    end
  end

  defp translate(_message), do: :ignore

  defp to_json({:ok, %SessionDescription{} = description}),
    do: {:ok, SessionDescription.to_json(description)}

  defp to_json(error), do: error
end
