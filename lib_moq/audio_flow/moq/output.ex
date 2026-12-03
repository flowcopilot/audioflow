defmodule AudioFlow.MoQ.Output do
  @moduledoc """
  Bounded, paced Opus output to a MoQ relay. Implements `AudioFlow.Output`.
  Enable with `AUDIOFLOW_MEDIA=1 AUDIOFLOW_MOQ=1`.

  The output starts one Membrane pipeline for its lifetime:
  paced PCM → `Membrane.Opus.Encoder` → `Membrane.MoQ.Sink`. The sink connects
  to `:url`, opens the broadcast `:broadcast` and publishes one Opus track
  (`:track`, default `"audio"`), advertised in the hang and MSF catalogs.
  Turns do not reopen the connection or the broadcast.

  Options: `:url` and `:broadcast` are required. Optional: `:track`,
  `:bitrate` (Opus bitrate, default `:auto`), `:disable_tls_verify?` (false,
  for self-signed local relays), `:max_queue_packets` (default 100, 2 s) and
  `:owner`.

  Accepts mono PCM16LE at any rate and resamples it to 48 kHz. Frames of 20 ms
  leave on absolute deadlines, so the encoder and the sink hold at most one
  frame and `flush/2` stops output within 20 ms. After silence the
  presentation time skips the idle time. Audio pushed before the relay
  connects waits in the queue.

  `push/3` applies back pressure: while `:max_queue_packets` frames are
  queued, a push waits until enough audio has left, and `flush/2`, a new turn
  or a stop release it with `{:error, :stale_turn}`. A push into an empty queue
  is always accepted. `finish/2` never waits: it drains with a padded final
  frame. Sent audio cannot be recalled and never implies playout.

  If the relay cannot be reached or the session drops, the output fails:
  calls return `{:error, reason}` and the owner receives
  `{AudioFlow.MoQ.Output, pid, {:error, reason}}`, with `reason`
  `{:moq_disconnected, detail}` or `{:pipeline_exit, detail}`. Start a new
  output to reconnect.
  """
  use GenServer
  @behaviour AudioFlow.Output
  alias AudioFlow.Audio
  alias AudioFlow.MoQ.FrameSource
  alias AudioFlow.MoQ.OutputPipeline
  alias AudioFlow.Resampler

  @rate 48_000
  @frame_bytes 1920
  @frame_ms 20
  @frame_ns @frame_ms * 1_000_000
  # A stream that is later than this resyncs to the clock instead of bursting.
  @max_behind_ms 60

  @vsn 1

  def start_link(options), do: GenServer.start_link(__MODULE__, options)

  @impl AudioFlow.Output
  def start_turn(pid, key), do: GenServer.call(pid, {:start, key})
  @impl AudioFlow.Output
  def push(pid, key, audio), do: GenServer.call(pid, {:push, key, audio}, :infinity)
  @impl AudioFlow.Output
  def finish(pid, key), do: GenServer.call(pid, {:finish, key}, :infinity)
  @impl AudioFlow.Output
  def flush(pid, key), do: GenServer.call(pid, {:flush, key})

  @impl GenServer
  def code_change(_old_vsn, state, _extra), do: {:ok, state}

  @impl GenServer
  def init(options) do
    limit = Keyword.get(options, :max_queue_packets, 100)
    unless is_integer(limit) and limit in 1..1500, do: raise(ArgumentError, "invalid queue limit")
    Process.flag(:trap_exit, true)

    pipeline_options = %{
      output: self(),
      url: Keyword.fetch!(options, :url),
      broadcast: Keyword.fetch!(options, :broadcast),
      track: Keyword.get(options, :track, "audio"),
      bitrate: Keyword.get(options, :bitrate, :auto),
      disable_tls_verify?: Keyword.get(options, :disable_tls_verify?, false)
    }

    {:ok, supervisor, _pipeline} = Membrane.Pipeline.start_link(OutputPipeline, pipeline_options)

    {:ok,
     %{
       supervisor: supervisor,
       source: nil,
       owner: Keyword.get(options, :owner),
       limit: limit,
       key: nil,
       resampler: nil,
       rate: nil,
       pending: <<>>,
       queue: :queue.new(),
       timer: nil,
       held: nil,
       sealed: false,
       spurt: true,
       pts: 0,
       next_at: nil,
       error: nil
     }}
  end

  @impl GenServer
  def handle_call({:flush, key}, _, %{key: key} = s), do: {:reply, :ok, %{clear(s) | key: nil}}
  def handle_call({:flush, _}, _, s), do: {:reply, :ok, s}

  def handle_call(_request, _, %{error: error} = s) when error != nil,
    do: {:reply, {:error, error}, s}

  def handle_call({:start, key}, _, s) when not is_nil(key),
    do: {:reply, :ok, %{clear(s) | key: key}}

  def handle_call({action, key, _}, _, s) when action == :push and (key == nil or key != s.key),
    do: {:reply, {:error, :stale_turn}, s}

  def handle_call({:finish, key}, _, s) when key == nil or key != s.key,
    do: {:reply, {:error, :stale_turn}, s}

  def handle_call({:finish, _}, _, %{sealed: true} = s), do: {:reply, :ok, s}

  def handle_call({:push, _, _}, _, %{held: held} = s) when held != nil,
    do: {:reply, {:error, :push_pending}, s}

  def handle_call({:push, _, audio}, from, s) do
    cond do
      not Audio.valid?(audio) ->
        {:reply, {:error, :unsupported_pcm}, s}

      s.sealed or (s.rate != nil and s.rate != audio.sample_rate) ->
        {:reply, {:error, :output_format_changed}, s}

      true ->
        s = %{s | rate: audio.sample_rate, resampler: s.resampler || resampler(audio.sample_rate)}
        data = s.pending <> resample(s.resampler, audio.data)
        admit(%{s | pending: <<>>}, from, data)
    end
  end

  # The session calls finish inside its server, so it never waits for room.
  def handle_call({:finish, _}, _, s) do
    tail = if s.resampler, do: Resampler.flush(s.resampler), else: <<>>
    data = s.pending <> tail
    padding = rem(@frame_bytes - rem(byte_size(data), @frame_bytes), @frame_bytes)
    s = enqueue(%{s | pending: <<>>}, data <> <<0::size(padding * 8)>>)
    {:reply, :ok, schedule(%{s | sealed: true, resampler: nil})}
  end

  @impl GenServer
  def handle_info({:tick, token}, %{timer: {_, token}} = s) do
    {{:value, frame}, queue} = :queue.out(s.queue)
    send(s.source, {:frame, s.pts, frame})

    s = %{
      s
      | queue: queue,
        timer: nil,
        spurt: false,
        pts: s.pts + @frame_ns,
        # The next deadline follows the previous one, not the time of this tick.
        next_at: s.next_at + @frame_ms
    }

    {:noreply, s |> admit_held() |> schedule()}
  end

  def handle_info({FrameSource, :ready, source}, %{error: nil} = s),
    do: {:noreply, schedule(%{s | source: source})}

  def handle_info({OutputPipeline, :disconnected, reason}, %{error: nil} = s),
    do: {:noreply, fail(s, {:moq_disconnected, reason})}

  def handle_info({:EXIT, supervisor, reason}, %{supervisor: supervisor} = s),
    do: {:noreply, fail(%{s | supervisor: nil}, {:pipeline_exit, reason})}

  def handle_info({:EXIT, _, reason}, s), do: {:stop, reason, s}
  def handle_info(_, s), do: {:noreply, s}

  @impl GenServer
  def terminate(_, s) do
    release(s, {:error, :stale_turn})
    if s.supervisor, do: stop_pipeline(s.supervisor)
    :ok
  end

  defp fail(s, reason) do
    s = %{clear(s, {:error, reason}) | error: reason, source: nil}
    if s.owner, do: send(s.owner, {__MODULE__, self(), {:error, reason}})
    s
  end

  defp stop_pipeline(supervisor) do
    Supervisor.stop(supervisor, :shutdown, 5000)
  catch
    :exit, _ -> :ok
  end

  # 48 kHz audio needs no resampler.
  defp resampler(@rate), do: nil
  defp resampler(rate), do: Resampler.new(rate, @rate)

  defp resample(nil, data), do: data
  defp resample(resampler, data), do: Resampler.push(resampler, data)

  # Accepts audio that fits in the queue, or any audio when the queue is empty.
  # Otherwise the push waits in `held` and its reply waits with it.
  defp admit(s, from, data) do
    if fits?(s, data) do
      {:reply, :ok, enqueue(s, data)}
    else
      {:noreply, %{s | held: {from, data}}}
    end
  end

  defp admit_held(%{held: {from, data}} = s) do
    if fits?(s, data) do
      GenServer.reply(from, :ok)
      enqueue(%{s | held: nil}, data)
    else
      s
    end
  end

  defp admit_held(s), do: s

  defp fits?(s, data) do
    count = div(byte_size(data), @frame_bytes)
    count == 0 or :queue.is_empty(s.queue) or :queue.len(s.queue) + count <= s.limit
  end

  defp enqueue(s, data) do
    size = div(byte_size(data), @frame_bytes) * @frame_bytes
    <<frames::binary-size(^size), rest::binary>> = data

    queue =
      for <<frame::binary-size(@frame_bytes) <- frames>>, reduce: s.queue do
        queue -> :queue.in(frame, queue)
      end

    schedule(%{s | queue: queue, pending: rest})
  end

  # Frames wait until the sink has connected and the source is playing.
  defp schedule(%{timer: nil, source: source} = s) when source != nil do
    if :queue.is_empty(s.queue) do
      s
    else
      s = resync(s, System.monotonic_time(:millisecond))
      token = make_ref()
      timer = Process.send_after(self(), {:tick, token}, s.next_at, abs: true)
      %{s | timer: {timer, token}}
    end
  end

  defp schedule(s), do: s

  # The start of a talkspurt, or a stream that fell far behind, begins at the
  # clock. The presentation time skips the idle time.
  defp resync(%{next_at: nil} = s, now), do: %{s | next_at: now}

  defp resync(s, now) do
    behind = now - s.next_at

    if behind > @max_behind_ms or (s.spurt and behind > 0),
      do: %{s | next_at: now, pts: s.pts + behind * 1_000_000},
      else: s
  end

  # Answers a waiting push, because its turn has ended.
  defp release(%{held: {from, _}} = s, reply) do
    GenServer.reply(from, reply)
    %{s | held: nil}
  end

  defp release(s, _reply), do: s

  defp clear(s, reply \\ {:error, :stale_turn}) do
    if s.timer, do: Process.cancel_timer(elem(s.timer, 0))

    %{
      release(s, reply)
      | queue: :queue.new(),
        pending: <<>>,
        resampler: nil,
        rate: nil,
        timer: nil,
        sealed: false,
        spurt: true
    }
  end
end
