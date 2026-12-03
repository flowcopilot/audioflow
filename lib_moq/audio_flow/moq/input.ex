defmodule AudioFlow.MoQ.Input do
  @moduledoc """
  MoQ subscription → Opus decoder → FFmpeg resampler → voice detector →
  session. Enable with `AUDIOFLOW_MEDIA=1 AUDIOFLOW_MOQ=1`.

  The pipeline connects to `:url` with `Membrane.MoQ.Source` and waits until
  the broadcast `:broadcast` is announced. It listens to one Opus track at a
  time: `:track` when given, otherwise the first Opus track in the catalog.
  When that track ends, changes format or its subscription fails, the chain
  behind it is removed, so the next matching track starts with fresh voice
  input. Other codecs are ignored.

  Options: `:url`, `:broadcast`, `:session` and `:vad` (a voice detector
  tuple) are required. Optional: `:track`, `:subscription`
  (`ExMoQ.Subscription`, default: start at the latest group and skip late
  groups), `:disable_tls_verify?` (false), `:voice_input`, `:sample_rate`
  (16,000) and `:observer` (caller).

  The observer receives `{AudioFlow.MoQ.Input, pipeline_pid, event}`:
  `{:track, name}` when a track is attached, `{:track_ended, name}`,
  `{:disconnected, reason}` and the notifications of the session sink, as in
  `AudioFlow.InputPipeline`. A disconnect stops the pipeline; start a new one
  to reconnect.
  """
  use Membrane.Pipeline

  @opus_rates [8000, 12_000, 16_000, 24_000, 48_000]

  def start_link(options),
    do: Membrane.Pipeline.start_link(__MODULE__, Keyword.put_new(options, :observer, self()))

  @impl true
  def handle_init(_ctx, options) do
    unless Keyword.has_key?(options, :vad),
      do: raise(ArgumentError, "MoQ input requires a voice detector tuple")

    source = %Membrane.MoQ.Source{
      url: Keyword.fetch!(options, :url),
      broadcast: Keyword.fetch!(options, :broadcast),
      disable_tls_verify?: Keyword.get(options, :disable_tls_verify?, false)
    }

    state = %{
      options: options,
      session: Keyword.fetch!(options, :session),
      observer: Keyword.fetch!(options, :observer),
      want: Keyword.get(options, :track),
      track: nil,
      generation: 0
    }

    {[spec: child(:moq_source, source)], state}
  end

  @impl true
  def handle_child_notification({:new_track, {name, %Membrane.Opus{}}}, :moq_source, _ctx, state)
      when state.track == nil and (state.want == nil or state.want == name) do
    group = {:track, state.generation + 1}
    notify(state, {:track, name})

    {[spec: {chain(name, state), group: group}],
     %{state | track: {name, group}, generation: state.generation + 1}}
  end

  def handle_child_notification({:track_removed, name}, :moq_source, _ctx, state),
    do: detach(name, state)

  def handle_child_notification({:subscription_died, {name, _reason}}, :moq_source, _ctx, state),
    do: detach(name, state)

  def handle_child_notification({:disconnected, reason}, :moq_source, _ctx, state) do
    notify(state, {:disconnected, reason})
    {[terminate: :normal], state}
  end

  def handle_child_notification({:new_track, _}, :moq_source, _ctx, state), do: {[], state}

  def handle_child_notification(notification, _child, _ctx, state) do
    notify(state, notification)
    {[], state}
  end

  defp chain(name, %{options: options, session: session}) do
    rate = Keyword.get(options, :sample_rate, 16_000)
    subscription = Keyword.get(options, :subscription, %ExMoQ.Subscription{})

    get_child(:moq_source)
    |> via_out(Pad.ref(:output, name), options: [track: name, subscription: subscription])
    # Opus decodes to any of its native rates directly.
    |> child(:opus_decoder, %Membrane.Opus.Decoder{
      sample_rate: if(rate in @opus_rates, do: rate, else: 48_000)
    })
    |> AudioFlow.Input.attach(session, options)
  end

  defp detach(name, %{track: {name, group}} = state) do
    notify(state, {:track_ended, name})
    {[remove_children: group], %{state | track: nil}}
  end

  defp detach(_name, state), do: {[], state}

  defp notify(state, event), do: send(state.observer, {__MODULE__, self(), event})
end
