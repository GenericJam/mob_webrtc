defmodule MobWebrtc.VideoViewTest do
  use ExUnit.Case, async: true

  alias MobWebrtc.VideoView

  defp mount(props) do
    {:ok, socket} = VideoView.mount(props, Mob.Socket.new(VideoView))
    socket
  end

  defp update(socket, props) do
    {:ok, socket} = VideoView.update(props, socket)
    socket
  end

  defp render(socket), do: VideoView.render(socket.assigns)

  describe "fit" do
    test "defaults to contain" do
      assert %{view_id: "remote", width: 320, height: 240, fit: "contain"} =
               render(mount(%{id: :remote}))
    end

    test "cover rides the render tree" do
      assert %{fit: "cover", width: 400, height: 800} =
               render(mount(%{id: :remote, fit: :cover, width: 400, height: 800}))
    end

    test "an update changes it, and an update without it keeps it" do
      socket = mount(%{id: :remote})
      socket = update(socket, %{id: :remote, fit: :cover})
      assert %{fit: "cover"} = render(socket)

      socket = update(socket, %{id: :remote, width: 200})
      assert %{fit: "cover", width: 200} = render(socket)

      assert %{fit: "contain"} = render(update(socket, %{id: :remote, fit: :contain}))
    end

    test "any other value raises, false and nil included, on mount and update" do
      assert_raise ArgumentError, ~r/:fit must be :contain or :cover, got: :fill/, fn ->
        mount(%{id: :remote, fit: :fill})
      end

      for bad <- [false, nil, "cover"] do
        assert_raise ArgumentError, ~r/got: #{Regex.escape(inspect(bad))}$/, fn ->
          mount(%{id: :remote, fit: bad})
        end

        assert_raise ArgumentError, ~r/got: #{Regex.escape(inspect(bad))}$/, fn ->
          update(mount(%{id: :remote, fit: :cover}), %{id: :remote, fit: bad})
        end
      end
    end
  end

  describe "MobWebrtc.video_view/1" do
    test "passes fit to the native view" do
      assert %{type: :native_view, props: %{module: VideoView, id: :remote, fit: :cover}} =
               MobWebrtc.video_view(id: :remote, fit: :cover)
    end

    test "rejects an unknown fit where it is declared, false and nil included" do
      for bad <- [:stretch, false, nil] do
        assert_raise ArgumentError, ~r/got: #{Regex.escape(inspect(bad))}$/, fn ->
          MobWebrtc.video_view(id: :remote, fit: bad)
        end
      end

      assert %{props: %{id: :remote}} = MobWebrtc.video_view(id: :remote)
    end
  end
end
