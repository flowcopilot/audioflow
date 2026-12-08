defmodule AudioFlow.RTVISamplePlug do
  import Plug.Conn

  def init(options), do: options

  def call(conn, port) do
    origins = ["http://127.0.0.1:#{port}", "http://localhost:#{port}"]

    cond do
      conn.host not in ["127.0.0.1", "localhost"] ->
        send_resp(conn, 403, "Loopback host required")

      conn.method != "GET" ->
        send_resp(conn, 405, "GET required")

      not allowed_origin?(get_req_header(conn, "origin"), origins) ->
        send_resp(conn, 403, "Sample page origin required")

      true ->
        conn
        |> WebSockAdapter.upgrade(
          AudioFlow.RTVI.WebSocket,
          [session: AudioFlow.Adapters.Demo.options()],
          timeout: 60_000,
          max_frame_size: 1_000_000
        )
        |> halt()
    end
  end

  # Native clients do not send Origin. Browser clients must use the sample page.
  defp allowed_origin?([], _), do: true
  defp allowed_origin?([origin], origins), do: origin in origins
  defp allowed_origin?(_, _), do: false
end

ui_port = String.to_integer(System.get_env("RTVI_UI_PORT", "5173"))

{:ok, server} =
  Bandit.start_link(plug: {AudioFlow.RTVISamplePlug, ui_port}, port: 0, ip: {127, 0, 0, 1})

{:ok, {_, port}} = ThousandIsland.listener_info(server)
IO.puts("RTVI_PORT=#{port}")
Process.sleep(:infinity)
