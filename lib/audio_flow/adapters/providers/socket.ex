defmodule AudioFlow.Adapters.Providers.Socket do
  @moduledoc false
  alias Mint.WebSocket, as: WS

  # Synchronous, caller-owned socket: terminating the turn closes the connection.
  # The byte budget also bounds fragmented messages before WebSocket decoding.
  def run(url, headers, frames, state, handler, options) do
    uri = URI.parse(url)

    unless (uri.scheme in ["ws", "wss"] and uri.host) && is_nil(uri.userinfo),
      do: raise(ArgumentError, "expected ws/wss endpoint without user information")

    timeout = positive!(options, :timeout_ms, 30_000)
    limit = positive!(options, :max_response_bytes, 16_777_216)
    deadline = System.monotonic_time(:millisecond) + timeout
    {scheme, port, path} = target(uri)

    case Mint.HTTP.connect(scheme, uri.host, port,
           mode: :passive,
           protocols: [:http1],
           transport_opts: [timeout: timeout]
         ) do
      {:ok, conn} ->
        socket = %{
          conn: conn,
          ws: nil,
          ref: nil,
          message_ref: options[:message_ref],
          deadline: deadline,
          event_deadline: nil,
          bytes: 0,
          limit: limit
        }

        upgrade(socket, scheme, path, headers, {frames, state, handler})

      {:error, _} ->
        {:error, :connect_failed}
    end
  end

  defp target(uri) do
    scheme = if uri.scheme == "wss", do: :https, else: :http
    port = uri.port || if(scheme == :https, do: 443, else: 80)
    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")
    {scheme, port, path}
  end

  defp upgrade(%{conn: conn} = socket, scheme, path, headers, {frames, state, handler}) do
    {:ok, conn, ref} =
      check(WS.upgrade(if(scheme == :https, do: :wss, else: :ws), conn, path, headers))

    handshake = %{status: nil, headers: [], pending: [], bytes: 0}
    {conn, headers, pending} = handshake(conn, ref, socket.deadline, socket.limit, handshake)
    mode = if socket.message_ref, do: :active, else: :passive
    {:ok, conn, ws} = check(WS.new(conn, ref, 101, headers, mode: mode))
    {:ok, conn} = check(Mint.HTTP.set_mode(conn, mode))

    socket = send_frames(%{socket | conn: conn, ws: ws, ref: ref}, frames)
    loop(socket, pending, state, handler)
  catch
    {:provider_socket, reason} -> {:error, reason}
  after
    Mint.HTTP.close(socket.conn)
  end

  defp check({:error, _, _}), do: throw({:provider_socket, :socket_error})
  defp check({:error, _}), do: throw({:provider_socket, :socket_error})
  defp check(result), do: result

  defp receive_data(_conn, 0), do: :timeout

  defp receive_data(conn, timeout) do
    case WS.recv(conn, 0, timeout) do
      {:ok, conn, responses} ->
        {:data, conn, responses}

      {:error, _, %Mint.TransportError{reason: :timeout}, _} ->
        :timeout

      {:error, _, :timeout, _} ->
        :timeout

      _ ->
        throw({:provider_socket, :incomplete_stream})
    end
  end

  defp handshake(conn, ref, deadline, limit, state) do
    case receive_data(conn, remaining(deadline)) do
      {:data, conn, responses} ->
        case upgrade_responses(responses, ref, state, limit) do
          {:done, state} -> {conn, state.headers, Enum.reverse(state.pending)}
          {:more, state} -> handshake(conn, ref, deadline, limit, state)
        end

      :timeout ->
        throw({:provider_socket, :timeout})
    end
  end

  defp upgrade_responses(responses, ref, state, limit) do
    {state, done?} =
      Enum.reduce(responses, {state, false}, fn
        {:status, ^ref, status}, {state, done?} when status in 100..199 ->
          {%{state | status: status, headers: []}, done?}

        {:status, ^ref, status}, _ ->
          throw({:provider_socket, {:http_status, status}})

        {:headers, ^ref, headers}, {state, done?} ->
          {%{state | headers: state.headers ++ headers}, done?}

        {:data, ^ref, data} = response, {%{status: 101} = state, done?} ->
          bytes = state.bytes + byte_size(data)
          if bytes > limit, do: throw({:provider_socket, :response_too_large})
          {%{state | pending: [response | state.pending], bytes: bytes}, done?}

        {:done, ^ref}, {%{status: 101} = state, _} ->
          {state, true}

        {:done, ^ref}, {%{status: status} = state, done?} when status in 100..199 ->
          {%{state | status: nil, headers: []}, done?}

        {:done, ^ref}, _ ->
          throw({:provider_socket, :invalid_upgrade})

        _, acc ->
          acc
      end)

    if done?, do: {:done, state}, else: {:more, state}
  end

  def notify(pid, ref, message), do: send(pid, {__MODULE__, ref, message})

  defp send_frames(socket, frames) do
    Enum.reduce(frames, socket, fn frame, socket ->
      {:ok, ws, data} = check(WS.encode(socket.ws, frame))
      {:ok, conn} = check(WS.stream_request_body(socket.conn, socket.ref, data))
      %{socket | ws: ws, conn: conn}
    end)
  end

  defp loop(socket, [], state, handler) do
    deadline = min(socket.deadline, socket.event_deadline || socket.deadline)

    case receive_event(socket, remaining(deadline)) do
      {:data, conn, responses} ->
        loop(%{socket | conn: conn}, responses, state, handler)

      {:message, message} ->
        advance(socket, handler, handler.({:message, message}, state))

      :timeout when socket.event_deadline == deadline ->
        advance(%{socket | event_deadline: nil}, handler, handler.(:idle, state))

      :timeout ->
        {:error, :timeout}
    end
  end

  defp loop(%{ref: ref} = socket, [{:data, ref, data} | rest], state, handler) do
    socket = %{socket | bytes: socket.bytes + byte_size(data)}
    if socket.bytes > socket.limit, do: throw({:provider_socket, :response_too_large})
    {:ok, ws, frames} = check(WS.decode(socket.ws, data))

    case frames(%{socket | ws: ws}, frames, state, handler) do
      {:cont, socket, state} -> loop(socket, rest, state, handler)
      result -> result
    end
  end

  defp loop(_, _, _, _), do: {:error, :incomplete_stream}

  defp remaining(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))

  defp receive_event(_socket, 0), do: :timeout

  defp receive_event(%{message_ref: nil, conn: conn}, timeout), do: receive_data(conn, timeout)

  defp receive_event(%{message_ref: ref, conn: conn}, timeout) do
    transport = Mint.HTTP.get_socket(conn)

    receive do
      {__MODULE__, ^ref, message} ->
        {:message, message}

      {tag, ^transport, _} = message when tag in [:tcp, :ssl, :tcp_error, :ssl_error] ->
        receive_active(conn, message)

      {tag, ^transport} = message when tag in [:tcp_closed, :ssl_closed] ->
        receive_active(conn, message)
    after
      timeout -> :timeout
    end
  end

  defp receive_active(conn, message) do
    case WS.stream(conn, message) do
      {:ok, conn, responses} -> {:data, conn, responses}
      _ -> throw({:provider_socket, :incomplete_stream})
    end
  end

  defp frames(socket, [], state, _), do: {:cont, socket, state}

  defp frames(socket, [{:ping, data} | rest], state, handler),
    do: frames(send_frames(socket, [{:pong, data}]), rest, state, handler)

  defp frames(socket, [{:pong, _} | rest], state, handler),
    do: frames(socket, rest, state, handler)

  defp frames(_socket, [{:close, _, _} | _], _state, _handler), do: {:error, :incomplete_stream}

  defp frames(socket, [{kind, data} | rest], state, handler) when kind in [:text, :binary] do
    case JSON.decode(data) do
      {:ok, event} when is_map(event) ->
        handle_event(socket, rest, handler, handler.(event, state))

      _ ->
        {:error, :invalid_event}
    end
  end

  defp frames(_, _, _, _), do: {:error, :invalid_frame}

  defp advance(socket, handler, result) do
    case handle_event(socket, [], handler, result) do
      {:cont, socket, state} -> loop(socket, [], state, handler)
      result -> result
    end
  end

  defp handle_event(socket, rest, handler, {:cont, state, outgoing}),
    do: frames(send_frames(socket, outgoing), rest, state, handler)

  defp handle_event(socket, rest, handler, {:wait, state, outgoing, timeout}) do
    deadline = if timeout, do: min(socket.deadline, System.monotonic_time(:millisecond) + timeout)
    handle_event(%{socket | event_deadline: deadline}, rest, handler, {:cont, state, outgoing})
  end

  defp handle_event(_socket, _rest, _handler, :done), do: :ok
  defp handle_event(_socket, _rest, _handler, {:error, _} = error), do: error

  def json(value), do: {:text, JSON.encode!(value)}

  def key(options) do
    case Keyword.fetch!(options, :api_key) do
      fun when is_function(fun, 0) -> fun.()
      key when is_binary(key) -> key
    end
  end

  def url(endpoint, params) do
    uri = URI.parse(endpoint)
    query = Map.merge(URI.decode_query(uri.query || ""), Map.new(params)) |> URI.encode_query()
    URI.to_string(%{uri | query: query})
  end

  def audio!(audio, rate \\ nil) do
    unless AudioFlow.Audio.valid?(audio) and audio.data != <<>> and
             byte_size(audio.data) <= 2_000_000 and (rate == nil or audio.sample_rate == rate),
           do:
             raise(
               ArgumentError,
               "expected nonempty mono s16le PCM, at most 2 MB, at the provider rate"
             )

    audio
  end

  def audio_event(data, rate, emit) when is_binary(data) do
    case Base.decode64(data) do
      {:ok, pcm} when rem(byte_size(pcm), 2) == 0 ->
        :ok = emit.({:audio, %AudioFlow.Audio{data: pcm, sample_rate: rate}})
        :ok

      _ ->
        {:error, :invalid_audio}
    end
  end

  def audio_event(_, _, _), do: {:error, :invalid_audio}

  def positive!(options, key, default) do
    value = Keyword.get(options, key, default)

    unless is_integer(value) and value > 0,
      do: raise(ArgumentError, "#{key} must be a positive integer")

    value
  end
end
