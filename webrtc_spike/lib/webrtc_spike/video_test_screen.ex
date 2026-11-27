defmodule WebrtcSpike.VideoTestScreen do
  @moduledoc """
  A `MobWebrtc.VideoView` with the id `"video_test"`, for driving the native
  decoder straight over dist: `viewer/video_push.exs` navigates here
  (`Mob.Test.navigate(node, WebrtcSpike.VideoTestScreen)`) and calls
  `:mob_webrtc_video_nif.video_frame/3` with that id.
  """

  use Mob.Screen

  def mount(_params, _session, socket), do: {:ok, socket}

  def render(_assigns) do
    ~MOB"""
    <Column background={:background} padding={:space_lg} fill_width={true}>
      <Text text="Video decode test" text_size={:xl} text_color={:on_surface} />
      <Spacer size={12} />
      {MobWebrtc.video_view(id: :video_test, width: 320, height: 180)}
    </Column>
    """
  end
end
