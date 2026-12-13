defmodule AudioFlow.Adapters.ACP do
  @moduledoc """
  LLM stage adapter for an agent that speaks the Agent Client Protocol,
  through a running `AudioFlow.ACP` client.

      llm: {AudioFlow.Adapters.ACP, agent: agent}

  Each turn sends the user's words as one ACP prompt and speaks the agent's
  reply, grouped into sentences with `AudioFlow.TextChunks`. Text before a
  tool call is spoken before the tool runs. The agent keeps the conversation,
  so session history is not needed. With history the prompt is the last user
  message. An interruption cancels the agent's prompt.

  ## Options

    * `:agent` (required): the `AudioFlow.ACP` pid or registered name.
    * `:max_text_bytes`: largest reply in one turn. Default 16384. A longer
      reply cancels the prompt and fails the turn with `:text_too_large`.
  """
  @behaviour AudioFlow.Adapter
  alias AudioFlow.ACP
  alias AudioFlow.Adapters.Options
  alias AudioFlow.TextChunks

  @space [" ", "\n", "\t"]

  @impl true
  def validate_options(options) do
    Options.known!(options, [:agent, :max_text_bytes])

    case Keyword.fetch(options, :agent) do
      {:ok, agent} when is_pid(agent) or (is_atom(agent) and agent not in [nil, true, false]) ->
        :ok

      {:ok, {:global, _}} ->
        :ok

      {:ok, {:via, module, _}} when is_atom(module) ->
        :ok

      {:ok, _} ->
        raise ArgumentError, "agent must be a pid or a registered name"

      :error ->
        raise ArgumentError, "agent is required"
    end

    Options.positive!(options, :max_text_bytes, 16_384)
    :ok
  end

  @impl true
  def run(input, options, emit) do
    :ok = validate_options(options)
    agent = Keyword.fetch!(options, :agent)

    case ACP.prompt(agent, prompt_text(input)) do
      {:ok, ref} ->
        state = %{
          ref: ref,
          emit: emit,
          limit: Options.positive!(options, :max_text_bytes, 16_384),
          pending: "",
          bytes: 0,
          text?: false,
          message: nil,
          boundary?: false,
          space?: true
        }

        try do
          receive_reply(state)
        after
          ACP.cancel(agent, ref)
          Process.demonitor(ref, [:flush])
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp prompt_text(text) when is_binary(text), do: text

  defp prompt_text(messages) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{role: role, content: content} when role in [:user, "user"] and is_binary(content) ->
        content

      %{"role" => "user", "content" => content} when is_binary(content) ->
        content

      _ ->
        nil
    end) || raise(ArgumentError, "ACP input has no user message")
  end

  defp prompt_text(_input), do: raise(ArgumentError, "ACP input must be text or messages")

  defp receive_reply(%{ref: ref} = state) do
    receive do
      {:acp, ^ref, {:text, text, message}} ->
        case text(state, text, message) do
          {:ok, state} -> receive_reply(state)
          error -> error
        end

      {:acp, ^ref, :tool_call} ->
        receive_reply(%{flush(state) | boundary?: true})

      {:acp, ^ref, {:done, "cancelled"}} ->
        {:error, :cancelled}

      {:acp, ^ref, {:done, reason}} ->
        flush(state)
        if state.text?, do: :ok, else: {:error, {:empty_response, reason}}

      {:acp, ^ref, {:error, reason}} ->
        {:error, reason}

      {:DOWN, ^ref, :process, _, reason} ->
        {:error, {:agent_down, reason}}
    end
  end

  # Text from separate agent messages, for example before and after a tool
  # call, gets a space between them when neither side has one.
  defp text(state, text, message) do
    text = separate(state, text, message)
    bytes = state.bytes + byte_size(text)

    if bytes > state.limit do
      {:error, :text_too_large}
    else
      {sentences, pending} = TextChunks.push(state.pending, text)
      Enum.each(sentences, fn sentence -> :ok = state.emit.(sentence) end)

      {:ok,
       %{
         state
         | pending: pending,
           bytes: bytes,
           text?: state.text? or String.trim(text) != "",
           message: message || state.message,
           boundary?: false,
           space?: if(text == "", do: state.space?, else: String.ends_with?(text, @space))
       }}
    end
  end

  defp separate(state, text, message) do
    boundary? = state.boundary? or (state.message != nil and message != state.message)

    if boundary? and not state.space? and not String.starts_with?(text, @space),
      do: " " <> text,
      else: text
  end

  defp flush(%{pending: ""} = state), do: state

  defp flush(state) do
    :ok = state.emit.(state.pending)
    %{state | pending: ""}
  end
end
