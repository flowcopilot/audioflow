defmodule AudioFlowUIWeb.DashboardSocket do
  @moduledoc false
  use Phoenix.LiveView.Socket, []

  # Phoenix dispatches sockets before endpoint plugs. Check the verified
  # cookie and host before this transport can join any LiveView channel.
  def connect(_params, socket, %{uri: uri, session: session}) do
    if AudioFlowUIWeb.Access.dashboard?(uri, session), do: {:ok, socket}, else: :error
  end

  def connect(_, _, _), do: :error
end
