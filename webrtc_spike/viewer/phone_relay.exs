# Connects two Mob devices peer to peer: the sender's screen and audio stream
# straight to the receiver over WebRTC. This script only relays signaling
# (offer, answer, ICE candidates) over dist; media goes device to device.
#
#   mix mob.connect --no-iex
#   elixir --name relay@127.0.0.1 --erl "-hidden" -S mix run --no-start \
#     viewer/phone_relay.exs <sender node> <receiver node> [mic | <tone Hz>]
#
# The audio source defaults to a 440 Hz tone. Both devices run
# WebrtcSpike.ShareScreen. The sender asks for screen-capture consent once the
# peers connect.

Node.set_cookie(MobDev.DistCookie.for_project!())

{sender, receiver, source} =
  case System.argv() do
    [s, r] -> {s, r, {:tone, 440}}
    [s, r, "mic"] -> {s, r, :mic}
    [s, r, hz] -> {s, r, {:tone, String.to_integer(hz)}}
  end
  |> then(fn {s, r, src} -> {String.to_atom(s), String.to_atom(r), src} end)

true = Node.connect(sender)
true = Node.connect(receiver)

defmodule Relay do
  # One process per side, so a {:candidate, _} says by where it arrived which
  # device it came from.
  def from_receiver(sender) do
    receive do
      {:answer, answer} -> send({:webrtc_share_screen, sender}, {:answer, answer})
      {:candidate, candidate} -> send({:webrtc_share_screen, sender}, {:candidate, candidate})
    end

    from_receiver(sender)
  end

  def from_sender(receiver, to_receiver_relay) do
    receive do
      {:offer, offer} ->
        send({:webrtc_share_screen, receiver}, {:watch, to_receiver_relay, offer})

      {:candidate, candidate} ->
        send({:webrtc_share_screen, receiver}, {:candidate, candidate})
    end

    from_sender(receiver, to_receiver_relay)
  end
end

receiver_side = spawn_link(fn -> Relay.from_receiver(sender) end)
sender_side = spawn_link(fn -> Relay.from_sender(receiver, receiver_side) end)
send({:webrtc_share_screen, sender}, {:viewer, sender_side, source: source})
IO.puts("relaying #{sender} -> #{receiver}")
Process.sleep(:infinity)
