defmodule WebrtcSpike.VideoTestScreen do
  @moduledoc """
  A `MobWebrtc.VideoView` with id `:video_test` and nothing feeding it: a host
  (`viewer/video_push.exs`) pushes H264 access units into it over dist with
  `:mob_webrtc_video_nif.video_frame/3` and reads `video_stats/1` back.

  Reached from `WebrtcSpike.ShareScreen` by sending `:video_test` to the
  process registered as `:webrtc_share_screen`.
  """

  use Mob.Screen

  def mount(_params, _session, socket), do: {:ok, socket}

  def render(_assigns) do
    ~MOB"""
    <Column background={:background} padding={:space_lg} fill_width={true}>
      <Text text="Video test" text_size={:xl} text_color={:on_surface} />
      <Spacer size={12} />
      {MobWebrtc.video_view(id: :video_test, width: 320, height: 180)}
    </Column>
    """
  end
end
