defmodule WebrtcSpike.ShareScreen do
  @moduledoc """
  One end of a `mob_webrtc` call: either it sends this device's screen
  (`mob_screencast`'s H264) and audio (`MobWebrtc.Audio`: the microphone or a
  test tone), or it receives another device's, showing the video in a
  `MobWebrtc.VideoView` and playing the audio.

  Signaling arrives over dist at the process registered as
  `:webrtc_share_screen`, from a relay on the Mac:

    * `{:viewer, relay}` or `{:viewer, relay, opts}` makes this device the
      sender (`opts[:source]`: `:mic` or `{:tone, hz}`, default
      `{:tone, 440}`). It sends `{:offer, description}` to `relay` and starts
      capture once connected. `viewer/screencast_viewer.exs` (to a browser)
      and `viewer/phone_relay.exs` (to another phone) start it this way.
    * `{:watch, relay, offer}` makes it the receiver. It answers with
      `{:answer, description}`, feeds the remote video track to the view and
      the remote audio track to the speaker, and shows what each decoder
      reports once a second.

  Both ends send `{:candidate, candidate}` to `relay` and take
  `{:candidate, candidate}` from it.
  """

  use Mob.Screen

  alias Mob.Socket

  def mount(_params, _session, socket) do
    Process.register(self(), :webrtc_share_screen)

    {:ok,
     Socket.assign(socket,
       role: nil,
       status: :waiting_for_peer,
       capture: nil,
       source: nil,
       mic: nil,
       audio_error: nil,
       relay: nil,
       peer: nil,
       video_track: nil,
       audio_track: nil,
       video: nil,
       audio: nil,
       received: %{},
       ticker: nil,
       play: true,
       mic_preset: :voice
     )}
  end

  def render(assigns) do
    ~MOB"""
    <Column background={:background} padding={:space_md} fill_width={true}>
      <Text text="Screen share" text_size={:xl} text_color={:on_surface} />
      <Text text={"Role: #{assigns.role || "none yet"}"} text_color={:on_surface} />
      <Text text={"Connection: #{assigns.status}"} text_color={:primary} />
      {details(assigns)}
    </Column>
    """
  end

  defp details(%{role: :receiving} = assigns) do
    ~MOB"""
    <Column fill_width={true}>
      <Text text={video_line(assigns.received[:video])} text_color={:on_surface} />
      <Text text={audio_line(assigns.received[:audio])} text_color={:on_surface} />
      {MobWebrtc.video_view(id: :remote, width: 300, height: 540)}
    </Column>
    """
  end

  defp details(assigns) do
    ~MOB"""
    <Column fill_width={true}>
      <Text text={"Capture: #{assigns.capture || "off"}"} text_color={:on_surface} />
      <Text text={"Audio: #{source_label(assigns)}"} text_color={:on_surface} />
    </Column>
    """
  end

  defp video_line(%{frames_decoded: n, width: w, height: h}),
    do: "Video: #{n} frames decoded, #{w}x#{h}"

  defp video_line(_), do: "Video: waiting"

  defp audio_line(%{decoded_packets: n, rx_freq_hz: hz, played_frames: played}),
    do: "Audio: #{n} packets, #{round(hz)} Hz, #{div(played, 48)} ms played"

  defp audio_line(_), do: "Audio: waiting"

  defp source_label(%{audio_error: reason}) when reason != nil,
    do: "failed to start (#{inspect(reason)})"

  defp source_label(%{source: {:tone, hz}}), do: "tone #{hz} Hz"
  defp source_label(%{source: :mic, mic: mic}), do: "microphone (permission: #{mic})"
  defp source_label(_assigns), do: "off"

  # A new relay (a browser reload, a fresh phone pairing) replaces the old
  # call, so the old peer's late events can't overwrite the new one's state.
  def handle_info({:viewer, relay}, socket), do: handle_info({:viewer, relay, []}, socket)

  def handle_info({:viewer, relay, opts}, socket) do
    socket = end_call(socket)
    {:ok, peer} = MobWebrtc.start_peer(video_codec: :h264)
    {:ok, video_track} = MobWebrtc.add_track(peer, :video)
    {:ok, audio_track} = MobWebrtc.add_track(peer, :audio)
    {:ok, offer} = MobWebrtc.create_offer(peer)
    :ok = MobWebrtc.set_local_description(peer, offer)
    send(relay, {:offer, offer})
    source = Keyword.get(opts, :source, {:tone, 440})

    # The microphone needs the permission before mob_audio_io opens its
    # input; a tone doesn't.
    socket =
      if source == :mic and socket.assigns.mic != :granted,
        do: socket |> Mob.Permissions.request(:microphone) |> Socket.assign(:mic, :asking),
        else: socket

    {:noreply,
     Socket.assign(socket,
       role: :sending,
       relay: relay,
       peer: peer,
       video_track: video_track,
       audio_track: audio_track,
       source: source,
       mic_preset: Keyword.get(opts, :mic_preset, :voice),
       audio_error: nil,
       status: :negotiating
     )}
  end

  def handle_info({:watch, relay, offer}, socket),
    do: handle_info({:watch, relay, offer, []}, socket)

  # `play: false` takes the remote audio without playing it, so a latency
  # test can time the sender's capture with no speaker for its mic to hear.
  def handle_info({:watch, relay, offer, opts}, socket) do
    socket = socket |> end_call() |> stop_capture()
    {:ok, peer} = MobWebrtc.start_peer(video_codec: :h264)
    :ok = MobWebrtc.set_remote_description(peer, offer)
    {:ok, answer} = MobWebrtc.create_answer(peer)
    :ok = MobWebrtc.set_local_description(peer, answer)
    send(relay, {:answer, answer})

    {:noreply,
     Socket.assign(socket,
       role: :receiving,
       relay: relay,
       peer: peer,
       received: %{},
       ticker: socket.assigns.ticker || start_ticker(),
       status: :negotiating,
       play: Keyword.get(opts, :play, true)
     )}
  end

  def handle_info({:answer, answer}, socket) do
    :ok = MobWebrtc.set_remote_description(socket.assigns.peer, answer)
    {:noreply, socket}
  end

  def handle_info({:candidate, candidate}, socket) do
    :ok = MobWebrtc.add_ice_candidate(socket.assigns.peer, candidate)
    {:noreply, socket}
  end

  # What the decoders report, once a second; a re-render per packet would
  # cost hundreds of renders a second.
  def handle_info(:tick, %{assigns: %{role: :receiving}} = socket) do
    received = %{
      video: socket.assigns.video && MobWebrtc.Video.stats(socket.assigns.video),
      audio: socket.assigns.audio && MobWebrtc.Audio.stats(socket.assigns.audio)
    }

    {:noreply, Socket.assign(socket, :received, received)}
  end

  def handle_info({:mob_webrtc, peer, event}, %{assigns: %{peer: peer}} = socket),
    do: peer_event(event, socket)

  def handle_info({:mob_webrtc, _stale_peer, _event}, socket), do: {:noreply, socket}

  def handle_info({:permission, :microphone, result}, socket),
    do: {:noreply, socket |> Socket.assign(:mic, result) |> start_audio()}

  def handle_info({:screencast, :permission, result}, socket),
    do: {:noreply, Socket.assign(socket, :capture, result)}

  # Frames stay out of assigns: a re-render per frame would cost the app a
  # render 30 times a second and put that churn into the capture.
  def handle_info(
        {:screencast, :frame, %{bytes: access_unit, timestamp_ms: timestamp_ms}},
        %{assigns: %{role: :sending}} = socket
      ) do
    MobWebrtc.send_h264(
      socket.assigns.peer,
      socket.assigns.video_track,
      access_unit,
      timestamp_ms
    )

    {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp end_call(socket) do
    for pid <- [socket.assigns.audio, socket.assigns.video, socket.assigns.peer],
        is_pid(pid) and Process.alive?(pid),
        do: GenServer.stop(pid)

    Socket.assign(socket, peer: nil, audio: nil, video: nil)
  end

  defp stop_capture(%{assigns: %{capture: nil}} = socket), do: socket

  defp stop_capture(socket),
    do: socket |> MobScreencast.stop_stream() |> Socket.assign(:capture, nil)

  defp start_ticker do
    {:ok, ticker} = :timer.send_interval(1_000, :tick)
    ticker
  end

  defp peer_event({:ice_candidate, candidate}, socket) do
    send(socket.assigns.relay, {:candidate, candidate})
    {:noreply, socket}
  end

  # The receiver learns the remote tracks here and gives each its sink.
  defp peer_event({:track, %{id: id, kind: :video}}, %{assigns: %{role: :receiving}} = socket) do
    {:ok, video} = MobWebrtc.Video.start_link(peer: socket.assigns.peer, track: id, view: :remote)
    {:noreply, Socket.assign(socket, :video, video)}
  end

  defp peer_event(
         {:track, %{kind: :audio}},
         %{assigns: %{role: :receiving, play: false}} = socket
       ),
       do: {:noreply, socket}

  defp peer_event({:track, %{id: id, kind: :audio}}, %{assigns: %{role: :receiving}} = socket) do
    {:ok, audio} = MobWebrtc.Audio.start_link(peer: socket.assigns.peer, receive_track: id)
    {:noreply, Socket.assign(socket, :audio, audio)}
  end

  # The sender starts capture and audio once connected. Capture starts once per
  # screen; a reconnecting viewer reuses it rather than asking for consent again.
  defp peer_event(
         {:connection_state, :connected},
         %{assigns: %{role: :sending, audio: nil}} = socket
       ) do
    socket = socket |> Socket.assign(:status, :connected) |> start_audio()

    if socket.assigns.capture do
      MobScreencast.request_keyframe()
      {:noreply, socket}
    else
      socket
      |> MobScreencast.start_stream(bitrate: 2_000_000, max_size: 1280)
      |> Socket.assign(:capture, :asking)
      |> then(&{:noreply, &1})
    end
  end

  defp peer_event({:connection_state, state}, socket),
    do: {:noreply, Socket.assign(socket, :status, state)}

  defp peer_event({:keyframe_request, _track}, socket) do
    MobScreencast.request_keyframe()
    {:noreply, socket}
  end

  defp peer_event(_event, socket), do: {:noreply, socket}

  # `source: :none` sends no audio of its own: a latency test injects Opus
  # packets on the audio track instead.
  defp start_audio(%{assigns: %{source: :none}} = socket), do: socket

  # Sending audio starts once connected and, for the microphone, once the
  # permission is granted, whichever comes last.
  defp start_audio(%{assigns: %{source: :mic, mic: mic}} = socket) when mic != :granted,
    do: socket

  defp start_audio(%{assigns: %{role: :sending, status: :connected, audio: nil}} = socket) do
    case MobWebrtc.Audio.start_link(
           peer: socket.assigns.peer,
           send_track: socket.assigns.audio_track,
           source: socket.assigns.source,
           mic_preset: socket.assigns.mic_preset
         ) do
      {:ok, audio} -> Socket.assign(socket, audio: audio, audio_error: nil)
      {:error, reason} -> Socket.assign(socket, :audio_error, reason)
    end
  end

  defp start_audio(socket), do: socket
end
