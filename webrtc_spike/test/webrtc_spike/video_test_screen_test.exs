defmodule WebrtcSpike.VideoTestScreenTest do
  use ExUnit.Case, async: true

  test "renders a MobWebrtc.VideoView with the id video_push.exs drives" do
    tree = WebrtcSpike.VideoTestScreen.render(%{})

    assert [%{type: :native_view, props: props}] =
             Enum.filter(tree.children, &(&1.type == :native_view))

    assert %{module: MobWebrtc.VideoView, id: :video_test, width: 320, height: 180} = props
  end
end
