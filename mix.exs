defmodule MobWebrtc.MixProject do
  use Mix.Project

  @source_url "https://github.com/GenericJam/mob_webrtc"

  def project do
    [
      app: :mob_webrtc,
      version: "0.1.2",
      elixir: "~> 1.17",
      description:
        "WebRTC peers on Mob devices: ex_webrtc with ex_dtls and ex_libsrtp linked as static NIFs.",
      source_url: @source_url,
      package: package(),
      docs: [main: "readme", extras: ["README.md", "CHANGELOG.md"]],
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {MobWebrtc.Application, []}]
  end

  defp deps do
    [
      {:mob, "~> 0.9"},
      {:ex_webrtc, "~> 0.18"},
      # TEMPORARY: ex_ice master for elixir-webrtc/ex_ice#116 (TURN packets
      # reach the relay candidate of the server that sent them, so two UDP
      # TURN URLs for one host no longer crash the peer connection). Hex has
      # nothing newer than 0.16.1, and a git dep blocks `mix hex.publish`:
      # replace this with the first Hex release of ex_ice after 0.16.1 before
      # releasing.
      {:ex_ice,
       github: "elixir-webrtc/ex_ice",
       ref: "79b23bfc1173e1fac45103255a3c31a380c2f7fb",
       override: true},
      # Data channels: ex_webrtc compiles its SCTP transport only when ExSCTP
      # is loadable at its compile time, so this dep turns them on.
      {:ex_sctp, "~> 0.1.3"},
      # Audio streams: mob_webrtc's audio NIF registers a mob_audio_io processor.
      {:mob_audio_io, "~> 0.1.0"},
      # mix mob.plugin.keygen / mob.plugin.sign / mob.validate_plugin.
      # Dev-only: never part of a host's dependency tree.
      {:mob_dev, "~> 0.7.33", only: :dev, runtime: false},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_slop, "~> 0.4.2", only: [:dev, :test], runtime: false}
    ]
  end

  # priv/ ships whole: the manifest, priv/mob_plugin.pub, the
  # priv/mob_plugin.sig the release workflow writes, and every native
  # source the host's build reads. The signature lists those files, so a
  # file left out of the package fails verification on every host.
  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib priv src mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end
end
