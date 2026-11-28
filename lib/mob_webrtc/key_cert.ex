defmodule MobWebrtc.KeyCert do
  @moduledoc """
  One DTLS key and certificate for every peer the app opens.

  `ex_dtls` only generates RSA-2048 keys, which took 150–1,100 ms each on the
  spike's simulator and emulator, and `ex_webrtc` generates one per
  PeerConnection unless it's given a `key_cert`. This process makes one at
  application start, off the call path. A `get/1` that arrives while it's
  still generating waits for it.
  """

  use GenServer

  require Logger

  @type key_cert :: {pkey :: binary(), cert :: binary()}

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_arg), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @spec get(timeout()) :: {:ok, key_cert()} | {:error, term()}
  def get(timeout \\ 5_000), do: GenServer.call(__MODULE__, :get, timeout)

  @spec status() :: :ready | {:error, term()}
  def status do
    case get() do
      {:ok, _} -> :ready
      error -> error
    end
  end

  @impl true
  def init(nil), do: {:ok, nil, {:continue, :generate}}

  @impl true
  def handle_continue(:generate, nil), do: {:noreply, generate()}

  @impl true
  def handle_call(:get, _from, result), do: {:reply, result, result}

  # Every NIF, not just ex_dtls: without ex_libsrtp a peer starts and then
  # crashes when its DTLS handshake finishes, and ex_webrtc sets up an SCTP
  # transport (ExSCTP) in every peer, data channels or not.
  defp generate do
    case MobWebrtc.Native.status() do
      %{ex_dtls: :loaded, ex_libsrtp: :loaded, ex_sctp: :loaded} ->
        {us, key_cert} = :timer.tc(fn -> ExDTLS.generate_key_cert() end)
        Logger.info("[mob_webrtc] DTLS key and certificate ready in #{div(us, 1000)} ms")
        {:ok, key_cert}

      status ->
        Logger.error("[mob_webrtc] NIFs not loaded (#{inspect(status)}); peers can't start")
        {:error, {:native, status}}
    end
  end
end
