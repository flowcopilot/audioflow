defmodule AudioFlow.ACP do
  @moduledoc """
  A client for the [Agent Client Protocol](https://agentclientprotocol.com)
  (ACP). Any agent that speaks ACP can then answer voice turns without
  being rebuilt in AudioFlow.

  The process starts the agent as a subprocess and speaks newline-delimited
  JSON-RPC to it over stdio. It runs `initialize` and opens one ACP session
  (`session/new`, or `session/load` with `:session_id`) before `start_link/1`
  returns. The agent keeps the conversation, its tools and its MCP servers.
  `AudioFlow.Adapters.ACP` puts the process in a session's `:llm` stage.

      {:ok, agent} =
        AudioFlow.ACP.start_link(
          command: "my-agent",
          args: ["--acp"],
          env: [{"ANTHROPIC_API_KEY", key}]
        )

      AudioFlow.start_session(stt: stt, llm: {AudioFlow.Adapters.ACP, agent: agent}, tts: tts)

  One process holds one ACP session, which is one conversation. Start one for
  each call. Prompts run one at a time. A prompt that arrives while an earlier
  one is still running waits for it. When the process that sent a prompt
  exits, for example a turn task killed by an interruption, the client sends
  `session/cancel` and answers open permission requests with `cancelled`.

  The client offers no file system or terminal methods to the agent. It
  answers `session/request_permission` with the `:permission` option and every
  other agent request with a JSON-RPC "method not found" error.

  The subprocess gets only `PATH` and the locale from this node, plus `:env`.
  Agents often need `HOME` and an API key there. `start_link/1` lists the
  options.
  """
  use GenServer
  require Logger
  alias AudioFlow.OSProcess

  @protocol_version 1
  # Bytes per port read. Longer lines arrive in parts and are joined, up to
  # `:max_message_bytes`.
  @line_bytes 65_536

  @schema [
    command: [
      type: :string,
      required: true,
      doc: "The agent executable: an absolute path or a name on `PATH`."
    ],
    args: [type: {:list, :string}, default: [], doc: "Arguments of the agent executable."],
    cwd: [
      type: :string,
      doc:
        "Working directory of the agent and of its ACP session. Defaults to the current directory."
    ],
    env: [
      type: {:list, {:tuple, [:string, :string]}},
      default: [],
      doc: "Environment variables `{name, value}` that the agent gets in addition to `PATH`."
    ],
    mcp_servers: [
      type: {:list, :map},
      default: [],
      doc: "MCP server configurations in ACP form, passed to the agent with the session."
    ],
    session_id: [
      type: :string,
      doc:
        "Load this earlier ACP session with `session/load` in place of a new one. " <>
          "Start fails when the agent cannot load sessions."
    ],
    permission: [
      type: {:or, [{:in, [:allow, :reject]}, {:fun, 1}]},
      default: :reject,
      doc:
        "Answer to tool permission requests. `:reject` and `:allow` pick the matching option " <>
          "of the agent. A one-argument function gets `%{tool_call: map, options: list}` and " <>
          "returns `:allow`, `:reject`, `{:select, option_id}` or `:cancel`. It runs in this " <>
          "process and must return quickly."
    ],
    startup_timeout_ms: [
      type: :pos_integer,
      default: 60_000,
      doc: "Time for the agent to start, initialize and open its session."
    ],
    max_message_bytes: [
      type: :pos_integer,
      default: 4_194_304,
      doc: "Largest JSON-RPC message from the agent."
    ],
    name: [type: :any, doc: "A `GenServer` name for the process."]
  ]

  @typedoc "A running ACP client: a pid or a registered name."
  @type agent :: GenServer.server()

  @doc """
  Starts the agent and opens its ACP session. Returns `{:error, reason}` when
  the executable is missing, the agent exits, speaks another protocol version
  or does not answer within `:startup_timeout_ms`.

  ## Options

  #{NimbleOptions.docs(@schema)}
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    options =
      case NimbleOptions.validate(options, @schema) do
        {:ok, options} ->
          options

        {:error, error} ->
          raise ArgumentError, "invalid ACP options: " <> Exception.message(error)
      end

    {name, options} = Keyword.pop(options, :name)
    GenServer.start_link(__MODULE__, options, if(name, do: [name: name], else: []))
  end

  @doc "The ACP session ID. Store it to load the conversation again with `:session_id`."
  @spec session_id(agent()) :: String.t()
  def session_id(agent), do: GenServer.call(agent, :session_id)

  @doc "The agent's `agentInfo` from `initialize`, or `nil` when it sent none."
  @spec agent_info(agent()) :: map() | nil
  def agent_info(agent), do: GenServer.call(agent, :agent_info)

  @doc """
  Sends a text prompt. Returns `{:ok, ref}`, where `ref` also monitors the
  client. The caller then receives `{:acp, ref, event}` messages:

    * `{:text, text, message_id}`: a chunk of the agent's reply. `message_id`
      is `nil` when the agent sends none.
    * `:tool_call`: the agent started a tool call.
    * `{:done, stop_reason}`: the prompt ended, for example with `"end_turn"`.
    * `{:error, reason}`: the agent answered the prompt with an error.

  A `{:DOWN, ref, ...}` message means the client stopped.
  """
  @spec prompt(agent(), String.t()) :: {:ok, reference()} | {:error, :noproc}
  def prompt(agent, text) when is_binary(text) do
    case GenServer.whereis(agent) do
      pid when is_pid(pid) ->
        ref = Process.monitor(pid)

        try do
          :ok = GenServer.call(pid, {:prompt, text, ref})
          {:ok, ref}
        catch
          :exit, _ ->
            Process.demonitor(ref, [:flush])
            {:error, :noproc}
        end

      _ ->
        {:error, :noproc}
    end
  end

  @doc """
  Cancels the prompt of `ref`: the agent gets `session/cancel` when the prompt
  is running, and a waiting prompt is dropped. No more events arrive for it.
  """
  @spec cancel(agent(), reference()) :: :ok
  def cancel(agent, ref), do: GenServer.cast(agent, {:cancel, ref})

  @impl true
  def init(options) do
    Process.flag(:trap_exit, true)
    command = options[:command]

    executable =
      if Path.type(command) == :absolute, do: command, else: System.find_executable(command)

    cwd = Path.expand(options[:cwd] || File.cwd!())

    cond do
      executable == nil or not File.regular?(executable) ->
        {:stop, {:executable_not_found, command}}

      not File.dir?(cwd) ->
        {:stop, {:invalid_cwd, cwd}}

      true ->
        port =
          OSProcess.open(executable, options[:args],
            line: @line_bytes,
            cd: String.to_charlist(cwd),
            env: options[:env]
          )

        state = %{
          port: port,
          buffer: [],
          buffer_bytes: 0,
          max_message_bytes: options[:max_message_bytes],
          next_id: 0,
          permission: options[:permission],
          session_id: nil,
          agent_info: nil,
          turn: nil,
          queue: []
        }

        case handshake(state, options, cwd) do
          {:ok, state} ->
            {:ok, state}

          {:error, reason} ->
            OSProcess.stop(port)
            {:stop, reason}
        end
    end
  end

  defp handshake(state, options, cwd) do
    deadline = OSProcess.now() + options[:startup_timeout_ms]

    params = %{
      protocolVersion: @protocol_version,
      clientCapabilities: %{fs: %{readTextFile: false, writeTextFile: false}, terminal: false},
      clientInfo: %{name: "audioflow", title: "AudioFlow", version: version()}
    }

    with {:ok, init, state} <- request_sync(state, "initialize", params, deadline),
         :ok <- check_version(init),
         {:ok, state} <- open_session(state, init, options, cwd, deadline) do
      {:ok, %{state | agent_info: init["agentInfo"]}}
    end
  end

  defp check_version(%{"protocolVersion" => @protocol_version}), do: :ok
  defp check_version(%{"protocolVersion" => other}), do: {:error, {:protocol_version, other}}
  defp check_version(_), do: {:error, :invalid_initialize_response}

  defp open_session(state, init, options, cwd, deadline) do
    params = %{cwd: cwd, mcpServers: options[:mcp_servers]}

    case options[:session_id] do
      nil ->
        case request_sync(state, "session/new", params, deadline) do
          {:ok, %{"sessionId" => id}, state} when is_binary(id) ->
            {:ok, %{state | session_id: id}}

          {:ok, _, _} ->
            {:error, :invalid_session_response}

          error ->
            error
        end

      id ->
        load_session(state, init, Map.put(params, :sessionId, id), deadline)
    end
  end

  # The agent replays the conversation as session/update notifications before
  # it answers. No prompt is running, so the client drops them.
  defp load_session(state, %{"agentCapabilities" => %{"loadSession" => true}}, params, deadline) do
    case request_sync(state, "session/load", params, deadline) do
      {:ok, _, state} -> {:ok, %{state | session_id: params.sessionId}}
      error -> error
    end
  end

  defp load_session(_state, _init, _params, _deadline), do: {:error, :load_session_unsupported}

  defp request_sync(state, method, params, deadline) do
    {id, state} = send_request(state, method, params)
    await(state, method, id, deadline)
  end

  defp await(%{port: port} = state, method, id, deadline) do
    receive do
      {^port, {:data, data}} ->
        case read(state, data) do
          {:ok, %{"id" => ^id} = message, state} when not is_map_key(message, "method") ->
            case message do
              %{"result" => result} -> {:ok, result, state}
              %{"error" => error} -> {:error, {:agent_error, method, error}}
              _ -> {:error, {:invalid_response, method}}
            end

          {:ok, message, state} ->
            await(handle_message(state, message), method, id, deadline)

          {:error, reason} ->
            {:error, reason}
        end

      {^port, {:exit_status, status}} ->
        {:error, {:agent_exit, status}}
    after
      OSProcess.remaining(deadline) -> {:error, :startup_timeout}
    end
  end

  @impl true
  def handle_call(:session_id, _from, state), do: {:reply, state.session_id, state}
  def handle_call(:agent_info, _from, state), do: {:reply, state.agent_info, state}

  def handle_call({:prompt, text, ref}, {pid, _}, state) do
    entry = %{ref: ref, pid: pid, monitor: Process.monitor(pid), text: text}
    {:reply, :ok, next_turn(%{state | queue: state.queue ++ [entry]})}
  end

  @impl true
  def handle_cast({:cancel, ref}, state), do: {:noreply, cancel_turn(state, &(&1.ref == ref))}

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    case read(state, data) do
      {:ok, nil, state} -> {:noreply, state}
      {:ok, message, state} -> {:noreply, handle_message(state, message)}
      {:error, reason} -> {:stop, reason, state}
    end
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state),
    do: {:stop, {:agent_exit, status}, state}

  def handle_info({:DOWN, monitor, :process, _, _}, state),
    do: {:noreply, cancel_turn(state, &(&1.monitor == monitor))}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: OSProcess.stop(state.port)

  # Drops a waiting prompt, or cancels the running one. The running prompt
  # stays until the agent answers it, so the next prompt waits for that.
  defp cancel_turn(state, match?) do
    {dropped, queue} = Enum.split_with(state.queue, match?)
    Enum.each(dropped, &Process.demonitor(&1.monitor, [:flush]))
    state = %{state | queue: queue}

    case state.turn do
      %{cancelled?: false} = turn ->
        if match?.(turn) do
          Process.demonitor(turn.monitor, [:flush])
          notify(state, "session/cancel", %{sessionId: state.session_id})
          %{state | turn: %{turn | cancelled?: true}}
        else
          state
        end

      _ ->
        state
    end
  end

  defp next_turn(%{turn: nil, queue: [entry | queue]} = state) do
    prompt = [%{type: "text", text: entry.text}]

    {id, state} =
      send_request(state, "session/prompt", %{sessionId: state.session_id, prompt: prompt})

    turn = entry |> Map.delete(:text) |> Map.merge(%{id: id, cancelled?: false})
    %{state | turn: turn, queue: queue}
  end

  defp next_turn(state), do: state

  # A response to the running prompt.
  defp handle_message(%{turn: %{id: id} = turn} = state, %{"id" => id} = message)
       when not is_map_key(message, "method") do
    unless turn.cancelled? do
      Process.demonitor(turn.monitor, [:flush])

      case message do
        %{"result" => %{"stopReason" => reason}} -> send_event(turn, {:done, reason})
        %{"error" => error} -> send_event(turn, {:error, {:agent_error, error}})
        _ -> send_event(turn, {:error, :invalid_prompt_response})
      end
    end

    next_turn(%{state | turn: nil})
  end

  defp handle_message(state, %{"id" => id, "method" => method} = message) do
    reply =
      case method do
        "session/request_permission" ->
          %{result: %{outcome: permission(state, message["params"] || %{})}}

        _ ->
          %{error: %{code: -32_601, message: "Method not found"}}
      end

    write(state, Map.merge(%{jsonrpc: "2.0", id: id}, reply))
    state
  end

  defp handle_message(state, %{"method" => "session/update", "params" => params}) do
    with %{turn: %{cancelled?: false} = turn, session_id: session} <- state,
         %{"sessionId" => ^session, "update" => update} <- params do
      update(turn, update)
    end

    state
  end

  # Responses to cancelled prompts and notifications the client does not use.
  defp handle_message(state, _message), do: state

  defp update(turn, %{"sessionUpdate" => "agent_message_chunk"} = update) do
    case update["content"] do
      %{"type" => "text", "text" => text} when is_binary(text) ->
        send_event(turn, {:text, text, update["messageId"]})

      _ ->
        :ok
    end
  end

  defp update(turn, %{"sessionUpdate" => "tool_call"}), do: send_event(turn, :tool_call)
  defp update(_turn, _update), do: :ok

  defp send_event(turn, event), do: send(turn.pid, {:acp, turn.ref, event})

  defp permission(%{turn: %{cancelled?: false}} = state, params) do
    options = if is_list(params["options"]), do: params["options"], else: []

    option =
      case decide(state.permission, %{tool_call: params["toolCall"], options: options}) do
        :allow -> option(options, ["allow_once", "allow_always"])
        :reject -> option(options, ["reject_once", "reject_always"])
        {:select, id} -> Enum.find(options, &(&1["optionId"] == id))
        _ -> nil
      end

    case option do
      %{"optionId" => id} -> %{outcome: "selected", optionId: id}
      _ -> %{outcome: "cancelled"}
    end
  end

  defp permission(_state, _params), do: %{outcome: "cancelled"}

  defp decide(decision, _request) when decision in [:allow, :reject], do: decision

  defp decide(fun, request) do
    fun.(request)
  rescue
    error ->
      Logger.error("AudioFlow.ACP permission function raised #{inspect(error.__struct__)}")
      :reject
  end

  defp option(options, kinds) do
    Enum.find_value(kinds, fn kind -> Enum.find(options, &(&1["kind"] == kind)) end)
  end

  # Port reads come in lines of at most @line_bytes, so a long message arrives
  # as :noeol parts that are joined here.
  defp read(state, {:noeol, part}) do
    bytes = state.buffer_bytes + byte_size(part)

    if bytes > state.max_message_bytes,
      do: {:error, :message_too_large},
      else: {:ok, nil, %{state | buffer: [state.buffer, part], buffer_bytes: bytes}}
  end

  defp read(state, {:eol, part}) do
    line = IO.iodata_to_binary([state.buffer, part])
    state = %{state | buffer: [], buffer_bytes: 0}

    cond do
      byte_size(line) > state.max_message_bytes ->
        {:error, :message_too_large}

      String.trim(line) == "" ->
        {:ok, nil, state}

      true ->
        case JSON.decode(line) do
          {:ok, message} when is_map(message) ->
            {:ok, message, state}

          _ ->
            # The line can hold anything the agent printed; log only its size.
            Logger.warning("AudioFlow.ACP skipped a #{byte_size(line)}-byte non-JSON-RPC line")
            {:ok, nil, state}
        end
    end
  end

  defp send_request(state, method, params) do
    id = state.next_id
    write(state, %{jsonrpc: "2.0", id: id, method: method, params: params})
    {id, %{state | next_id: id + 1}}
  end

  defp notify(state, method, params),
    do: write(state, %{jsonrpc: "2.0", method: method, params: params})

  # JSON escapes newlines in strings, so each message is one line.
  defp write(state, message), do: Port.command(state.port, [JSON.encode_to_iodata!(message), ?\n])

  defp version do
    case Application.spec(:audio_flow, :vsn) do
      nil -> "0.0.0"
      vsn -> List.to_string(vsn)
    end
  end
end
