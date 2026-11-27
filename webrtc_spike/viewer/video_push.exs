# Pushes a raw H264 file (Annex-B, an AUD before every access unit) into the
# device's MobWebrtc.VideoView over dist, at a fixed frame rate, then reads the
# decoder's own counters back. Exercises mob_webrtc_video_nif without WebRTC.
#
#   /opt/homebrew/bin/ffmpeg -f lavfi -i testsrc2=size=640x360:rate=30 -t 5 \
#     -c:v libx264 -profile:v baseline \
#     -x264-params aud=1:keyint=30:repeat-headers=1 \
#     -bsf:v h264_mp4toannexb -f h264 /tmp/testsrc2.h264
#   mix mob.connect --no-iex --device <device>
#   elixir --name push@127.0.0.1 --erl "-hidden" -S mix run --no-start \
#     viewer/video_push.exs <node> /tmp/testsrc2.h264 [--skip N] [--fps 30] \
#     [--id video_test] [--no-open] [--no-reset] [--burst]
#
# --skip N starts N access units into the file (mid-GOP when N isn't a multiple
# of the keyframe interval): the frames before the next IDR must be dropped and
# counted, and decoding must start at that IDR. The screen is opened by sending
# :video_test to WebrtcSpike.ShareScreen (--no-open when it already is) and the
# id's decoder is reset first (--no-reset keeps it, e.g. to change the stream's
# SPS under a running decoder). An --id other than video_test has no view: its
# frames are decoded and counted but not shown. --burst pushes the whole file
# at once instead of at --fps, to overflow the decoder's input queue.

Node.set_cookie(MobDev.DistCookie.for_project!())

{opts, [node, path], _} =
  OptionParser.parse(System.argv(),
    strict: [
      skip: :integer,
      fps: :integer,
      id: :string,
      open: :boolean,
      reset: :boolean,
      burst: :boolean
    ]
  )

node = String.to_atom(node)
skip = Keyword.get(opts, :skip, 0)
fps = Keyword.get(opts, :fps, 30)
view_id = Keyword.get(opts, :id, "video_test")
true = Node.connect(node)

defmodule AnnexB do
  # Splits at each access unit delimiter (NAL type 9), keeping a 4-byte start
  # code's leading zero with the unit it starts.
  def access_units(data) do
    starts =
      for {pos, 3} <- :binary.matches(data, <<0, 0, 1>>),
          pos + 3 < byte_size(data),
          Bitwise.band(:binary.at(data, pos + 3), 0x1F) == 9 do
        if pos > 0 and :binary.at(data, pos - 1) == 0, do: pos - 1, else: pos
      end

    starts
    |> Enum.zip(tl(starts) ++ [byte_size(data)])
    |> Enum.map(fn {from, to} -> binary_part(data, from, to - from) end)
  end

  def nal_types(au) do
    for {pos, 3} <- :binary.matches(au, <<0, 0, 1>>), pos + 3 < byte_size(au) do
      Bitwise.band(:binary.at(au, pos + 3), 0x1F)
    end
  end
end

aus = path |> File.read!() |> AnnexB.access_units() |> Enum.drop(skip)
first_idr = Enum.find_index(aus, &(5 in AnnexB.nal_types(&1)))

IO.puts(
  "#{length(aus)} access units after skipping #{skip}; first IDR at #{first_idr}, " <>
    "IDRs carry #{inspect(aus |> Enum.at(first_idr) |> AnnexB.nal_types())}"
)

if Keyword.get(opts, :open, true) do
  send({:webrtc_share_screen, node}, :video_test)
  Process.sleep(1_500)
end

if Keyword.get(opts, :reset, true),
  do: :ok = :rpc.call(node, :mob_webrtc_video_nif, :video_reset, [view_id])

stats = fn -> :rpc.call(node, :mob_webrtc_video_nif, :video_stats, [view_id]) end
frame_us = div(1_000_000, fps)
t0 = System.monotonic_time(:microsecond)

results =
  if Keyword.get(opts, :burst, false) do
    # One device-side loop (erl_eval; a fun from this script isn't loaded on
    # the device), as fast as the NIF takes them: overflows the decoder's
    # queue, which must answer {error, queue_full} and want a keyframe.
    {:ok, tokens, _} =
      :erl_scan.string(~c"[mob_webrtc_video_nif:video_frame(Id, AU, 0) || AU <- AUs].")

    {:ok, exprs} = :erl_parse.parse_exprs(tokens)
    bindings = :erl_eval.add_binding(:AUs, aus, :erl_eval.add_binding(:Id, view_id, %{}))
    {:value, results, _} = :rpc.call(node, :erl_eval, :exprs, [exprs, bindings])
    IO.puts("right after the burst #{inspect(stats.())}")
    results
  else
    aus
    |> Enum.with_index()
    |> Enum.map(fn {au, i} ->
      wait = t0 + i * frame_us - System.monotonic_time(:microsecond)
      if wait > 0, do: Process.sleep(div(wait, 1000))
      if rem(i, fps) == 0, do: IO.puts("t=#{div(i, fps)}s #{inspect(stats.())}")
      :rpc.call(node, :mob_webrtc_video_nif, :video_frame, [view_id, au, i * frame_us])
    end)
  end

Process.sleep(1_000)
final = stats.()

IO.puts("""
sent #{length(aus)} (#{Enum.count(results, &(&1 == :ok))} accepted, \
others #{inspect(results |> Enum.reject(&(&1 == :ok)) |> Enum.frequencies())})
expected dropped before the first IDR: #{first_idr}, decodable: #{length(aus) - first_idr}
final #{inspect(final)}
""")
