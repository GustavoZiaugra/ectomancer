defmodule Ectomancer.ObanBridgeJobsTest do
  @moduledoc """
  Calls the Oban tools while Oban runs real jobs, on `Oban.Engines.Lite`.
  """

  use ExUnit.Case, async: false

  alias Ectomancer.ObanBridge

  defmodule Repo do
    use Ecto.Repo, otp_app: :ectomancer, adapter: Ecto.Adapters.SQLite3
  end

  defmodule Migration do
    use Ecto.Migration
    def change, do: Oban.Migration.up()
  end

  defmodule Failing do
    use Oban.Worker, max_attempts: 1

    @impl Oban.Worker
    def perform(%{args: %{"pid" => pid}, attempt: attempt}) do
      pid |> String.to_charlist() |> :erlang.list_to_pid() |> send({:ran, attempt})
      {:error, "boom"}
    end
  end

  defmodule Slow do
    use Oban.Worker

    @impl Oban.Worker
    def perform(%{args: %{"pid" => pid}}) do
      pid = pid |> String.to_charlist() |> :erlang.list_to_pid()
      send(pid, {:started, self()})
      Process.sleep(1_000)
      send(pid, :finished)
      :ok
    end
  end

  defmodule DefaultMCP do
    use Ectomancer, name: "default-oban"
    expose_oban_jobs(authorize: fn actor, _action -> actor == :admin end)
  end

  defmodule NamedMCP do
    use Ectomancer, name: "named-oban"

    expose_oban_jobs(
      name: Ectomancer.ObanBridgeJobsTest.Oban,
      authorize: fn actor, _action -> actor == :admin end
    )
  end

  setup do
    original = Application.get_env(:ectomancer, :repo)
    Application.put_env(:ectomancer, :repo, Repo)

    path =
      Path.join(System.tmp_dir!(), "ectomancer_oban_#{System.unique_integer([:positive])}.db")

    start_supervised!({Repo, database: path, pool_size: 5, log: false})
    Ecto.Migrator.up(Repo, 1, Migration, log: false)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ectomancer, :repo, original),
        else: Application.delete_env(:ectomancer, :repo)

      for file <- Path.wildcard(path <> "*"), do: File.rm(file)
    end)
  end

  for {name, server} <- [{Oban, DefaultMCP}, {Ectomancer.ObanBridgeJobsTest.Oban, NamedMCP}] do
    describe "with the instance #{inspect(name)}" do
      setup do
        start_oban(unquote(name))
        %{oban: unquote(name), server: unquote(server)}
      end

      test "retry_job runs a discarded job again", %{oban: oban, server: server} do
        {:ok, job} = Oban.insert(oban, Failing.new(%{pid: pid()}))
        assert_receive {:ran, 1}, 5_000
        assert wait_for_state(job, "discarded").max_attempts == 1

        assert %{"job_id" => id} = call(server, :RetryJob, %{"job_id" => job.id})
        assert id == job.id
        assert_receive {:ran, 2}, 5_000
        assert wait_for_state(job, "discarded").attempt == 2
      end

      test "cancel_job stops a job that is running", %{oban: oban, server: server} do
        {:ok, job} = Oban.insert(oban, Slow.new(%{pid: pid()}))
        assert_receive {:started, worker}, 5_000
        ref = Process.monitor(worker)

        call(server, :CancelJob, %{"job_id" => job.id})
        assert_receive {:DOWN, ^ref, :process, _, _}, 900
        refute_receive :finished, 1_200
        assert wait_for_state(job, "cancelled").cancelled_at
      end

      test "list_oban_queues shows configured queues without jobs", %{oban: oban, server: server} do
        assert [%{"queue" => "default", "total" => 0}, %{"queue" => "mailers", "total" => 0}] =
                 call(server, :ListObanQueues, %{})["queues"]

        {:ok, _} = Oban.insert(oban, Slow.new(%{pid: pid()}, queue: :mailers, schedule_in: 60))
        {:ok, _} = Oban.insert(oban, Slow.new(%{pid: pid()}, queue: :elsewhere, schedule_in: 60))

        assert [{"default", 0}, {"elsewhere", 1}, {"mailers", 1}] =
                 for(
                   q <- call(server, :ListObanQueues, %{})["queues"],
                   do: {q["queue"], q["total"]}
                 )
      end
    end
  end

  describe "without a running instance" do
    test "retry_job leaves a job that Oban can run" do
      job =
        insert!(state: "discarded", attempt: 3, max_attempts: 3, discarded_at: DateTime.utc_now())

      assert {:ok, _} = ObanBridge.retry_job(job.id)

      assert %{state: "available", max_attempts: 4, discarded_at: nil} =
               Repo.get(Oban.Job, job.id)

      job = insert!(state: "retryable", attempt: 1, max_attempts: 3)
      assert {:ok, _} = ObanBridge.retry_job(job.id)
      assert %{state: "available", max_attempts: 3} = Repo.get(Oban.Job, job.id)
    end

    test "cancel_job keeps the job, and does not claim to stop a running one" do
      job = insert!(state: "available")
      assert {:ok, _} = ObanBridge.cancel_job(job.id)
      assert %{state: "cancelled", cancelled_at: %DateTime{}} = Repo.get(Oban.Job, job.id)
      assert {:error, message} = ObanBridge.cancel_job(job.id)
      assert message =~ "already completed, cancelled"

      job = insert!(state: "executing")
      assert {:error, message} = ObanBridge.cancel_job(job.id)
      assert message =~ "cannot be stopped"
      assert Repo.get(Oban.Job, job.id).state == "executing"
    end
  end

  defp start_oban(name) do
    start_supervised!(
      {Oban,
       name: name,
       repo: Repo,
       engine: Oban.Engines.Lite,
       notifier: Oban.Notifiers.PG,
       stage_interval: 50,
       queues: [default: 2, mailers: 1],
       log: false}
    )
  end

  defp insert!(attributes) do
    %{pid: pid()} |> Slow.new() |> Ecto.Changeset.change(attributes) |> Repo.insert!()
  end

  defp pid, do: self() |> :erlang.pid_to_list() |> List.to_string()

  defp call(server, tool, params) do
    frame = %{assigns: %{ectomancer_actor: :admin}}

    assert {:reply, %{isError: false, content: [%{"text" => text}]}, _frame} =
             Module.concat([server, Tool, tool]).execute(params, frame)

    Jason.decode!(text)
  end

  defp wait_for_state(job, state, attempts \\ 100) do
    case Repo.get(Oban.Job, job.id) do
      %{state: ^state} = job ->
        job

      %{state: other} ->
        if attempts == 0, do: flunk("job is #{other}, not #{state}")
        Process.sleep(50)
        wait_for_state(job, state, attempts - 1)
    end
  end
end
