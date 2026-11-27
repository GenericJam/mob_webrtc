defmodule MobWebrtc.Engine do
  @moduledoc """
  What a WebRTC implementation provides to `MobWebrtc.Peer`.

  An engine owns one peer connection per `start_link/1` and reports to the
  process that called it with messages of its own shape; `event/1` turns each
  into the engine-neutral events `MobWebrtc` documents, so a screen never sees
  which engine is underneath. Descriptions and ICE candidates are JSON-shaped
  maps with string keys (`RTCSessionDescriptionInit`, `RTCIceCandidateInit`),
  ready to send over signaling as they are.

  Engines:

    * `MobWebrtc.Engine.ExWebRTC`: `ex_webrtc` over the static NIFs.
    * `MobWebrtc.Engine.Fake`: no network or native code, for host tests and
      for driving a screen without a remote peer.
  """

  @type pc :: pid()
  @type description :: %{String.t() => String.t()}
  @type candidate :: %{String.t() => term()}
  @type kind :: :audio | :video
  @type track_id :: term()

  @callback start_link(opts :: keyword()) :: {:ok, pc()} | {:error, term()}
  @callback add_track(pc(), kind()) :: {:ok, track_id()} | {:error, term()}
  @callback create_offer(pc()) :: {:ok, description()} | {:error, term()}
  @callback create_answer(pc()) :: {:ok, description()} | {:error, term()}
  @callback set_local_description(pc(), description()) :: :ok | {:error, term()}
  @callback set_remote_description(pc(), description()) :: :ok | {:error, term()}
  @callback add_ice_candidate(pc(), candidate()) :: :ok | {:error, term()}
  @callback send_rtp(pc(), track_id(), ExRTP.Packet.t()) :: :ok
  @callback get_stats(pc()) :: map()
  @doc "Asks the remote sender of `track_id` (a receive track) for a keyframe (RTCP PLI)."
  @callback request_keyframe(pc(), track_id()) :: :ok
  @callback close(pc()) :: :ok

  @doc "Turns a message the engine sent its caller into `MobWebrtc` events, or `:ignore`."
  @callback event(message :: term()) :: {:ok, [MobWebrtc.event()]} | :ignore
end
