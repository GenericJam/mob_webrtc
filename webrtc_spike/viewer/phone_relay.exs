# Connects two Mob devices peer to peer: the sender's screen and audio stream
# straight to the receiver over WebRTC. This script only relays signaling
# (offer, answer, ICE candidates) over dist; media goes device to device.
#
#   mix mob.connect --no-iex
#   elixir --name relay@127.0.0.1 --erl "-hidden" -S mix run --no-start \
#     viewer/phone_relay.exs <sender node> <receiver node> [mic | none | <tone Hz>] [mute]
#
# The audio source defaults to a 440 Hz tone. Both devices run
# WebrtcSpike.ShareScreen. The sender asks for screen-capture consent once the
# peers connect.

Node.set_cookie(MobDev.DistCookie.for_project!())

# Latency tests (no speaker for a mic to hear): `none` sends no audio from the
# sender (packets are injected instead), and a trailing `mute` makes the
# receiver take the audio track without playing it.
{sender, receiver, source, play} =
  case System.argv() do
    [s, r] -> {s, r, "440", true}
    [s, r, src, "mute"] -> {s, r, src, false}
    [s, r, src] -> {s, r, src, true}
  end
  |> then(fn {s, r, src, play} ->
    source =
      case src do
        "mic" -> :mic
        "none" -> :none
        hz -> {:tone, String.to_integer(hz)}
      end

    {String.to_atom(s), String.to_atom(r), source, play}
  end)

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

  def from_sender(receiver, to_receiver_relay, play) do
    receive do
      {:offer, offer} ->
        send(
          {:webrtc_share_screen, receiver},
          {:watch, to_receiver_relay, offer, play: play}
        )

      {:candidate, candidate} ->
        send({:webrtc_share_screen, receiver}, {:candidate, candidate})
    end

    from_sender(receiver, to_receiver_relay, play)
  end
end

receiver_side = spawn_link(fn -> Relay.from_receiver(sender) end)
sender_side = spawn_link(fn -> Relay.from_sender(receiver, receiver_side, play) end)
send({:webrtc_share_screen, sender}, {:viewer, sender_side, source: source})
IO.puts("relaying #{sender} -> #{receiver}")
Process.sleep(:infinity)
