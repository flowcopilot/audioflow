if System.get_env("AUDIOFLOW_MEDIA") == "1" do
  defmodule AudioFlow.PCMSinkTest do
    use ExUnit.Case, async: true
    @moduletag capture_log: true
    import Membrane.ChildrenSpec
    import Membrane.Testing.Assertions

    alias AudioFlow.Adapters.Demo
    alias Membrane.Testing.Pipeline

    defmodule FailingOutput do
      @behaviour AudioFlow.Output
      @impl true
      def start_turn(_, _), do: :ok
      @impl true
      def push(_, _, _), do: :ok
      @impl true
      def finish(_, _), do: :ok
      @impl true
      def flush(_, _), do: {:error, :device_gone}
    end

    test "Membrane frames interrupt a reply and submit one complete utterance" do
      owner = self()

      options =
        Keyword.merge(Demo.options(),
          stt:
            {AudioFlow.Adapters.Function,
             run: fn audio, emit ->
               send(owner, {:transcribed, audio})
               emit.("Hello")
             end},
          llm:
            {AudioFlow.Adapters.Function,
             run: fn _, emit ->
               send(owner, {:generating, self()})

               receive do
                 :continue -> emit.("A reply.")
               end
             end}
        )

      {:ok, session} = AudioFlow.start_session(options)
      on_exit(fn -> if Process.alive?(session), do: AudioFlow.stop_session(session) end)
      original = %AudioFlow.Audio{data: <<0, 0>>, sample_rate: 16_000}
      {:ok, first_turn} = AudioFlow.submit(session, original)
      assert_receive {:transcribed, ^original}
      assert_receive {:generating, first_worker}
      monitor = Process.monitor(first_worker)

      speech = :binary.copy(<<32_000::little-signed-16>>, 512 * 3)
      silence = :binary.copy(<<0, 0>>, 512 * 2)
      data = speech <> silence
      parts = [binary_part(data, 0, 300), binary_part(data, 300, byte_size(data) - 300)]

      spec =
        child(:source, %Membrane.Testing.Source{
          output: parts,
          stream_format: %Membrane.RawAudio{
            sample_format: :s16le,
            channels: 1,
            sample_rate: 16_000
          }
        })
        |> child(:input, %AudioFlow.PCMSink{
          session: session,
          vad: {AudioFlow.Test.FrameDetector, []},
          voice_input: [pre_roll_ms: 0, min_silence_ms: 64]
        })

      pipeline = Pipeline.start_link_supervised!(spec: spec)
      assert_pipeline_notified(pipeline, :input, {:audio_flow_speech_started, ^session})
      assert_receive {AudioFlow, ^session, ^first_turn, {:cancelled, _}}
      assert_receive {:DOWN, ^monitor, :process, ^first_worker, :killed}
      assert_pipeline_notified(pipeline, :input, {:audio_flow_input, {:ok, next_turn}})
      assert_receive {:transcribed, %AudioFlow.Audio{data: ^data, sample_rate: 16_000}}
      assert_receive {:generating, next_worker}
      send(next_worker, :continue)
      assert_receive {AudioFlow, ^session, ^next_turn, {:audio, %AudioFlow.Audio{}}}
      assert_receive {AudioFlow, ^session, ^next_turn, {:done, _}}
      assert_end_of_stream(pipeline, :input)
    end

    test "speech reports output flush errors without stopping capture" do
      parent = self()

      options =
        Keyword.merge(Demo.options(),
          output: {FailingOutput, nil},
          stt:
            {AudioFlow.Adapters.Function,
             run: fn audio, emit ->
               send(parent, {:transcribed, audio})
               emit.("Hello")
             end},
          llm: {AudioFlow.Adapters.Function, run: fn _, _ -> Process.sleep(:infinity) end}
        )

      {:ok, session} = AudioFlow.start_session(options)
      on_exit(fn -> if Process.alive?(session), do: AudioFlow.stop_session(session) end)
      initial_audio = %AudioFlow.Audio{data: <<0, 0>>, sample_rate: 16_000}
      assert {:ok, turn} = AudioFlow.submit(session, initial_audio)
      assert_receive {:transcribed, ^initial_audio}

      speech = :binary.copy(<<32_000::little-signed-16>>, 512 * 3)

      spec =
        child(:source, %Membrane.Testing.Source{
          output: [speech],
          stream_format: %Membrane.RawAudio{
            sample_format: :s16le,
            channels: 1,
            sample_rate: 16_000
          }
        })
        |> child(:input, %AudioFlow.PCMSink{
          session: session,
          vad: {AudioFlow.Test.FrameDetector, []},
          voice_input: [pre_roll_ms: 0]
        })

      pipeline = Pipeline.start_link_supervised!(spec: spec)
      assert_pipeline_notified(pipeline, :input, {:audio_flow_speech_started, ^session})

      assert_pipeline_notified(
        pipeline,
        :input,
        {:audio_flow_input, {:error, {:cancel, :device_gone}}}
      )

      assert_receive {AudioFlow, ^session, ^turn, {:error, {:output_flush, :device_gone}, _}}
      assert_pipeline_notified(pipeline, :input, {:audio_flow_input, {:ok, _}})
      assert_receive {:transcribed, %AudioFlow.Audio{data: ^speech}}
      assert_end_of_stream(pipeline, :input)
    end

    defmodule CompleteTurn do
      def init(options), do: options

      def predict(_audio, options) do
        send(options[:owner], :turn_started)
        0.9
      end
    end

    test "async semantic checks submit the utterance from handle_info" do
      {:ok, session} = AudioFlow.start_session(Demo.options())
      on_exit(fn -> if Process.alive?(session), do: AudioFlow.stop_session(session) end)

      data =
        :binary.copy(<<32_000::little-signed-16>>, 512 * 3) <> :binary.copy(<<0, 0>>, 512 * 2)

      # The source stays open after its buffers, so only handle_info can end the utterance.
      source = %Membrane.Testing.Source{
        output:
          {[data],
           fn
             [], _size ->
               receive do
                 :never -> {[], []}
               end

             [payload | rest], _size ->
               {[buffer: {:output, %Membrane.Buffer{payload: payload}}, redemand: :output], rest}
           end},
        stream_format: %Membrane.RawAudio{
          sample_format: :s16le,
          channels: 1,
          sample_rate: 16_000
        }
      }

      spec =
        child(:source, source)
        |> child(:input, %AudioFlow.PCMSink{
          session: session,
          vad: {AudioFlow.Test.FrameDetector, []},
          voice_input: [
            pre_roll_ms: 0,
            min_silence_ms: 64,
            turn_detector: {CompleteTurn, owner: self()},
            async_turn: true
          ]
        })

      pipeline = Pipeline.start_link_supervised!(spec: spec)
      assert_receive :turn_started, 2000
      assert_pipeline_notified(pipeline, :input, {:audio_flow_input, {:ok, _turn}}, 2000)
    end
  end
end
