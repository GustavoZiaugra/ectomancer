defmodule Ectomancer.CombinedRulesTest do
  @moduledoc """
  Authorization, scopes, field rules, soft delete and routes in one server, called
  over HTTP and over WebSocket.
  """
  use Ectomancer.DataCase

  alias Ectomancer.HTTPClient
  alias Ectomancer.Plug.WebSocket

  defmodule Address do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field(:city, :string)
      field(:secret, :string)
      field(:salary, :integer)
    end
  end

  defmodule Member do
    use Ecto.Schema

    schema "combined_members" do
      field(:org_id, :integer)
      field(:name, :string)
      field(:secret, :string)
      field(:salary, :integer)
      field(:hidden, :boolean, default: false)
      field(:deleted_at, :naive_datetime)
      embeds_one(:address, Address)
    end

    def changeset(member, attrs) do
      Ecto.Changeset.cast(member, attrs, [:org_id, :name, :secret, :salary, :hidden])
    end
  end

  # The server-level policy: login is required, and every row belongs to a tenant
  defmodule TenantPolicy do
    import Ecto.Query

    def authorize(nil, _action), do: {:error, "login required"}
    def authorize(%{role: :root}, _action), do: :ok

    def authorize(%{org_id: org_id}, _action) do
      {:ok, :scoped, fn query -> where(query, [m], m.org_id == ^org_id) end}
    end
  end

  # The policy of the schema: users read, editors change some rows, admins do all
  defmodule MemberPolicy do
    import Ecto.Query

    def authorize(_actor, action) when action in [:list, :get], do: :ok
    def authorize(%{role: role}, _action) when role in [:admin, :root], do: :ok

    def authorize(%{role: :editor}, action) when action in [:update, :batch_update] do
      {:ok, :scoped, fn query -> where(query, [m], like(m.name, "pub%")) end}
    end

    def authorize(_actor, _action), do: {:error, "not allowed"}
  end

  defmodule Rules do
    import Ecto.Query

    def visible(query, _actor), do: where(query, [m], m.hidden == false)
    def show_field?(actor, field), do: field != :salary or actor.role in [:admin, :root]
    def logged_in?(actor, _action), do: actor != nil
  end

  defmodule ItemController do
    use Phoenix.Controller, formats: []
    import Plug.Conn

    plug(:require_admin when action == :delete)

    def index(conn, _params), do: text(conn, "items")
    def delete(conn, %{"id" => id}), do: text(conn, "deleted #{id}")

    defp require_admin(conn, _opts) do
      if conn.assigns.ectomancer_actor.role == :admin,
        do: conn,
        else: conn |> send_resp(403, "admins only") |> halt()
    end
  end

  defmodule Router do
    use Phoenix.Router, helpers: false

    get("/items", ItemController, :index)
    head("/ping", ItemController, :index)
    delete("/items/:id", ItemController, :delete)
  end

  defmodule Server do
    use Ectomancer, name: "combined", version: "1.0.0", authorize: TenantPolicy

    expose(Member,
      actions: [:list, :get, :create, :update, :destroy, :batch_update, :batch_destroy],
      authorize: MemberPolicy,
      scope: &Rules.visible/2,
      except: [:secret],
      field_authorize: &Rules.show_field?/2,
      soft_delete: true
    )

    expose_routes(Router, authorize: &Rules.logged_in?/2)

    tool :count_members do
      handle(fn _params, _actor, scope ->
        {:ok, Member |> scope.() |> TestRepo.aggregate(:count)}
      end)
    end

    tool :public_status do
      authorize(:none)
      handle(fn _params, _actor -> {:ok, "up"} end)
    end
  end

  # Here the routes and the Oban tools inherit the policy
  defmodule InheritingServer do
    use Ectomancer, name: "inheriting", version: "1.0.0", authorize: TenantPolicy

    expose_routes(Router)
    expose_oban_jobs()
  end

  defmodule RulesServer do
    use Ectomancer,
      name: "rules",
      version: "1.0.0",
      authorize: [get: fn _actor, _action -> false end]

    expose_routes(Router, methods: ["GET", "HEAD"])
  end

  @moduletag schemas: [Member], capture_log: true

  @actors %{
    "user" => %{id: 1, role: :user, org_id: 1},
    "editor" => %{id: 2, role: :editor, org_id: 1},
    "admin" => %{id: 3, role: :admin, org_id: 1},
    "root" => %{id: 4, role: :root}
  }

  setup do
    settings = [repo: TestRepo, actor_from: &__MODULE__.actor_from/1, ws_server: Server]
    previous = for {key, _} <- settings, do: {key, Application.fetch_env(:ectomancer, key)}
    for {key, value} <- settings, do: Application.put_env(:ectomancer, key, value)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:ectomancer, key, value)
        {key, :error} -> Application.delete_env(:ectomancer, key)
      end)
    end)

    address = %Address{city: "X", secret: "nested", salary: 7}

    for {id, org_id, name, hidden, deleted_at} <- [
          {1, 1, "public", false, nil},
          {2, 1, "private", false, nil},
          {3, 1, "public but hidden", true, nil},
          {4, 2, "public in another org", false, nil},
          {5, 1, "public but deleted", false, ~N[2026-01-01 00:00:00]}
        ] do
      TestRepo.insert!(%Member{
        id: id,
        org_id: org_id,
        name: name,
        hidden: hidden,
        deleted_at: deleted_at,
        secret: "secret#{id}",
        salary: 100 * id,
        address: address
      })
    end

    :ok
  end

  for transport <- [:http, :websocket] do
    describe "over #{transport}" do
      setup do
        start_supervised!({Server, transport: {:streamable_http, start: true}})
        {:ok, call: &call_tool(unquote(transport), &1, &2, &3)}
      end

      test "without an actor only the tool that opts out runs", %{call: call} do
        assert {:ok, "up"} = call.(nil, "public_status", %{})

        for {tool, args} <- [
              {"list_members", %{}},
              {"get_member", %{id: 1}},
              {"destroy_member", %{id: 1}},
              {"count_members", %{}},
              {"get_items", %{}},
              {"delete_item", %{id: "1"}}
            ] do
          assert {:error, -32_001, _} = call.(nil, tool, args)
        end
      end

      test "reads apply every scope and every field rule", %{call: call} do
        assert {:ok, [first, second]} = call.("user", "list_members", %{})
        assert [first["id"], second["id"]] == [1, 2]
        assert first["address"] == %{"city" => "X"}
        refute Map.has_key?(first, "secret")
        refute Map.has_key?(first, "salary")

        assert {:ok, admin_view} = call.("admin", "get_member", %{id: 1})
        assert admin_view["salary"] == 100
        assert admin_view["address"] == %{"city" => "X", "salary" => 7}
        refute Map.has_key?(admin_view, "secret")

        for id <- [3, 4],
            do: assert({:error, -32_002, _} = call.("user", "get_member", %{id: id}))

        assert {:error, -32_602, _} = call.("user", "list_members", %{salary: 100})
        assert {:error, -32_602, _} = call.("admin", "list_members", %{secret: "secret1"})
        # Only the policies: the option `scope:` belongs to the schema
        assert {:ok, 4} = call.("user", "count_members", %{})
      end

      test "writes must pass both policies and all scopes", %{call: call} do
        assert {:error, -32_001, _} = call.("user", "update_member", %{id: 1, name: "public x"})
        assert {:error, -32_001, _} = call.("editor", "destroy_member", %{id: 1})

        # Row 2 is outside of the schema policy's scope, 3 of the option, 4 of the tenant
        for id <- [2, 3, 4] do
          assert {:error, -32_002, _} =
                   call.("editor", "update_member", %{id: id, name: "public x"})
        end

        # The change would move the row out of one of the scopes
        for change <- [%{org_id: 2}, %{name: "private x"}, %{hidden: true}] do
          assert {:error, -32_002, _} =
                   call.("editor", "update_member", Map.put(change, :id, 1))
        end

        assert {:error, -32_602, _} = call.("editor", "update_member", %{id: 1, salary: 1})
        assert {:error, -32_002, _} = call.("admin", "create_member", %{name: "n", org_id: 2})

        records = [
          %{id: 1, name: "public x", secret: "changed"},
          %{id: 1, salary: 1},
          %{id: 2, name: "public x"},
          %{id: 4, name: "public x"}
        ]

        assert {:ok, %{"succeeded" => [%{"record" => record}], "failed" => [_, _, _]}} =
                 call.("editor", "batch_update_members", %{records: records})

        assert record["name"] == "public x"
        refute Map.has_key?(record, "salary")

        assert %{name: "public x", secret: "secret1", salary: 100} = TestRepo.get(Member, 1)
        assert %{name: "private"} = TestRepo.get(Member, 2)
        assert %{name: "public in another org"} = TestRepo.get(Member, 4)
      end

      test "soft delete keeps rows and follows the scopes", %{call: call} do
        assert {:ok, %{"deleted_at" => "20" <> _}} = call.("admin", "destroy_member", %{id: 1})
        for id <- [3, 4], do: assert({:error, _, _} = call.("admin", "destroy_member", %{id: id}))

        assert {:ok, [%{"id" => 2}]} = call.("admin", "list_members", %{})
        assert {:error, -32_001, _} = call.("editor", "restore_member", %{id: 1})
        assert {:ok, %{"deleted_at" => nil}} = call.("admin", "restore_member", %{id: 1})

        assert TestRepo.aggregate(Member, :count) == 5
        assert TestRepo.get(Member, 4).deleted_at == nil
      end

      test "routes run the rule of expose_routes and the controller's plugs", %{call: call} do
        assert {:ok, "Status: 200\n\nitems"} = call.("user", "get_items", %{})
        assert {:tool_error, "Status: 403" <> _} = call.("user", "delete_item", %{id: "1"})
        assert {:ok, "Status: 200\n\ndeleted 1"} = call.("admin", "delete_item", %{id: "1"})
      end
    end
  end

  describe "a policy that limits rows" do
    @tools [
      {"GetItems", %{}, :get},
      {"DeleteItem", %{"id" => "1"}, :destroy},
      {"ListObanQueues", %{}, :list_queues},
      {"GetQueueDepth", %{"queue_name" => "default"}, :get_queue_depth},
      {"ListStuckJobs", %{}, :list_stuck_jobs},
      {"RetryJob", %{"job_id" => 1}, :retry_job},
      {"CancelJob", %{"job_id" => 1}, :cancel_job}
    ]

    test "refuses the tools that cannot apply the limit" do
      report_denials()

      for {tool, args, action} <- @tools do
        assert {:error, %{code: -32_001, message: message}, _} = execute(tool, args, "admin")
        assert message =~ "rows"
        assert_received {:denied, ^action}
      end
    end

    test "does not refuse actors without a limit" do
      for {tool, args, _action} <- @tools do
        refute match?({:error, %{code: -32_001}, _}, execute(tool, args, "root"))
      end
    end
  end

  test "a server-level rule for :get covers HEAD routes" do
    for tool <- [RulesServer.Tool.GetItems, RulesServer.Tool.Ping] do
      assert {:error, %{code: -32_001}, _} = tool.execute(%{}, frame("admin"))
    end
  end

  def actor_from(%Plug.Conn{} = conn) do
    conn |> Plug.Conn.get_req_header("x-actor") |> List.first() |> then(&@actors[&1])
  end

  def actor_from(%{params: params}), do: @actors[params["actor"]]

  defp execute(tool, args, actor) do
    Module.concat(InheritingServer, "Tool.#{tool}").execute(args, frame(actor))
  end

  defp frame(actor), do: %Anubis.Server.Frame{assigns: %{ectomancer_actor: @actors[actor]}}

  defp report_denials do
    test = self()

    :telemetry.attach(
      __MODULE__,
      [:ectomancer, :authorization, :denied],
      fn _event, _measurements, metadata, _config -> send(test, {:denied, metadata.action}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(__MODULE__) end)
  end

  defp call_tool(:http, actor, name, args) do
    headers = if actor, do: [{"x-actor", actor}], else: []
    Server |> HTTPClient.connect(headers) |> HTTPClient.call_tool(name, args) |> result()
  end

  defp call_tool(:websocket, actor, name, args) do
    {:ok, state} = WebSocket.connect(%{params: %{"actor" => actor}})
    {:ok, state} = WebSocket.init(state)

    client = %{name: "test", version: "1.0.0"}
    hello = %{protocolVersion: "2025-06-18", capabilities: %{}, clientInfo: client}
    request(state, "initialize", hello)

    initialized = Jason.encode!(%{jsonrpc: "2.0", method: "notifications/initialized"})
    {:ok, ^state} = WebSocket.handle_in({initialized, opcode: :text}, state)

    response = request(state, "tools/call", %{name: name, arguments: args})
    WebSocket.terminate(:closed, state)
    result(response)
  end

  defp request(state, method, params) do
    message = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
    {:reply, :ok, {:text, body}, ^state} = WebSocket.handle_in({message, opcode: :text}, state)
    Jason.decode!(body)
  end

  defp result(%{"error" => error}), do: {:error, error["code"], error["message"]}

  defp result(%{"result" => %{"content" => [%{"text" => text}]} = result}) do
    value =
      case Jason.decode(text) do
        {:ok, value} -> value
        {:error, _} -> text
      end

    {if(result["isError"], do: :tool_error, else: :ok), value}
  end
end
