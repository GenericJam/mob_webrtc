defmodule WebrtcSpike.ShareScreen do
  @moduledoc """
  Publishes this device's screen to a browser: `mob_screencast`'s H264 goes out
  through a `mob_webrtc` peer.

  Signaling comes over dist from the viewer on the Mac
  (`viewer/screencast_viewer.exs`). It sends `{:viewer, pid}` to the process
  registered as `:webrtc_share_screen`, then relays `{:answer, description}`
  and `{:candidate, candidate}` from the browser; this screen sends
  `{:offer, description}` and `{:candidate, candidate}` back to `pid`.
  Capture starts once the peer connects. `MobWebrtc.status/0` counts what was
  sent.
  """

  use Mob.Screen

  alias Mob.Socket

  def mount(_params, _session, socket) do
    Process.register(self(), :webrtc_share_screen)

    {:ok,
     Socket.assign(socket,
       status: :waiting_for_viewer,
       capture: nil,
       viewer: nil,
       peer: nil,
       track: nil
     )}
  end

  def render(assigns) do
    ~MOB"""
    <Column background={:background} padding={:space_lg}>
      <Text text="Screen share" text_size={:xl} text_color={:on_surface} />
      <Spacer size={12} />
      <Text text={"Connection: #{assigns.status}"} text_color={:primary} />
      <Text text={"Capture: #{assigns.capture || "off"}"} text_color={:on_surface} />
    </Column>
    """
  end

  # A browser reload sends a new {:viewer, pid}: the old peer goes, so its
  # late events can't overwrite the new one's state.
  def handle_info({:viewer, viewer}, socket) do
    if socket.assigns.peer, do: MobWebrtc.close(socket.assigns.peer)

    {:ok, peer} = MobWebrtc.start_peer(video_codec: :h264)
    {:ok, track} = MobWebrtc.add_track(peer, :video)
    {:ok, offer} = MobWebrtc.create_offer(peer)
    :ok = MobWebrtc.set_local_description(peer, offer)
    send(viewer, {:offer, offer})

    {:noreply,
     Socket.assign(socket, viewer: viewer, peer: peer, track: track, status: :negotiating)}
  end

  def handle_info({:answer, answer}, socket) do
    :ok = MobWebrtc.set_remote_description(socket.assigns.peer, answer)
    {:noreply, socket}
  end

  def handle_info({:candidate, candidate}, socket) do
    :ok = MobWebrtc.add_ice_candidate(socket.assigns.peer, candidate)
    {:noreply, socket}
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
        socket
      ) do
    MobWebrtc.send_h264(socket.assigns.peer, socket.assigns.track, access_unit, timestamp_ms)
    {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp peer_event({:ice_candidate, candidate}, socket) do
    send(socket.assigns.viewer, {:candidate, candidate})
    {:noreply, socket}
  end

  # Capture starts once per screen; a reconnecting viewer reuses it rather than
  # asking the user to consent again.
  defp peer_event({:connection_state, :connected}, %{assigns: %{capture: nil}} = socket) do
    socket
    |> MobScreencast.start_stream(bitrate: 2_000_000, max_size: 1280)
    |> Socket.assign(status: :connected, capture: :asking)
    |> then(&{:noreply, &1})
  end

  defp peer_event({:connection_state, :connected}, socket) do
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
