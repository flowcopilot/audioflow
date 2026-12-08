defmodule AudioFlow.PacketWorker do
  @moduledoc false
  use GenServer
  alias AudioFlow.OSProcess

  def start_link(options), do: GenServer.start_link(__MODULE__, options)

  def request(worker, data, timeout) when is_integer(timeout) and timeout > 0 do
    GenServer.call(worker, {:request, data, OSProcess.now() + timeout}, timeout + 1000)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :unavailable}
  end

  @impl true
  def init(options) do
    Process.flag(:trap_exit, true)

    state = %{
      executable: Keyword.fetch!(options, :executable) |> Path.expand(),
      args: Keyword.get(options, :args, []),
      startup_timeout: Keyword.get(options, :startup_timeout, 30_000),
      port: nil
    }

    case start(state, state.startup_timeout) do
      {:ok, port} -> {:ok, %{state | port: port}}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:request, data, deadline}, {caller, _}, state) do
    with :ok <- check_request(caller, deadline),
         {:ok, port} <- ready_port(state, deadline) do
      case send_request(port, data, caller, deadline) do
        :ok ->
          monitor = Process.monitor(caller)
          reply = response(port, deadline, monitor)
          Process.demonitor(monitor, [:flush])
          {:reply, reply, %{state | port: if(match?({:ok, _}, reply), do: port)}}

        {:error, _} = error ->
          {:reply, error, %{state | port: port}}
      end
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  @impl true
  def handle_info({port, {:exit_status, _}}, %{port: port} = state),
    do: {:noreply, %{state | port: nil}}

  def handle_info({:EXIT, port, _}, %{port: port} = state),
    do: {:noreply, %{state | port: nil}}

  def handle_info({port, _}, state) when is_port(port), do: {:noreply, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{port: port}) when is_port(port), do: OSProcess.stop(port)
  def terminate(_reason, _state), do: :ok

  defp ready_port(%{port: port}, _deadline) when is_port(port), do: {:ok, port}

  defp ready_port(state, deadline),
    do: start(state, min(OSProcess.remaining(deadline), state.startup_timeout))

  defp start(state, timeout) do
    port = OSProcess.open(state.executable, state.args, [{:packet, 4}])

    receive do
      {^port, {:data, "ready"}} -> {:ok, port}
      {^port, {:exit_status, status}} -> {:error, {:worker_exit, status}}
      {:EXIT, ^port, reason} -> {:error, {:worker_exit, reason}}
    after
      timeout ->
        OSProcess.stop(port)
        {:error, :startup_timeout}
    end
  rescue
    error in [ArgumentError, ErlangError] -> {:error, {:worker_start, Exception.message(error)}}
  end

  defp check_request(caller, deadline) do
    if OSProcess.remaining(deadline) == 0 or not Process.alive?(caller),
      do: {:error, :timeout},
      else: :ok
  end

  defp send_request(port, data, caller, deadline) do
    with :ok <- check_request(caller, deadline) do
      if Port.command(port, data, [:nosuspend]), do: :ok, else: {:error, :busy}
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  defp response(port, deadline, monitor) do
    receive do
      {^port, {:data, response}} ->
        {:ok, response}

      {^port, {:exit_status, status}} ->
        {:error, {:worker_exit, status}}

      {:EXIT, ^port, reason} ->
        {:error, {:worker_exit, reason}}

      {:DOWN, ^monitor, :process, _, _} ->
        OSProcess.stop(port)
        {:error, :cancelled}
    after
      OSProcess.remaining(deadline) ->
        OSProcess.stop(port)
        {:error, :timeout}
    end
  end
end
