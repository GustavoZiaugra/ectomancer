defmodule Ectomancer.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      # Names for WebSocket sessions, see Ectomancer.Plug.WebSocket
      {Registry, keys: :unique, name: Ectomancer.SessionRegistry}
    ]

    opts = [strategy: :one_for_one, name: Ectomancer.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
