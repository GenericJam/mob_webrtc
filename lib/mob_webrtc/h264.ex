defmodule MobWebrtc.H264 do
  @moduledoc """
  RTP payloads for one H264 access unit (RFC 6184, packetization mode 1).

  `ex_webrtc` ships an H264 depayloader but no payloader. Input is an Annex-B
  access unit, as `mob_screencast` delivers it: NAL units behind `00 00 01` or
  `00 00 00 01` start codes, SPS/PPS ahead of a keyframe's slices. Each NAL unit
  that fits in `max_payload` bytes is one payload (single NAL unit packet);
  larger ones are split into FU-A fragments.
  """

  import Bitwise

  @fu_a 28

  @doc "The RTP payloads for `access_unit`, in order; the last one ends the frame (marker bit)."
  @spec payloads(binary(), pos_integer()) :: [binary()]
  def payloads(access_unit, max_payload \\ 1_200) when max_payload > 2 do
    access_unit |> nal_units() |> Enum.flat_map(&fragment(&1, max_payload))
  end

  @doc "The NAL units of an Annex-B access unit, without start codes."
  @spec nal_units(binary()) :: [binary()]
  def nal_units(access_unit) do
    starts = for {pos, len} <- :binary.matches(access_unit, <<0, 0, 1>>), do: pos + len
    ends = Enum.map(Enum.drop(starts, 1), &(&1 - 3)) ++ [byte_size(access_unit)]

    starts
    |> Enum.zip(ends)
    |> Enum.map(fn {from, to} -> access_unit |> binary_part(from, to - from) |> trim_zeros() end)
    |> Enum.reject(&(&1 == <<>>))
  end

  # The zero byte of a following 4-byte start code (and any trailing_zero_8bits)
  # belongs to the start code, not the NAL unit.
  defp trim_zeros(<<>>), do: <<>>

  defp trim_zeros(nal) do
    case :binary.last(nal) do
      0 -> trim_zeros(binary_part(nal, 0, byte_size(nal) - 1))
      _ -> nal
    end
  end

  defp fragment(nal, max_payload) when byte_size(nal) <= max_payload, do: [nal]

  defp fragment(<<header, body::binary>>, max_payload) do
    indicator = (header &&& 0xE0) ||| @fu_a
    type = header &&& 0x1F
    chunks = chunk(body, max_payload - 2)
    last = length(chunks) - 1

    for {piece, i} <- Enum.with_index(chunks) do
      start_bit = if i == 0, do: 0x80, else: 0
      end_bit = if i == last, do: 0x40, else: 0
      <<indicator, start_bit ||| end_bit ||| type, piece::binary>>
    end
  end

  defp chunk(bin, size) when byte_size(bin) <= size, do: [bin]

  defp chunk(bin, size) do
    <<piece::binary-size(^size), rest::binary>> = bin
    [piece | chunk(rest, size)]
  end
end
