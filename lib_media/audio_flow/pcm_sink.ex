defmodule AudioFlow.PCMSink do
  @moduledoc """
  Membrane ingress for mono s16le buffers.

  With `vad`, input buffers are audio chunks. Speech confirmation cancels
  the active turn and notifies the parent to flush playback. Endpoint detection
  submits a complete utterance. Without `vad`, each buffer is one utterance.
  Busy input is reported to the parent; it is not queued.

  Set `async_turn: true` in `voice_input` (with a `:turn_detector`) to run
  semantic turn checks without blocking the element. The sink routes the check's
  messages itself; the utterance is submitted when the check resolves, with the
  event order documented in `AudioFlow.VoiceInput`.
  """
  use Membrane.Sink

  def_options(
    session: [spec: pid()],
    vad: [spec: {module(), keyword()} | nil, default: nil],
    voice_input: [spec: keyword(), default: []]
  )

  def_input_pad(:input,
    accepted_format: %Membrane.RawAudio{sample_format: :s16le, channels: 1},
    flow_control: :auto
  )

  @impl true
  def handle_init(_ctx, options) do
    input = if options.vad, do: AudioFlow.VoiceInput.new(options.vad, options.voice_input)
    {[], %{session: options.session, rate: nil, input: input, reference: <<>>}}
  end

  @impl true
  def handle_parent_notification({:audio_flow_reference, _audio}, _ctx, %{input: nil} = state),
    do: {[], state}

  def handle_parent_notification(
        {:audio_flow_reference, _audio},
        _ctx,
        %{input: %{preprocessor: nil}} = state
      ),
      do: {[], state}

  def handle_parent_notification({:audio_flow_reference, %AudioFlow.Audio{} = audio}, _ctx, state) do
    # The VAD rate is known before the first Membrane stream format arrives.
    rate = state.input.rate

    unless AudioFlow.Audio.valid?(audio) and audio.sample_rate == rate and
             byte_size(state.reference) + byte_size(audio.data) <= rate * 2,
           do:
             raise(
               ArgumentError,
               "reference must match input rate and queue must not exceed one second"
             )

    {[], %{state | reference: queue_reference(state, audio)}}
  end

  defp queue_reference(%{input: %{preprocessor: preprocessor}} = state, audio)
       when preprocessor != nil,
       do: state.reference <> audio.data

  defp queue_reference(_state, _audio), do: <<>>

  @impl true
  def handle_stream_format(:input, format, _ctx, state) do
    if state.input && state.input.rate != format.sample_rate,
      do: raise(ArgumentError, "resample audio to #{state.input.rate} Hz before VAD")

    {[], %{state | rate: format.sample_rate}}
  end

  @impl true
  def handle_buffer(:input, buffer, _ctx, state) do
    audio = %AudioFlow.Audio{data: buffer.payload, sample_rate: state.rate}

    {events, state} = capture(audio, state)
    {dispatch(events, state.session), state}
  end

  @impl true
  def handle_info(message, _ctx, %{input: %AudioFlow.VoiceInput{} = input} = state) do
    case AudioFlow.VoiceInput.handle_info(input, message) do
      {:ok, events, input} -> {dispatch(events, state.session), %{state | input: input}}
      :unknown -> {[], state}
    end
  end

  def handle_info(_message, _ctx, state), do: {[], state}

  @impl true
  def handle_end_of_stream(:input, _ctx, %{input: nil} = state), do: {[], state}

  def handle_end_of_stream(:input, _ctx, state) do
    {events, input} = AudioFlow.VoiceInput.flush(state.input)
    {dispatch(events, state.session), %{state | input: input}}
  end

  defp capture(audio, %{input: nil} = state), do: {[{:utterance, audio, :buffer}], state}

  defp capture(audio, %{input: %{preprocessor: nil}} = state) do
    {events, input} = AudioFlow.VoiceInput.push(state.input, audio)
    {events, %{state | input: input}}
  end

  defp capture(audio, state) do
    count = min(byte_size(state.reference), byte_size(audio.data))
    <<reference::binary-size(^count), remaining::binary>> = state.reference
    reference = reference <> :binary.copy(<<0>>, byte_size(audio.data) - count)
    {events, input} = AudioFlow.VoiceInput.push(state.input, audio, %{audio | data: reference})
    {events, %{state | input: input, reference: remaining}}
  end

  defp dispatch(events, session) do
    Enum.flat_map(events, fn
      :speech_started ->
        speech = {:notify_parent, {:audio_flow_speech_started, session}}

        case AudioFlow.cancel(session) do
          :ok ->
            [speech]

          {:error, reason} ->
            [speech, {:notify_parent, {:audio_flow_input, {:error, {:cancel, reason}}}}]
        end

      {:utterance, audio, _reason} ->
        [notify_parent: {:audio_flow_input, AudioFlow.submit(session, audio)}]
    end)
  end
end
