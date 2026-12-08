defmodule AudioFlow.Graph.Nodes.ReqLLM do
  @moduledoc "HTTP inference through server-configured LLM profiles."
  @behaviour AudioFlow.Graph.Node

  @impl true
  def nodes do
    [
      %{
        type: "llm.req_llm",
        title: "ReqLLM",
        description: "HTTP inference through a server-configured LLM profile.",
        input: :text,
        output: :text,
        history: true,
        options: [
          %{name: :profile, type: :string, required: true, description: "Server LLM profile."},
          %{name: :system_prompt, type: :string, description: "System instruction."},
          %{name: :tools_profile, type: :string, description: "Trusted Jido tool profile."},
          %{name: :timeout_ms, type: :positive, default: 30_000, description: "Request deadline."}
        ]
      }
    ]
  end

  @impl true
  def adapter("llm.req_llm", options) do
    with {:ok, config} <- profile(:llm_profiles, options.profile, "LLM profile"),
         {:ok, tools} <- tools(options[:tools_profile]),
         :ok <- validate_profile(config, options.profile) do
      request =
        Keyword.take(config, [:base_url, :model]) ++
          Map.to_list(Map.take(options, [:system_prompt])) ++
          [audio_flow: [tools: tools, timeout_ms: options.timeout_ms]]

      {AudioFlow.Adapters.ReqLLM, credential(request, config[:api_key_env])}
    end
  end

  defp validate_profile(config, name) do
    if Keyword.keyword?(config) and valid_profile?(config),
      do: :ok,
      else: {:error, "invalid LLM profile #{inspect(name)}"}
  end

  defp valid_profile?(config) do
    model = config[:model]
    base_url = config[:base_url]
    key = config[:api_key_env]

    (nonempty?(model) or is_map(model)) and
      (base_url == nil or http_url?(base_url)) and (key == nil or nonempty?(key))
  end

  defp nonempty?(value), do: is_binary(value) and value != ""

  defp credential(opts, nil), do: opts
  defp credential(opts, key), do: Keyword.put(opts, :api_key, fn -> System.get_env(key) end)

  defp http_url?(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, fragment: nil}} ->
        scheme in ["http", "https"] and nonempty?(host)

      _ ->
        false
    end
  end

  defp http_url?(_), do: false

  defp tools(nil), do: {:ok, []}
  defp tools(name), do: profile(:chat_tool_profiles, name, "chat tool profile")

  defp profile(key, name, label) do
    case Application.get_env(:audio_flow, key, %{}) do
      %{^name => value} -> {:ok, value}
      _ -> {:error, "unknown #{label} #{inspect(name)}"}
    end
  end
end
