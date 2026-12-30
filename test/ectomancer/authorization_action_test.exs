# credo:disable-for-this-file Credo.Check.Design.AliasUsage
defmodule Ectomancer.AuthorizationActionTest do
  @moduledoc "The action that authorization functions and policy modules receive."
  use Ectomancer.DataCase

  defmodule Doc do
    use Ecto.Schema

    schema "action_docs" do
      field(:title, :string)
      field(:deleted_at, :utc_datetime)
    end
  end

  defmodule PageController do
    def run(conn, _params), do: %{conn | status: 200}
  end

  defmodule Router do
    def __routes__ do
      for verb <- [:get, :post, :put, :patch, :delete, :*] do
        %{path: "/pages", plug: PageController, plug_opts: :run, verb: verb}
      end
    end
  end

  # Tells the test which action it got, then refuses
  defmodule Report do
    def authorize(actor, action) do
      send(actor.pid, {:action, action})
      {:error, "refused"}
    end
  end

  @actions [
    :list,
    :get,
    :create,
    :update,
    :destroy,
    :upsert,
    :batch_create,
    :batch_update,
    :batch_destroy
  ]

  defmodule Server do
    use Ectomancer, name: "actions", version: "1.0.0", authorize: Report

    expose(Doc,
      actions: [
        :list,
        :get,
        :create,
        :update,
        :destroy,
        :upsert,
        :batch_create,
        :batch_update,
        :batch_destroy
      ],
      conflict_target: :id,
      soft_delete: true
    )

    expose(Doc,
      actions: [
        :list,
        :get,
        :create,
        :update,
        :destroy,
        :upsert,
        :batch_create,
        :batch_update,
        :batch_destroy
      ],
      conflict_target: :id,
      soft_delete: true,
      namespace: :admin
    )

    expose_routes(Router)
    expose_oban_jobs()
    expose_oban_jobs(namespace: :admin)

    tool :get_report do
      handle(fn _params, _actor -> {:ok, "done"} end)
    end

    tool :delete_everything do
      handle(fn _params, _actor -> {:ok, "done"} end)
    end

    tool :batch_update_prices do
      handle(fn _params, _actor -> {:ok, "done"} end)
    end

    tool :getaway do
      handle(fn _params, _actor -> {:ok, "done"} end)
    end

    tool :send_mail do
      handle(fn _params, _actor -> {:ok, "done"} end)
    end
  end

  defmodule AdminRoutesServer do
    use Ectomancer, name: "admin-routes", version: "1.0.0", authorize: Report

    expose_routes(Router, namespace: :admin)
  end

  # The function forms from the documentation
  defmodule RuleServer do
    use Ectomancer, name: "rules", version: "1.0.0"

    expose(Doc,
      actions: [:list, :get, :destroy],
      authorize: fn actor, action -> actor.role == :admin or action in [:list, :get] end
    )

    expose(Doc,
      actions: [:destroy],
      namespace: :other,
      authorize: fn actor, action -> action != :destroy or actor.role == :admin end
    )
  end

  @moduletag schemas: [Doc], capture_log: true

  setup do
    Application.put_env(:ectomancer, :repo, TestRepo)
    on_exit(fn -> Application.delete_env(:ectomancer, :repo) end)
  end

  for namespace <- ["", "Admin"] do
    test "expose passes the exposed action (namespace #{inspect(namespace)})" do
      for action <- @actions ++ [:restore] do
        noun =
          if action in [:list, :batch_create, :batch_update, :batch_destroy],
            do: "Docs",
            else: "Doc"

        tool = "#{unquote(namespace)}#{Macro.camelize(to_string(action))}#{noun}"
        assert action_for(Server, tool) == action
      end
    end

    test "expose_oban_jobs passes the name of its rule (namespace #{inspect(namespace)})" do
      for {tool, action} <- [
            {"ListObanQueues", :list_queues},
            {"GetQueueDepth", :get_queue_depth},
            {"ListStuckJobs", :list_stuck_jobs},
            {"RetryJob", :retry_job},
            {"CancelJob", :cancel_job}
          ] do
        assert action_for(Server, unquote(namespace) <> tool) == action
      end
    end
  end

  test "expose_routes passes the action for the HTTP method" do
    for {method, action} <- [
          {"Get", :get},
          {"Post", :create},
          {"Put", :update},
          {"Patch", :update},
          {"Delete", :destroy},
          {"Call", :execute}
        ] do
      assert action_for(Server, "#{method}Pages") == action
      assert action_for(AdminRoutesServer, "Admin#{method}Pages") == action
    end
  end

  test "custom tools pass the action their name starts with, or :execute" do
    assert action_for(Server, "GetReport") == :get
    assert action_for(Server, "DeleteEverything") == :destroy
    assert action_for(Server, "BatchUpdatePrices") == :batch_update
    assert action_for(Server, "Getaway") == :execute
    assert action_for(Server, "SendMail") == :execute
  end

  test "custom tool names can separate words in any way" do
    names = [
      "delete-user",
      "deleteUser",
      "DeleteUser",
      "delete.user",
      "delete user",
      "DELETE_user"
    ]

    for name <- names do
      server = Module.concat(__MODULE__, "Names#{System.unique_integer([:positive])}")

      Code.eval_string("""
      defmodule #{inspect(server)} do
        use Ectomancer, name: "names", version: "1.0.0"

        tool #{inspect(name)} do
          authorize fn _actor, action -> {:error, "action: \#{action}"} end
        end
      end
      """)

      tool = Module.concat(server, "Tool.#{Macro.camelize(name)}")
      frame = %Anubis.Server.Frame{assigns: %{}}
      assert {:error, %{message: message}, _} = tool.execute(%{}, frame)
      assert {name, message} == {name, "Unauthorized: action: destroy"}
    end
  end

  test "a rule by action allows reads and refuses destroy" do
    insert!(Doc, %{id: 1, title: "kept"})
    user = %Anubis.Server.Frame{assigns: %{ectomancer_actor: %{role: :user}}}

    assert {:reply, _, _} = RuleServer.Tool.ListDocs.execute(%{}, user)
    assert {:reply, _, _} = RuleServer.Tool.GetDoc.execute(%{"id" => 1}, user)
    assert {:error, %{code: -32_001}, _} = RuleServer.Tool.DestroyDoc.execute(%{"id" => 1}, user)

    assert {:error, %{code: -32_001}, _} =
             RuleServer.Tool.OtherDestroyDoc.execute(%{"id" => 1}, user)

    assert count(Doc) == 1
  end

  defp action_for(server, tool) do
    frame = %Anubis.Server.Frame{assigns: %{ectomancer_actor: %{pid: self()}}}

    assert {:error, %{code: -32_001}, _} =
             Module.concat(server, "Tool.#{tool}").execute(%{}, frame)

    assert_received {:action, action}
    action
  end
end
