defmodule AudioFlow.Adapters.Providers.ReqLLMOptions do
  @moduledoc false

  def model(%LLMDB.Model{} = spec), do: ReqLLM.model(spec)

  def model(spec) when is_binary(spec) or (is_map(spec) and not is_struct(spec)),
    do: ReqLLM.model(spec)

  def model({provider, options} = spec) when is_atom(provider) and is_list(options),
    do: ReqLLM.model(spec)

  def model({provider, id, options} = spec)
      when is_atom(provider) and is_binary(id) and is_list(options),
      do: ReqLLM.model(spec)

  def model(_), do: {:error, :invalid_model}

  def resolve_key(options) do
    case Keyword.get(options, :api_key) do
      fun when is_function(fun, 0) ->
        case fun.() do
          nil -> {:ok, Keyword.delete(options, :api_key)}
          key when is_binary(key) -> {:ok, Keyword.put(options, :api_key, key)}
          _ -> {:error, :invalid_api_key}
        end

      _ ->
        {:ok, options}
    end
  end
end
