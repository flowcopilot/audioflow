if System.get_env("AUDIOFLOW_ML") == "1" do
  defmodule AudioFlow.GraphModelsTest do
    use ExUnit.Case, async: false
    alias AudioFlow.Graph
    alias AudioFlow.Graph.Nodes.Models
    alias AudioFlow.Servings
    alias AudioFlow.Text

    setup tags do
      start_supervised!({Servings, max_servings: tags[:max_servings] || 16})
      :ok
    end

    defp doubler, do: Nx.Serving.jit(&Nx.multiply(&1, 2), compiler: EXLA)

    defp double(name, number),
      do: Nx.Serving.batched_run(name, Nx.Batch.stack([Nx.tensor([number])])) |> Nx.to_flat_list()

    test "concurrent fetches share one load, and the serving is shared" do
      parent = self()

      build = fn ->
        send(parent, :building)
        Process.sleep(50)
        doubler()
      end

      [{:ok, name}, {:ok, name}] =
        [
          Task.async(fn -> Servings.fetch(:double, build) end),
          Task.async(fn -> Servings.fetch(:double, build) end)
        ]
        |> Task.await_many()

      assert_received :building
      refute_received :building
      assert double(name, 3) == [6.0]
      assert {:ok, ^name} = Servings.fetch(:double, build)
      assert Servings.loaded() == [:double]

      assert :ok = Servings.release(:double)
      assert Servings.loaded() == []
    end

    @tag :capture_log
    test "a failed load is reported and tried again on the next fetch" do
      assert {:error, :offline} = Servings.fetch(:flaky, fn -> {:error, :offline} end)
      assert {:error, {:load_exit, _}} = Servings.fetch(:flaky, fn -> raise "no weights" end)
      assert {:ok, _} = Servings.fetch(:flaky, &doubler/0)
    end

    @tag max_servings: 1
    test "reclaims the bounded serving slot after a crash and explicit release" do
      assert {:ok, name} = Servings.fetch(:first, &doubler/0)
      assert {:error, :serving_limit} = Servings.fetch(:second, &doubler/0)
      pid = Process.whereis(name)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      # Wait for the Nx supervisor to finish stopping before asking for a reload.
      supervisor = Module.safe_concat(name, "Supervisor")
      ref = Process.monitor(supervisor)
      assert_receive {:DOWN, ^ref, :process, {^supervisor, _}, _}
      assert {:ok, name} = Servings.fetch(:first, &doubler/0)
      assert double(name, 7) == [14.0]
      assert :ok = Servings.release(:first)
      assert {:ok, replacement} = Servings.fetch(:second, &doubler/0)
      assert double(replacement, 3) == [6.0]
    end

    @tag :capture_log
    test "a loader restart stops its existing servings" do
      assert {:ok, original} = Servings.fetch(:first, &doubler/0)
      pid = Process.whereis(original)
      ref = Process.monitor(pid)
      Process.exit(Process.whereis(Servings.Loader), :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}

      assert Enum.any?(Supervisor.which_children(Servings), fn
               {Servings.Loader, pid, :worker, _} -> is_pid(pid)
               _ -> false
             end)

      assert Servings.loaded() == []
      assert {:ok, name} = Servings.fetch(:first, &doubler/0)
      assert double(name, 5) == [10.0]
    end

    test "every model node type has a valid spec and adapter" do
      catalog = Graph.catalog([Graph.Nodes.Input, Models])

      for spec <- Graph.node_types(catalog), spec.input != nil do
        options =
          for option <- spec.options, into: %{} do
            {option.name, Map.get(option, :default, "x")}
          end

        case Models.adapter(spec.type, options) do
          # Speech recognition uses the common local STT adapter.
          {AudioFlow.STT.Bumblebee, adapter} ->
            assert {_, _} =
                     AudioFlow.STT.split_options!(Keyword.take(adapter, [:model, :language]))

          {AudioFlow.Graph.ModelAdapter, adapter} ->
            assert is_function(adapter[:build], 0)
        end
      end

      # British voices share one serving with British English phonemes.
      key = fn voice ->
        {_, options} = Models.adapter("kokoro.tts", %{voice: voice})
        options[:key]
      end

      assert key.("bf_emma") == key.("bm_george")
      assert key.("bf_emma") != key.("af_heart")
    end

    @tag :model
    @tag timeout: 600_000
    test "a text graph replies with Qwen3 and embeds the message" do
      graph = %{
        "nodes" => [
          %{"id" => "in", "type" => "input.text"},
          %{"id" => "llm", "type" => "qwen3.llm", "options" => %{"max_new_tokens" => 24}},
          %{"id" => "embed", "type" => "text.embedding"}
        ],
        "edges" => [%{"from" => "in", "to" => "llm"}, %{"from" => "in", "to" => "embed"}],
        "settings" => %{"timeout_ms" => 600_000}
      }

      catalog = Graph.catalog([Graph.Nodes.Input, Models])
      {:ok, options} = Graph.session_options(graph, catalog)
      {:ok, session} = AudioFlow.start_session(options)
      {:ok, turn} = AudioFlow.submit(session, %Text{data: "Say hello."})

      assert_receive {AudioFlow, ^session, ^turn, {:text, text, "llm"}}, 600_000
      assert String.trim(text) != ""
      assert_receive {AudioFlow, ^session, ^turn, {:vector, vector, "embed"}}, 600_000
      # Exact size check.
      # credo:disable-for-next-line ExSlop.Check.Refactor.LengthComparison
      assert length(vector) == 384
      assert_receive {AudioFlow, ^session, ^turn, {:done, _}}, 600_000
    end
  end
end
