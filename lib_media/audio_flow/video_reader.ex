defmodule AudioFlow.VideoReader do
  @moduledoc false
  use Membrane.Pipeline
  alias Membrane.Pad
  @box_scan_limit 1_024

  @impl true
  def handle_init(_ctx, options) do
    owner = Keyword.fetch!(options, :owner)

    state = %{
      owner_ref: Process.monitor(owner),
      options: options,
      pending: nil,
      frame: nil,
      demanded?: false,
      ready?: false,
      eof?: false,
      error: nil
    }

    cond do
      source = options[:source] ->
        spec = child(:source, source) |> rgb_chain(options)
        {[spec: {spec, group: :decode, crash_group_mode: :temporary}], %{state | ready?: true}}

      trackless?(options[:location]) ->
        {[], %{state | error: :no_h264_track}}

      true ->
        spec =
          child(:source, %Membrane.File.Source{
            location: options[:location],
            seekable?: true,
            chunk_size: 4096,
            content_format: Membrane.MP4
          })
          |> child(:demuxer, %Membrane.MP4.Demuxer.ISOM{optimize_for_non_fast_start?: true})

        {[spec: {spec, group: :decode, crash_group_mode: :temporary}], state}
    end
  end

  @impl true
  def handle_child_notification({:new_tracks, tracks}, :demuxer, _ctx, state) do
    candidates =
      Enum.filter(tracks, fn {_, format} -> match?(%Membrane.H264{}, format) end)
      |> Enum.sort_by(&elem(&1, 0))

    selected =
      if id = state.options[:track_id],
        do: Enum.find(candidates, &(elem(&1, 0) == id)),
        else: List.first(candidates)

    if selected == nil do
      fail(state, :no_h264_track)
    else
      {selected_id, _} = selected

      specs = Enum.map(tracks, fn {id, _} -> track_spec(id, selected_id, state.options) end)

      {actions, state} = demand(%{state | ready?: true})
      {[{:spec, {specs, group: :decode, crash_group_mode: :temporary}} | actions], state}
    end
  end

  def handle_child_notification({:frame, image}, :frames, _ctx, state) do
    case state.pending do
      nil -> {[], %{state | demanded?: false, frame: image}}
      _ -> reply(%{state | demanded?: false}, {:ok, image})
    end
  end

  def handle_child_notification(:frames_done, :frames, _ctx, state),
    do: reply(%{state | eof?: true, demanded?: false}, :eof)

  def handle_child_notification({:frame_error, reason}, :frames, _ctx, state),
    do: fail(state, reason)

  def handle_child_notification(_, _, _, state), do: {[], state}

  @impl true
  def handle_call({:next_frame, timeout}, ctx, state) do
    cond do
      state.error != nil -> {[reply: {:error, state.error}], state}
      state.frame != nil -> {[reply: {:ok, state.frame}], %{state | frame: nil}}
      state.eof? -> {[reply: :eof], state}
      state.pending != nil -> {[reply: {:error, :busy}], state}
      true -> demand(%{state | pending: request(ctx.from, timeout)})
    end
  end

  @impl true
  def handle_element_end_of_stream(:demuxer, :input, _ctx, %{ready?: false, error: nil} = state),
    do: fail(state, :no_h264_track)

  def handle_element_end_of_stream(_, _, _, state), do: {[], state}

  @impl true
  def handle_crash_group_down(:decode, ctx, state),
    do: fail(state, {:decode_failed, ctx.crash_reason})

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, _ctx, %{owner_ref: ref} = state),
    do: {[terminate: :normal], state}

  def handle_info({:read_timeout, token}, _ctx, %{pending: %{token: token}} = state),
    do: reply(state, {:error, :timeout})

  def handle_info(_, _, state), do: {[], state}

  defp demand(%{ready?: true, demanded?: false, pending: pending} = state) when pending != nil,
    do: {[notify_child: {:frames, :next_frame}], %{state | demanded?: true}}

  defp demand(state), do: {[], state}

  defp request(from, :infinity), do: %{from: from, token: nil, timer: nil}

  defp request(from, timeout) do
    token = make_ref()
    timer = Process.send_after(self(), {:read_timeout, token}, timeout)
    %{from: from, token: token, timer: timer}
  end

  defp fail(state, reason), do: reply(%{state | error: reason}, {:error, reason})

  defp reply(%{pending: nil} = state, _result), do: {[], state}

  defp reply(%{pending: pending} = state, result) do
    if pending.timer, do: Process.cancel_timer(pending.timer)
    {[reply_to: {pending.from, result}], %{state | pending: nil}}
  end

  # A seekable source does not send EOS until the demuxer requests its final
  # read. With no tracks and no mdat that request never happens. Scan box
  # headers without reading any media payloads. Leave invalid files to the
  # decoder so its normal error handling still applies.
  defp trackless?(path) when is_binary(path) do
    File.regular?(path) and
      File.open(path, [:read, :raw, :binary], &scan_tracks/1) == {:ok, :missing}
  end

  defp trackless?(_), do: false

  defp scan_tracks(file) do
    with {:ok, size} <- :file.position(file, :eof),
         {:ok, start, stop} <- find_box(file, 0, size, "moov", @box_scan_limit) do
      find_box(file, start, stop, "trak", @box_scan_limit)
    end
  end

  defp find_box(_file, offset, offset, _type, _remaining), do: :missing
  defp find_box(_file, _offset, _stop, _type, 0), do: :unknown

  defp find_box(file, offset, stop, type, remaining) do
    with {:ok, data} <- :file.pread(file, offset, min(16, stop - offset)),
         {name, header, size} <- box(data, stop - offset),
         true <- size >= header and offset + size <= stop do
      if name == type,
        do: {:ok, offset + header, offset + size},
        else: find_box(file, offset + size, stop, type, remaining - 1)
    else
      _ -> :unknown
    end
  end

  defp box(<<0::32, name::binary-size(4), _::binary>>, remaining), do: {name, 8, remaining}
  defp box(<<1::32, name::binary-size(4), size::64, _::binary>>, _), do: {name, 16, size}
  defp box(<<size::32, name::binary-size(4), _::binary>>, _) when size >= 8, do: {name, 8, size}
  defp box(_, _), do: :unknown

  defp track_spec(id, selected_id, options) do
    link = get_child(:demuxer) |> via_out(Pad.ref(:output, id))

    if id == selected_id do
      link
      |> child(:parser, %Membrane.H264.Parser{
        output_stream_structure: :annexb,
        output_alignment: :au
      })
      |> child(:decoder, Membrane.H264.FFmpeg.Decoder)
      |> rgb_chain(options)
    else
      link |> child({:discard, id}, Membrane.Fake.Sink)
    end
  end

  defp rgb_chain(builder, options) do
    builder
    |> via_in(:input, target_queue_size: 1, min_demand_factor: 0, auto_demand_size: 1)
    |> child(:rgb, %Membrane.FFmpeg.SWScale.Converter{
      format: :RGB,
      output_width: options[:width],
      output_height: options[:height]
    })
    |> via_in(:input, target_queue_size: 1, min_demand_factor: 0, auto_demand_size: 1)
    |> child(:frames, %AudioFlow.VideoFrameSink{
      interval_ns: options[:interval_ms] * 1_000_000,
      max_frame_bytes: options[:max_frame_bytes],
      normalize_timestamps?: options[:normalize_timestamps?]
    })
  end
end
