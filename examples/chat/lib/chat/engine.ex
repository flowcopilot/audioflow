defmodule Chat.Engine do
  @moduledoc "Profile boundary: only native builds start model processes."
  @compile {:no_warn_undefined, Chat.LocalEngine}
  def native?, do: Application.fetch_env!(:chat, :native_profile)

  def child_spec(_) do
    if native?(),
      do: %{
        id: __MODULE__,
        start:
          {Supervisor, :start_link,
           [[AudioFlow.Servings, Chat.LocalEngine], [strategy: :one_for_one]]}
      },
      else: %{id: __MODULE__, start: {Agent, :start_link, [fn -> nil end]}}
  end

  def topic, do: "models"

  def status do
    if native?(),
      do: Chat.LocalEngine.status(),
      else: %{
        selection: Chat.Catalog.defaults(),
        status: %{},
        memory_gb: 0
      }
  end

  def select(stage, id) do
    cond do
      is_nil(Chat.Catalog.fetch(stage, id)) -> {:error, :unknown_selection}
      native?() -> Chat.LocalEngine.select(stage, id)
      true -> {:error, :native_profile_required}
    end
  end

  def run(stage, input, emit) do
    if native?(),
      do: Chat.LocalEngine.run(stage, input, emit),
      else: {:error, :native_profile_required}
  end

  def transcribe(audio),
    do: if(native?(), do: Chat.LocalEngine.transcribe(audio), else: {:error, :synthetic_demo})
end
