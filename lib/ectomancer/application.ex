defmodule Ectomancer.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # An invalid limit should stop the boot, not every tool call
    Ectomancer.RateLimiter.validate_config!()

    children = [
      # Owns the rate limit table, which has to outlive the tool calls
      Ectomancer.RateLimiter.Table,
      # Names for WebSocket sessions, see Ectomancer.Plug.WebSocket
      {Registry, keys: :unique, name: Ectomancer.SessionRegistry}
    ]

    opts = [strategy: :one_for_one, name: Ectomancer.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
