defmodule AudioFlow.OSProcess do
  @moduledoc false

  def open(executable, args, options \\ []) do
    env = Enum.map(cleared_env(), fn {key, nil} -> {String.to_charlist(key), false} end)

    Port.open(
      {:spawn_executable, String.to_charlist(executable)},
      [:binary, :exit_status, args: Enum.map(args, &String.to_charlist/1), env: env] ++ options
    )
  end

  # Closing a port closes its pipes but does not stop a child that is busy
  # computing or ignores EOF. Signal the child before closing the port.
  def stop(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        if kill = System.find_executable("kill") do
          System.cmd(kill, ["-KILL", Integer.to_string(pid)],
            stderr_to_stdout: true,
            env: cleared_env()
          )
        end

      nil ->
        :ok
    end
  after
    close(port)
  end

  defp close(port) do
    if Port.info(port), do: Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp cleared_env do
    for {key, _} <- System.get_env(),
        key not in ["PATH", "LANG", "LC_ALL", "LC_CTYPE"],
        into: %{},
        do: {key, nil}
  end

  def now, do: System.monotonic_time(:millisecond)
  def remaining(deadline), do: max(deadline - now(), 0)
end
