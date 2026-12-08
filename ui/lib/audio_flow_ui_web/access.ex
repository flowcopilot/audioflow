defmodule AudioFlowUIWeb.Access do
  @moduledoc false
  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(mode), do: mode

  @impl true
  def call(%{host: host} = conn, :loopback) when host in ["localhost", "127.0.0.1"], do: conn
  def call(conn, :loopback), do: conn |> send_resp(403, "Loopback host required") |> halt()

  def call(conn, :mcp) do
    case access() do
      :local -> conn
      {:token, token} -> check_bearer(conn, token)
      :disabled -> unauthorized_mcp(conn)
    end
  end

  def call(conn, :browser) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case access() do
      :local ->
        conn

      {:token, token} ->
        conn = Plug.BasicAuth.basic_auth(conn, username: "audioflow", password: token)

        if conn.halted,
          do: send_resp(conn),
          else: put_session(conn, :dashboard_access, proof(token))

      :disabled ->
        conn |> send_resp(401, "Set AUDIOFLOW_UI_TOKEN to access the dashboard") |> halt()
    end
  end

  defp check_bearer(conn, token) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> given] ->
        if Plug.Crypto.secure_compare(given, token), do: conn, else: unauthorized_mcp(conn)

      _ ->
        unauthorized_mcp(conn)
    end
  end

  def on_mount(:default, _params, session, socket) do
    if dashboard?(Phoenix.LiveView.get_connect_info(socket, :uri), session),
      do: {:cont, socket},
      else: {:halt, Phoenix.LiveView.redirect(socket, to: "/")}
  end

  def dashboard?(%URI{host: host}, session) when host in ["localhost", "127.0.0.1"],
    do: valid_proof?(access(), session["dashboard_access"])

  def dashboard?(_, _), do: false

  defp valid_proof?(:local, _), do: true

  defp valid_proof?({:token, token}, given) when is_binary(given),
    do: Plug.Crypto.secure_compare(given, proof(token))

  defp valid_proof?(_, _), do: false

  defp access do
    case Application.get_env(:audio_flow_ui, :access_token) do
      token when is_binary(token) and byte_size(token) > 0 ->
        if String.trim(token) == "", do: :disabled, else: {:token, token}

      nil ->
        if Application.get_env(:audio_flow_ui, :allow_unauthenticated, false),
          do: :local,
          else: :disabled

      _ ->
        :disabled
    end
  end

  defp proof(token) do
    secret = AudioFlowUIWeb.Endpoint.config(:secret_key_base)
    Base.url_encode64(:crypto.mac(:hmac, :sha256, secret, "ui dashboard:" <> token))
  end

  defp unauthorized_mcp(conn) do
    conn
    |> put_resp_header("www-authenticate", ~s(Bearer realm="audioflow"))
    |> send_resp(401, "")
    |> halt()
  end
end
