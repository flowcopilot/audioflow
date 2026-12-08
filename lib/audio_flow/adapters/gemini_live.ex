defmodule AudioFlow.Adapters.GeminiLive do
  @moduledoc """
  One committed audio turn over Gemini Live v1beta WebSocket.
  Direct callers receive transcript/text deltas and Audio tuples, like OpenAIRealtime.
  Use directly or in Session `:speech_to_speech`; see
  https://flowcopilot.github.io/audioflow/docs/features/providers/.
  """
  @behaviour AudioFlow.Adapter
  alias AudioFlow.Adapters.Options
  alias AudioFlow.Adapters.Providers.Socket

  @impl true
  def validate_options(options) do
    Options.string!(options, :model)
    Options.api_key!(options)
    Options.optional_string!(options, :endpoint)
    Options.text!(options, :instructions)
    Socket.validate_options!(options)
  end

  @impl true
  def run(audio, options, emit) do
    :ok = validate_options(options)
    Socket.audio!(audio, 16_000)

    setup = %{
      model: Keyword.fetch!(options, :model),
      generationConfig: %{responseModalities: ["AUDIO"]},
      inputAudioTranscription: %{},
      outputAudioTranscription: %{},
      realtimeInputConfig: %{automaticActivityDetection: %{disabled: true}}
    }

    setup =
      if options[:instructions],
        do: Map.put(setup, :systemInstruction, %{parts: [%{text: options[:instructions]}]}),
        else: setup

    input =
      Enum.map(
        [
          %{realtimeInput: %{activityStart: %{}}},
          %{
            realtimeInput: %{
              audio: %{mimeType: "audio/pcm;rate=16000", data: Base.encode64(audio.data)}
            }
          },
          %{realtimeInput: %{activityEnd: %{}}}
        ],
        &Socket.json/1
      )

    endpoint =
      Keyword.get(
        options,
        :endpoint,
        "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
      )

    Socket.run(
      endpoint,
      [{"x-goog-api-key", Socket.key(options)}],
      [Socket.json(%{setup: setup})],
      false,
      fn
        %{"setupComplete" => _}, false ->
          {:cont, true, input}

        %{"error" => _}, _ ->
          {:error, :remote_error}

        %{"toolCall" => _}, _ ->
          {:error, :unsupported_tool_call}

        %{"goAway" => _}, _ ->
          {:error, :server_go_away}

        %{"serverContent" => %{"interrupted" => true}}, _ ->
          {:error, :interrupted}

        %{"serverContent" => content}, true ->
          server_content(content, emit)

        %{"serverContent" => _}, false ->
          {:error, :invalid_event}

        _, sent ->
          {:cont, sent, []}
      end,
      options
    )
  end

  defp server_content(content, emit) when is_map(content) do
    with {:ok, input} <- transcription(content["inputTranscription"]),
         {:ok, output} <- transcription(content["outputTranscription"]),
         {:ok, parts} <- parts(content["modelTurn"]),
         done when done in [nil, false, true] <- content["turnComplete"] do
      :ok = emit_transcription(emit, :transcript, input)
      :ok = emit_transcription(emit, :text, output)
      emit_model_turn(parts, done, emit)
    else
      _ -> {:error, :invalid_event}
    end
  end

  defp server_content(_, _), do: {:error, :invalid_event}

  defp emit_transcription(_, _, nil), do: :ok
  defp emit_transcription(emit, kind, text), do: emit.({kind, text})

  defp emit_model_turn(parts, done, emit) do
    with :ok <- stream_parts(parts, emit),
         do: if(done, do: :done, else: {:cont, true, []})
  end

  defp transcription(%{"text" => text}) when is_binary(text), do: {:ok, text}

  defp transcription(fields) when is_map(fields) and not is_map_key(fields, "text"),
    do: {:ok, nil}

  defp transcription(nil), do: {:ok, nil}
  defp transcription(_), do: :error

  defp parts(%{"parts" => parts}) when is_list(parts), do: {:ok, parts}
  defp parts(nil), do: {:ok, []}
  defp parts(_), do: :error

  defp stream_parts(parts, emit) do
    Enum.reduce_while(parts, :ok, fn
      %{"inlineData" => %{"mimeType" => "audio/pcm;rate=24000", "data" => data}}, :ok ->
        case Socket.audio_event(data, 24_000, emit) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end

      %{"inlineData" => _}, _ ->
        {:halt, {:error, :unsupported_audio_format}}

      part, :ok when is_map(part) ->
        {:cont, :ok}

      _, :ok ->
        {:halt, {:error, :invalid_event}}
    end)
  end
end
