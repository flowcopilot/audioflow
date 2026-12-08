defmodule AudioFlow.PacketWorkerTest do
  use ExUnit.Case, async: true

  alias AudioFlow.Audio
  alias AudioFlow.PacketWorker
  alias AudioFlow.SmartTurn
  alias AudioFlow.VoiceInput

  defp worker do
    executable = System.find_executable("escript")
    args = [Path.join(__DIR__, "fixtures/packet_worker.escript")]
    start_supervised!({PacketWorker, executable: executable, args: args})
  end

  test "a deadline stops the old process and the worker serves the next request" do
    pid = worker()
    assert {:ok, old_pid} = PacketWorker.request(pid, "pid", 1_000)
    assert {:error, :timeout} = PacketWorker.request(pid, "wait", 20)
    assert {:ok, new_pid} = PacketWorker.request(pid, "pid", 5_000)
    assert old_pid != new_pid
    assert {_, 1} = System.cmd("kill", ["-0", old_pid], stderr_to_stdout: true, env: %{})
  end

  test "Smart Turn uses the configured speech endpoint deadline" do
    speaking = :binary.copy(<<32_000::little-signed-16>>, 512)
    silence = :binary.copy(<<0, 0>>, 512)
    audio = %Audio{data: speaking <> silence, sample_rate: 16_000}

    input =
      VoiceInput.new({AudioFlow.Test.FrameDetector, []},
        min_speech_ms: 32,
        min_silence_ms: 32,
        turn_timeout_ms: 5_000,
        turn_detector: {SmartTurn, worker: worker()}
      )

    assert {[:speech_started, {:utterance, result, reason}], _} =
             VoiceInput.push(input, audio)

    assert reason == :semantic
    assert result == audio
  end
end
