defmodule AudioFlow.Servings do
  @moduledoc """
  Shared `Nx.Serving` processes that load on first use.

  Graph model nodes name a model; `fetch/2` loads it once and returns the
  serving name for all sessions. Add this module to the inference children:

      config :audio_flow, :inference_children, [AudioFlow.Servings]

  `build` is a function of no arguments that returns an `Nx.Serving`, or
  `{:ok, serving}` or `{:error, reason}`. One load runs for each key, and
  other callers of the same key wait for it. The load runs in a task of the
  registry, so a cancelled or timed-out turn does not stop a download. A
  failed load is not kept, so the next call tries again. A loaded serving
  stays until `release/1` or until it exits. `:max_servings` limits the sum
  of loaded models and loads in progress (default 16, maximum 32). A fetch
  for a new key returns `{:error, :serving_limit}` when all slots are in use.
  Do not keep a serving name after release or after the serving exits.
  """
  use Supervisor

  @loader AudioFlow.Servings.Loader

  def start_link(options \\ []), do: Supervisor.start_link(__MODULE__, options, name: __MODULE__)

  @impl true
  def init(options) do
    Supervisor.init(
      [
        {DynamicSupervisor, name: AudioFlow.Servings.Supervisor, strategy: :one_for_one},
        {Task.Supervisor, name: AudioFlow.Servings.LoadTasks},
        {@loader, options}
      ],
      strategy: :one_for_all
    )
  end

  @doc "Returns `{:ok, serving_name}` or `{:error, reason}`. Waits for the load."
  def fetch(key, build) when is_function(build, 0),
    do: GenServer.call(@loader, {:fetch, key, build}, :infinity)

  @doc "The keys of loaded servings."
  def loaded, do: GenServer.call(@loader, :loaded)

  @doc "Stops an unused serving. Its key loads again on the next fetch."
  def release(key), do: GenServer.call(@loader, {:release, key}, :infinity)
end

defmodule AudioFlow.Servings.Loader do
  @moduledoc false
  use GenServer

  # Nx.Serving requires an atom name and derives two more registered names
  # from it. Neither serving keys nor load attempts can grow this pool.
  @names Enum.map(0..31, &Module.concat(AudioFlow.Servings, "Serving#{&1}"))

  def start_link(options), do: GenServer.start_link(__MODULE__, options, name: __MODULE__)

  @impl true
  def init(options) do
    limit = Keyword.get(options, :max_servings, 16)
    unless is_integer(limit) and limit in 1..32, do: raise(ArgumentError, "invalid serving limit")
    {:ok, %{loaded: %{}, loading: %{}, idle: Enum.take(@names, limit)}}
  end

  @impl true
  def handle_call({:fetch, key, build}, from, state) do
    case state do
      %{loaded: %{^key => %{name: name, pid: pid} = entry}} ->
        if Process.alive?(pid),
          do: {:reply, {:ok, name}, state},
          else: start_load(drop(state, key, entry), key, build, from)

      %{loading: %{^key => load}} ->
        {:noreply, put_in(state.loading[key], %{load | waiters: [from | load.waiters]})}

      _ ->
        start_load(state, key, build, from)
    end
  end

  def handle_call(:loaded, _from, state) do
    keys = for {key, %{pid: pid}} <- state.loaded, Process.alive?(pid), do: key
    {:reply, keys, state}
  end

  def handle_call({:release, key}, _from, state) do
    case Map.get(state.loaded, key) do
      nil ->
        {:reply, {:error, :not_loaded}, state}

      %{pid: pid} = entry ->
        DynamicSupervisor.terminate_child(AudioFlow.Servings.Supervisor, pid)
        {:reply, :ok, drop(state, key, entry)}
    end
  end

  @impl true
  def handle_info({ref, result}, state) do
    case Enum.find(state.loading, fn {_, load} -> load.ref == ref end) do
      {key, load} ->
        Process.demonitor(ref, [:flush])
        state = %{state | loading: Map.delete(state.loading, key)}
        {:noreply, load_result(state, key, load, result)}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _, reason}, state) do
    case Enum.find(state.loading, fn {_, load} -> load.ref == ref end) do
      {key, load} ->
        reply(load, {:error, {:load_exit, reason}})
        {:noreply, recycle(%{state | loading: Map.delete(state.loading, key)}, load.name)}

      nil ->
        {:noreply, drop_monitored(state, ref)}
    end
  end

  defp load_result(state, key, load, {:ok, pid}) do
    if Process.alive?(pid) do
      ref = Process.monitor(pid)
      reply(load, {:ok, load.name})
      put_in(state.loaded[key], %{name: load.name, pid: pid, ref: ref})
    else
      load_result(state, key, load, {:error, :serving_exit})
    end
  end

  defp load_result(state, _key, load, {:error, _} = error) do
    reply(load, error)
    recycle(state, load.name)
  end

  defp drop_monitored(state, ref) do
    case Enum.find(state.loaded, fn {_, entry} -> entry.ref == ref end) do
      {key, entry} -> drop(state, key, entry)
      nil -> state
    end
  end

  defp start_load(%{idle: []} = state, _, _, _),
    do: {:reply, {:error, :serving_limit}, state}

  defp start_load(%{idle: [name | idle]} = state, key, build, from) do
    task = Task.Supervisor.async_nolink(AudioFlow.Servings.LoadTasks, fn -> load(name, build) end)
    load = %{ref: task.ref, name: name, waiters: [from]}
    {:noreply, %{state | loading: Map.put(state.loading, key, load), idle: idle}}
  end

  defp drop(state, key, entry) do
    Process.demonitor(entry.ref, [:flush])
    recycle(%{state | loaded: Map.delete(state.loaded, key)}, entry.name)
  end

  defp recycle(state, name), do: %{state | idle: [name | state.idle]}

  defp reply(load, result), do: Enum.each(load.waiters, &GenServer.reply(&1, result))

  defp load(name, build) do
    serving =
      case build.() do
        %Nx.Serving{} = serving -> {:ok, serving}
        {:ok, %Nx.Serving{}} = ok -> ok
        {:error, _} = error -> error
        other -> {:error, {:invalid_serving, other}}
      end

    with {:ok, serving} <- serving do
      DynamicSupervisor.start_child(
        AudioFlow.Servings.Supervisor,
        Supervisor.child_spec(AudioFlow.Models.child_spec(name, serving), restart: :temporary)
      )
    end
  end
end
