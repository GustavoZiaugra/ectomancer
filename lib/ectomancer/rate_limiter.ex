defmodule Ectomancer.RateLimiter do
  @moduledoc """
  Token bucket rate limiter backed by ETS.

  Limits how many tools can be called, for the whole application, per tool, per
  server, and per actor. Designed for LLM clients that may make rapid consecutive
  requests. Calls above a limit are answered with the error code `-32029`.

  ## Configuration

  In `config.exs`, for all servers together and for single tools:

      config :ectomancer, :rate_limits,
        enabled: true,
        global: [max_requests: 100, time_window_ms: 60_000],
        per_tool: [search_users: [max_requests: 10, time_window_ms: 60_000]]

  The shorter form sets one limit for all servers together:

      config :ectomancer, :rate_limit,
        max: 100,
        window_ms: 60_000,
        per_actor: false

  For one server, in `use Ectomancer`:

      use Ectomancer,
        name: "my-app",
        rate_limit: [max: 100, window_ms: 60_000]

  Every limit takes the same options:

    * `:max` or `:max_requests` - Calls allowed per window. Default: `100`
    * `:window_ms` or `:time_window_ms` - Length of the window. Default: `60_000`
    * `:per_actor` - Count each actor separately. Default: `false`. Actors with an
      `:id` are told apart by their struct and `:id`, others by their whole value

  When several limits are configured, a call must be within all of them. Only calls
  that pass authorization count. Limits are kept in memory, per node.

  An option that is not understood raises `ArgumentError`: for `use Ectomancer` at
  compile time, and for the application config when `:ectomancer` starts.

  ## Algorithm

  Token bucket with self-refilling tokens. On each request:

    1. Read the bucket: its tokens and when they were last refilled
    2. Calculate new tokens based on elapsed time since last refill
    3. Cap at `max` (burst capacity)
    4. If >= 1 token available: consume one, write new state. If another call
       changed the bucket in the meantime, start again
    5. If no tokens: return `{:error, :rate_limited, retry_after_ms}`
  """

  alias Ectomancer.RateLimiter.Table

  @table_name Table.name()

  @default_limit %{max: 100, window_ms: 60_000, per_actor: false}

  @doc """
  Makes sure the ETS table exists. Idempotent — safe to call multiple times.

  The `:ectomancer` application creates the table when it starts, so this is only
  needed in code that runs without starting its applications.
  """
  @spec init() :: :ok
  def init do
    {:ok, _started} = Application.ensure_all_started(:ectomancer)
    :ok
  end

  @doc """
  Checks if a request is within configured rate limits.

  ## Options

    * `:max` — Maximum token capacity (burst limit). Default: `100`
    * `:window_ms` — Refill window in milliseconds. Default: `60_000`
    * `:key` — Bucket identifier. Default: `:global`

  ## Returns

    * `:ok` — Request allowed, one token consumed
    * `{:error, :rate_limited, retry_after_ms}` — Denied, suggests retry delay
  """
  @spec check(keyword()) :: :ok | {:error, :rate_limited, non_neg_integer()}
  def check(opts \\ []) do
    max = Keyword.get(opts, :max, @default_limit.max)
    window_ms = Keyword.get(opts, :window_ms, @default_limit.window_ms)
    key = Keyword.get(opts, :key, :global)

    # As a binary, because atoms such as :_ inside a key would be wildcards
    case take_token(:erlang.term_to_binary(key, [:deterministic]), max, window_ms) do
      :ok ->
        :ok

      {:error, :rate_limited, retry_after} ->
        Ectomancer.Telemetry.rate_limited(key, window_ms)
        {:error, :rate_limited, retry_after}
    end
  end

  defp take_token(id, max, window_ms) do
    now = System.monotonic_time(:millisecond)
    refill_per_ms = if window_ms > 0, do: max / window_ms, else: 0

    bucket = @table_name |> :ets.lookup(id) |> List.first()
    tokens = available_tokens(bucket, max, refill_per_ms, now)

    cond do
      tokens < 1 -> {:error, :rate_limited, retry_after(tokens, refill_per_ms, window_ms)}
      write(bucket, {id, tokens - 1, now, window_ms}) -> :ok
      # Another call changed the bucket first
      true -> take_token(id, max, window_ms)
    end
  end

  defp available_tokens(nil, max, _refill_per_ms, _now), do: max

  defp available_tokens({_id, tokens, refilled_at, _window_ms}, max, refill_per_ms, now) do
    min(max, tokens + max(now - refilled_at, 0) * refill_per_ms)
  end

  defp retry_after(_tokens, refill_per_ms, window_ms) when refill_per_ms <= 0, do: window_ms
  defp retry_after(tokens, refill_per_ms, _window_ms), do: ceil((1 - tokens) / refill_per_ms)

  defp write(nil, new), do: :ets.insert_new(@table_name, new)

  defp write(old, new) do
    :ets.select_replace(@table_name, [{old, [], [{:const, new}]}]) == 1
  end

  @doc false
  # Applies every configured limit to a tool call, the most specific one first
  # so that calls refused by it do not use up the others.
  def check_tool_call(server, tool_name, actor) do
    limits = tool_limits(tool_name) ++ server_limits(server) ++ app_limits()

    Enum.reduce_while(limits, :ok, fn {key, limit}, :ok ->
      key = if limit.per_actor, do: actor_key(key, actor), else: key

      case check(max: limit.max, window_ms: limit.window_ms, key: key) do
        :ok -> {:cont, :ok}
        limited -> {:halt, limited}
      end
    end)
  end

  defp actor_key(:global, actor), do: {:actor, actor_id(actor)}
  defp actor_key(key, actor), do: {key, {:actor, actor_id(actor)}}

  # The other fields of an actor can change between requests
  defp actor_id(%{id: id} = actor) when not is_nil(id), do: {Map.get(actor, :__struct__), id}
  defp actor_id(actor), do: actor

  defp server_limits(server) do
    if Code.ensure_loaded?(server) and function_exported?(server, :__ectomancer_rate_limit__, 0),
      do: named({:server, server}, server.__ectomancer_rate_limit__()),
      else: []
  end

  defp tool_limits(tool_name), do: named({:tool, tool_name}, rate_limits().per_tool[tool_name])

  defp app_limits do
    named(:all_tools, rate_limits().global) ++ named(:global, rate_limit())
  end

  defp named(_key, nil), do: []
  defp named(key, limit), do: [{key, limit}]

  defp rate_limits, do: parse_limits!(Application.get_env(:ectomancer, :rate_limits))
  defp rate_limit, do: parse_limit!(Application.get_env(:ectomancer, :rate_limit))

  @doc false
  def validate_config! do
    rate_limits()
    rate_limit()
    :ok
  end

  @doc false
  # Parses one limit into a map, or nil for no limit
  def parse_limit!(nil), do: nil

  def parse_limit!(options) do
    if Keyword.keyword?(options),
      do: Enum.reduce(options, @default_limit, &parse_option!/2),
      else: invalid!(options)
  end

  defp parse_option!({key, max}, limit)
       when key in [:max, :max_requests] and is_number(max) and max >= 0,
       do: %{limit | max: max}

  defp parse_option!({key, window_ms}, limit)
       when key in [:window_ms, :time_window_ms] and is_integer(window_ms) and window_ms >= 0,
       do: %{limit | window_ms: window_ms}

  defp parse_option!({:per_actor, per_actor}, limit) when is_boolean(per_actor),
    do: %{limit | per_actor: per_actor}

  defp parse_option!(option, _limit), do: invalid!([option])

  defp parse_limits!(nil), do: %{global: nil, per_tool: %{}}

  defp parse_limits!(options) do
    if not Keyword.keyword?(options), do: invalid!(options)

    {enabled, options} = Keyword.pop(options, :enabled, true)
    if not is_boolean(enabled), do: invalid!(enabled: enabled)

    limits = Enum.reduce(options, parse_limits!(nil), &parse_level!/2)
    if enabled, do: limits, else: parse_limits!(nil)
  end

  defp parse_level!({:global, limit}, limits), do: %{limits | global: parse_limit!(limit)}

  defp parse_level!({:per_tool, tools}, limits) when is_list(tools) do
    per_tool =
      Map.new(tools, fn
        {tool, limit} -> {to_string(tool), parse_limit!(limit)}
        other -> invalid!(other)
      end)

    %{limits | per_tool: per_tool}
  end

  defp parse_level!(option, _limits), do: invalid!([option])

  @spec invalid!(term()) :: no_return()
  defp invalid!(options) do
    raise ArgumentError,
          "Invalid Ectomancer rate limit: #{inspect(options)}. " <>
            "See the documentation of Ectomancer.RateLimiter for the options"
  end

  @doc """
  Resets all rate limit buckets. Useful for testing.
  """
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table_name)
    :ok
  end
end
