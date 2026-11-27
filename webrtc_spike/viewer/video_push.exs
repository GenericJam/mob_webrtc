# Pushes an Annex-B H264 file into a device's MobWebrtc.VideoView over dist,
# one access unit per call at 30 fps, then reads the decoder's own counters
# and the pixels on screen back.
#
#   ffmpeg -f lavfi -i testsrc2=size=640x360:rate=30 -t 5 -c:v libx264 \
#     -profile:v baseline -x264-params aud=1:keyint=30 \
#     -bsf:v h264_mp4toannexb -f h264 out.h264
#   mix mob.connect --no-iex
#   elixir --name push@127.0.0.1 --erl "-hidden" -S mix run --no-start \
#     viewer/video_push.exs <node> out.h264 [skip]
#
# Access units are split at access unit delimiters (NAL type 9), which the
# x264 aud=1 option writes. `skip` drops that many from the start, so the
# stream joins mid-GOP. The device shows WebrtcSpike.VideoTestScreen, whose
# view id is "video_test".
#
# The pixel check compares the view's average colour (Mob.Test.sample_color/2,
# a capture of the app's window) with ffmpeg's own decode of the last frame
# pushed, both reduced by Mob.Test.reduce_rgba/3.

Node.set_cookie(MobDev.DistCookie.for_project!())
[node_arg, path | rest] = System.argv()
node = String.to_atom(node_arg)
skip = rest |> List.first("0") |> String.to_integer()
true = Node.connect(node)
id = "video_test"

nal_type = fn <<_::3, type::5, _::binary>> -> type end

access_units =
  path
  |> File.read!()
  |> MobWebrtc.H264.nal_units()
  |> Enum.chunk_while(
    [],
    fn nal, acc ->
      if nal_type.(nal) == 9 and acc != [],
        do: {:cont, Enum.reverse(acc), [nal]},
        else: {:cont, [nal | acc]}
    end,
    fn
      [] -> {:cont, []}
      acc -> {:cont, Enum.reverse(acc), []}
    end
  )

idr? = fn nals -> Enum.any?(nals, &(nal_type.(&1) == 5)) end
annex_b = fn nals -> IO.iodata_to_binary(Enum.map(nals, &[<<0, 0, 0, 1>>, &1])) end
sent = Enum.drop(access_units, skip)
last_index = length(access_units) - 1

:ok = Mob.Test.navigate(node, WebrtcSpike.VideoTestScreen)
:ok = :rpc.call(node, :mob_webrtc_video_nif, :video_reset, [id])
Process.sleep(1_000)

start = System.monotonic_time(:millisecond)

sent
|> Enum.with_index()
|> Enum.each(fn {nals, i} ->
  :ok = :rpc.call(node, :mob_webrtc_video_nif, :video_frame, [id, annex_b.(nals), i * 33_333])
  wait = start + div(i * 1_000, 30) - System.monotonic_time(:millisecond)
  if wait > 0, do: Process.sleep(wait)
end)

Process.sleep(500)

IO.puts(
  "sent #{length(sent)} access units (skipped #{skip}), " <>
    "#{Enum.find_index(sent, idr?)} before the first IDR, #{Enum.count(sent, idr?)} IDRs"
)

IO.inspect(:rpc.call(node, :mob_webrtc_video_nif, :video_stats, [id]), label: "video_stats")

{reference_rgba, 0} =
  System.cmd("ffmpeg", [
    "-v",
    "error",
    "-i",
    path,
    "-vf",
    "select=eq(n\\,#{last_index})",
    "-fps_mode",
    "passthrough",
    "-pix_fmt",
    "rgba",
    "-f",
    "rawvideo",
    "-"
  ])

channels = fn argb ->
  <<_a, r, g, b>> = <<argb::32>>
  {r, g, b}
end

{:ok, reference} = Mob.Test.reduce_rgba(reference_rgba, 640, 360)
IO.inspect(channels.(reference.average), label: "ffmpeg last frame average RGB")
IO.inspect(Mob.Test.frame(node, :video_test), label: "view frame")

case Mob.Test.sample_color(node, :video_test) do
  {:ok, sample} ->
    IO.inspect(channels.(sample.average), label: "on-screen view average RGB")
    IO.inspect(Map.take(sample, [:distinct, :dominant_share, :pixels]), label: "on-screen sample")

  other ->
    IO.inspect(other, label: "sample_color")
end
