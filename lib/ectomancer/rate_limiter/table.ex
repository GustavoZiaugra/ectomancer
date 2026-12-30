defmodule Ectomancer.RateLimiter.Table do
  @moduledoc false
  # Owns the ETS table of Ectomancer.RateLimiter. Each tool call runs in its own
  # process, so a table created during a call would be gone after it.

  use GenServer

  @table_name :ectomancer_rate_limit
  @cleanup_interval 60_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc false
  def name, do: @table_name

  @doc false
  # A bucket that was not used for a whole window is full again, the same as a
  # new one. Without this, limits per actor would keep a bucket for every actor.
  def delete_full_buckets do
    now = System.monotonic_time(:millisecond)

    :ets.select_delete(@table_name, [
      {{:_, :_, :"$1", :"$2"}, [{:>, :"$2", 0}, {:<, {:+, :"$1", :"$2"}, now}], [true]}
    ])
  end

  @impl true
  def init(nil) do
    :ets.new(@table_name, [:set, :public, :named_table, write_concurrency: true])
    schedule_cleanup()
    {:ok, nil}
  end

  @impl true
  def handle_info(:cleanup, state) do
    delete_full_buckets()
    schedule_cleanup()
    {:noreply, state}
  end

  defp schedule_cleanup, do: Process.send_after(self(), :cleanup, @cleanup_interval)
end
