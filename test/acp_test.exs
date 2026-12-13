defmodule AudioFlow.ACPTest do
  use ExUnit.Case, async: true
  # The fake agent prints a non-JSON line first, which the client logs.
  @moduletag :capture_log
  alias AudioFlow.ACP
  alias AudioFlow.Adapters.ACP, as: Adapter
  alias AudioFlow.Adapters.Demo
  alias AudioFlow.Text

  @agent Path.expand("fixtures/acp_agent", __DIR__)

  defp agent(options \\ []) do
    args = Keyword.get(options, :args, [])

    options =
      [command: @agent, args: args]
      |> Keyword.merge(Keyword.delete(options, :args))

    start_supervised!({ACP, options}, id: make_ref())
  end

  defp session(agent, options \\ []) do
    {:ok, session} =
      Demo.options()
      |> Keyword.put(:llm, {Adapter, agent: agent})
      |> Keyword.merge(options)
      |> AudioFlow.start_session()

    on_exit(fn -> if Process.alive?(session), do: AudioFlow.stop_session(session) end)
    session
  end

  defp texts(session, turn, acc \\ []) do
    receive do
      {AudioFlow, ^session, ^turn, {:text, text}} -> texts(session, turn, [text | acc])
      {AudioFlow, ^session, ^turn, {:done, _}} -> {:done, Enum.reverse(acc)}
      {AudioFlow, ^session, ^turn, {:error, reason, _}} -> {:error, reason, Enum.reverse(acc)}
    after
      10_000 -> flunk("no turn result")
    end
  end

  test "a voice session speaks the agent's reply in sentences and the agent keeps the conversation" do
    agent = agent()
    assert %{"name" => "fake-agent"} = ACP.agent_info(agent)
    assert ACP.session_id(agent) == "sess_1"
    session = session(agent, history: true)

    {:ok, turn} = AudioFlow.submit(session, %Text{data: "hello"})
    assert texts(session, turn) == {:done, ["Turn 1: you said hello. ", "Bye."]}

    {:ok, turn} = AudioFlow.submit(session, %Text{data: "again"})
    assert texts(session, turn) == {:done, ["Turn 2: you said again. ", "Bye."]}
  end

  test "agent requests get method-not-found, and permission follows the :permission option" do
    session = session(agent())
    {:ok, turn} = AudioFlow.submit(session, %Text{data: "tool"})
    # The text before the tool call is spoken before the tool runs.
    assert texts(session, turn) ==
             {:done, ["Let me check", " Read failed -32601, permission no."]}

    owner = self()

    permission = fn request ->
      send(owner, {:permission, request})
      {:select, "yes"}
    end

    session = session(agent(permission: permission))
    {:ok, turn} = AudioFlow.submit(session, %Text{data: "tool"})
    assert {:done, [_, " Read failed -32601, permission yes."]} = texts(session, turn)
    assert_received {:permission, %{tool_call: %{"toolCallId" => "c1"}, options: [_, _]}}
  end

  test "an interrupted turn cancels the agent's prompt and the next prompt waits for it" do
    agent = agent()
    session = session(agent)
    {:ok, turn} = AudioFlow.submit(session, %Text{data: "hang"})
    assert_receive {AudioFlow, ^session, ^turn, {:text, "Thinking. "}}
    assert :ok = AudioFlow.cancel(session)
    assert_receive {AudioFlow, ^session, ^turn, {:cancelled, _}}

    # The fake agent raises on a prompt that overlaps the cancelled one.
    {:ok, turn} = AudioFlow.submit(session, %Text{data: "next"})
    assert {:done, ["Turn 2: you said next. ", "Bye."]} = texts(session, turn)
  end

  test "agent errors and empty replies fail the turn" do
    session = session(agent())
    {:ok, turn} = AudioFlow.submit(session, %Text{data: "fail"})

    assert {:error, {:adapter_error, Adapter, {:agent_error, %{"message" => "boom"}}}, []} =
             texts(session, turn)

    {:ok, turn} = AudioFlow.submit(session, %Text{data: "silent"})

    assert {:error, {:adapter_error, Adapter, {:empty_response, "end_turn"}}, []} =
             texts(session, turn)
  end

  test "session/load resumes a stored session and skips the replayed history" do
    agent = agent(args: ["--loadable"], session_id: "sess_old")
    assert ACP.session_id(agent) == "sess_old"
    session = session(agent)
    {:ok, turn} = AudioFlow.submit(session, %Text{data: "back"})
    assert texts(session, turn) == {:done, ["Turn 2: you said back. ", "Bye."]}
  end

  test "start fails for a missing executable, another protocol version or no session/load" do
    Process.flag(:trap_exit, true)

    assert {:error, {:executable_not_found, "no-such-acp-agent"}} =
             ACP.start_link(command: "no-such-acp-agent")

    assert {:error, {:protocol_version, 2}} =
             ACP.start_link(command: @agent, args: ["--version", "2"])

    assert {:error, :load_session_unsupported} =
             ACP.start_link(command: @agent, session_id: "sess_old")
  end

  test "adapter options are checked when the session starts" do
    assert_raise ArgumentError, ~r/:llm adapter: agent is required/, fn ->
      AudioFlow.start_session(Keyword.put(Demo.options(), :llm, {Adapter, []}))
    end
  end
end
