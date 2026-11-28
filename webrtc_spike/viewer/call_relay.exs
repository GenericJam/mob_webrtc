# A two-way call between two Mob devices on ONE peer connection: each sends a
# tone and plays the other's, and a "tp" data channel carries messages both
# ways. This script relays signaling (offer, answer, trickled candidates) over
# dist, then reads both sides back.
#
#   mix mob.connect --no-iex
#   elixir --name relay@127.0.0.1 --erl "-hidden" -S mix run --no-start \
#     viewer/call_relay.exs <host node> <guest node> [host Hz] [guest Hz]
#
# Tones default to 440 Hz (host) and 1000 Hz (guest). Tones, not the
# microphone: two phones in one room playing and capturing would feed back.
# Both devices are navigated to WebrtcSpike.CallScreen. After the readback the
# host is muted for a few seconds, and the guest's received level read again.

Node.set_cookie(MobDev.DistCookie.for_project!())

{host, guest, host_hz, guest_hz} =
  case System.argv() do
    [h, g] -> {h, g, 440, 1000}
    [h, g, hh, gh] -> {h, g, String.to_integer(hh), String.to_integer(gh)}
  end
  |> then(fn {h, g, hh, gh} -> {String.to_atom(h), String.to_atom(g), hh, gh} end)

true = Node.connect(host)
true = Node.connect(guest)

for node <- [host, guest] do
  :ok = Mob.Test.navigate(node, WebrtcSpike.CallScreen)
end

defmodule CallRelay do
  # One process per side, so a {:candidate, _} says by where it arrived which
  # device it came from.
  def from_host(guest, guest_relay, guest_opts) do
    receive do
      {:offer, offer} ->
        send({:webrtc_call, guest}, {:call_guest, guest_relay, offer, guest_opts})

      {:candidate, candidate} ->
        send({:webrtc_call, guest}, {:candidate, candidate})
    end

    from_host(guest, guest_relay, guest_opts)
  end

  def from_guest(host) do
    receive do
      {:answer, answer} -> send({:webrtc_call, host}, {:answer, answer})
      {:candidate, candidate} -> send({:webrtc_call, host}, {:candidate, candidate})
    end

    from_guest(host)
  end

  def wait_until(what, check, deadline_ms \\ 30_000) do
    deadline = System.monotonic_time(:millisecond) + deadline_ms
    poll(what, check, deadline)
  end

  defp poll(what, check, deadline) do
    cond do
      check.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        IO.puts("TIMEOUT waiting for #{what}")
        :timeout

      true ->
        Process.sleep(500)
        poll(what, check, deadline)
    end
  end

  def assigns(node), do: Mob.Test.assigns(node)

  def summary(node) do
    a = assigns(node)
    stats = a.audio_stats || %{}
    peers = :rpc.call(node, MobWebrtc, :status, []).peers

    %{
      role: a.role,
      status: a.status,
      peer_connections: length(peers),
      sending_hz: a.tone,
      rx_freq_hz: stats[:rx_freq_hz],
      rx_rms_db: stats[:rx_rms_db],
      decoded_packets: stats[:decoded_packets],
      rtp_sent: stats[:rtp_sent],
      rtp_received: stats[:rtp_received],
      muted: stats[:muted],
      chat_state: a.chat_state,
      chat_out: Enum.map(a.chat_out, & &1["text"]),
      chat_in: Enum.map(a.chat_in, & &1["text"]),
      data_channels: peers |> Enum.flat_map(&Map.values(&1.data_channels)),
      tracks:
        peers
        |> Enum.flat_map(&Map.values(&1.tracks))
        |> Enum.map(&Map.take(&1, [:kind, :direction, :packets]))
    }
  end
end

# Wait until both screens are mounted (registered) before signaling.
CallRelay.wait_until("CallScreen on both", fn ->
  Enum.all?([host, guest], &(:rpc.call(&1, Process, :whereis, [:webrtc_call]) not in [nil]))
end)

guest_side = spawn_link(fn -> CallRelay.from_guest(host) end)
host_side = spawn_link(fn -> CallRelay.from_host(guest, guest_side, tone: guest_hz) end)
send({:webrtc_call, host}, {:call_host, host_side, tone: host_hz})
IO.puts("calling #{host} (#{host_hz} Hz) <-> #{guest} (#{guest_hz} Hz)")

near = fn hz, target -> is_number(hz) and abs(hz - target) <= target * 0.05 end

CallRelay.wait_until("both sides hearing the other's tone and 3 chat messages", fn ->
  h = CallRelay.assigns(host)
  g = CallRelay.assigns(guest)

  near.(get_in(h, [:audio_stats, :rx_freq_hz]), guest_hz) and
    near.(get_in(g, [:audio_stats, :rx_freq_hz]), host_hz) and
    length(h.chat_in) >= 3 and length(g.chat_in) >= 3
end)

# Two more seconds of audio, so the frequency is from a steady second.
Process.sleep(2_000)
IO.puts("\nREADBACK")
IO.inspect(CallRelay.summary(host), label: "host #{host}", limit: :infinity)
IO.inspect(CallRelay.summary(guest), label: "guest #{guest}", limit: :infinity)

send({:webrtc_call, host}, {:mute, true})
Process.sleep(3_000)
IO.puts("\nHOST MUTED 3 s")
IO.inspect(Map.take(CallRelay.summary(guest), [:rx_freq_hz, :rx_rms_db, :decoded_packets]),
  label: "guest hears"
)

send({:webrtc_call, host}, {:mute, false})
Process.sleep(3_000)
IO.puts("\nHOST UNMUTED 3 s")
IO.inspect(Map.take(CallRelay.summary(guest), [:rx_freq_hz, :rx_rms_db, :decoded_packets]),
  label: "guest hears"
)
