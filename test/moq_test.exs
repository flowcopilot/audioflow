if System.get_env("AUDIOFLOW_MOQ") == "1" do
  defmodule AudioFlow.MoQTest do
    use ExUnit.Case, async: true
    alias AudioFlow.Audio
    alias AudioFlow.MoQ.Input
    alias AudioFlow.MoQ.Output
    alias ExMoQ.Test.Relay

    @moduletag capture_log: true

    defmodule Detector do
      def init(_), do: {320, 16_000, nil}

      def predict(%Audio{data: data}, state) do
        speech = for(<<x::little-signed-16 <- data>>, do: abs(x)) |> Enum.max()
        {if(speech > 1000, do: 1.0, else: 0.0), state}
      end
    end

    defp tone(ms, rate \\ 16_000) do
      for index <- 0..(div(rate * ms, 1000) - 1), into: <<>> do
        <<round(12_000 * :math.sin(2 * :math.pi() * 1000 * index / rate))::little-signed-16>>
      end
    end

    defp silence(ms, rate \\ 16_000), do: :binary.copy(<<0, 0>>, div(rate * ms, 1000))

    defp closed_port do
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)
      :ok = :gen_tcp.close(socket)
      port
    end

    test "an unreachable relay fails the output and tells its owner" do
      {:ok, output} =
        Output.start_link(
          url: "tcp://127.0.0.1:#{closed_port()}",
          broadcast: "agent",
          owner: self()
        )

      assert_receive {Output, ^output, {:error, reason}}, 10_000
      key = {self(), make_ref()}
      assert Output.start_turn(output, key) == {:error, reason}

      assert Output.push(output, key, %Audio{data: silence(20), sample_rate: 16_000}) ==
               {:error, reason}

      # The session flushes on cancel; a failed output must not fail that.
      assert Output.flush(output, key) == :ok
      assert Process.alive?(output)
    end

    test "audio waits for the relay, and a flush releases a held push" do
      # A relay that accepts TCP but never answers keeps the sink connecting.
      {:ok, silent} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(silent)

      {:ok, output} =
        Output.start_link(
          url: "tcp://127.0.0.1:#{port}",
          broadcast: "agent",
          owner: self(),
          max_queue_packets: 2
        )

      key = {self(), make_ref()}
      :ok = Output.start_turn(output, key)
      # An empty queue takes any amount.
      assert :ok = Output.push(output, key, %Audio{data: tone(100), sample_rate: 16_000})

      held =
        Task.async(fn ->
          Output.push(output, key, %Audio{data: tone(40), sample_rate: 16_000})
        end)

      refute Task.yield(held, 100)

      assert :ok = Output.flush(output, key)
      assert Task.await(held) == {:error, :stale_turn}

      assert Output.push(output, key, %Audio{data: tone(20), sample_rate: 16_000}) ==
               {:error, :stale_turn}

      refute_received {Output, ^output, {:error, _}}
    end

    describe "through a relay" do
      @describetag skip: !Relay.find_binary() && "needs moq-relay on PATH or in MOQ_RELAY"

      setup do
        relay = Relay.start_supervised!()
        test = self()

        {:ok, session} =
          AudioFlow.start_session(
            stt:
              {AudioFlow.Adapters.Function,
               run: fn audio, emit ->
                 send(test, {:heard, audio})
                 emit.("hello")
               end},
            llm: {AudioFlow.Adapters.Function, run: fn _, emit -> emit.("ok") end},
            tts: {AudioFlow.Adapters.Function, run: fn _, _ -> :ok end}
          )

        on_exit(fn -> if Process.alive?(session), do: AudioFlow.stop_session(session) end)

        broadcast = "agent-#{System.unique_integer([:positive])}"
        output = start_supervised!({Output, url: relay.url, broadcast: broadcast, owner: test})

        {:ok, _supervisor, input} =
          Input.start_link(
            url: relay.url,
            broadcast: broadcast,
            session: session,
            vad: {Detector, []},
            voice_input: [min_speech_ms: 60, min_silence_ms: 100, pre_roll_ms: 0]
          )

        assert_receive {Input, ^input, {:track, "audio"}}, 10_000
        %{output: output, input: input}
      end

      test "published speech reaches the subscriber's session as 16 kHz audio", %{output: output} do
        key = {self(), make_ref()}
        :ok = Output.start_turn(output, key)
        # Lead-in silence covers the subscription starting.
        pcm = silence(300) <> tone(400) <> silence(300)
        :ok = Output.push(output, key, %Audio{data: pcm, sample_rate: 16_000})
        :ok = Output.finish(output, key)

        assert_receive {:heard, %Audio{sample_rate: 16_000, data: heard}}, 10_000
        samples = for <<x::little-signed-16 <- heard>>, do: x
        # Most of the 400 ms tone survives Opus at 20 ms frames.
        assert Enum.count(samples, &(abs(&1) > 1000)) > 4000

        middle = Enum.drop_while(samples, &(abs(&1) < 1000)) |> Enum.slice(800, 3200)

        crossings =
          Enum.chunk_every(middle, 2, 1, :discard) |> Enum.count(fn [a, b] -> a < 0 != b < 0 end)

        # 1 kHz over 200 ms.
        assert crossings in 380..420
      end

      test "a flush stops publishing within a frame or two", %{output: output} do
        key = {self(), make_ref()}
        :ok = Output.start_turn(output, key)

        :ok =
          Output.push(output, key, %Audio{data: silence(300) <> tone(2000), sample_rate: 16_000})

        Process.sleep(500)
        :ok = Output.flush(output, key)

        # Silence after the flush lets the detector end the utterance.
        next = {self(), make_ref()}
        :ok = Output.start_turn(output, next)
        :ok = Output.push(output, next, %Audio{data: silence(300), sample_rate: 16_000})

        assert_receive {:heard, %Audio{data: heard}}, 10_000
        loud = Enum.count(for(<<x::little-signed-16 <- heard>>, do: x), &(abs(&1) > 1000))
        # About 200 ms of tone left before the flush, not the whole 2 s.
        assert loud < 8000
      end
    end
  end
end
