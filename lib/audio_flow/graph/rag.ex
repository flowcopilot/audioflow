defmodule AudioFlow.Graph.Nodes.RAG do
  @moduledoc "Vector-to-document retrieval. Profiles are trusted application configuration."
  @behaviour AudioFlow.Graph.Node

  @impl true
  def nodes do
    [
      %{
        type: "rag.retrieve",
        title: "Retrieve documents",
        description: "Cosine search over pgvector embeddings; emits JSON documents.",
        input: :vector,
        output: :text,
        options: [
          %{
            name: :profile,
            type: :string,
            required: true,
            description: "Configured retrieval profile."
          },
          %{name: :limit, type: :integer, default: 5},
          %{name: :max_bytes, type: :positive, default: 32_768}
        ]
      }
    ]
  end

  @impl true
  def prerequisites("rag.retrieve", options) do
    if Map.has_key?(
         Application.get_env(:audio_flow, :retrieval_profiles, %{}),
         options["profile"]
       ),
       do: [],
       else: ["retrieval profile is not configured on the server (database/backend required)"]
  end

  @impl true
  def adapter("rag.retrieve", options) do
    name = options.profile

    case Application.get_env(:audio_flow, :retrieval_profiles, %{}) do
      %{^name => config} when options.limit in 1..100 ->
        if Keyword.keyword?(config) do
          {AudioFlow.RAG.Retrieve,
           Keyword.merge(config, limit: options.limit, max_bytes: options.max_bytes)}
        else
          {:error, "invalid retrieval profile #{inspect(name)}"}
        end

      %{^name => _} ->
        {:error, "retrieval limit must be between 1 and 100"}

      _ ->
        {:error, "unknown retrieval profile #{inspect(name)}"}
    end
  end
end
