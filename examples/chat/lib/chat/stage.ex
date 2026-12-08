defmodule Chat.Stage do
  @moduledoc "Session adapter that runs the current model of one stage, so model switches keep the session."
  @behaviour AudioFlow.Adapter

  @impl true
  def run(input, options, emit), do: Chat.Engine.run(Keyword.fetch!(options, :stage), input, emit)

  def session_options do
    [
      stt: {__MODULE__, stage: :stt},
      llm: {__MODULE__, stage: :llm},
      tts: {__MODULE__, stage: :tts},
      history: true,
      timeout_ms: 120_000,
      max_events: 4096
    ]
  end
end
