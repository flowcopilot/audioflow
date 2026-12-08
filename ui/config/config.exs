import Config

# Local settings. The dashboard and its MCP endpoint listen on the loopback interface only.
config :audio_flow_ui, AudioFlowUIWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  pubsub_server: AudioFlowUI.PubSub

config :phoenix, :json_library, Jason

if System.get_env("AUDIOFLOW_ML") == "1" do
  # Model nodes load their weights on first use, through AudioFlow.Servings.
  config :audio_flow, :inference_children, [AudioFlow.Servings]
  config :bumblebee, :progress_bar_enabled, false
  config :transmuter, progress_bar_enabled: false
end

config :logger, level: String.to_existing_atom(System.get_env("LOG_LEVEL", "info"))
config :logger, :default_formatter, format: "$time [$level] $message\n"

case config_env() do
  :dev ->
    config :audio_flow_ui, AudioFlowUIWeb.Endpoint,
      code_reloader: true,
      debug_errors: true,
      live_reload: [
        web_console_logger: true,
        patterns: [~r"priv/static/assets/.*(js|css)$", ~r"lib/audio_flow_ui_web/.*ex$"]
      ]

  :test ->
    config :audio_flow_ui, AudioFlowUIWeb.Endpoint, server: false

    config :audio_flow_ui,
      data_dir: Path.join(System.tmp_dir!(), "audioflow_ui_test"),
      allow_unauthenticated: true,
      seed: false

    config :logger, level: :warning

  :prod ->
    :ok
end
