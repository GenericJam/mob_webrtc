defmodule MobWebrtc.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    MobWebrtc.Native.prepare()

    children = [
      {DynamicSupervisor, name: MobWebrtc.PeerSupervisor, strategy: :one_for_one},
      MobWebrtc.KeyCert
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: MobWebrtc.Supervisor)
  end
end
