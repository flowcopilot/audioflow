defmodule AudioFlow.MoQ.FrameSource do
  @moduledoc false
  # Push source for `AudioFlow.MoQ.Output`. The output paces 20 ms frames of
  # mono 48 kHz PCM and sends them here as `{:frame, pts, data}`. Once playing,
  # which is after the MoQ sink connected, the source tells the output its pid.
  use Membrane.Source

  def_options(output: [spec: pid()])

  def_output_pad(:output,
    flow_control: :push,
    accepted_format: %Membrane.RawAudio{channels: 1, sample_format: :s16le, sample_rate: 48_000}
  )

  @impl true
  def handle_init(_ctx, options), do: {[], %{output: options.output}}

  @impl true
  def handle_playing(_ctx, state) do
    send(state.output, {__MODULE__, :ready, self()})
    format = %Membrane.RawAudio{channels: 1, sample_format: :s16le, sample_rate: 48_000}
    {[stream_format: {:output, format}], state}
  end

  @impl true
  def handle_info({:frame, pts, data}, _ctx, state),
    do: {[buffer: {:output, %Membrane.Buffer{payload: data, pts: pts}}], state}
end
