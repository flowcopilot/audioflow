defmodule AudioFlow.WebRTC.Transport do
  @moduledoc """
  Bounded, paced PCMU output for a WebRTC peer. Implements `AudioFlow.Output`.
  Accepts mono PCM16LE at 8 or 16 kHz, preserving resampler state across chunks.
  Queue overflow fails the turn rather than growing latency without bound. One
  extra packet is reserved for the resampler tail. `finish/2` seals the turn
  and starts asynchronous drain. A new turn does not discard sealed media.
  `flush/2` on the current turn discards all pending media. Sent RTP cannot be
  recalled and never implies remote playout.
  """
  use GenServer
  @behaviour AudioFlow.Output
  alias AudioFlow.Audio
  alias AudioFlow.Telephony.MuLaw
  alias AudioFlow.Telephony.RateConverter
  alias AudioFlow.WebRTC

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  @impl true
  def start_turn(pid, key), do: GenServer.call(pid, {:start, key})
  @impl true
  def push(pid, key, audio), do: GenServer.call(pid, {:push, key, audio})
  @impl true
  def finish(pid, key), do: GenServer.call(pid, {:finish, key}, :infinity)
  @impl true
  def flush(pid, key), do: GenServer.call(pid, {:flush, key})

  @impl true
  def init(opts) do
    peer = Keyword.fetch!(opts, :peer)
    Process.monitor(peer)
    limit = Keyword.get(opts, :max_queue_packets, 100)
    unless is_integer(limit) and limit in 1..1500, do: raise(ArgumentError, "invalid queue limit")

    {:ok,
     %{
       peer: peer,
       owner: Keyword.get(opts, :owner),
       limit: limit,
       key: nil,
       sending: nil,
       queue: :queue.new(),
       pending: <<>>,
       rate: nil,
       converter: %RateConverter{},
       timer: nil,
       sealed: false,
       pts: 0,
       next_at: System.monotonic_time(:millisecond),
       error: nil
     }}
  end

  @impl true
  def handle_call({:start, key}, _, s) when not is_nil(key) do
    # Session calls this in its server. Do not wait for paced playback here or
    # in finish: cancel must remain available while RTP drains.
    s = if s.sealed, do: s, else: discard_unsealed(s)
    {:reply, :ok, %{reset_input(s) | key: key}}
  end

  def handle_call({:flush, key}, _, %{key: key} = s) do
    if s.sending, do: WebRTC.flush(s.peer, s.sending)
    {:reply, :ok, %{clear(s) | key: nil}}
  end

  def handle_call({:flush, _}, _, s), do: {:reply, :ok, s}

  def handle_call({action, key, _}, _, s) when action == :push and (key == nil or key != s.key),
    do: {:reply, {:error, :stale_turn}, s}

  def handle_call({:finish, key}, _, s) when key == nil or key != s.key,
    do: {:reply, {:error, :stale_turn}, s}

  def handle_call({:push, _, _}, _, %{error: error} = s) when error != nil,
    do: {:reply, {:error, error}, s}

  def handle_call({:finish, _}, _, %{error: error} = s) when error != nil,
    do: {:reply, {:error, error}, s}

  def handle_call({:finish, _}, _, %{sealed: true} = s), do: {:reply, :ok, s}

  def handle_call({:push, _, audio}, _, s) do
    case push_error(audio, s) do
      nil when audio.data == <<>> -> {:reply, :ok, s}
      nil -> push_audio(audio, s)
      reason -> {:reply, {:error, reason}, s}
    end
  end

  def handle_call({:finish, _}, _from, s) do
    {tail, _} =
      if s.rate == 16_000,
        do: RateConverter.down(:binary.copy(<<0>>, 60), s.converter),
        else: {<<>>, s.converter}

    data = s.pending <> MuLaw.encode(tail)
    padding = rem(160 - rem(byte_size(data), 160), 160)
    s = queue_bytes(s, data <> :binary.copy(<<255>>, padding))
    {:reply, :ok, schedule(%{s | sealed: true})}
  end

  @impl true
  def handle_info({:tick, token}, %{timer: {_, token}} = s) do
    {{:value, {key, packet}}, queue} = :queue.out(s.queue)

    with :ok <- activate_peer(s, key),
         :ok <- WebRTC.publish(s.peer, key, :audio, packet, s.pts) do
      # Relative scheduling prevents a delayed scheduler from bursting to catch up.
      s = %{
        s
        | queue: queue,
          sending: key,
          timer: nil,
          pts: s.pts + 20_000,
          next_at: System.monotonic_time(:millisecond) + 20
      }

      {:noreply, schedule(s)}
    else
      {:error, reason} ->
        WebRTC.flush(s.peer, key)
        if s.owner, do: send(s.owner, {__MODULE__, self(), {:error, reason}})
        {:noreply, %{clear(s) | error: reason}}
    end
  end

  def handle_info({:DOWN, _, :process, _, _}, s), do: {:stop, :normal, s}
  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, s), do: clear(s)

  defp activate_peer(%{sending: key}, key), do: :ok
  defp activate_peer(s, key), do: WebRTC.start_turn(s.peer, key)

  defp push_error(audio, s) do
    cond do
      not Audio.valid?(audio) or audio.sample_rate not in [8000, 16_000] ->
        :unsupported_pcm

      s.sealed or (s.rate != nil and s.rate != audio.sample_rate) ->
        :output_format_changed

      byte_size(audio.data) > s.limit * if(audio.sample_rate == 8000, do: 320, else: 640) ->
        :queue_limit

      true ->
        nil
    end
  end

  defp push_audio(audio, s) do
    {data, converter} =
      if audio.sample_rate == 16_000,
        do: RateConverter.down(audio.data, s.converter),
        else: {audio.data, s.converter}

    case enqueue(s.pending <> MuLaw.encode(data), %{
           s
           | converter: converter,
             rate: audio.sample_rate
         }) do
      {:ok, s} -> {:reply, :ok, schedule(s)}
      {:error, reason} -> {:reply, {:error, reason}, s}
    end
  end

  defp enqueue(data, s) do
    count = div(byte_size(data) + 159, 160)

    if :queue.len(s.queue) + count > s.limit do
      {:error, :queue_limit}
    else
      {:ok, queue_bytes(s, data)}
    end
  end

  defp queue_bytes(s, data) do
    queue =
      for <<packet::binary-size(160) <- data>>, reduce: s.queue do
        queue -> :queue.in({s.key, packet}, queue)
      end

    rest = rem(byte_size(data), 160)
    pending = :binary.copy(binary_part(data, byte_size(data) - rest, rest))
    %{s | queue: queue, pending: pending}
  end

  defp schedule(%{timer: nil} = s) do
    if :queue.is_empty(s.queue) do
      s
    else
      token = make_ref()
      delay = max(0, s.next_at - System.monotonic_time(:millisecond))
      timer = Process.send_after(self(), {:tick, token}, delay)
      %{s | timer: {timer, token}}
    end
  end

  defp schedule(s), do: s

  defp clear(s) do
    if s.timer, do: Process.cancel_timer(elem(s.timer, 0))
    reset_input(%{s | queue: :queue.new(), timer: nil, sending: nil})
  end

  defp reset_input(s) do
    %{
      s
      | pending: <<>>,
        converter: %RateConverter{},
        sealed: false,
        rate: nil,
        error: nil
    }
  end

  defp discard_unsealed(s) do
    queue = :queue.filter(fn {key, _packet} -> key != s.key end, s.queue)
    s = %{s | queue: queue}

    if s.timer && :queue.is_empty(queue) do
      Process.cancel_timer(elem(s.timer, 0))
      %{s | timer: nil}
    else
      s
    end
  end
end
