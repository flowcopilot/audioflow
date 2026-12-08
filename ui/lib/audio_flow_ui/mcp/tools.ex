# Tools of AudioFlowUI.MCP. They are in their own file because the server compiles their specs.

defmodule AudioFlowUI.MCP.ListNodeTypes do
  @moduledoc false

  use Sake.Tool,
    name: "list_node_types",
    description:
      "Lists the node types that a graph can use, with their input and output ports and their options. " <>
        "An edge connects an output port to an input port of the same kind (audio, image, or text).",
    annotations: [read_only: true, idempotent: true]

  @impl true
  def execute(_args, _ctx), do: {:ok, %{"node_types" => AudioFlowUI.node_types()}}
end

defmodule AudioFlowUI.MCP.ListGraphs do
  @moduledoc false

  use Sake.Tool,
    name: "list_graphs",
    description: "Lists the saved agent graphs with their validation errors.",
    annotations: [read_only: true, idempotent: true]

  @impl true
  def execute(_args, _ctx) do
    graphs =
      for graph <- AudioFlowUI.Graphs.list() do
        %{"id" => graph["id"], "name" => graph["name"], "errors" => AudioFlowUI.errors(graph)}
      end

    {:ok, %{"graphs" => graphs}}
  end
end

defmodule AudioFlowUI.MCP.GetGraph do
  @moduledoc false

  use Sake.Tool,
    name: "get_graph",
    description: "Returns one saved graph and its validation errors.",
    annotations: [read_only: true, idempotent: true]

  arg :id, :string, required: true, description: "The graph id."

  @impl true
  def execute(%{id: id}, _ctx) do
    with {:ok, graph} <- AudioFlowUI.MCP.fetch(id), do: {:ok, AudioFlowUI.MCP.graph_result(graph)}
  end
end

defmodule AudioFlowUI.MCP.SaveGraph do
  @moduledoc false

  use Sake.Tool,
    name: "save_graph",
    description: """
    Creates a graph, or replaces the saved graph with the same id. An incomplete graph is saved \
    and its validation errors are returned, so you can build it in steps. The graph is an object: \
    "id" (lowercase letters, digits, "_" and "-"), "name", "nodes" (each with "id", "type", \
    optional "options" and "position" {"x", "y"}), "edges" (each with "from" and "to" node ids), \
    and "settings" ("history", "timeout_ms", "max_events"). A valid graph has an input node, \
    no cycles, and a path from an input to each node. A node can have several sources and \
    targets. A "join" node runs once on the output of all its sources; a "stream" node runs \
    for each value. With "history", one node that accepts history gets the conversation. \
    Call list_node_types for the types. To protect concurrent edits, pass the revision from get_graph as if_revision.\
    """,
    annotations: [idempotent: true]

  arg :graph, :any, required: true, description: "The complete graph object."
  arg :if_revision, :string, description: "Save only when the current graph has this revision."

  @impl true
  def execute(%{graph: graph} = args, _ctx) do
    case AudioFlowUI.Graphs.put(graph, args[:if_revision]) do
      {:ok, graph} -> {:ok, AudioFlowUI.MCP.graph_result(graph)}
      {:error, error} -> {:error, AudioFlowUI.MCP.message(error)}
    end
  end
end

defmodule AudioFlowUI.MCP.ValidateGraph do
  @moduledoc false

  use Sake.Tool,
    name: "validate_graph",
    description:
      "Validates a graph object without saving it. Returns its errors, or an empty list.",
    annotations: [read_only: true, idempotent: true]

  arg :graph, :any, required: true, description: "The graph object, as for save_graph."

  @impl true
  def execute(%{graph: graph}, _ctx) do
    case AudioFlowUI.Graphs.prepare(graph) do
      {:ok, graph} -> {:ok, %{"errors" => AudioFlowUI.errors(graph)}}
      {:error, reason} -> {:ok, %{"errors" => [reason]}}
    end
  end
end

defmodule AudioFlowUI.MCP.DeleteGraph do
  @moduledoc false

  use Sake.Tool,
    name: "delete_graph",
    description: "Deletes a saved graph.",
    annotations: [destructive: true, idempotent: true]

  arg :id, :string, required: true, description: "The graph id."

  @impl true
  def execute(%{id: id}, _ctx) do
    case AudioFlowUI.Graphs.delete(id) do
      :ok -> {:ok, "Deleted graph #{inspect(id)}."}
      {:error, :not_found} -> {:error, "no graph with id #{inspect(id)}"}
      {:error, reason} -> {:error, AudioFlowUI.MCP.message(reason)}
    end
  end
end

defmodule AudioFlowUI.MCP.RunGraph do
  @moduledoc false

  use Sake.Tool,
    name: "run_graph",
    description: """
    Runs one text turn of a saved, valid graph and returns the reply, the events of each node, \
    and timing metrics in microseconds. The graph needs a text input node. Audio, image, and \
    vector events give their size only.\
    """,
    annotations: [open_world: true]

  arg :id, :string, required: true, description: "The graph id."
  arg :text, :string, required: true, min_length: 1, description: "The user message."

  @impl true
  def execute(%{id: id, text: text}, _ctx) do
    with {:ok, graph} <- AudioFlowUI.MCP.fetch(id) do
      case AudioFlowUI.Runs.run_text(graph, text) do
        {:ok, result} -> {:ok, result}
        {:error, error} -> {:error, AudioFlowUI.MCP.message(error)}
      end
    end
  end
end

defmodule AudioFlowUI.MCP.EvaluateConversation do
  @moduledoc false

  use Sake.Tool,
    name: "evaluate_conversation",
    description:
      "Runs 1–10 text turns in one saved graph session. Script lines are input => exact expected reply. Returns actual replies and pass/fail; no recording or audio grading.",
    annotations: [open_world: true]

  arg :id, :string, required: true
  arg :script, :string, required: true

  def execute(%{id: id, script: script}, _) do
    with {:ok, graph} <- AudioFlowUI.MCP.fetch(id) do
      case AudioFlowUI.Examples.evaluate(graph, script) do
        {:ok, results} -> {:ok, %{"results" => results}}
        {:error, reason} -> {:error, AudioFlowUI.MCP.message(reason)}
      end
    end
  end
end
