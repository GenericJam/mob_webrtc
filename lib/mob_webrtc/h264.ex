defmodule MobWebrtc.H264 do
  @moduledoc """
  H264 over RTP (RFC 6184, packetization mode 1), both directions.

  Sending: `payloads/2` turns an Annex-B access unit, as `mob_screencast`
  delivers it (NAL units behind `00 00 01` or `00 00 00 01` start codes,
  SPS/PPS ahead of a keyframe's slices), into RTP payloads: each NAL unit that
  fits in `max_payload` bytes is one payload (single NAL unit packet), larger
  ones are split into FU-A fragments.

  Receiving: `depayload/3` turns RTP payloads back into NAL units. ex_webrtc
  0.18's H264 depayloader drops the header byte of single-NAL-unit packets, so
  an SPS (type 7) comes out as a type 2 slice fragment and no decoder can
  start; this one keeps whole NAL units.
  """

  import Bitwise

  @fu_a 28
  @stap_a 24

  @typedoc "An FU-A unit being reassembled, and the sequence number expected next."
  @type depayloader :: %{fragments: [binary()] | nil, next_seq: non_neg_integer() | nil}

  @doc "The RTP payloads for `access_unit`, in order; the last one ends the frame (marker bit)."
  @spec payloads(binary(), pos_integer()) :: [binary()]
  def payloads(access_unit, max_payload \\ 1_200) when max_payload > 2 do
    access_unit |> nal_units() |> Enum.flat_map(&fragment(&1, max_payload))
  end

  @spec depayloader() :: depayloader()
  def depayloader, do: %{fragments: nil, next_seq: nil}

  @doc """
  The whole NAL units (without start codes) that the RTP payload with
  `sequence_number` completes. A fragmented NAL unit that misses a packet, or
  whose start was never seen, is dropped rather than passed on corrupt.
  """
  @spec depayload(depayloader(), binary(), non_neg_integer()) :: {[binary()], depayloader()}
  def depayload(state, payload, sequence_number) do
    in_order? = state.next_seq in [nil, sequence_number]
    state = %{state | next_seq: sequence_number + 1 &&& 0xFFFF}
    unpack(payload, in_order?, state)
  end

  defp unpack(<<_f::1, _nri::2, type::5, _::binary>> = nal, _in_order?, state)
       when type in 1..23,
       do: {[nal], %{state | fragments: nil}}

  defp unpack(<<_::3, @stap_a::5, rest::binary>>, _in_order?, state),
    do: {stap_units(rest), %{state | fragments: nil}}

  defp unpack(<<indicator, start::1, stop::1, _::1, type::5, data::binary>>, in_order?, state)
       when (indicator &&& 0x1F) == @fu_a do
    fragments =
      cond do
        start == 1 -> [<<(indicator &&& 0xE0) ||| type, data::binary>>]
        in_order? and state.fragments != nil -> [data | state.fragments]
        true -> nil
      end

    case {stop, fragments} do
      {1, [_ | _]} ->
        {[fragments |> Enum.reverse() |> IO.iodata_to_binary()], %{state | fragments: nil}}

      _ ->
        {[], %{state | fragments: fragments}}
    end
  end

  defp unpack(_payload, _in_order?, state), do: {[], %{state | fragments: nil}}

  defp stap_units(<<size::16, nal::binary-size(size), rest::binary>>),
    do: [nal | stap_units(rest)]

  defp stap_units(_rest), do: []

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
