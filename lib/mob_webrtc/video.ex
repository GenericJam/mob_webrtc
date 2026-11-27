defmodule MobWebrtc.Video do
  @moduledoc """
  Shows a remote H264 track in a `MobWebrtc.VideoView`.

      {:ok, _} = MobWebrtc.Video.start_link(peer: peer, track: track_id, view: :remote)

      # in render/1
      MobWebrtc.video_view(id: :remote, width: 320, height: 568)

  It takes the track's RTP from the peer (`MobWebrtc.route/3`), rebuilds
  Annex-B access units (`ex_webrtc`'s H264 depayloader, a frame per marker
  bit) and hands each to the view's native decoder. When the decoder needs a
  keyframe (it joined mid-stream, or a frame failed) it asks the sender for one
  over RTCP, at most once a second.

  `stats/1` is the decoder's own readback: frames in, decoded and dropped, the
  decoded size, decode errors.
  """

  use GenServer

  alias ExWebRTC.RTP.Depayloader
  alias ExWebRTC.RTPCodecParameters

  @keyframe_interval_ms 1_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "The native decoder's counters for the view (`mob_webrtc_video_nif:video_stats/1`)."
  @spec stats(pid()) :: map() | {:error, term()}
  def stats(video), do: GenServer.call(video, :stats)

  @impl true
  def init(opts) do
    peer = Keyword.fetch!(opts, :peer)
    track = Keyword.fetch!(opts, :track)
    view_id = opts |> Keyword.fetch!(:view) |> to_string()
    :ok = MobWebrtc.route(peer, track, self())
    Process.monitor(peer)

    {:ok, depayloader} =
      Depayloader.new(%RTPCodecParameters{
        payload_type: 96,
        mime_type: "video/H264",
        clock_rate: 90_000
      })

    {:ok,
     %{
       peer: peer,
       track: track,
       view_id: view_id,
       depayloader: depayloader,
       nals: [],
       last_keyframe_request: nil
     }}
  end

  @impl true
  def handle_call(:stats, _from, state), do: {:reply, native_stats(state.view_id), state}

  @impl true
  def handle_info({:mob_webrtc, peer, {:rtp, _track, _rid, packet}}, %{peer: peer} = state) do
    {nal, depayloader} = Depayloader.depayload(state.depayloader, packet)
    nals = if nal, do: [nal | state.nals], else: state.nals
    state = %{state | depayloader: depayloader, nals: nals}

    if packet.marker, do: {:noreply, frame(state, packet.timestamp)}, else: {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, peer, _reason}, %{peer: peer} = state),
    do: {:stop, :normal, state}

  def handle_info(_message, state), do: {:noreply, state}

  defp frame(%{nals: []} = state, _timestamp), do: state

  defp frame(state, timestamp) do
    access_unit = state.nals |> Enum.reverse() |> IO.iodata_to_binary()
    # 90 kHz RTP clock to microseconds; the decoder only needs it monotonic.
    pts_us = div(timestamp * 1_000, 90)
    _ = nif(:video_frame, [state.view_id, access_unit, pts_us])
    maybe_request_keyframe(%{state | nals: []})
  end

  defp maybe_request_keyframe(state) do
    now = System.monotonic_time(:millisecond)

    with %{needs_keyframe: true} <- native_stats(state.view_id),
         true <-
           is_nil(state.last_keyframe_request) or
             now - state.last_keyframe_request >= @keyframe_interval_ms do
      MobWebrtc.request_keyframe(state.peer, state.track)
      %{state | last_keyframe_request: now}
    else
      _ -> state
    end
  end

  defp native_stats(view_id), do: nif(:video_stats, [view_id])

  # Off the device (mix test, a host BEAM) the NIF isn't loaded.
  defp nif(fun, args) do
    apply(:mob_webrtc_video_nif, fun, args)
  rescue
    e in ErlangError ->
      if e.original == :nif_not_loaded,
        do: {:error, :nif_not_loaded},
        else: reraise(e, __STACKTRACE__)
  end
end
