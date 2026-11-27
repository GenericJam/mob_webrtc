defmodule MobWebrtc.Native do
  @moduledoc """
  Gets the static `ex_dtls` and `ex_libsrtp` NIFs loading on a Mob device.

  Both NIF modules come from Bundlex, whose `on_load` builds the library path
  from `:code.priv_dir/1` and falls back to `Mix.Project.build_path/0` when
  that fails. Mob deploys every `.beam` to one flat directory, so
  `:code.priv_dir/1` answers `{:error, :bad_name}` for these apps, Mix isn't
  on the device, and `on_load` fails. An empty `lib/<app>/ebin`, added to the
  code path, gives each app a lib dir. The path is never opened: the BEAM finds
  a static NIF by its module name. The dirs go under `MOB_DATA_DIR`, not the
  beams dir, which is the read-only signed bundle in an iOS release build.

  `prepare/0` runs at application start, before anything touches the NIF
  modules. Off the device (no `MOB_DATA_DIR`) it does nothing.
  """

  require Logger

  @nif_modules [ex_dtls: ExDTLS.Native.Nif, ex_libsrtp: ExLibSRTP.Native.Nif]

  @spec prepare() :: :ok
  def prepare do
    case System.get_env("MOB_DATA_DIR") do
      nil -> :ok
      data_dir -> register_lib_dirs(Path.join(data_dir, "mob_webrtc"), Keyword.keys(@nif_modules))
    end
  end

  @doc false
  @spec register_lib_dirs(Path.t(), [atom()]) :: :ok
  def register_lib_dirs(root, apps) do
    for app <- apps, :code.priv_dir(app) == {:error, :bad_name} do
      ebin = Path.join([root, "lib", Atom.to_string(app), "ebin"])

      with :ok <- File.mkdir_p(ebin),
           true <- :code.add_pathz(String.to_charlist(ebin)) do
        :ok
      else
        error ->
          Logger.error("[mob_webrtc] can't give #{app} a lib dir at #{ebin}: #{inspect(error)}")
      end
    end

    :ok
  end

  @doc "Whether each NIF module is loaded, loading it if it isn't yet."
  @spec status() :: %{ex_dtls: :loaded | {:error, term()}, ex_libsrtp: :loaded | {:error, term()}}
  def status do
    Map.new(@nif_modules, fn {app, mod} ->
      case Code.ensure_loaded(mod) do
        {:module, ^mod} -> {app, :loaded}
        {:error, reason} -> {app, {:error, reason}}
      end
    end)
  end
end
