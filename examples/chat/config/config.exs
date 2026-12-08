import Config

# Development settings only. This example is not a production deployment.
config :chat, ChatWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  code_reloader: config_env() == :dev,
  debug_errors: false,
  pubsub_server: Chat.PubSub,
  live_reload: [
    web_console_logger: true,
    patterns: [~r"priv/static/assets/.*(js|css)$", ~r"lib/chat_web/.*ex$"]
  ]

config :phoenix, :json_library, Jason
# Model downloads would print progress bars into the server log.
if System.get_env("AUDIOFLOW_ML") == "1" do
  config :bumblebee, :progress_bar_enabled, false
  config :transmuter, progress_bar_enabled: false
end

# Keep recorded PCM out of any request log.
config :phoenix, :filter_parameters, ["password", "pcm", "text"]
# Debug logs print every LiveView event. Set LOG_LEVEL=debug to see them.
config :logger, level: String.to_existing_atom(System.get_env("LOG_LEVEL", "info"))
config :logger, :default_formatter, format: "$time [$level] $message\n"
