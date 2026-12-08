defmodule AudioFlowUI.Graphs do
  @moduledoc """
  Saved graphs, one JSON file each in the data directory.

  A graph can be saved while it is incomplete, so an editor or an agent can
  build it in steps. Only a valid graph runs. The id must match
  `#{inspect(~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/.source)}`, so it is safe as a
  file name. Each change broadcasts `{:graph_saved, graph}` or
  `{:graph_deleted, id}` on `topic/0`.
  """
  use GenServer
  alias AudioFlow.Graph

  @id ~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/
  @topic "graphs"
  @max_graphs 100
  @max_bytes 256 * 1024
  @max_nodes 128
  @max_edges 512

  def start_link(options), do: GenServer.start_link(__MODULE__, options, name: __MODULE__)
  def topic, do: @topic
  def subscribe, do: Phoenix.PubSub.subscribe(AudioFlowUI.PubSub, @topic)

  @doc "All graphs, sorted by id."
  def list, do: GenServer.call(__MODULE__, :list)

  def get(id), do: GenServer.call(__MODULE__, {:get, id})

  @doc "Creates a graph, or replaces it only when its saved revision matches."
  def put(graph, expected_revision \\ nil) do
    with {:ok, graph} <- prepare(graph),
         do: GenServer.call(__MODULE__, {:put, graph, expected_revision})
  end

  @doc "Creates a graph under the first available id based on `base`."
  def create(base, graph), do: GenServer.call(__MODULE__, {:create, base, graph})

  @doc "Applies an editor change to the current graph in the same call that saves it."
  def edit(id, change), do: GenServer.call(__MODULE__, {:edit, id, change})

  @doc "Returns a revision for use with a conditional save."
  def revision(graph),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(graph, [:deterministic]))
      |> Base.url_encode64(padding: false)

  def delete(id), do: GenServer.call(__MODULE__, {:delete, id})

  @doc "Checks the stored representation independently of graph topology."
  def prepare(graph) when is_map(graph) and not is_struct(graph) do
    graph = Graph.normalize(graph)

    graph =
      graph
      |> Map.put_new("name", graph["id"])
      |> Map.put_new("nodes", [])
      |> Map.put_new("edges", [])

    with :ok <- check_shape(graph), {:ok, _} <- encode(graph) do
      {:ok, graph}
    end
  end

  def prepare(_), do: {:error, "graph must be a map"}

  defp check_shape(graph) do
    cond do
      not (is_binary(graph["id"]) and Regex.match?(@id, graph["id"])) ->
        {:error, "graph id must match #{@id.source}"}

      not valid_name?(graph["name"]) ->
        {:error, "graph name must be 1 to 256 bytes"}

      not is_list(graph["nodes"]) ->
        {:error, "nodes must be a list"}

      not is_list(graph["edges"]) ->
        {:error, "edges must be a list"}

      true ->
        check_elements(graph["nodes"], graph["edges"])
    end
  end

  defp valid_name?(name), do: is_binary(name) and byte_size(name) in 1..256

  defp check_elements(nodes, edges) do
    cond do
      Enum.count_until(nodes, @max_nodes + 1) > @max_nodes ->
        {:error, "a graph can have at most #{@max_nodes} nodes"}

      Enum.count_until(edges, @max_edges + 1) > @max_edges ->
        {:error, "a graph can have at most #{@max_edges} edges"}

      not Enum.all?(nodes, &valid_node?/1) ->
        {:error, "each node needs a string id and type and a map of options if supplied"}

      not Enum.all?(edges, &valid_edge?/1) ->
        {:error, "each edge needs string from and to node ids"}

      true ->
        :ok
    end
  end

  defp valid_node?(%{"id" => id, "type" => type} = node) do
    is_binary(id) and byte_size(id) in 1..128 and is_binary(type) and byte_size(type) in 1..128 and
      is_map(Map.get(node, "options", %{}))
  end

  defp valid_node?(_), do: false

  defp valid_edge?(%{"from" => from, "to" => to}) do
    is_binary(from) and byte_size(from) in 1..128 and is_binary(to) and byte_size(to) in 1..128
  end

  defp valid_edge?(_), do: false

  @impl true
  def init(_options) do
    dir = data_dir()
    new? = not File.dir?(dir)

    with :ok <- File.mkdir_p(dir), {:ok, files} <- File.ls(dir) do
      graphs =
        files
        |> Enum.sort()
        |> Stream.filter(&String.ends_with?(&1, ".json"))
        |> Stream.flat_map(&load(dir, &1))
        |> Enum.take(@max_graphs)
        |> Map.new()

      seed(%{dir: dir, graphs: graphs}, new? and Application.get_env(:audio_flow_ui, :seed, true))
    else
      {:error, reason} -> {:stop, {:graph_directory, reason}}
    end
  end

  defp load(dir, file) do
    path = Path.join(dir, file)

    with {:ok, %{type: :regular, size: size}} when size <= @max_bytes <- File.lstat(path),
         {:ok, bytes} when is_binary(bytes) and byte_size(bytes) <= @max_bytes <-
           File.open(path, [:read, :binary], &IO.binread(&1, @max_bytes + 1)),
         {:ok, graph} <- Jason.decode(bytes),
         {:ok, %{"id" => id} = graph} <- prepare(graph),
         true <- file == id <> ".json" do
      [{id, graph}]
    else
      _ -> []
    end
  end

  defp seed(state, false), do: {:ok, state}

  defp seed(state, true) do
    case save(state, demo()) do
      {:ok, state} -> {:ok, state}
      {:error, _} -> {:ok, state}
    end
  end

  @impl true
  def handle_call(:list, _from, state),
    do: {:reply, state.graphs |> Map.values() |> Enum.sort_by(& &1["id"]), state}

  def handle_call({:get, id}, _from, state) do
    case Map.fetch(state.graphs, id) do
      {:ok, graph} -> {:reply, {:ok, graph}, state}
      :error -> {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:put, graph, expected_revision}, _from, state) do
    previous = state.graphs[graph["id"]]

    cond do
      is_nil(previous) and is_nil(expected_revision) ->
        store(state, graph)

      is_nil(expected_revision) ->
        {:reply, {:error, "a revision is required to replace a graph"}, state}

      previous && revision(previous) == expected_revision ->
        store(state, graph)

      true ->
        {:reply, {:error, "graph changed since it was read"}, state}
    end
  end

  def handle_call({:create, base, graph}, _from, state) do
    id = AudioFlowUI.GraphEdits.unique(base, Map.keys(state.graphs))

    case prepare(Map.put(graph, "id", id)) do
      {:ok, graph} -> store(state, graph)
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:edit, id, change}, _from, state) do
    with {:ok, graph} <- Map.fetch(state.graphs, id),
         {:ok, edited} <- change.(graph),
         {:ok, graph} <- prepare(Map.put(edited, "id", id)) do
      store(state, graph)
    else
      :error -> {:reply, {:error, :not_found}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:delete, id}, _from, state) do
    if Map.has_key?(state.graphs, id) do
      case File.rm(path(state, id)) do
        result when result in [:ok, {:error, :enoent}] ->
          Phoenix.PubSub.broadcast(AudioFlowUI.PubSub, @topic, {:graph_deleted, id})
          {:reply, :ok, %{state | graphs: Map.delete(state.graphs, id)}}

        {:error, _} ->
          {:reply, {:error, "could not delete the graph file"}, state}
      end
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  defp store(state, graph) do
    if map_size(state.graphs) >= @max_graphs and not Map.has_key?(state.graphs, graph["id"]) do
      {:reply, {:error, "the graph store is full"}, state}
    else
      case save(state, graph) do
        {:ok, state} ->
          Phoenix.PubSub.broadcast(AudioFlowUI.PubSub, @topic, {:graph_saved, graph})
          {:reply, {:ok, graph}, state}

        {:error, _} = error ->
          {:reply, error, state}
      end
    end
  end

  # A temporary file and a rename keep the saved file complete after a crash.
  defp save(state, graph) do
    path = path(state, graph["id"])

    temporary =
      path <> ".tmp-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    with {:ok, data} <- encode(graph),
         :ok <- File.write(temporary, data, [:exclusive]),
         :ok <- File.rename(temporary, path) do
      {:ok, put_in(state.graphs[graph["id"]], graph)}
    else
      {:error, _} ->
        File.rm(temporary)
        {:error, "could not save the graph file"}
    end
  end

  defp encode(graph) do
    case Jason.encode_to_iodata(graph) do
      {:ok, data} ->
        if IO.iodata_length(data) <= @max_bytes,
          do: {:ok, data},
          else: {:error, "a graph file can have at most 256 KiB"}

      {:error, _} ->
        {:error, "the graph must contain valid JSON values"}
    end
  end

  defp path(state, id), do: Path.join(state.dir, id <> ".json")

  defp data_dir,
    do:
      Application.get_env(:audio_flow_ui, :data_dir) ||
        :filename.basedir(:user_data, "audioflow_ui")

  defp demo do
    %{
      "id" => "demo",
      "name" => "Demo voice agent",
      "nodes" => [
        %{"id" => "mic", "type" => "input.audio", "position" => %{"x" => 0, "y" => 0}},
        %{"id" => "keys", "type" => "input.text", "position" => %{"x" => 0, "y" => 200}},
        %{"id" => "stt", "type" => "demo.stt", "position" => %{"x" => 320, "y" => 0}},
        %{"id" => "llm", "type" => "demo.llm", "position" => %{"x" => 640, "y" => 100}},
        %{"id" => "tts", "type" => "demo.tts", "position" => %{"x" => 960, "y" => 100}}
      ],
      "edges" => [
        %{"from" => "mic", "to" => "stt"},
        %{"from" => "keys", "to" => "llm"},
        %{"from" => "stt", "to" => "llm"},
        %{"from" => "llm", "to" => "tts"}
      ]
    }
  end
end
