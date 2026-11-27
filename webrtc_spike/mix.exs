defmodule WebrtcSpike.MixProject do
  use Mix.Project

  def project do
    [
      app: :webrtc_spike,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: false,
      deps: deps(),
      aliases: aliases(),
      erlc_paths: ["src"],
      erlc_options: [:debug_info]
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    [
      {:mob, path: Path.expand("../../mob", __DIR__), override: true},
      # mob_dev with cpp_archive isolate_symbols (beads webrtc-a9t.6), until released.
      {:mob_dev,
       path: Path.expand("../../mob_dev-worktrees/webrtc-isolate-symbols", __DIR__),
       only: :dev,
       runtime: false},
      {:ecto_sqlite3, "~> 0.18"},
      {:mob_webrtc, path: ".."},
      {:mob_screencast, "~> 0.1.3"},
      # Code quality — Credo + ex_slop (catches AI-generated patterns
      # like blanket rescue, narrator docs, redundant Enum chains, etc).
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_slop, "~> 0.4.2", only: [:dev, :test], runtime: false}
    ]
  end

  # Shorthands for the common mob workflows — `mix deploy` is `mix mob.deploy`,
  # etc. Extra args pass through to the underlying task, so `mix deploy
  # --device <udid>` works as expected.
  defp aliases do
    [
      connect: ["mob.connect"],
      deploy: ["mob.deploy"],
      watch: ["mob.watch"],
      icon: ["mob.icon"],
      ios: ["mob.deploy --ios"],
      "ios.native": ["mob.deploy --native --ios"],
      android: ["mob.deploy --android"],
      "android.native": ["mob.deploy --native --android"]
    ]
  end
end
