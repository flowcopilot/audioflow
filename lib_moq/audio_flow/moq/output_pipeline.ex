defmodule AudioFlow.MoQ.OutputPipeline do
  @moduledoc false
  # FrameSource → Opus encoder → MoQ sink. Reports sink disconnects to the
  # output as `{AudioFlow.MoQ.OutputPipeline, :disconnected, reason}`.
  use Membrane.Pipeline

  @impl true
  def handle_init(_ctx, options) do
    spec =
      child(:source, %AudioFlow.MoQ.FrameSource{output: options.output})
      |> child(:encoder, %Membrane.Opus.Encoder{
        application: :voip,
        signal_type: :voice,
        bitrate: options.bitrate
      })
      |> via_in(Pad.ref(:input, options.track), options: [track: options.track])
      |> child(:sink, %Membrane.MoQ.Sink{
        url: options.url,
        broadcast: options.broadcast,
        disable_tls_verify?: options.disable_tls_verify?
      })

    {[spec: spec], %{output: options.output}}
  end

  @impl true
  def handle_child_notification({:disconnected, reason}, :sink, _ctx, state) do
    send(state.output, {__MODULE__, :disconnected, reason})
    {[], state}
  end

  def handle_child_notification(_notification, _child, _ctx, state), do: {[], state}
end
