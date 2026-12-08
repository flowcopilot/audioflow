defmodule AudioFlow.Graph.Nodes.Input do
  @moduledoc "Input nodes. Each one marks an input type that the agent accepts."
  @behaviour AudioFlow.Graph.Node

  @impl true
  def nodes do
    for {kind, title, description} <- [
          {:audio, "Audio input", "Mono 16-bit PCM from a microphone or a file."},
          {:image, "Image input", "RGB images or video frames."},
          {:text, "Text input", "Typed messages. They go directly to the LLM."}
        ] do
      %{
        type: "input.#{kind}",
        title: title,
        description: description,
        input: nil,
        output: kind,
        options: []
      }
    end
  end
end

defmodule AudioFlow.Graph.Nodes.Demo do
  @moduledoc "Synthetic nodes for setup checks. See `AudioFlow.Adapters.Demo`."
  @behaviour AudioFlow.Graph.Node

  @impl true
  def nodes do
    [
      spec("demo.stt", "Demo STT", "Emits a fixed transcript.", :audio, :text,
        event: :transcript
      ),
      spec("demo.llm", "Demo LLM", "Repeats the prompt.", :text, :text, history: true),
      spec("demo.tts", "Demo TTS", "Emits 50 ms of silent PCM.", :text, :audio,
        input_mode: :stream
      )
    ]
  end

  @impl true
  def adapter(type, _options) do
    stage = Map.fetch!(%{"demo.stt" => :stt, "demo.llm" => :llm, "demo.tts" => :tts}, type)
    {AudioFlow.Adapters.Demo, [stage: stage]}
  end

  defp spec(type, title, description, input, output, extra) do
    Map.merge(
      %{
        type: type,
        title: title,
        description: description,
        input: input,
        output: output,
        options: []
      },
      Map.new(extra)
    )
  end
end

defmodule AudioFlow.Graph.Nodes.ChatHTTP do
  @moduledoc "ReqLLM inference nodes, including the deprecated chat-completions configuration node."
  @behaviour AudioFlow.Graph.Node

  @impl true
  def nodes do
    for {type, title, prompt} <- [
          {"llm.chat_http", "Chat completions LLM (deprecated)", :system},
          {"llm.req_llm", "ReqLLM", :system_prompt}
        ] do
      %{
        type: type,
        title: title,
        description: "HTTP inference through a server-configured LLM profile.",
        input: :text,
        output: :text,
        history: true,
        options: [
          %{name: :profile, type: :string, required: true, description: "Server LLM profile."},
          %{name: prompt, type: :string, description: "System instruction."},
          %{name: :tools_profile, type: :string, description: "Trusted chat tool profile."},
          %{name: :timeout_ms, type: :positive, default: 30_000, description: "Request deadline."}
        ]
      }
    end
  end

  @impl true
  def adapter(type, options) do
    with {:ok, config} <- profile(:llm_profiles, options.profile, "LLM profile"),
         {:ok, tools} <- tools(options[:tools_profile]),
         {:ok, opts} <- configured_options(type, config, options, tools) do
      {module(type), credential(opts, config[:api_key_env])}
    end
  end

  defp configured_options(type, config, options, tools) do
    if Keyword.keyword?(config) and valid_profile?(type, config) do
      {:ok, request_options(type, config, options, tools)}
    else
      {:error, "invalid LLM profile #{inspect(options.profile)}"}
    end
  end

  defp valid_profile?("llm.chat_http", config) do
    nonempty?(config[:model]) and http_url?(config[:endpoint]) and valid_key?(config)
  end

  defp valid_profile?("llm.req_llm", config) do
    model = config[:model]
    base_url = config[:base_url]

    (nonempty?(model) or is_map(model)) and
      (base_url == nil or http_url?(base_url)) and valid_key?(config)
  end

  defp nonempty?(value), do: is_binary(value) and value != ""
  defp valid_key?(config), do: config[:api_key_env] == nil or nonempty?(config[:api_key_env])

  defp credential(opts, nil), do: opts
  defp credential(opts, key), do: Keyword.put(opts, :api_key, fn -> System.get_env(key) end)

  defp http_url?(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, fragment: nil}} ->
        scheme in ["http", "https"] and is_binary(host) and host != ""

      _ ->
        false
    end
  end

  defp http_url?(_), do: false

  defp request_options("llm.chat_http", config, options, tools) do
    Keyword.take(config, [:endpoint, :model]) ++
      Map.to_list(Map.take(options, [:system, :timeout_ms])) ++ [tools: tools]
  end

  defp request_options("llm.req_llm", config, options, tools) do
    Keyword.take(config, [:base_url, :model]) ++
      Map.to_list(Map.take(options, [:system_prompt])) ++
      [audio_flow: [tools: tools, timeout_ms: options.timeout_ms]]
  end

  defp module("llm.chat_http"), do: AudioFlow.Adapters.ChatHTTP
  defp module("llm.req_llm"), do: AudioFlow.Adapters.ReqLLM

  defp tools(nil), do: {:ok, []}
  defp tools(name), do: profile(:chat_tool_profiles, name, "chat tool profile")

  defp profile(key, name, label) do
    case Application.get_env(:audio_flow, key, %{}) do
      %{^name => value} -> {:ok, value}
      _ -> {:error, "unknown #{label} #{inspect(name)}"}
    end
  end
end

defmodule AudioFlow.Graph.Nodes.Audio do
  @moduledoc "Audio conversion nodes."
  @behaviour AudioFlow.Graph.Node

  @rates [8_000, 16_000, 22_050, 24_000, 44_100, 48_000]

  @impl true
  def nodes do
    [
      %{
        type: "audio.resample",
        title: "Resample",
        description: "Converts the complete PCM input to another sample rate.",
        input: :audio,
        output: :audio,
        options: [
          %{
            name: :sample_rate,
            type: {:enum, @rates},
            default: 16_000,
            description: "Output sample rate in Hz. Whisper needs 16000."
          }
        ]
      }
    ]
  end

  @impl true
  def adapter("audio.resample", %{sample_rate: rate}),
    do: {AudioFlow.Adapters.Function, [run: fn audio, emit -> emit.(resample(audio, rate)) end]}

  @doc "Converts complete mono signed 16-bit PCM with the shared low-pass filter."
  defdelegate resample(audio, rate), to: AudioFlow.Resampler, as: :convert
end
