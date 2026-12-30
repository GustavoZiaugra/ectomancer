defmodule Ectomancer.RateLimitTest do
  @moduledoc "The documented rate limit options, applied to calls through the plug."
  use ExUnit.Case, async: false

  alias Ectomancer.HTTPClient
  alias Ectomancer.RateLimiter

  defmodule Server do
    use Ectomancer, name: "limits", version: "1.0.0"

    tool :ping do
      handle(fn _params, _actor -> {:ok, "pong"} end)
    end

    tool :search_users do
      handle(fn _params, _actor -> {:ok, "found"} end)
    end
  end

  defmodule InlineServer do
    use Ectomancer,
      name: "inline-limits",
      version: "1.0.0",
      rate_limit: [max: 2, window_ms: 60_000]

    tool :ping do
      handle(fn _params, _actor -> {:ok, "pong"} end)
    end
  end

  @moduletag capture_log: true

  setup do
    RateLimiter.reset()

    on_exit(fn ->
      for key <- [:rate_limit, :rate_limits, :actor_from],
          do: Application.delete_env(:ectomancer, key)

      RateLimiter.reset()
    end)
  end

  test ":rate_limits with a global limit" do
    configure(:rate_limits, enabled: true, global: [max_requests: 2, time_window_ms: 60_000])
    client = start(Server)

    assert [:ok, :ok, :limited, :limited] = call(client, ~w(ping search_users ping search_users))
  end

  test ":rate_limits with a limit for one tool" do
    configure(:rate_limits,
      enabled: true,
      global: [max_requests: 100, time_window_ms: 60_000],
      per_tool: [search_users: [max_requests: 1, time_window_ms: 60_000]]
    )

    client = start(Server)

    assert [:ok, :limited, :ok, :ok] = call(client, ~w(search_users search_users ping ping))
  end

  test ":rate_limits with enabled: false" do
    configure(:rate_limits, enabled: false, global: [max_requests: 1, time_window_ms: 60_000])
    assert [:ok, :ok, :ok] = call(start(Server), ~w(ping ping ping))
  end

  test ":rate_limit" do
    configure(:rate_limit, max: 2, window_ms: 60_000, per_actor: false)
    assert [:ok, :ok, :limited] = call(start(Server), ~w(ping ping ping))
  end

  test "both settings are enforced together" do
    configure(:rate_limit, max: 1, window_ms: 60_000)
    configure(:rate_limits, global: [max_requests: 10, time_window_ms: 60_000])
    assert [:ok, :limited] = call(start(Server), ~w(ping ping))
  end

  test "use Ectomancer, rate_limit: ..." do
    assert [:ok, :ok, :limited] = call(start(InlineServer), ~w(ping ping ping))
  end

  test "use Ectomancer refuses a limit it cannot understand" do
    for limit <- ["[maximum: 1]", "[max: -1]", "[max: :none]", "10"] do
      assert_raise ArgumentError, ~r/rate limit/, fn ->
        Code.eval_string("""
        defmodule Ectomancer.RateLimitTest.Invalid do
          use Ectomancer, name: "invalid", rate_limit: #{limit}
        end
        """)
      end
    end
  end

  test "the application does not start with a limit it cannot understand" do
    for {key, value} <- [
          rate_limit: [maximum: 1],
          rate_limits: [golbal: [max_requests: 1]],
          rate_limits: [enabled: "yes"],
          rate_limits: [per_tool: [ping: [max_requests: "1"]]],
          rate_limits: [per_tool: [:ping]]
        ] do
      configure(key, value)
      assert_raise ArgumentError, ~r/rate limit/, &RateLimiter.validate_config!/0
      Application.delete_env(:ectomancer, key)
    end

    assert RateLimiter.validate_config!() == :ok
  end

  test "a new session does not start with a new limit" do
    configure(:rate_limit, max: 1, window_ms: 60_000)
    first = start(Server)

    assert [:ok] = call(first, ["ping"])
    assert [:limited] = call(HTTPClient.connect(Server), ["ping"])
  end

  test "per_actor counts each actor, also when other fields of the actor change" do
    configure(:rate_limit, max: 1, window_ms: 60_000, per_actor: true)

    Application.put_env(:ectomancer, :actor_from, fn conn ->
      [id] = Plug.Conn.get_req_header(conn, "x-id")
      %{id: id, last_seen_at: System.unique_integer()}
    end)

    alice = start(Server, [{"x-id", "alice"}])
    bob = HTTPClient.connect(Server, [{"x-id", "bob"}])

    assert [:ok, :limited] = call(alice, ~w(ping ping))
    assert [:ok, :limited] = call(bob, ~w(ping ping))
  end

  test "concurrent calls are all counted and none crashes" do
    configure(:rate_limit, max: 50, window_ms: 3_600_000)
    client = start(Server)
    clients = [client | for(_ <- 1..9, do: HTTPClient.connect(Server))]

    results =
      clients
      |> Task.async_stream(&call(&1, List.duplicate("ping", 20)), max_concurrency: 10)
      |> Enum.flat_map(fn {:ok, results} -> results end)

    assert Enum.frequencies(results) == %{ok: 50, limited: 150}
  end

  defp configure(key, value), do: Application.put_env(:ectomancer, key, value)

  defp start(server, headers \\ []) do
    start_supervised!({server, transport: {:streamable_http, start: true}})
    HTTPClient.connect(server, headers)
  end

  defp call(client, tools) do
    Enum.map(tools, fn tool ->
      case HTTPClient.call_tool(client, tool) do
        %{"result" => _} -> :ok
        %{"error" => %{"code" => -32_029}} -> :limited
        other -> other
      end
    end)
  end
end
