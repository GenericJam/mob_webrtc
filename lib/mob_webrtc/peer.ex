defmodule MobWebrtc.Peer do
  @moduledoc """
  One peer connection: owns the engine's connection, forwards its events to
  the owner as `{:mob_webrtc, peer, event}`, and keeps the counters
  `MobWebrtc.status/0` reports.

  The peer closes when its owner exits, and exits when the engine's connection
  does. Started by `MobWebrtc.start_peer/1` under `MobWebrtc.PeerSupervisor`;
  call it through `MobWebrtc`.
  """

  use GenServer, restart: :temporary

  import Bitwise

  require Logger

  @doc false
  def start_link({engine, owner, engine_opts}),
    do: GenServer.start_link(__MODULE__, {engine, owner, engine_opts})

  @doc "This peer's state as a plain map (see `MobWebrtc.status/0`)."
  @spec info(pid()) :: map()
  def info(peer), do: GenServer.call(peer, :info, 1_000)

  @impl true
  def init({engine, owner, engine_opts}) do
    Process.flag(:trap_exit, true)

    case engine.start_link(engine_opts) do
      {:ok, pc} ->
        {:ok,
         %{
           engine: engine,
           pc: pc,
           owner: owner,
           owner_ref: Process.monitor(owner),
           started_at: System.monotonic_time(:millisecond),
           connection_state: :new,
           ice_gathering_state: :new,
           tracks: %{},
           sinks: %{},
           sequence: %{},
           local_candidates: 0,
           keyframe_requests: 0,
           channels: %{}
         }}

      {:error, reason} ->
        Logger.error("[mob_webrtc] peer can't start #{inspect(engine)}: #{inspect(reason)}")
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:info, _from, state), do: {:reply, info_map(state), state}

  def handle_call({:add_track, kind}, _from, state) do
    case state.engine.add_track(state.pc, kind) do
      {:ok, id} -> {:reply, {:ok, id}, put_track(state, id, kind, :send)}
      error -> {:reply, error, state}
    end
  end

  def handle_call({:engine, fun, args}, _from, state),
    do: {:reply, apply(state.engine, fun, [state.pc | args]), state}

  def handle_call({:route, track_id, sink}, _from, state) do
    Process.monitor(sink)
    {:reply, :ok, put_in(state.sinks[track_id], sink)}
  end

  def handle_call({:create_data_channel, label, opts}, _from, state) do
    case state.engine.create_data_channel(state.pc, label, opts) do
      {:ok, ref} -> {:reply, {:ok, ref}, put_channel(state, ref, label)}
      error -> {:reply, error, state}
    end
  end

  # sctp-proto's largest message; ex_webrtc asserts the send succeeded, so a
  # larger one would crash the connection after this call had answered :ok.
  @max_message 65_536

  # Checked here, not left to the engine: ex_webrtc drops a message for an
  # unknown or unopened channel, or on a failed or closed connection, with
  # only a log line. Best effort: a send racing the remote side's close can
  # still be dropped that way.
  def handle_call({:send_data, _ref, data, _type}, _from, state)
      when byte_size(data) > @max_message,
      do: {:reply, {:error, :too_large}, state}

  def handle_call({:send_data, ref, _data, _type}, _from, state)
      when state.connection_state in [:failed, :closed] and is_map_key(state.channels, ref),
      do: {:reply, {:error, :not_open}, state}

  def handle_call({:send_data, ref, data, type}, _from, state) do
    case state.channels do
      %{^ref => %{state: :open} = channel} ->
        :ok = state.engine.send_data(state.pc, ref, data, type)

        {:reply, :ok,
         put_in(state.channels[ref], %{
           channel
           | sent: channel.sent + 1,
             sent_bytes: channel.sent_bytes + byte_size(data)
         })}

      %{^ref => _channel} ->
        {:reply, {:error, :not_open}, state}

      _ ->
        {:reply, {:error, :unknown_channel}, state}
    end
  end

  @impl true
  def handle_cast({:send_rtp, track_id, %ExRTP.Packet{} = packet}, state) do
    :ok = state.engine.send_rtp(state.pc, track_id, packet)
    {:noreply, count(state, track_id, packet)}
  end

  # 90 kHz RTP clock; sequence numbers start at random per track (RFC 3550).
  def handle_cast({:send_h264, track_id, access_unit, timestamp_ms}, state) do
    timestamp = timestamp_ms * 90 &&& 0xFFFFFFFF
    payloads = MobWebrtc.H264.payloads(access_unit)
    last = length(payloads) - 1
    first_seq = Map.get_lazy(state.sequence, track_id, fn -> :rand.uniform(0xFFFF) end)

    sent =
      payloads
      |> Enum.with_index()
      |> Enum.reduce(state, fn {payload, i}, acc ->
        packet =
          ExRTP.Packet.new(payload,
            sequence_number: first_seq + i &&& 0xFFFF,
            timestamp: timestamp,
            marker: i == last
          )

        :ok = acc.engine.send_rtp(acc.pc, track_id, packet)
        count(acc, track_id, packet)
      end)

    {:noreply, put_in(sent.sequence[track_id], first_seq + length(payloads) &&& 0xFFFF)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _owner, _reason}, %{owner_ref: ref} = state),
    do: {:stop, :normal, state}

  def handle_info({:DOWN, _ref, :process, sink, _reason}, state) do
    {:noreply, %{state | sinks: Map.reject(state.sinks, fn {_track, pid} -> pid == sink end)}}
  end

  def handle_info({:EXIT, pc, reason}, %{pc: pc} = state) do
    Logger.warning("[mob_webrtc] peer connection exited: #{inspect(reason)}")
    {:stop, reason, %{state | pc: nil}}
  end

  def handle_info(message, state) do
    case state.engine.event(message) do
      {:ok, events} -> {:noreply, Enum.reduce(events, state, &deliver/2)}
      :ignore -> {:noreply, state}
    end
  end

  @impl true
  def terminate(_reason, %{pc: pc, engine: engine}) when is_pid(pc) do
    if Process.alive?(pc), do: engine.close(pc)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  # A track's RTP goes to its sink (MobWebrtc.route/3) when it has one, so
  # media doesn't pass through the owner; every other event goes to the owner.
  defp deliver({:rtp, track_id, _rid, _packet} = event, %{sinks: sinks} = state)
       when is_map_key(sinks, track_id) do
    send(Map.fetch!(sinks, track_id), {:mob_webrtc, self(), event})
    record(event, state)
  end

  defp deliver({:data_channel, %{ref: ref, label: label}} = event, state) do
    send(state.owner, {:mob_webrtc, self(), event})
    put_channel(state, ref, label)
  end

  defp deliver(event, state) do
    send(state.owner, {:mob_webrtc, self(), event})
    record(event, state)
  end

  defp record({:connection_state, same}, %{connection_state: same} = state), do: state

  defp record({:connection_state, connection_state}, state) do
    Logger.info(
      "[mob_webrtc] peer #{inspect(self())} #{state.connection_state} -> #{connection_state}"
    )

    %{state | connection_state: connection_state}
  end

  defp record({:ice_gathering_state, gathering}, state),
    do: %{state | ice_gathering_state: gathering}

  defp record({:ice_candidate, _}, state),
    do: %{state | local_candidates: state.local_candidates + 1}

  defp record({:track, %{id: id, kind: kind}}, state), do: put_track(state, id, kind, :receive)
  defp record({:rtp, track_id, _rid, packet}, state), do: count(state, track_id, packet)

  defp record({:keyframe_request, _}, state),
    do: %{state | keyframe_requests: state.keyframe_requests + 1}

  # A closed channel is forgotten: its ref can't send again.
  defp record({:data_channel_state, ref, :closed}, state),
    do: %{state | channels: Map.delete(state.channels, ref)}

  defp record({:data_channel_state, ref, channel_state}, %{channels: channels} = state)
       when is_map_key(channels, ref),
       do: put_in(state.channels[ref].state, channel_state)

  defp record({:data, ref, data}, %{channels: channels} = state)
       when is_map_key(channels, ref) do
    channel = channels[ref]

    put_in(state.channels[ref], %{
      channel
      | received: channel.received + 1,
        received_bytes: channel.received_bytes + byte_size(data)
    })
  end

  defp record(_event, state), do: state

  defp put_track(state, id, kind, direction),
    do:
      put_in(state.tracks[id], %{
        kind: kind,
        direction: direction,
        packets: 0,
        bytes: 0,
        frames: 0
      })

  defp put_channel(state, ref, label),
    do:
      put_in(state.channels[ref], %{
        label: label,
        state: :connecting,
        sent: 0,
        sent_bytes: 0,
        received: 0,
        received_bytes: 0
      })

  # A video frame ends on the packet with the marker bit (RFC 3550, 6184), so
  # `frames` counts whole frames sent or received on video tracks.
  defp count(state, track_id, packet) do
    case state.tracks do
      %{^track_id => track} ->
        put_in(state.tracks[track_id], %{
          track
          | packets: track.packets + 1,
            bytes: track.bytes + byte_size(packet.payload),
            frames: track.frames + if(packet.marker, do: 1, else: 0)
        })

      _ ->
        state
    end
  end

  defp info_map(state) do
    %{
      peer: self(),
      owner: state.owner,
      engine: state.engine,
      connection_state: state.connection_state,
      ice_gathering_state: state.ice_gathering_state,
      age_ms: System.monotonic_time(:millisecond) - state.started_at,
      tracks: state.tracks,
      local_candidates: state.local_candidates,
      keyframe_requests: state.keyframe_requests,
      data_channels: state.channels
    }
  end
end
