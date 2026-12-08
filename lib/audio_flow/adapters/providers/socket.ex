defmodule AudioFlow.Adapters.Providers.Socket do
  @moduledoc false
  alias AudioFlow.Adapters.Options
  alias Mint.WebSocket, as: WS

  # Synchronous, caller-owned socket: terminating the turn closes the connection.
  # The byte budget also bounds fragmented messages before WebSocket decoding.
  # `decode` maps each `{:text | :binary, data}` frame to a handler event; the
  # default accepts JSON objects only.
  #
  # `:timeout_ms` bounds the time spent waiting for the provider: connect,
  # handshake and reads. Time inside the handler (the output callback applies
  # back pressure, and speech synthesis can run in it) moves the deadline, so a
  # slow consumer cannot fail a healthy stream. The session deadline bounds the
  # whole turn.
  #
  # A handler can return `{:wait, state, frames, ms, reason}` to expect the next
  # event within `ms` of provider time. The call then fails with `{:error, reason}`
  # when the event does not arrive in time.
  def run(url, headers, frames, state, handler, options, decode \\ &json_event/1) do
    endpoint!(url)
    timeout = positive!(options, :timeout_ms, 30_000)
    limit = positive!(options, :max_response_bytes, 16_777_216)
    deadline = System.monotonic_time(:millisecond) + timeout

    message_ref = options[:message_ref]
    mode = if message_ref, do: :active, else: :passive

    case open(url, headers, deadline, mode: mode, max_response_bytes: limit) do
      {:ok, conn, ws, ref, pending} ->
        socket = %{
          conn: conn,
          ws: ws,
          ref: ref,
          deadline: deadline,
          grace: nil,
          bytes: 0,
          limit: limit,
          decode: decode,
          message_ref: message_ref
        }

        stream(socket, frames, pending, state, handler)

      {:error, _} = error ->
        error
    end
  end

  def notify(pid, ref, message), do: send(pid, {__MODULE__, ref, message})

  # Checks the options that `run/7` reads, for `validate_options/1` callbacks.
  def validate_options!(options) do
    if options[:endpoint], do: endpoint!(Options.string!(options, :endpoint))
    positive!(options, :timeout_ms, 30_000)
    positive!(options, :max_response_bytes, 16_777_216)
    :ok
  end

  def endpoint!(url) do
    uri = URI.parse(url)

    unless (uri.scheme in ["ws", "wss"] and uri.host) && is_nil(uri.userinfo),
      do: raise(ArgumentError, "expected ws/wss endpoint without user information")

    url
  end

  # Connects and completes the WebSocket upgrade before `deadline` (monotonic
  # milliseconds). The caller owns the connection. `pending` holds responses
  # that arrived with the upgrade. Options: `:mode` for `Mint.WebSocket.new/5`
  # and extra `:transport_opts`.
  def open(url, headers, deadline, options) do
    uri = URI.parse(url)
    {scheme, port, path} = target(uri)
    timeout = max(deadline - System.monotonic_time(:millisecond), 1)
    transport = [timeout: timeout] ++ Keyword.get(options, :transport_opts, [])

    case Mint.HTTP.connect(scheme, uri.host, port,
           mode: :passive,
           protocols: [:http1],
           transport_opts: transport
         ) do
      {:ok, conn} -> upgrade(conn, scheme, path, headers, deadline, options)
      {:error, _} -> {:error, :connect_failed}
    end
  end

  defp target(uri) do
    scheme = if uri.scheme == "wss", do: :https, else: :http
    port = uri.port || if(scheme == :https, do: 443, else: 80)
    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")
    {scheme, port, path}
  end

  defp upgrade(conn, scheme, path, headers, deadline, options) do
    {:ok, conn, ref} =
      check(WS.upgrade(if(scheme == :https, do: :wss, else: :ws), conn, path, headers))

    limit = positive!(options, :max_response_bytes, 16_777_216)
    handshake = %{status: nil, headers: [], pending: [], bytes: 0}
    {conn, headers, pending} = handshake(conn, ref, deadline, limit, handshake)
    {:ok, conn, ws} = check(WS.new(conn, ref, 101, headers, mode: options[:mode]))
    {:ok, conn, ws, ref, pending}
  catch
    {:provider_socket, reason} ->
      Mint.HTTP.close(conn)
      {:error, reason}
  end

  defp stream(socket, frames, pending, state, handler) do
    socket = socket |> activate() |> send_frames(frames)
    loop(socket, pending, state, handler)
  catch
    {:provider_socket, reason} -> {:error, reason}
  after
    Mint.HTTP.close(socket.conn)
  end

  # Duplex transfers the passive connection before it activates the socket.
  defp activate(%{message_ref: nil} = socket), do: socket

  defp activate(socket) do
    {:ok, conn} = check(Mint.HTTP.set_mode(socket.conn, :active))
    %{socket | conn: conn}
  end

  defp check({:error, _, _}), do: throw({:provider_socket, :socket_error})
  defp check({:error, _}), do: throw({:provider_socket, :socket_error})
  defp check(result), do: result

  defp receive_data(conn, deadline, reason \\ :timeout) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining <= 0, do: throw({:provider_socket, reason})

    case WS.recv(conn, 0, remaining) do
      {:ok, conn, responses} ->
        {conn, responses}

      {:error, _, %Mint.TransportError{reason: :timeout}, _} ->
        throw({:provider_socket, reason})

      {:error, _, :timeout, _} ->
        throw({:provider_socket, reason})

      _ ->
        throw({:provider_socket, :incomplete_stream})
    end
  end

  defp handshake(conn, ref, deadline, limit, state) do
    {conn, responses} = receive_data(conn, deadline)

    case upgrade_responses(responses, ref, state, limit) do
      {:done, state} -> {conn, state.headers, Enum.reverse(state.pending)}
      {:more, state} -> handshake(conn, ref, deadline, limit, state)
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

  defp send_frames(socket, frames) do
    Enum.reduce(frames, socket, fn frame, socket ->
      {:ok, ws, data} = check(WS.encode(socket.ws, frame))
      {:ok, conn} = check(WS.stream_request_body(socket.conn, socket.ref, data))
      %{socket | ws: ws, conn: conn}
    end)
  end

  defp loop(socket, [], state, handler) do
    {deadline, reason} =
      case socket.grace do
        {grace, reason} when grace < socket.deadline -> {grace, reason}
        _ -> {socket.deadline, :timeout}
      end

    case receive_event(socket, deadline, reason) do
      {:data, conn, responses} ->
        loop(%{socket | conn: conn}, responses, state, handler)

      {:message, message} ->
        case handle_event(socket, [], handler, {:message, message}, state) do
          {:cont, socket, state} -> loop(socket, [], state, handler)
          result -> result
        end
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

  defp receive_event(%{message_ref: nil, conn: conn}, deadline, reason) do
    {conn, responses} = receive_data(conn, deadline, reason)
    {:data, conn, responses}
  end

  defp receive_event(%{message_ref: ref, conn: conn}, deadline, reason) do
    transport = Mint.HTTP.get_socket(conn)
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining <= 0, do: throw({:provider_socket, reason})

    receive do
      {__MODULE__, ^ref, message} ->
        {:message, message}

      {tag, ^transport, _} = message when tag in [:tcp, :ssl, :tcp_error, :ssl_error] ->
        receive_active(conn, message)

      {tag, ^transport} = message when tag in [:tcp_closed, :ssl_closed] ->
        receive_active(conn, message)
    after
      remaining -> throw({:provider_socket, reason})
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
    case socket.decode.({kind, data}) do
      {:ok, event} -> handle_event(socket, rest, handler, event, state)
      :error -> {:error, :invalid_event}
    end
  end

  defp frames(_, _, _, _), do: {:error, :invalid_frame}

  defp handle_event(socket, rest, handler, event, state) do
    started = System.monotonic_time(:millisecond)
    result = handler.(event, state)
    socket = pause(socket, System.monotonic_time(:millisecond) - started)

    case result do
      {:cont, state, outgoing} ->
        frames(send_frames(socket, outgoing), rest, state, handler)

      {:wait, state, outgoing, ms, reason} ->
        grace = if ms, do: {System.monotonic_time(:millisecond) + ms, reason}
        frames(send_frames(%{socket | grace: grace}, outgoing), rest, state, handler)

      :done ->
        :ok

      {:error, _} = error ->
        error
    end
  end

  # Time that the handler used is not provider time.
  defp pause(socket, elapsed) do
    grace = with {at, reason} <- socket.grace, do: {at + elapsed, reason}
    %{socket | deadline: socket.deadline + elapsed, grace: grace}
  end

  defp json_event({_kind, data}) do
    case JSON.decode(data) do
      {:ok, event} when is_map(event) -> {:ok, event}
      _ -> :error
    end
  end

  def json(value), do: {:text, JSON.encode!(value)}

  # Raises `ArgumentError` that names the option only, never its value.
  def key(options), do: Options.resolve_key!(options)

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

  defdelegate positive!(options, key, default), to: Options
end
