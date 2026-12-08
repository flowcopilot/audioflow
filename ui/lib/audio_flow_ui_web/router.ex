defmodule AudioFlowUIWeb.Router do
  use Phoenix.Router
  import Phoenix.LiveView.Router
  import Sake.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug AudioFlowUIWeb.Access, :browser
    plug :fetch_live_flash
    plug :put_root_layout, html: {AudioFlowUIWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :mcp do
    plug AudioFlowUIWeb.Access, :mcp
  end

  scope "/" do
    pipe_through :mcp
    # Sake rejects requests with browser Origin headers by default.
    sake_endpoint "/mcp", server: AudioFlowUI.MCP, json_limit: 524_288
  end

  scope "/" do
    pipe_through :browser

    live_session :dashboard, on_mount: AudioFlowUIWeb.Access do
      live "/", AudioFlowUIWeb.GraphsLive
      live "/examples", AudioFlowUIWeb.ExamplesLive
      live "/graphs/:id", AudioFlowUIWeb.GraphLive
    end
  end
end
