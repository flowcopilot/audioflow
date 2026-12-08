import Config

port = String.to_integer(System.get_env("PORT", "4100"))

secret =
  case System.get_env("AUDIOFLOW_UI_SECRET_KEY_BASE") do
    nil -> Base.encode64(:crypto.strong_rand_bytes(64))
    value when byte_size(value) >= 64 -> value
    _ -> raise "AUDIOFLOW_UI_SECRET_KEY_BASE must be at least 64 bytes"
  end

config :audio_flow_ui, AudioFlowUIWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: port],
  url: [host: "localhost", port: port],
  check_origin: ["http://localhost:#{port}", "http://127.0.0.1:#{port}"],
  secret_key_base: secret,
  live_view: [
    signing_salt: Base.url_encode64(:crypto.mac(:hmac, :sha256, secret, "ui live view"))
  ]

if config_env() != :test do
  config :audio_flow_ui, :access_token, System.get_env("AUDIOFLOW_UI_TOKEN")

  config :audio_flow_ui,
         :allow_unauthenticated,
         config_env() == :dev and System.get_env("AUDIOFLOW_UI_ALLOW_UNAUTHENTICATED") == "1"
end

if dir = System.get_env("AUDIOFLOW_UI_DATA"), do: config(:audio_flow_ui, :data_dir, dir)

if dir = System.get_env("AUDIOFLOW_UI_RECORDINGS"),
  do: config(:audio_flow_ui, :recordings_dir, dir)
