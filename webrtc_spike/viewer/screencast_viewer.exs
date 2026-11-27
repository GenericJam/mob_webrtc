# Shows a Mob device's screen in a browser, over WebRTC. The device runs
# WebrtcSpike.ShareScreen; this script serves the page on http://localhost:4400
# and relays the offer, answer and ICE candidates between the browser (a
# WebSocket) and the device (dist). Media flows device -> browser directly.
#
#   mix mob.connect --no-iex
#   elixir --name viewer@127.0.0.1 --erl "-hidden" -S mix run --no-start \
#     viewer/screencast_viewer.exs <device node>
#
# Chrome advertises its host candidates as mDNS names, which a device on another
# network namespace (an emulator) can't resolve. Launch it with
# --disable-features=WebRtcHideLocalIpsWithMdns for those.

Node.set_cookie(MobDev.DistCookie.for_project!())
[device] = Enum.map(System.argv(), &String.to_atom/1)
true = Node.connect(device)
{:ok, _} = Application.ensure_all_started(:bandit)

defmodule Viewer.Socket do
  @behaviour WebSock

  @impl true
  def init(device) do
    send({:webrtc_share_screen, device}, {:viewer, self()})
    {:ok, device}
  end

  @impl true
  def handle_in({json, opcode: :text}, device) do
    case JSON.decode!(json) do
      %{"answer" => answer} -> send({:webrtc_share_screen, device}, {:answer, answer})
      %{"candidate" => candidate} -> send({:webrtc_share_screen, device}, {:candidate, candidate})
    end

    {:ok, device}
  end

  @impl true
  def handle_info({:offer, offer}, device),
    do: {:push, {:text, JSON.encode!(%{offer: offer})}, device}

  def handle_info({:candidate, candidate}, device),
    do: {:push, {:text, JSON.encode!(%{candidate: candidate})}, device}
end

defmodule Viewer.Router do
  use Plug.Router

  plug(:match)
  plug(:dispatch)

  @page """
  <!doctype html>
  <title>Mob screen</title>
  <video id="video" autoplay muted playsinline style="max-height:90vh;background:#000"></video>
  <pre id="state"></pre>
  <script>
  const ws = new WebSocket(`ws://${location.host}/ws`);
  const pc = new RTCPeerConnection();
  pc.ontrack = (e) => { video.srcObject = e.streams[0] || new MediaStream([e.track]); };
  pc.onicecandidate = (e) => { if (e.candidate) ws.send(JSON.stringify({candidate: e.candidate.toJSON()})); };
  pc.onconnectionstatechange = () => { state.textContent = pc.connectionState; };
  ws.onmessage = async (m) => {
    const msg = JSON.parse(m.data);
    if (msg.offer) {
      await pc.setRemoteDescription(msg.offer);
      await pc.setLocalDescription(await pc.createAnswer());
      ws.send(JSON.stringify({answer: pc.localDescription}));
    } else if (msg.candidate) {
      await pc.addIceCandidate(msg.candidate);
    }
  };
  // For agents: decoded-frame evidence from the browser's own counters.
  window.videoStats = async () => {
    const stats = [...(await pc.getStats()).values()];
    const rtp = stats.find((s) => s.type === "inbound-rtp" && s.kind === "video") || {};
    return {connection: pc.connectionState, framesDecoded: rtp.framesDecoded || 0,
            width: video.videoWidth, height: video.videoHeight, codec: (stats.find((s) => s.id === rtp.codecId) || {}).mimeType};
  };
  </script>
  """

  get "/" do
    conn |> put_resp_content_type("text/html") |> send_resp(200, @page)
  end

  get "/ws" do
    conn
    |> WebSockAdapter.upgrade(Viewer.Socket, conn.private.device, timeout: :infinity)
    |> halt()
  end
end

defmodule Viewer.Endpoint do
  @behaviour Plug

  def init(device), do: device

  def call(conn, device),
    do:
      conn |> Plug.Conn.put_private(:device, device) |> Viewer.Router.call(Viewer.Router.init([]))
end

# Loopback only: anyone who can open the page gets the device's screen.
{:ok, _} = Bandit.start_link(plug: {Viewer.Endpoint, device}, ip: :loopback, port: 4400)
IO.puts("viewer on http://localhost:4400 for #{device}")
Process.sleep(:infinity)
