defmodule WebrtcSpike.CallScreen do
  @moduledoc """
  One end of a two-way call on ONE peer connection, the shape Teleport uses:
  audio both ways (`MobWebrtc.Audio` with a send and a receive track) and a
  `"tp"` data channel both ways.

  The audio source is a tone, never the microphone, so two phones in one room
  can't feed back, and each side can prove what it heard: the other side's
  tone frequency shows up in `MobWebrtc.Audio.stats/1`'s `rx_freq_hz`.

  Signaling arrives over dist at the process registered as `:webrtc_call`,
  from `viewer/call_relay.exs` on the Mac:

    * `{:call_host, relay, opts}`: adds the audio track and the `"tp"`
      channel, then sends `{:offer, description}` to `relay`.
    * `{:call_guest, relay, offer, opts}`: answers the offer with its own audio
      track on the offered transceiver and sends `{:answer, description}`.
    * `{:answer, description}` and `{:candidate, candidate}` from the relay;
      both ends trickle `{:candidate, candidate}` to it.
    * `{:mute, boolean}`: `MobWebrtc.Audio.set_muted/2`.

  `opts`: `tone: hz` (default 440) and `messages: n`, how many chat messages
  to send once the channel opens (default 3). Assigns carry the readback:
  `audio_stats` (refreshed once a second), `chat_in` / `chat_out`.
  """

  use Mob.Screen

  alias Mob.Socket

  def mount(_params, _session, socket) do
    Process.register(self(), :webrtc_call)

    {:ok,
     Socket.assign(socket,
       role: nil,
       status: :waiting,
       relay: nil,
       peer: nil,
       tone: nil,
       messages: 3,
       local_track: nil,
       remote_track: nil,
       audio: nil,
       audio_error: nil,
       audio_stats: nil,
       chat: nil,
       chat_state: nil,
       chat_in: [],
       chat_out: [],
       ticker: nil
     )}
  end

  def render(assigns) do
    ~MOB"""
    <Column background={:background} padding={:space_md} fill_width={true}>
      <Text text="Two-way call" text_size={:xl} text_color={:on_surface} />
      <Text text={"Role: #{assigns.role || "none yet"}"} text_color={:on_surface} />
      <Text text={"Connection: #{assigns.status}"} text_color={:primary} />
      <Text text={"Sending tone: #{assigns.tone || "-"} Hz"} text_color={:on_surface} />
      <Text text={audio_line(assigns)} text_color={:on_surface} />
      <Text
        text={"Chat: #{assigns.chat_state || "none"}, #{length(assigns.chat_out)} sent, #{length(assigns.chat_in)} received"}
        text_color={:on_surface}
      />
      <Text
        text={"Received: " <> Enum.map_join(assigns.chat_in, " | ", & &1["text"])}
        text_color={:on_surface}
      />
    </Column>
    """
  end

  defp audio_line(%{audio_error: reason}) when reason != nil,
    do: "Audio: failed to start (#{inspect(reason)})"

  defp audio_line(%{audio_stats: %{rx_freq_hz: hz, decoded_packets: n, muted: muted}}),
    do: "Audio: hearing #{round(hz)} Hz, #{n} packets#{if muted, do: ", muted"}"

  defp audio_line(_assigns), do: "Audio: waiting"

  def handle_info({:call_host, relay, opts}, socket) do
    socket = end_call(socket)
    {:ok, peer} = MobWebrtc.start_peer()
    {:ok, track} = MobWebrtc.add_track(peer, :audio)
    {:ok, chat} = MobWebrtc.create_data_channel(peer, "tp")
    {:ok, offer} = MobWebrtc.create_offer(peer)
    :ok = MobWebrtc.set_local_description(peer, offer)
    send(relay, {:offer, offer})

    {:noreply,
     socket
     |> call_assigns(:host, relay, peer, track, opts)
     |> Socket.assign(chat: chat, chat_state: :connecting)}
  end

  # The guest adds its track after the offer is set, so add_track takes the
  # offered audio transceiver and the answer is sendrecv on it.
  def handle_info({:call_guest, relay, offer, opts}, socket) do
    socket = end_call(socket)
    {:ok, peer} = MobWebrtc.start_peer()
    :ok = MobWebrtc.set_remote_description(peer, offer)
    {:ok, track} = MobWebrtc.add_track(peer, :audio)
    {:ok, answer} = MobWebrtc.create_answer(peer)
    :ok = MobWebrtc.set_local_description(peer, answer)
    send(relay, {:answer, answer})

    {:noreply, call_assigns(socket, :guest, relay, peer, track, opts)}
  end

  def handle_info({:answer, answer}, socket) do
    :ok = MobWebrtc.set_remote_description(socket.assigns.peer, answer)
    {:noreply, socket}
  end

  def handle_info({:candidate, candidate}, socket) do
    :ok = MobWebrtc.add_ice_candidate(socket.assigns.peer, candidate)
    {:noreply, socket}
  end

  def handle_info({:mute, muted}, %{assigns: %{audio: audio}} = socket) when is_pid(audio) do
    :ok = MobWebrtc.Audio.set_muted(audio, muted)
    {:noreply, socket}
  end

  def handle_info(:tick, %{assigns: %{audio: audio}} = socket) when is_pid(audio),
    do: {:noreply, Socket.assign(socket, :audio_stats, MobWebrtc.Audio.stats(audio))}

  def handle_info({:mob_webrtc, peer, event}, %{assigns: %{peer: peer}} = socket),
    do: {:noreply, peer_event(event, socket)}

  def handle_info(_message, socket), do: {:noreply, socket}

  defp call_assigns(socket, role, relay, peer, track, opts) do
    Socket.assign(socket,
      role: role,
      status: :negotiating,
      relay: relay,
      peer: peer,
      local_track: track,
      tone: Keyword.get(opts, :tone, 440),
      messages: Keyword.get(opts, :messages, 3),
      ticker: socket.assigns.ticker || start_ticker()
    )
  end

  defp end_call(socket) do
    for pid <- [socket.assigns.audio, socket.assigns.peer],
        is_pid(pid) and Process.alive?(pid),
        do: GenServer.stop(pid)

    Socket.assign(socket,
      peer: nil,
      audio: nil,
      audio_error: nil,
      audio_stats: nil,
      remote_track: nil,
      chat: nil,
      chat_state: nil,
      chat_in: [],
      chat_out: []
    )
  end

  defp start_ticker do
    {:ok, ticker} = :timer.send_interval(1_000, :tick)
    ticker
  end

  defp peer_event({:ice_candidate, candidate}, socket) do
    send(socket.assigns.relay, {:candidate, candidate})
    socket
  end

  defp peer_event({:track, %{id: id, kind: :audio}}, socket),
    do: socket |> Socket.assign(:remote_track, id) |> start_audio()

  defp peer_event({:connection_state, state}, socket),
    do: socket |> Socket.assign(:status, state) |> start_audio()

  defp peer_event({:data_channel, %{ref: ref, label: "tp"}}, socket),
    do: Socket.assign(socket, chat: ref, chat_state: :connecting)

  defp peer_event({:data_channel_state, ref, :open}, %{assigns: %{chat: ref}} = socket) do
    socket = Socket.assign(socket, :chat_state, :open)
    Enum.reduce(1..socket.assigns.messages//1, socket, &send_chat/2)
  end

  defp peer_event({:data_channel_state, ref, state}, %{assigns: %{chat: ref}} = socket),
    do: Socket.assign(socket, :chat_state, state)

  defp peer_event({:data, ref, json}, %{assigns: %{chat: ref}} = socket),
    do: Socket.assign(socket, :chat_in, socket.assigns.chat_in ++ [JSON.decode!(json)])

  defp peer_event(_event, socket), do: socket

  # Teleport's chat payload (contracts.md §2).
  defp send_chat(n, socket) do
    message = %{
      "id" => Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
      "text" => "#{socket.assigns.role} message #{n}",
      "sent_at" => System.os_time(:millisecond)
    }

    :ok = MobWebrtc.send_data(socket.assigns.peer, socket.assigns.chat, JSON.encode!(message))
    Socket.assign(socket, :chat_out, socket.assigns.chat_out ++ [message])
  end

  # Audio starts once the remote track is known and the connection is up,
  # whichever comes last.
  defp start_audio(
         %{assigns: %{status: :connected, remote_track: remote, audio: nil, audio_error: nil}} =
           socket
       )
       when remote != nil do
    case MobWebrtc.Audio.start_link(
           peer: socket.assigns.peer,
           send_track: socket.assigns.local_track,
           receive_track: remote,
           source: {:tone, socket.assigns.tone}
         ) do
      {:ok, audio} -> Socket.assign(socket, :audio, audio)
      {:error, reason} -> Socket.assign(socket, :audio_error, reason)
    end
  end

  defp start_audio(socket), do: socket
end
