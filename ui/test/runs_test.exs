defmodule AudioFlowUI.RunsTest do
  use ExUnit.Case, async: false
  alias AudioFlowUI.Runs

  defmodule Fixture do
    @behaviour AudioFlow.Graph.Node

    @impl true
    def nodes do
      [
        %{
          type: "fixture.reply",
          title: "Reply",
          description: "Test text output",
          input: :text,
          output: :text,
          options: []
        }
      ]
    end

    @impl true
    def adapter("fixture.reply", _options) do
      owner = Application.fetch_env!(:audio_flow_ui, :run_test_owner)
      {AudioFlow.Adapters.Function, run: &reply(owner, &1, &2)}
    end

    defp reply(owner, "hold", emit) do
      send(owner, {:waiting, self()})

      receive do
        :finish -> emit.("done")
      end
    end

    defp reply(_owner, "stream", emit) do
      Enum.each(1..10, fn _ ->
        emit.("part ")
        Process.sleep(50)
      end)
    end

    defp reply(_owner, text, emit), do: emit.(text)
  end

  setup do
    prior = Application.fetch_env(:audio_flow_ui, :nodes)
    Application.put_env(:audio_flow_ui, :nodes, [AudioFlow.Graph.Nodes.Input, Fixture])
    Application.put_env(:audio_flow_ui, :run_test_owner, self())

    on_exit(fn ->
      Application.delete_env(:audio_flow_ui, :run_test_owner)

      case prior do
        {:ok, nodes} -> Application.put_env(:audio_flow_ui, :nodes, nodes)
        :error -> Application.delete_env(:audio_flow_ui, :nodes)
      end
    end)

    graph = %{
      "nodes" => [
        %{"id" => "in", "type" => "input.text"},
        %{"id" => "out", "type" => "fixture.reply"}
      ],
      "edges" => [%{"from" => "in", "to" => "out"}]
    }

    %{graph: graph}
  end

  test "each output does not extend the run deadline", %{graph: graph} do
    assert {:error, :timeout} = Runs.run_text(graph, "stream", 250)
  end

  test "a fifth graph run is refused until another run ends", %{graph: graph} do
    tasks = for _ <- 1..4, do: Task.async(fn -> Runs.run_text(graph, "hold") end)

    workers =
      for _ <- tasks do
        assert_receive {:waiting, worker}
        worker
      end

    assert {:error, "All graph run slots" <> _} = Runs.run_text(graph, "fast", 250)

    Enum.each(workers, &send(&1, :finish))
    assert Enum.all?(Task.await_many(tasks), &match?({:ok, %{"reply" => "done"}}, &1))
    assert {:ok, %{"reply" => "fast"}} = Runs.run_text(graph, "fast")
  end
end
