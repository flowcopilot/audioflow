native? =
  System.get_env("CHAT_PROFILE", if(:os.type() == {:unix, :darwin}, do: "native", else: "demo")) ==
    "native"

System.put_env("AUDIOFLOW_ML", if(native?, do: "1", else: "0"))

defmodule Chat.MixProject do
  use Mix.Project
  @native_profile System.get_env("AUDIOFLOW_ML") == "1"
  # AUDIOFLOW_MEDIA=1 compiles AudioFlow's media modules (Duplex, Moshi) into the
  # dependency. Each profile has its own build path, so a profile change never
  # reuses modules compiled for another profile. Native keeps the default path.
  @media_profile System.get_env("AUDIOFLOW_MEDIA") == "1"
  @build_path (case {@native_profile, @media_profile} do
                 {true, false} -> "_build"
                 {true, true} -> "_build/native_media"
                 {false, true} -> "_build/demo_media"
                 {false, false} -> "_build/demo"
               end)

  # Set LIVE_SHADCN_PATH to a live_shadcn checkout to use local packages.
  @live_shadcn "3ddada48f623d72260360acf115e5d9b5eacd1cf"
  @emlx "5f5cd886fd2550b1e9452ddc3943fec5597b0cd5"

  def project do
    [
      app: :chat,
      version: "0.1.0",
      elixir: "~> 1.18",
      build_path: @build_path,
      listeners: [Phoenix.CodeReloader],
      elixirc_paths: ["lib"] ++ if(@native_profile, do: ["native"], else: []),
      deps: deps(),
      aliases: aliases()
    ]
  end

  def application,
    do: [
      mod: {Chat.Application, []},
      extra_applications: [:logger],
      env: [native_profile: @native_profile]
    ]

  defp deps do
    [
      {:audio_flow, path: "../.."},
      live_shadcn(:live_base),
      live_shadcn(:live_shadcn),
      live_shadcn(:live_ai_elements),
      {:phoenix, "~> 1.8"},
      {:phoenix_live_view, "~> 1.2"},
      {:phoenix_live_reload, "~> 1.6", only: :dev},
      {:bandit, "~> 1.5"},
      {:jason, "~> 1.4"},
      {:lucide_icons, "~> 2.3"},
      # lucide_icons parses its SVG files at runtime.
      {:lazy_html, ">= 0.1.0"}
    ] ++
      if(@native_profile or Mix.env() == :test,
        do: [{:hf_hub, "~> 0.3.1"}],
        else: []
      ) ++
      if(@native_profile,
        do: [
          {:emlx, github: "elixir-nx/emlx", ref: @emlx, sparse: "emlx", override: true},
          {:emlx_axon, github: "elixir-nx/emlx", ref: @emlx, sparse: "emlx_axon"}
        ],
        else: []
      )
  end

  # The packages refer to each other by path. `override` replaces those nested
  # path dependencies with the same pinned source.
  defp live_shadcn(name) do
    case System.get_env("LIVE_SHADCN_PATH") do
      nil ->
        {name,
         github: "TudorAndrei/live_shadcn",
         ref: @live_shadcn,
         sparse: "packages/#{name}",
         override: true}

      root ->
        {name, path: Path.join([root, "packages", to_string(name)]), override: true}
    end
  end

  defp aliases do
    [
      setup: ["deps.get", "assets.setup", "assets.build"],
      test: "test --warnings-as-errors",
      "assets.setup": ["cmd --cd assets npm install"],
      "assets.build": ["compile", &colocated_hooks/1, "cmd --cd assets npm run build"]
    ]
  end

  # LiveView writes colocated hooks to phoenix-colocated/<app> in the build path.
  defp colocated_hooks(_args), do: System.put_env("NODE_PATH", Mix.Project.build_path())
end
