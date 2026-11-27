defmodule MobWebrtc.H264Test do
  use ExUnit.Case, async: true

  import Bitwise

  alias MobWebrtc.H264

  # nal_unit_type 7 (SPS), 8 (PPS), 5 (IDR slice), nal_ref_idx 3.
  @sps <<0x67, 0x42, 0xC0, 0x1F, 0xDA>>
  @pps <<0x68, 0xCE, 0x3C, 0x80>>
  @idr <<0x65>> <> :binary.copy(<<0xAB, 0xCD>>, 1_500)

  defp au(nals, start_code \\ <<0, 0, 0, 1>>), do: Enum.map_join(nals, &(start_code <> &1))

  test "NAL units come out without start codes, with 3- or 4-byte codes" do
    assert H264.nal_units(au([@sps, @pps, @idr])) == [@sps, @pps, @idr]
    assert H264.nal_units(au([@sps, @pps], <<0, 0, 1>>)) == [@sps, @pps]
  end

  test "small NAL units are one payload each; a large one is FU-A fragments that rebuild it" do
    [sps, pps | fragments] = H264.payloads(au([@sps, @pps, @idr]), 1_200)

    assert sps == @sps
    assert pps == @pps
    assert [_, _, _] = fragments
    assert Enum.all?(fragments, &(byte_size(&1) <= 1_200))

    # FU indicator keeps F/NRI and says type 28; FU header carries S/E and the type.
    assert Enum.all?(fragments, fn <<indicator, _::binary>> ->
             indicator == ((0x65 &&& 0xE0) ||| 28)
           end)

    headers = for <<_, header, _::binary>> <- fragments, do: header
    assert headers == [0x80 ||| 5, 5, 0x40 ||| 5]

    rebuilt = <<0x65>> <> Enum.map_join(fragments, fn <<_, _, body::binary>> -> body end)
    assert rebuilt == @idr
  end

  test "an access unit with no start code has nothing to send" do
    assert H264.payloads(<<1, 2, 3>>) == []
  end

  describe "send_h264 on a peer" do
    test "marks the last packet of each frame, continues sequence numbers, 90 kHz timestamps" do
      {:ok, peer} = MobWebrtc.start_peer(engine: MobWebrtc.Engine.Fake)
      {:ok, track} = MobWebrtc.add_track(peer, :video)

      MobWebrtc.send_h264(peer, track, au([@sps, @pps, @idr]), 1_000)
      MobWebrtc.send_h264(peer, track, au([@pps]), 1_033)

      %{recent_rtp: %{^track => packets}} = MobWebrtc.get_stats(peer)

      assert Enum.map(packets, & &1.marker) == [false, false, false, false, true, true]
      assert Enum.map(packets, & &1.timestamp) == List.duplicate(90_000, 5) ++ [92_970]

      [first | _] = seqs = Enum.map(packets, & &1.sequence_number)
      assert seqs == Enum.map(0..5, &(first + &1 &&& 0xFFFF))
    end
  end
end
