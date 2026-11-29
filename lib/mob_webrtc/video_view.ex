defmodule MobWebrtc.VideoView do
  @moduledoc """
  The native view a remote video track is shown in: a decoded H264 picture,
  scaled to the view's `:fit`. Place it with `MobWebrtc.video_view/1` and feed
  it with `MobWebrtc.Video`, both naming the same `:id`.

  `:fit` is `:contain` (the default: the whole picture, centred, black bands
  where its aspect ratio differs from the view's) or `:cover` (the picture
  fills the view, centred, and what overflows is cropped; never stretched).

  iOS draws into an `AVSampleBufferDisplayLayer` from a VideoToolbox decoder;
  Android into a `SurfaceView` a `MediaCodec` decoder renders to. Only the
  view id, size and fit ride the render tree; frames go to the decoder through
  `mob_webrtc_video_nif`, keyed by the same id.

  Native registration key (module name, dots → underscores):
  `"MobWebrtc_VideoView"`.
  """

  use Mob.Component

  @fits [:contain, :cover]

  @impl true
  def mount(props, socket) do
    {:ok,
     Mob.Socket.assign(socket,
       view_id: props |> Map.fetch!(:id) |> to_string(),
       width: props[:width] || 320,
       height: props[:height] || 240,
       fit: props |> Map.get(:fit, :contain) |> fit!()
     )}
  end

  @impl true
  def update(props, socket) do
    {:ok,
     Mob.Socket.assign(socket,
       width: props[:width] || socket.assigns.width,
       height: props[:height] || socket.assigns.height,
       fit: props |> Map.get(:fit, socket.assigns.fit) |> fit!()
     )}
  end

  @impl true
  def render(assigns) do
    %{
      view_id: assigns.view_id,
      width: assigns.width,
      height: assigns.height,
      fit: Atom.to_string(assigns.fit)
    }
  end

  @doc false
  # Also called by MobWebrtc.video_view/1, so a bad fit raises in the screen
  # that declared it rather than in the component process.
  @spec fit!(term()) :: :contain | :cover
  def fit!(fit) when fit in @fits, do: fit

  def fit!(fit) do
    raise ArgumentError,
          "MobWebrtc.VideoView :fit must be :contain or :cover, got: #{inspect(fit)}"
  end
end
