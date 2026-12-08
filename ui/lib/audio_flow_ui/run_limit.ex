defmodule AudioFlowUI.RunLimit do
  @moduledoc false
  use GenServer

  @max_runs 4

  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  def with_slot(run) do
    case GenServer.call(__MODULE__, :acquire) do
      {:ok, ref} ->
        try do
          run.()
        after
          GenServer.call(__MODULE__, {:release, ref})
        end

      :busy ->
        {:error, "All graph run slots are in use. Try again when a run ends."}
    end
  end

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call(:acquire, {caller, _}, state) when map_size(state) < @max_runs do
    ref = Process.monitor(caller)
    {:reply, {:ok, ref}, Map.put(state, ref, caller)}
  end

  def handle_call(:acquire, _, state), do: {:reply, :busy, state}

  def handle_call({:release, ref}, _, state) do
    Process.demonitor(ref, [:flush])
    {:reply, :ok, Map.delete(state, ref)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state), do: {:noreply, Map.delete(state, ref)}
end
