%{
  configs: [
    %{
      name: "default",
      # ex_slop is a credo plugin, so it goes under plugins; its checks are
      # added on top of credo's defaults.
      plugins: [{ExSlop, []}],
      files: %{included: ["lib/", "test/"], excluded: [~r"/_build/", ~r"/deps/"]},
      strict: true,
      checks: %{extra: Enum.map(ExSlop.recommended_checks(), &{&1, []})}
    }
  ]
}
