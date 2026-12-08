defmodule AudioFlowUIWeb.WebTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import AudioFlowUI.TestGraphs

  @endpoint AudioFlowUIWeb.Endpoint

  setup do
    clear()
    on_exit(&clear/0)
    {:ok, _} = AudioFlowUI.Graphs.put(voice())
    %{conn: local_conn()}
  end

  test "the list and the canvas follow saves from elsewhere", %{conn: conn} do
    {:ok, list, html} = live(conn, "/")
    assert html =~ "Voice"
    {:ok, _} = AudioFlowUI.Graphs.put(voice("other"))
    assert render(list) =~ "other"

    {:ok, canvas, _} = live(conn, "/graphs/voice")
    assert has_element?(canvas, "#canvas-node-stt")
    assert has_element?(canvas, ~s([data-edge][data-from="llm"][data-to="tts"]))

    {:ok, saved} = AudioFlowUI.Graphs.get("voice")
    modified = Map.update!(saved, "edges", &Enum.drop(&1, -1))
    {:ok, _} = AudioFlowUI.Graphs.put(modified, AudioFlowUI.Graphs.revision(saved))
    refute has_element?(canvas, ~s([data-edge][data-from="llm"][data-to="tts"]))
    assert render(canvas) =~ ~s(node &quot;tts&quot; has no path from an input node)
  end

  test "a text run shows the reply", %{conn: conn} do
    {:ok, canvas, _} = live(conn, "/graphs/voice")
    canvas |> form("#run", %{"text" => "Hi"}) |> render_submit()
    # The run is a task; the next render shows its result.
    assert_eventually(fn -> render(canvas) =~ "You said: Hi." end)
  end

  test "MCP and the browser require the configured token", %{conn: conn} do
    set_access("secret", true)

    conn = Plug.Conn.put_req_header(conn, "content-type", "application/json")
    assert conn |> post("/mcp", "{}") |> response(401)

    assert conn
           |> Plug.Conn.put_req_header("authorization", "Bearer wrong")
           |> post("/mcp", "{}")
           |> response(401)

    # With the token, the request reaches Sake, which rejects the empty JSON-RPC body.
    conn =
      conn |> Plug.Conn.put_req_header("authorization", "Bearer secret") |> post("/mcp", "{}")

    assert conn.status in 400..499 and conn.status != 401

    browser = local_conn()
    assert browser |> get("/") |> response(401)
    assert browser |> get("/examples") |> response(401)
    assert browser |> get("/graphs/voice") |> response(401)
    assert browser |> get("/live/websocket?vsn=2.0.0") |> response(403)

    header = Plug.BasicAuth.encode_basic_auth("audioflow", "secret")
    browser = Plug.Conn.put_req_header(browser, "authorization", header)
    assert {:ok, view, _} = live(browser, "/graphs/voice")
    assert has_element?(view, "#canvas-node-stt")
  end

  test "missing or empty tokens do not grant access", %{conn: conn} do
    set_access(nil, false)

    for token <- [nil, "", "  "] do
      Application.put_env(:audio_flow_ui, :access_token, token)
      assert conn |> get("/") |> response(401)

      mcp = conn |> Plug.Conn.put_req_header("content-type", "application/json")
      assert mcp |> post("/mcp", "{}") |> response(401)
    end
  end

  test "the dashboard and MCP routes accept only loopback hosts", %{conn: conn} do
    conn = %{conn | host: "other.test"}
    assert conn |> get("/") |> response(403)
    assert conn |> get("/mcp") |> response(403)
  end

  defp set_access(token, allow_local?) do
    old_token = Application.fetch_env(:audio_flow_ui, :access_token)
    old_allow = Application.fetch_env(:audio_flow_ui, :allow_unauthenticated)
    Application.put_env(:audio_flow_ui, :access_token, token)
    Application.put_env(:audio_flow_ui, :allow_unauthenticated, allow_local?)

    on_exit(fn ->
      restore(:access_token, old_token)
      restore(:allow_unauthenticated, old_allow)
    end)
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:audio_flow_ui, key, value)
  defp restore(key, :error), do: Application.delete_env(:audio_flow_ui, key)

  defp assert_eventually(fun, attempts \\ 50) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition was not met")
      true -> Process.sleep(20) && assert_eventually(fun, attempts - 1)
    end
  end
end
