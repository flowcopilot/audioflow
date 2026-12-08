defmodule AudioFlowUIWeb.GraphsLive do
  @moduledoc "The saved graphs. The list follows changes from the MCP endpoint."
  use Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: AudioFlowUI.Graphs.subscribe()
    {:ok, assign(socket, graphs: graphs(), mcp_url: AudioFlowUIWeb.Endpoint.url() <> "/mcp")}
  end

  @impl true
  def handle_event("new_graph", _params, socket) do
    case AudioFlowUI.Graphs.create("graph", %{"name" => "Untitled graph"}) do
      {:ok, %{"id" => id}} -> {:noreply, push_navigate(socket, to: "/graphs/#{id}")}
      {:error, reason} -> {:noreply, put_flash(socket, :error, reason)}
    end
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  @impl true
  def handle_info({event, _}, socket) when event in [:graph_saved, :graph_deleted],
    do: {:noreply, assign(socket, graphs: graphs())}

  defp graphs,
    do: for(graph <- AudioFlowUI.Graphs.list(), do: {graph, AudioFlowUI.errors(graph)})

  @impl true
  def render(assigns) do
    ~H"""
    <main class="mx-auto flex max-w-3xl flex-col gap-6 p-8">
      <p :if={Phoenix.Flash.get(@flash, :error)} role="alert" class="text-destructive">
        {Phoenix.Flash.get(@flash, :error)}
      </p>
      <header class="flex flex-col gap-1">
        <div class="flex items-center justify-between gap-4">
          <h1 class="flex items-center gap-2.5 text-xl font-bold">
            <AudioFlowUIWeb.Layouts.logo /> Agent graphs
          </h1>
          <.link navigate="/examples">Runnable examples</.link>
          <button
            type="button"
            phx-click="new_graph"
            class="rounded-md bg-primary px-3 py-1.5 text-sm text-primary-foreground"
          >
            New graph
          </button>
        </div>
        <p class="text-sm text-muted-foreground">
          Coding agents can edit these graphs through MCP. Configure the token in the client.
          <code class="rounded bg-muted px-1 py-0.5 font-mono text-xs">
            claude mcp add --transport http audioflow {@mcp_url} --header "Authorization: Bearer $AUDIOFLOW_UI_TOKEN"
          </code>
        </p>
      </header>

      <p :if={@graphs == []} class="text-sm text-muted-foreground">
        No graphs. Make one with New graph, or ask a coding agent to use the <code>save_graph</code>
        tool.
      </p>

      <ul class="flex flex-col gap-2">
        <li :for={{graph, errors} <- @graphs}>
          <.link
            navigate={"/graphs/#{graph["id"]}"}
            class="flex items-center justify-between rounded-md border bg-card p-4 hover:bg-secondary"
          >
            <span class="flex flex-col">
              <span class="font-medium">{graph["name"]}</span>
              <span class="font-mono text-xs text-muted-foreground">
                {graph["id"]} · {length(graph["nodes"] || [])} nodes
              </span>
            </span>
            <span class={[
              "rounded-full border px-2 py-0.5 text-xs",
              if(errors == [], do: "text-foreground", else: "border-destructive text-destructive")
            ]}>
              {if errors == [], do: "Valid", else: "#{length(errors)} errors"}
            </span>
          </.link>
        </li>
      </ul>
    </main>
    """
  end
end
