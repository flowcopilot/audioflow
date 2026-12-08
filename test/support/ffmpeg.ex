defmodule AudioFlow.Test.FFmpeg do
  @moduledoc false

  def run(args) do
    env = Map.new(System.get_env(), fn {key, _} -> {key, nil} end)
    System.cmd("ffmpeg", args, env: env)
  end
end
