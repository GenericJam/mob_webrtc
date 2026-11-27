# Connects two Mob devices peer to peer: the sender's screen streams straight to
# the receiver over WebRTC. This script only relays signaling (offer, answer,
# ICE candidates) over dist; media goes device to device.
#
#   mix mob.connect --no-iex
#   elixir --name relay@127.0.0.1 --erl "-hidden" -S mix run --no-start \
#     viewer/phone_relay.exs <sender node> <receiver node>
#
# Both devices run WebrtcSpike.ShareScreen. The sender asks for screen-capture
# consent once the peers connect.

Node.set_cookie(MobDev.DistCookie.for_project!())
[sender, receiver] = Enum.map(System.argv(), &String.to_atom/1)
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
send({:webrtc_share_screen, sender}, {:viewer, sender_side})
IO.puts("relaying #{sender} -> #{receiver}")
Process.sleep(:infinity)
