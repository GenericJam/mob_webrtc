defmodule MobWebrtc.VideoView do
  @moduledoc """
  The native view a remote video track is shown in: a decoded H264 picture,
  scaled to fit. Place it with `MobWebrtc.video_view/1` and feed it with
  `MobWebrtc.Video`, both naming the same `:id`.

  iOS draws into an `AVSampleBufferDisplayLayer` from a VideoToolbox decoder;
  Android into a `SurfaceView` a `MediaCodec` decoder renders to. Only the
  view id and size ride the render tree; frames go to the decoder through
  `mob_webrtc_video_nif`, keyed by the same id.

  Native registration key (module name, dots → underscores):
  `"MobWebrtc_VideoView"`.
  """

  use Mob.Component

  @impl true
  def mount(props, socket) do
    {:ok,
     Mob.Socket.assign(socket,
       view_id: props |> Map.fetch!(:id) |> to_string(),
       width: props[:width] || 320,
       height: props[:height] || 240
     )}
  end

  @impl true
  def update(props, socket) do
    {:ok,
     Mob.Socket.assign(socket,
       width: props[:width] || socket.assigns.width,
       height: props[:height] || socket.assigns.height
     )}
  end

  @impl true
  def render(assigns),
    do: %{view_id: assigns.view_id, width: assigns.width, height: assigns.height}
end
