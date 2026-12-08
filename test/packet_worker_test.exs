defmodule AudioFlow.PacketWorkerTest do
  use ExUnit.Case, async: true
  alias AudioFlow.Audio
  alias AudioFlow.PacketWorker
  alias AudioFlow.SmartTurn

  @script Path.expand("fixtures/packet_worker.escript", __DIR__)

  @moduletag capture_log: true
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    log = Path.join(dir, "worker.log")

    worker =
      start_supervised!(
        {PacketWorker, executable: System.find_executable("escript"), args: [@script, log]}
      )

    # The program starts with the first request. Start it now, so that the short
    # deadlines of the tests do not include its start-up time on a loaded machine.
    assert {:ok, "echo warm"} = PacketWorker.request(worker, "echo warm", 10_000)
    {:ok, worker: worker, log: log}
  end

  defp lines(log), do: log |> File.read!() |> String.split("\n", trim: true)
  defp starts(log), do: Enum.count(lines(log), &(&1 == "start"))

  test "a timed-out native process is stopped and the next request uses a new process",
       %{worker: worker, log: log} do
    assert {:ok, pid} = PacketWorker.request(worker, "pid", 1_000)
    assert {:error, :timeout} = PacketWorker.request(worker, "hang", 100)
    assert {:ok, "echo recovered"} = PacketWorker.request(worker, "echo recovered", 5_000)
    assert {:ok, new_pid} = PacketWorker.request(worker, "pid", 1_000)
    assert pid != new_pid

    assert {_, 1} =
             System.cmd("sh", ["-c", ~s(kill -0 "$1"), "sh", pid],
               stderr_to_stdout: true,
               env: %{}
             )

    assert starts(log) == 2
  end

  test "a crashed program is restarted", %{worker: worker, log: log} do
    assert {:error, {:worker_exit, 3}} = PacketWorker.request(worker, "die", 2000)
    assert {:ok, "echo again"} = PacketWorker.request(worker, "echo again", 5000)
    assert Process.alive?(worker)
    assert starts(log) == 2
  end

  test "stray messages do not stop the worker", %{worker: worker} do
    send(worker, :unexpected)
    send(worker, {make_ref(), {:data, "late"}})
    assert {:ok, "echo ok"} = PacketWorker.request(worker, "echo ok", 1000)
  end

  test "queued requests whose deadline passed never reach the program", %{
    worker: worker,
    log: log
  } do
    busy = Task.async(fn -> PacketWorker.request(worker, "slow:400", 2000) end)
    Process.sleep(100)

    assert {:error, :timeout} = PacketWorker.request(worker, "echo expired", 50)
    assert {:ok, "slow"} = Task.await(busy)
    assert {:ok, "echo live"} = PacketWorker.request(worker, "echo live", 1000)

    received = lines(log)
    assert "recv:echo live" in received
    refute "recv:echo expired" in received
  end

  test "queued requests whose caller died never reach the program", %{worker: worker, log: log} do
    busy = Task.async(fn -> PacketWorker.request(worker, "slow:400", 2000) end)
    Process.sleep(100)
    {pid, monitor} = spawn_monitor(fn -> PacketWorker.request(worker, "echo orphan", 2000) end)
    Process.sleep(50)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    assert {:ok, "slow"} = Task.await(busy)
    assert {:ok, "echo live"} = PacketWorker.request(worker, "echo live", 1000)

    refute "recv:echo orphan" in lines(log)
  end

  test "one worker serves several streams without cross-talk", %{worker: worker} do
    results =
      1..6
      |> Enum.map(fn i ->
        Task.async(fn -> PacketWorker.request(worker, "echo #{i}", 2000) end)
      end)
      |> Task.await_many()

    assert results == for(i <- 1..6, do: {:ok, "echo #{i}"})
  end

  test "Smart Turn recovers after a slow inference", %{worker: worker} do
    pcm = fn prefix -> prefix <> :binary.copy(<<0>>, 64) end
    slow = %Audio{data: pcm.("slow:700"), sample_rate: 16_000}
    fast = %Audio{data: pcm.("prob"), sample_rate: 16_000}

    assert_raise RuntimeError, fn -> SmartTurn.predict(slow, worker) end
    assert SmartTurn.predict(fast, worker) == 0.75
  end

  test "Smart Turn uses the configured speech endpoint deadline", %{worker: worker} do
    speaking = :binary.copy(<<32_000::little-signed-16>>, 512)
    silence = :binary.copy(<<0, 0>>, 512)
    audio = %Audio{data: speaking <> silence, sample_rate: 16_000}

    input =
      AudioFlow.VoiceInput.new({AudioFlow.Test.FrameDetector, []},
        min_speech_ms: 32,
        min_silence_ms: 32,
        turn_timeout_ms: 5_000,
        turn_detector: {SmartTurn, worker: worker}
      )

    assert {[:speech_started, {:utterance, result, reason}], _} =
             AudioFlow.VoiceInput.push(input, audio)

    assert reason == :semantic
    assert result == audio
  end
end
