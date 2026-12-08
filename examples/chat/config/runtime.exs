import Config

port = String.to_integer(System.get_env("PORT", "4000"))

secret =
  case System.get_env("CHAT_SECRET_KEY_BASE") do
    nil -> Base.encode64(:crypto.strong_rand_bytes(64))
    value when byte_size(value) >= 64 -> value
    _ -> raise "CHAT_SECRET_KEY_BASE must be at least 64 bytes"
  end

config :chat, ChatWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: port],
  url: [host: "localhost", port: port],
  check_origin: ["http://localhost:#{port}", "http://127.0.0.1:#{port}"],
  secret_key_base: secret,
  live_view: [
    signing_salt: Base.url_encode64(:crypto.mac(:hmac, :sha256, secret, "chat live view"))
  ]
