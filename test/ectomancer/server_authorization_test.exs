# credo:disable-for-this-file Credo.Check.Design.AliasUsage
defmodule Ectomancer.ServerAuthorizationTest do
  @moduledoc "The policy from `use Ectomancer, authorize: ...` on custom tools and schemas."
  use Ectomancer.DataCase

  alias Ectomancer.HTTPClient

  defmodule Note do
    use Ecto.Schema

    schema "server_notes" do
      field(:org_id, :integer)
      field(:hidden, :boolean)
    end
  end

  defmodule AdminServer do
    use Ectomancer,
      name: "admin",
      version: "1.0.0",
      authorize: fn actor, _action -> actor.role == :admin end

    tool :inherits do
      handle(fn _params, _actor -> {:ok, "custom data"} end)
    end

    tool :opens do
      authorize(:none)
      handle(fn _params, _actor -> {:ok, "custom data"} end)
    end

    tool :narrows do
      authorize(fn actor, _action -> actor.active end)
      handle(fn _params, _actor -> {:ok, "custom data"} end)
    end

    expose(Note, actions: [:list], authorize: :none)

    expose(Note,
      as: :mixed_note,
      actions: [:list, :destroy],
      authorize: [all: :none, destroy: fn actor, _action -> actor.active end]
    )
  end

  defmodule RulesServer do
    use Ectomancer,
      name: "rules",
      version: "1.0.0",
      authorize: [
        all: fn _actor, _action -> true end,
        destroy: fn actor, _action -> actor.role == :admin end,
        cancel_job: fn _actor, _action -> false end
      ]

    tool :list_things do
      handle(fn _params, _actor -> {:ok, "custom data"} end)
    end

    tool :delete_things do
      handle(fn _params, _actor -> {:ok, "custom data"} end)
    end

    expose_oban_jobs()
  end

  # Every query is limited to one organization, and each schema adds a rule
  defmodule ScopedServer do
    use Ectomancer,
      name: "scoped",
      version: "1.0.0",
      authorize: fn _actor, _action ->
        {:ok, :scoped,
         fn query ->
           import Ecto.Query
           from(n in query, where: n.org_id == 1)
         end}
      end

    expose(Note,
      actions: [:list, :get, :update, :destroy],
      authorize: [
        list: fn _actor, _action ->
          {:ok, :scoped,
           fn query ->
             import Ecto.Query
             from(n in query, where: n.hidden == false)
           end}
        end,
        get: fn _actor, _action -> true end,
        update: fn _actor, _action -> false end,
        destroy: fn actor, _action -> actor.role == :admin end
      ]
    )

    tool :visible do
      handle(fn _params, _actor, scope -> {:ok, is_function(scope, 1)} end)
    end
  end

  @moduletag schemas: [Note], capture_log: true

  setup do
    Application.put_env(:ectomancer, :repo, TestRepo)
    on_exit(fn -> Application.delete_env(:ectomancer, :repo) end)
    insert!(Note, %{id: 1, org_id: 1, hidden: false})
    insert!(Note, %{id: 2, org_id: 1, hidden: true})
    insert!(Note, %{id: 3, org_id: 2, hidden: false})
    :ok
  end

  describe "custom tools" do
    test "inherit the server-level policy" do
      assert_denied(AdminServer.Tool.Inherits.execute(%{}, frame(:user)))
      assert {:reply, _, _} = AdminServer.Tool.Inherits.execute(%{}, frame(:admin))
    end

    test "are refused over HTTP" do
      Application.put_env(:ectomancer, :actor_from, fn _conn -> %{role: :user} end)
      on_exit(fn -> Application.delete_env(:ectomancer, :actor_from) end)
      start_supervised!({AdminServer, transport: {:streamable_http, start: true}})

      client = HTTPClient.connect(AdminServer)
      assert HTTPClient.call_tool(client, "inherits")["error"]["code"] == -32_001
      assert HTTPClient.call_tool(client, "opens")["result"]
    end

    test "can opt out with authorize :none, like schemas" do
      assert {:reply, _, _} = AdminServer.Tool.Opens.execute(%{}, frame(:user))
      assert {:reply, _, _} = AdminServer.Tool.ListNotes.execute(%{}, frame(:user))
    end

    test "a schema that opts out keeps its rules for single actions" do
      destroy = &AdminServer.Tool.DestroyMixedNote.execute(%{"id" => 1}, frame(&1, active: &2))

      assert {:reply, _, _} = AdminServer.Tool.ListMixedNotes.execute(%{}, frame(:user))
      assert_denied(destroy.(:user, true))
      assert_denied(destroy.(:admin, false))
      assert count(Note) == 3
      assert {:reply, _, _} = destroy.(:admin, true)
    end

    test "must pass both policies when they have their own" do
      narrows = &AdminServer.Tool.Narrows.execute(%{}, frame(&1, active: &2))

      assert_denied(narrows.(:user, true))
      assert_denied(narrows.(:admin, false))
      assert {:reply, _, _} = narrows.(:admin, true)
    end

    test "follow server-level rules for their action" do
      assert {:reply, _, _} = RulesServer.Tool.ListThings.execute(%{}, frame(:user))
      assert_denied(RulesServer.Tool.DeleteThings.execute(%{}, frame(:user)))
      assert {:reply, _, _} = RulesServer.Tool.DeleteThings.execute(%{}, frame(:admin))
    end

    test "receive the server-level scope" do
      assert {:reply, response, _} = ScopedServer.Tool.Visible.execute(%{}, frame(:user))
      assert [%{"text" => "true"}] = response.content
    end
  end

  test "server-level rules apply to Oban tools" do
    assert_denied(RulesServer.Tool.CancelJob.execute(%{"job_id" => 1}, frame(:admin)))
  end

  describe "a server-level scope" do
    test "does not replace the rules of the schema" do
      assert_denied(ScopedServer.Tool.DestroyNote.execute(%{"id" => 1}, frame(:user)))

      assert_denied(
        ScopedServer.Tool.UpdateNote.execute(%{"id" => 1, "org_id" => 1}, frame(:admin))
      )

      assert count(Note) == 3
    end

    test "still applies when the schema allows the action" do
      assert {:reply, _, _} = ScopedServer.Tool.GetNote.execute(%{"id" => 1}, frame(:user))
      assert {:error, error, _} = ScopedServer.Tool.GetNote.execute(%{"id" => 3}, frame(:user))
      assert error.message == "Resource not found"

      assert {:error, _, _} = ScopedServer.Tool.DestroyNote.execute(%{"id" => 3}, frame(:admin))
      assert count(Note) == 3
    end

    test "is combined with the scope of the schema" do
      assert {:reply, response, _} = ScopedServer.Tool.ListNotes.execute(%{}, frame(:user))
      assert [%{"text" => json}] = response.content
      assert [%{"id" => 1}] = json |> Jason.decode!() |> rows()
    end
  end

  defp rows(%{"data" => rows}), do: rows
  defp rows(rows), do: rows

  defp assert_denied(result), do: assert({:error, %{code: -32_001}, _} = result)

  defp frame(role, extra \\ []) do
    actor = Map.merge(%{role: role, active: true}, Map.new(extra))
    %Anubis.Server.Frame{assigns: %{ectomancer_actor: actor}}
  end
end
