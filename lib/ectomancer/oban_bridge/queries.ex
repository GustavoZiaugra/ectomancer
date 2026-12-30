if Code.ensure_loaded?(Oban) do
  defmodule Ectomancer.ObanBridge.Queries do
    @moduledoc false

    import Ecto.Query

    alias Ectomancer.Repo.Filtering

    require Logger

    # Tools take the name of the Oban instance. The defaults are for the instance that
    # `{Oban, config}` starts without a `:name`.

    def list_queues(name \\ Oban) do
      _ = repo()

      try do
        queues =
          Oban.Job
          |> select(
            [j],
            {j.queue, fragment("COUNT(*)"),
             fragment("SUM(CASE WHEN state = 'executing' THEN 1 ELSE 0 END)"),
             fragment("SUM(CASE WHEN state = 'available' THEN 1 ELSE 0 END)"),
             fragment("SUM(CASE WHEN state = 'retryable' THEN 1 ELSE 0 END)"),
             fragment("SUM(CASE WHEN state = 'discarded' THEN 1 ELSE 0 END)")}
          )
          |> group_by([j], j.queue)
          |> order_by([j], j.queue)
          |> repo_all()

        formatted =
          Enum.map(queues, fn {queue, total, executing, available, retryable, discarded} ->
            %{
              queue: queue,
              total: total || 0,
              executing: executing || 0,
              available: available || 0,
              retryable: retryable || 0,
              discarded: discarded || 0
            }
          end)

        {:ok, %{queues: with_idle_queues(formatted, name)}}
      rescue
        e ->
          log_query_error(:list_queues, e, __STACKTRACE__)
          {:error, "Failed to list queues"}
      end
    end

    # Queues without jobs have no rows to count
    defp with_idle_queues(queues, name) do
      idle =
        for queue <- configured_queues(name), Enum.all?(queues, &(&1.queue != queue)) do
          %{queue: queue, total: 0, executing: 0, available: 0, retryable: 0, discarded: 0}
        end

      Enum.sort_by(queues ++ idle, & &1.queue)
    end

    defp configured_queues(name) do
      if running?(name),
        do: Enum.map(Oban.config(name).queues, fn {queue, _opts} -> to_string(queue) end),
        else: []
    end

    defp running?(name), do: is_pid(Oban.whereis(name))

    def get_queue_depth(queue_name) when is_binary(queue_name) do
      _ = repo()

      try do
        counts =
          Oban.Job
          |> where([j], j.queue == ^queue_name)
          |> select([j], {
            fragment("COUNT(*)"),
            fragment("SUM(CASE WHEN state = 'executing' THEN 1 ELSE 0 END)"),
            fragment("SUM(CASE WHEN state = 'available' THEN 1 ELSE 0 END)"),
            fragment("SUM(CASE WHEN state = 'retryable' THEN 1 ELSE 0 END)"),
            fragment("SUM(CASE WHEN state = 'discarded' THEN 1 ELSE 0 END)")
          })
          |> repo_one()

        case counts do
          nil ->
            {:ok,
             %{
               queue: queue_name,
               total: 0,
               executing: 0,
               available: 0,
               retryable: 0,
               discarded: 0
             }}

          {total, executing, available, retryable, discarded} ->
            {:ok,
             %{
               queue: queue_name,
               total: total || 0,
               executing: executing || 0,
               available: available || 0,
               retryable: retryable || 0,
               discarded: discarded || 0
             }}
        end
      rescue
        e ->
          log_query_error(:get_queue_depth, e, __STACKTRACE__)
          {:error, "Failed to get queue depth"}
      end
    end

    def get_queue_depth(_), do: {:error, "queue_name must be a string"}

    def list_stuck_jobs(filters \\ %{}) do
      _ = repo()

      try do
        query =
          Oban.Job
          |> where([j], j.state == "executing")

        query =
          Enum.reduce(filters, query, fn
            {:queue, queue}, q ->
              where(q, [j], j.queue == ^queue)

            {:worker, worker}, q ->
              where(q, [j], j.worker == ^worker)

            {:min_age_minutes, minutes}, q ->
              cutoff = DateTime.utc_now() |> DateTime.add(-minutes, :minute)
              where(q, [j], j.attempted_at < ^cutoff)

            _, q ->
              q
          end)

        query =
          query
          |> order_by([j], desc: j.attempted_at)
          |> limit(^Filtering.clamp_limit(filters[:limit]))

        jobs = repo_all(query)

        formatted =
          Enum.map(jobs, fn job ->
            %{
              id: job.id,
              queue: job.queue,
              worker: job.worker,
              args: job.args,
              state: job.state,
              attempt: job.attempt,
              max_attempts: job.max_attempts,
              attempted_at: job.attempted_at,
              inserted_at: job.inserted_at,
              errors: job.errors
            }
          end)

        {:ok, %{jobs: formatted, count: length(formatted)}}
      rescue
        e ->
          log_query_error(:list_stuck_jobs, e, __STACKTRACE__)
          {:error, "Failed to list stuck jobs"}
      end
    end

    def retry_job(job_id, name \\ Oban)

    def retry_job(job_id, name) when is_integer(job_id) do
      _ = repo()

      try do
        Oban.Job
        |> where([j], j.id == ^job_id)
        |> where([j], j.state in ["retryable", "discarded"])
        |> retry_all(name)
        |> case do
          0 -> {:error, "Job #{job_id} not found or not in retryable/discarded state"}
          _ -> {:ok, %{message: "Job #{job_id} scheduled for retry", job_id: job_id}}
        end
      rescue
        e ->
          log_query_error(:retry_job, e, __STACKTRACE__)
          {:error, "Failed to retry job"}
      end
    end

    def retry_job(_, _name), do: {:error, "job_id must be an integer"}

    defp retry_all(query, name) do
      if running?(name) do
        {:ok, count} = Oban.retry_all_jobs(name, query)
        count
      else
        # What Oban does. It never runs a job that has no attempts left
        {count, _} =
          query
          |> update([j],
            set: [
              state: "available",
              max_attempts:
                fragment(
                  "CASE WHEN ? >= ? THEN ? + 1 ELSE ? END",
                  j.attempt,
                  j.max_attempts,
                  j.attempt,
                  j.max_attempts
                ),
              scheduled_at: ^DateTime.utc_now(),
              completed_at: nil,
              cancelled_at: nil,
              discarded_at: nil
            ]
          )
          |> repo_update_all([])

        count
      end
    end

    def cancel_job(job_id, name \\ Oban)

    def cancel_job(job_id, name) when is_integer(job_id) do
      _ = repo()

      try do
        query = where(Oban.Job, [j], j.id == ^job_id)

        case cancel_all(query, name) do
          0 -> {:error, not_cancelled(query, job_id, name)}
          _ -> {:ok, %{message: "Job #{job_id} cancelled", job_id: job_id}}
        end
      rescue
        e ->
          log_query_error(:cancel_job, e, __STACKTRACE__)
          {:error, "Failed to cancel job"}
      end
    end

    def cancel_job(_, _name), do: {:error, "job_id must be an integer"}

    defp cancel_all(query, name) do
      if running?(name) do
        {:ok, count} = Oban.cancel_all_jobs(name, query)
        count
      else
        # Only Oban can stop a job that is executing
        {count, _} =
          query
          |> where([j], j.state not in ["executing", "completed", "cancelled", "discarded"])
          |> repo_update_all(set: [state: "cancelled", cancelled_at: DateTime.utc_now()])

        count
      end
    end

    defp not_cancelled(query, job_id, name) do
      if repo_one(select(query, [j], j.state)) == "executing" do
        "Job #{job_id} is executing and cannot be stopped, because the Oban instance " <>
          "#{inspect(name)} is not running here"
      else
        "Job #{job_id} not found or already completed, cancelled or discarded"
      end
    end

    def repo do
      Application.get_env(:ectomancer, :repo) ||
        raise ArgumentError,
              "Ectomancer repo not configured. Set config :ectomancer, :repo, YourApp.Repo"
    end

    defp log_query_error(operation, exception, stacktrace) do
      Logger.error(
        "Ectomancer.ObanBridge #{operation} failed: " <>
          Exception.format(:error, exception, stacktrace)
      )
    end

    defp repo_all(query), do: repo().all(query)
    defp repo_one(query), do: repo().one(query)
    defp repo_update_all(query, opts), do: repo().update_all(query, opts)
  end
else
  defmodule Ectomancer.ObanBridge.Queries do
    @moduledoc false
  end
end
