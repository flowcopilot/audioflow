defmodule AudioFlowUI.Runs do
  @moduledoc """
  Runs one text turn of a graph and collects its events.

  The calling process owns a new session for the turn and stops it after the
  turn. Each event names its node. Audio, image, and vector events report
  their size, not their data. The reply is the text of the last text nodes:
  those whose text does not go on to another text node.
  """
  alias AudioFlow.Graph
  alias AudioFlow.Text

  @timeout_ms 120_000
  @max_text_bytes 16_384
  @max_events 4_096
  @max_pcm_bytes 8_000_000

  def run_text(graph, text, timeout_ms \\ @timeout_ms) do
    with :ok <- text_input(graph, text), do: run(graph, %Text{data: text}, timeout_ms, 0)
  end

  def run_audio(graph, %AudioFlow.Audio{} = audio, timeout_ms \\ @timeout_ms),
    do: run(graph, audio, timeout_ms, 0)

  def run_browser_text(graph, text) do
    with :ok <- text_input(graph, text),
         do: run(graph, %Text{data: text}, @timeout_ms, @max_pcm_bytes)
  end

  def run_browser_audio(graph, audio), do: run(graph, audio, @timeout_ms, @max_pcm_bytes)

  defp run(graph, input, timeout_ms, pcm_budget)
       when is_integer(timeout_ms) and timeout_ms in 1..@timeout_ms do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    AudioFlowUI.RunLimit.with_slot(fn -> run_graph(graph, input, deadline, pcm_budget) end)
  end

  defp run(_graph, _input, _timeout_ms, _pcm_budget), do: {:error, "Invalid run timeout"}

  defp run_graph(graph, input, deadline, pcm_budget) do
    with :ok <- prerequisites(graph),
         {:ok, options} <- Graph.session_options(graph, AudioFlowUI.catalog()),
         options = limit_options(options),
         {:ok, session} <- AudioFlow.start_session(options) do
      try do
        case AudioFlow.submit(session, input) do
          {:ok, turn} -> collect(session, turn, graph, [], deadline, pcm_budget)
          {:error, reason} -> {:error, reason}
        end
      after
        AudioFlow.stop_session(session)
      end
    end
  rescue
    _ -> {:error, "Could not configure graph; check server profiles and node options"}
  end

  @doc false
  def limit_options(options),
    do: Keyword.update(options, :max_events, 1024, &min(&1, @max_events))

  defp prerequisites(graph) do
    case AudioFlowUI.Prerequisites.errors(graph) do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  defp text_input(graph, text) when is_binary(text) and byte_size(text) in 1..@max_text_bytes do
    case Graph.normalize(graph) do
      %{"nodes" => nodes} when is_list(nodes) ->
        if Enum.any?(nodes, &match?(%{"type" => "input.text"}, &1)),
          do: :ok,
          else: {:error, ["the graph has no text input node"]}

      _ ->
        {:error, ["the graph has no text input node"]}
    end
  end

  defp text_input(_, _), do: {:error, ["text must be 1 to 16384 bytes"]}

  defp collect(session, turn, graph, events, deadline, pcm_budget) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      next_event(session, turn, graph, events, deadline, pcm_budget, remaining)
    end
  end

  defp next_event(session, turn, graph, events, deadline, pcm_budget, remaining) do
    receive do
      {AudioFlow, ^session, ^turn, {status, metrics}} when status in [:done, :cancelled] ->
        {:ok, result(status, events, metrics, graph)}

      {AudioFlow, ^session, ^turn, {:error, _reason, metrics}} ->
        {:ok, Map.put(result(:error, events, metrics, graph), "error", "Graph run failed")}

      {AudioFlow, ^session, ^turn, value} ->
        {serialized, pcm_budget} = keep_pcm(value, event(value), pcm_budget)
        collect(session, turn, graph, [serialized | events], deadline, pcm_budget)
    after
      remaining -> {:error, :timeout}
    end
  end

  defp keep_pcm({:audio, audio, _}, event, budget) when budget > 0 do
    size = min(byte_size(audio.data), budget)
    {Map.put(event, "_pcm", binary_part(audio.data, 0, size)), budget - size}
  end

  defp keep_pcm(_value, event, budget), do: {event, budget}

  defp result(status, events, metrics, graph) do
    events = Enum.reverse(events)
    reply_nodes = reply_nodes(graph)

    %{
      "status" => Atom.to_string(status),
      "reply" =>
        for(
          %{"type" => "text", "text" => text, "node" => node} <- events,
          node in reply_nodes,
          into: "",
          do: text
        ),
      "events" => Enum.map(events, &Map.delete(&1, "_pcm")),
      "audio" => AudioFlowUI.Wave.outputs(events),
      "metrics" => Map.new(metrics, fn {key, value} -> {Atom.to_string(key), value} end)
    }
  end

  # Nodes with text events, except those whose text goes on to another text node.
  defp reply_nodes(graph) do
    graph = Graph.normalize(graph)
    types = Map.new(AudioFlowUI.node_types(), &{&1["type"], &1})
    events = Map.new(graph["nodes"] || [], &{&1["id"], types[&1["type"]]["event"]})
    targets = Enum.group_by(graph["edges"] || [], & &1["from"], & &1["to"])

    for {id, "text"} <- events,
        not Enum.any?(Map.get(targets, id, []), &(events[&1] == "text")),
        do: id
  end

  defp event({kind, value, node}),
    do: Map.merge(%{"node" => node, "type" => Atom.to_string(kind)}, value(kind, value))

  defp value(:audio, audio),
    do: %{"bytes" => byte_size(audio.data), "sample_rate" => audio.sample_rate}

  defp value(:image, image), do: %{"width" => image.width, "height" => image.height}
  defp value(:vector, vector), do: %{"dimensions" => length(vector)}
  defp value(_, text), do: %{"text" => text}
end
