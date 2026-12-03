excluded =
  if(System.get_env("AUDIOFLOW_MODEL_TESTS") == "1", do: [], else: [:model]) ++
    if(System.get_env("AUDIOFLOW_PIPELINE_TESTS") == "1", do: [], else: [:pipeline_model]) ++
    if(System.get_env("AUDIOFLOW_DISTRIBUTED_TESTS") == "1", do: [], else: [:distributed]) ++
    if(System.get_env("AUDIOFLOW_HTTP_MODEL_TESTS") == "1", do: [], else: [:http_model])

# AudioFlow.Application loads the LLMDB model catalog at boot, which takes
# seconds. Wait for that load instead of starting one, so the first async test
# that resolves a model does not spend its assert_receive timeout on it, and a
# boot that stops loading it fails here.
loaded? =
  Enum.any?(1..300, fn _ ->
    LLMDB.snapshot() != nil or (Process.sleep(100) && false)
  end)

unless loaded?, do: raise("AudioFlow.Application did not load the LLMDB model catalog in 30 s")

# assert_receive returns as soon as the message arrives, so a long limit only
# slows failing tests and keeps loaded machines (parallel builds) from flaking.
ExUnit.start(exclude: excluded, assert_receive_timeout: 5000)
