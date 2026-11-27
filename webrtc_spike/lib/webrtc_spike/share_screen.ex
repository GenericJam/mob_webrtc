defmodule WebrtcSpike.ShareScreen do
  @moduledoc """
  One end of a `mob_webrtc` screen share: either it sends this device's screen
  (`mob_screencast`'s H264) or it receives another device's.

  Signaling arrives over dist at the process registered as
  `:webrtc_share_screen`, from a relay on the Mac:

    * `{:viewer, relay}` makes this device the sender. It sends
      `{:offer, description}` to `relay` and starts capture once connected.
      `viewer/screencast_viewer.exs` (to a browser) and
      `viewer/phone_relay.exs` (to another phone) both start it this way.
    * `{:watch, relay, offer}` makes it the receiver. It answers with
      `{:answer, description}` and shows what arrives, once a second.

  Both ends send `{:candidate, candidate}` to `relay` and take
  `{:candidate, candidate}` from it. `MobWebrtc.status/0` counts packets and
  frames either way.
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
       relay: nil,
       peer: nil,
       track: nil,
       received: nil,
       ticker: nil
     )}
  end

  def render(assigns) do
    ~MOB"""
    <Column background={:background} padding={:space_lg} fill_width={true}>
      <Text text="Screen share" text_size={:xl} text_color={:on_surface} />
      <Spacer size={12} />
      <Text text={"Role: #{assigns.role || "none yet"}"} text_color={:on_surface} />
      <Text text={"Connection: #{assigns.status}"} text_color={:primary} />
      <Text text={detail(assigns)} text_color={:on_surface} />
    </Column>
    """
  end

  defp detail(%{role: :receiving, received: nil}), do: "Received: nothing yet"

  defp detail(%{role: :receiving, received: r}),
    do: "Received: #{r.frames} frames, #{r.packets} packets, #{div(r.bytes, 1024)} KB"

  defp detail(assigns), do: "Capture: #{assigns.capture || "off"}"

  # A new relay (a browser reload, a fresh phone pairing) replaces the old peer,
  # so the old one's late events can't overwrite the new one's state.
  def handle_info({:viewer, relay}, socket) do
    close_peer(socket)

    {:ok, peer} = MobWebrtc.start_peer(video_codec: :h264)
    {:ok, track} = MobWebrtc.add_track(peer, :video)
    {:ok, offer} = MobWebrtc.create_offer(peer)
    :ok = MobWebrtc.set_local_description(peer, offer)
    send(relay, {:offer, offer})

    {:noreply,
     Socket.assign(socket,
       role: :sending,
       relay: relay,
       peer: peer,
       track: track,
       status: :negotiating
     )}
  end

  def handle_info({:watch, relay, offer}, socket) do
    close_peer(socket)

    {:ok, peer} = MobWebrtc.start_peer(video_codec: :h264)
    :ok = MobWebrtc.set_remote_description(peer, offer)
    {:ok, answer} = MobWebrtc.create_answer(peer)
    :ok = MobWebrtc.set_local_description(peer, answer)
    send(relay, {:answer, answer})
    ticker = socket.assigns.ticker || start_ticker()

    # A device that was sending stops capturing: otherwise its screen keeps
    # being recorded (Android's cast indicator stays on) with nowhere to go.
    {:noreply,
     socket
     |> stop_capture()
     |> Socket.assign(
       role: :receiving,
       relay: relay,
       peer: peer,
       track: nil,
       received: nil,
       ticker: ticker,
       status: :negotiating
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

  # Received counts come from the peer once a second; a re-render per packet
  # would cost hundreds of renders a second.
  def handle_info(:tick, %{assigns: %{peer: peer}} = socket) when is_pid(peer) do
    received =
      peer
      |> MobWebrtc.Peer.info()
      |> Map.fetch!(:tracks)
      |> Map.values()
      |> Enum.find(&(&1.direction == :receive and &1.kind == :video))

    {:noreply, Socket.assign(socket, :received, received)}
  end

  def handle_info({:mob_webrtc, peer, event}, %{assigns: %{peer: peer}} = socket),
    do: peer_event(event, socket)

  def handle_info({:mob_webrtc, _stale_peer, _event}, socket), do: {:noreply, socket}

  def handle_info({:screencast, :permission, result}, socket),
    do: {:noreply, Socket.assign(socket, :capture, result)}

  # Frames stay out of assigns: a re-render per frame would cost the app a
  # render 30 times a second and put that churn into the capture.
  def handle_info(
        {:screencast, :frame, %{bytes: access_unit, timestamp_ms: timestamp_ms}},
        %{assigns: %{role: :sending}} = socket
      ) do
    MobWebrtc.send_h264(socket.assigns.peer, socket.assigns.track, access_unit, timestamp_ms)
    {:noreply, socket}
  end

  # `viewer/video_push.exs` opens the decoder test screen this way.
  def handle_info(:video_test, socket),
    do: {:noreply, Socket.push_screen(socket, WebrtcSpike.VideoTestScreen)}

  def handle_info(_message, socket), do: {:noreply, socket}

  defp close_peer(%{assigns: %{peer: peer}}) when is_pid(peer) do
    if Process.alive?(peer), do: MobWebrtc.close(peer)
  end

  defp close_peer(_socket), do: :ok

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

  # Capture starts once per screen; a reconnecting viewer reuses it rather than
  # asking the user to consent again.
  defp peer_event(
         {:connection_state, :connected},
         %{assigns: %{role: :sending, capture: nil}} = socket
       ) do
    socket
    |> MobScreencast.start_stream(bitrate: 2_000_000, max_size: 1280)
    |> Socket.assign(status: :connected, capture: :asking)
    |> then(&{:noreply, &1})
  end

  defp peer_event({:connection_state, :connected}, %{assigns: %{role: :sending}} = socket) do
    MobScreencast.request_keyframe()
    {:noreply, Socket.assign(socket, :status, :connected)}
  end

  defp peer_event({:connection_state, state}, socket),
    do: {:noreply, Socket.assign(socket, :status, state)}

  defp peer_event({:keyframe_request, _track}, socket) do
    MobScreencast.request_keyframe()
    {:noreply, socket}
  end

  defp peer_event(_event, socket), do: {:noreply, socket}
end
