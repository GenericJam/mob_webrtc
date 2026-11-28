defmodule MobWebrtc.Audio do
  @moduledoc """
  Opus audio between the device's audio stream and a peer's RTP.

      # Send a 440 Hz tone and play what the other side sends:
      {:ok, track} = MobWebrtc.add_track(peer, :audio)
      {:ok, audio} =
        MobWebrtc.Audio.start_link(peer: peer, send_track: track,
                                   receive_track: remote_track, source: {:tone, 440})

  Options:

    * `:peer` (required).
    * `:send_track`: a local audio track to send on. Sending also needs a
      `:source`.
    * `:source`: `:mic` (the microphone, through a duplex stream with echo
      cancellation; needs the microphone permission) or `{:tone, hz}` (a sine
      instead of the microphone, so the receiver can prove what it heard).
      Omitted: nothing is sent.
    * `:muted`: start muted (default `false`; see `set_muted/2`).
    * `:receive_track`: a remote audio track to play. It is routed to this
      process (`MobWebrtc.route/3`). Any other audio track routed here plays
      too, e.g. another peer's in a loopback.
    * `:bitrate`: Opus bits per second (default 32 000).
    * `:mic_preset`: the input preset for `source: :mic` (`MobAudioIo.open/3`'s
      `:preset`; default `:voice`, which brings echo cancellation and noise
      suppression). `:performance` or `:unprocessed` capture with less delay
      and no echo cancellation, so a speaker near the microphone feeds back.

  The audio never passes through the BEAM as PCM: `mob_webrtc_audio_nif` is a
  `mob_audio_io` processor (`"mob_webrtc_audio"`). With `source: :mic` this
  process opens a `:duplex` stream (`preset: :voice` unless `:mic_preset`
  says otherwise); otherwise an `:output`
  stream, which needs no permission (a tone is paced by the output's clock).
  The NIF hands back one Opus packet per 20 ms, which goes out as RTP (48 kHz
  timestamps, sequence numbers of its own); each received RTP payload is
  decoded into the stream's playout buffer.

  The NIF's state is one per device (one encoder, one playout buffer), so
  this process is too: it registers as `MobWebrtc.Audio`, and a second
  `start_link/1` answers `{:error, {:already_started, pid}}`.

  `start_link/1` answers `{:error, :nif_not_loaded}` off the device and
  `{:error, reason}` when the stream doesn't open (`MobAudioIo.open/3`'s
  reasons, e.g. `:permission`); a caller doesn't exit with it.

  `stats/1` is the NIF's readback (`mob_webrtc_audio_nif:audio_stats/0`:
  packets encoded and decoded, frames played, underruns, the playout
  buffer's depth (`playout_ms`, `playout_min_ms` over the last second, held
  near `playout_target_ms`, which follows the arrival jitter (`jitter_ms`)
  over the last 30 s; `drained_frames` were dropped to get it there),
  and the level and dominant frequency of the last second received) plus the
  stream's `MobAudioIo.status/1` and this process's RTP counters. The NIF's
  counters start from zero when this process opens.
  """

  use GenServer

  import Bitwise

  require Logger

  @processor "mob_webrtc_audio"

  # One 20 ms CELT frame (TOC 0xF8: fullband, mono, one frame) that decodes
  # to silence.
  @opus_silence <<0xF8, 0xFF, 0xFE>>

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    with {:ok, audio} <- GenServer.start_link(__MODULE__, opts, name: __MODULE__) do
      case GenServer.call(audio, :open) do
        :ok ->
          {:ok, audio}

        {:error, _} = error ->
          GenServer.stop(audio)
          error
      end
    end
  end

  @doc "The NIF's counters merged with the stream's state and the RTP counters."
  @spec stats(pid()) :: map() | {:error, term()}
  def stats(audio), do: GenServer.call(audio, :stats)

  @doc """
  Mutes or unmutes what this process sends. Muted, every 20 ms packet still
  goes out, as an Opus frame of silence, with the same sequence numbers and
  timestamps it would have had: the receiver's playout sees no gap or jump,
  and the source (the microphone, or a tone) stays open, so unmuting is
  instant. Receiving is unaffected.
  """
  @spec set_muted(pid(), boolean()) :: :ok
  def set_muted(audio, muted) when is_boolean(muted),
    do: GenServer.call(audio, {:set_muted, muted})

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    source = Keyword.get(opts, :source)
    send_track = Keyword.get(opts, :send_track)

    {:ok,
     %{
       peer: Keyword.fetch!(opts, :peer),
       send_track: send_track,
       receive_track: Keyword.get(opts, :receive_track),
       source: if(send_track, do: source),
       bitrate: Keyword.get(opts, :bitrate),
       mic_preset: Keyword.get(opts, :mic_preset, :voice),
       # The NIF module; host tests pass a stand-in.
       native: Keyword.get(opts, :native, :mob_webrtc_audio_nif),
       stream: nil,
       stream_event: nil,
       sequence_number: :rand.uniform(0x10000) - 1,
       timestamp: :rand.uniform(0x100000000) - 1,
       rtp_sent: 0,
       rtp_received: 0,
       play_errors: 0,
       muted: Keyword.get(opts, :muted, false)
     }}
  end

  @impl true
  def handle_call(:open, _from, state) do
    with :ok <- native_loaded(state),
         :ok <- nif(state, :audio_reset, []),
         :ok <- start_sending(state),
         {:ok, stream} <- open_stream(state) do
      if state.receive_track, do: :ok = MobWebrtc.route(state.peer, state.receive_track, self())
      Process.monitor(state.peer)
      {:reply, :ok, %{state | stream: stream}}
    else
      {:error, reason} = error ->
        if state.source, do: nif(state, :audio_stop, [])
        Logger.warning("[mob_webrtc] audio can't start: #{inspect(reason)}")
        {:reply, error, state}
    end
  end

  def handle_call(:stats, _from, state) do
    reply =
      case nif(state, :audio_stats, []) do
        %{} = native ->
          Map.merge(native, %{
            stream: MobAudioIo.status(state.stream),
            stream_event: state.stream_event,
            rtp_sent: state.rtp_sent,
            muted: state.muted,
            rtp_received: state.rtp_received,
            play_errors: state.play_errors
          })

        error ->
          error
      end

    {:reply, reply, state}
  end

  def handle_call({:set_muted, muted}, _from, state), do: {:reply, :ok, %{state | muted: muted}}

  @impl true
  def handle_info({:mob_webrtc_audio, :opus, packet, samples}, state) do
    rtp =
      ExRTP.Packet.new(if(state.muted, do: @opus_silence, else: packet),
        sequence_number: state.sequence_number,
        timestamp: state.timestamp
      )

    :ok = MobWebrtc.send_rtp(state.peer, state.send_track, rtp)

    {:noreply,
     %{
       state
       | sequence_number: state.sequence_number + 1 &&& 0xFFFF,
         timestamp: state.timestamp + samples &&& 0xFFFFFFFF,
         rtp_sent: state.rtp_sent + 1
     }}
  end

  def handle_info({:mob_webrtc, _peer, {:rtp, _track, _rid, packet}}, state) do
    state = %{state | rtp_received: state.rtp_received + 1}

    case nif(state, :audio_play, [packet.payload, packet.timestamp]) do
      :ok -> {:noreply, state}
      {:error, _} -> {:noreply, %{state | play_errors: state.play_errors + 1}}
    end
  end

  def handle_info({:mob_audio_io, kind, stream, payload}, %{stream: stream} = state)
      when kind != :post,
      do: {:noreply, %{state | stream_event: {kind, payload}}}

  def handle_info({:DOWN, _ref, :process, peer, _reason}, %{peer: peer} = state),
    do: {:stop, :normal, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.source, do: nif(state, :audio_stop, [])
    if state.stream, do: MobAudioIo.close(state.stream)
    :ok
  end

  # A receive-only stream calls nothing native before it opens: ask first, so
  # the host answers :nif_not_loaded rather than mob_audio_io's :unsupported.
  defp native_loaded(state) do
    case nif(state, :audio_stats, []) do
      %{} -> :ok
      error -> error
    end
  end

  defp start_sending(%{source: nil}), do: :ok

  defp start_sending(state) do
    opts =
      if state.bitrate,
        do: %{source: state.source, bitrate: state.bitrate},
        else: %{source: state.source}

    nif(state, :audio_start, [self(), opts])
  end

  defp open_stream(state) do
    {direction, opts} =
      if state.source == :mic,
        do: {:duplex, [preset: state.mic_preset, input_channels: 1]},
        else: {:output, []}

    MobAudioIo.open(
      self(),
      direction,
      [processor: @processor, module: state.native, channels: 1] ++ opts
    )
  end

  # Off the device (mix test, a host BEAM) the NIF isn't loaded.
  defp nif(state, fun, args) do
    apply(state.native, fun, args)
  rescue
    e in ErlangError ->
      if e.original == :nif_not_loaded,
        do: {:error, :nif_not_loaded},
        else: reraise(e, __STACKTRACE__)
  end
end
