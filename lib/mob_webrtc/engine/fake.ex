defmodule MobWebrtc.Engine.Fake do
  @moduledoc """
  A `MobWebrtc.Engine` with no network and no native code, for host tests and
  for driving a screen when there's no remote peer.

  It follows the offer/answer state machine closely enough to catch misuse:
  `create_answer/1` needs a remote offer, and a peer reports
  `{:connection_state, :connected}` once it has both a local and a remote
  description. Descriptions are recognisably fake (`"sdp" => "v=0 fake …"`).
  `send_rtp/3` sends nothing; `MobWebrtc.get_stats/1` reports how many packets
  each track sent (`:rtp_sent`) and the last 100 of them (`:recent_rtp`).

  A data channel opens (`{:data_channel_state, ref, :open}`) once the peer is
  connected. `send_data/4` sends nothing either; `:data_sent` in the stats
  holds each channel's messages as `{type, binary}`, oldest first.

  The first local description starts ICE gathering, which completes at once
  (`{:ice_gathering_state, :gathering}`, then `:complete`), and
  `local_description/1` then carries one fake host candidate.

  To play the remote side, inject events into a peer with `emit/2`; they reach
  the owner exactly as the real engine's would:

      MobWebrtc.Engine.Fake.emit(peer, {:keyframe_request, track_id})

  A channel the remote side opened, then a message on it:

      ref = make_ref()
      MobWebrtc.Engine.Fake.emit(peer, {:data_channel, %{ref: ref, label: "chat"}})
      MobWebrtc.Engine.Fake.emit(peer, {:data_channel_state, ref, :open})
      MobWebrtc.Engine.Fake.emit(peer, {:data, ref, ~s({"text":"hi"})})
  """

  @behaviour MobWebrtc.Engine

  use GenServer

  @recent 100

  @doc "Delivers `event` to `peer`'s owner as if it came from the network."
  @spec emit(MobWebrtc.peer(), MobWebrtc.event()) :: :ok
  def emit(peer, event) do
    send(peer, {:mob_webrtc_fake, [event]})
    :ok
  end

  @impl MobWebrtc.Engine
  def start_link(_opts), do: GenServer.start_link(__MODULE__, self())

  @impl MobWebrtc.Engine
  def add_track(pc, kind), do: GenServer.call(pc, {:add_track, kind})

  @impl MobWebrtc.Engine
  def create_offer(pc), do: GenServer.call(pc, {:create, "offer"})

  @impl MobWebrtc.Engine
  def create_answer(pc), do: GenServer.call(pc, {:create, "answer"})

  @impl MobWebrtc.Engine
  def set_local_description(pc, description), do: GenServer.call(pc, {:set, :local, description})

  @impl MobWebrtc.Engine
  def set_remote_description(pc, description),
    do: GenServer.call(pc, {:set, :remote, description})

  @impl MobWebrtc.Engine
  def add_ice_candidate(pc, %{"candidate" => _} = candidate),
    do: GenServer.call(pc, {:candidate, candidate})

  @impl MobWebrtc.Engine
  def send_rtp(pc, track_id, %ExRTP.Packet{} = packet),
    do: GenServer.cast(pc, {:rtp, track_id, packet})

  @impl MobWebrtc.Engine
  def get_stats(pc), do: GenServer.call(pc, :stats)

  @impl MobWebrtc.Engine
  def request_keyframe(pc, track_id), do: GenServer.cast(pc, {:pli, track_id})

  @impl MobWebrtc.Engine
  def close(pc), do: GenServer.stop(pc)

  @impl MobWebrtc.Engine
  def local_description(pc), do: GenServer.call(pc, :local_description)

  @impl MobWebrtc.Engine
  def create_data_channel(pc, label, _opts) when is_binary(label),
    do: GenServer.call(pc, {:create_data_channel, label})

  @impl MobWebrtc.Engine
  def send_data(pc, ref, data, type), do: GenServer.cast(pc, {:send_data, ref, data, type})

  @impl MobWebrtc.Engine
  def event({:mob_webrtc_fake, events}), do: {:ok, events}
  def event(_message), do: :ignore

  @impl GenServer
  def init(notify) do
    {:ok,
     %{
       notify: notify,
       tracks: [],
       local: nil,
       remote: nil,
       connected: false,
       candidates: [],
       sent: %{},
       pli: %{},
       channels: %{},
       data_sent: %{}
     }}
  end

  @impl GenServer
  def handle_call({:add_track, kind}, _from, state) do
    id = length(state.tracks) + 1
    {:reply, {:ok, id}, %{state | tracks: state.tracks ++ [{id, kind}]}}
  end

  def handle_call({:create, "answer"}, _from, %{remote: %{"type" => "offer"}} = state),
    do: {:reply, {:ok, description("answer", state)}, state}

  def handle_call({:create, "answer"}, _from, state),
    do: {:reply, {:error, :no_remote_offer}, state}

  def handle_call({:create, "offer"}, _from, state),
    do: {:reply, {:ok, description("offer", state)}, state}

  def handle_call({:set, side, %{"type" => type, "sdp" => sdp} = description}, _from, state)
      when type in ["offer", "answer"] and is_binary(sdp) do
    updated = Map.put(state, side, description)

    gathering =
      if side == :local and state.local == nil,
        do: [{:ice_gathering_state, :gathering}, {:ice_gathering_state, :complete}],
        else: []

    {connected, updated} =
      if updated.local && updated.remote do
        opened = for {ref, _label} <- updated.channels, do: {:data_channel_state, ref, :open}
        {[{:connection_state, :connected} | opened], %{updated | connected: true}}
      else
        {[], updated}
      end

    if gathering ++ connected != [],
      do: send(updated.notify, {:mob_webrtc_fake, gathering ++ connected})

    {:reply, :ok, updated}
  end

  def handle_call(:local_description, _from, %{local: nil} = state), do: {:reply, nil, state}

  def handle_call(:local_description, _from, %{local: local} = state),
    do:
      {:reply,
       %{local | "sdp" => local["sdp"] <> "\r\na=candidate:1 1 UDP 1 127.0.0.1 9 typ host"},
       state}

  def handle_call({:create_data_channel, label}, _from, state) do
    ref = make_ref()

    if state.connected,
      do: send(state.notify, {:mob_webrtc_fake, [{:data_channel_state, ref, :open}]})

    {:reply, {:ok, ref}, put_in(state.channels[ref], label)}
  end

  def handle_call({:set, _side, _description}, _from, state),
    do: {:reply, {:error, :invalid_description}, state}

  def handle_call({:candidate, candidate}, _from, state),
    do: {:reply, :ok, %{state | candidates: [candidate | state.candidates]}}

  def handle_call(:stats, _from, state) do
    {:reply,
     %{
       engine: :fake,
       rtp_sent: Map.new(state.sent, fn {track, {count, _}} -> {track, count} end),
       recent_rtp:
         Map.new(state.sent, fn {track, {_, recent}} -> {track, Enum.reverse(recent)} end),
       remote_candidates: length(state.candidates),
       keyframe_requests_sent: state.pli,
       data_sent: Map.new(state.data_sent, fn {ref, sent} -> {ref, Enum.reverse(sent)} end)
     }, state}
  end

  @impl GenServer
  def handle_cast({:rtp, track_id, packet}, state) do
    {count, recent} = Map.get(state.sent, track_id, {0, []})
    {:noreply, put_in(state.sent[track_id], {count + 1, Enum.take([packet | recent], @recent)})}
  end

  def handle_cast({:pli, track_id}, state),
    do: {:noreply, %{state | pli: Map.update(state.pli, track_id, 1, &(&1 + 1))}}

  def handle_cast({:send_data, ref, data, type}, state) do
    sent = Map.get(state.data_sent, ref, [])
    {:noreply, put_in(state.data_sent[ref], [{type, data} | sent])}
  end

  defp description(type, state) do
    media =
      Enum.map_join(state.tracks, "\r\n", fn {id, kind} ->
        "m=#{kind} 9 UDP/TLS/RTP/SAVPF 0 a=mid:#{id}"
      end)

    %{"type" => type, "sdp" => "v=0 fake #{type}\r\n" <> media}
  end
end
