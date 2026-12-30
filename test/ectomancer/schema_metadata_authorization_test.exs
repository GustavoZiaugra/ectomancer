defmodule Ectomancer.SchemaMetadataAuthorizationTest do
  @moduledoc """
  Who can read `ectomancer://schemas` and the metadata of each schema: the actors that
  can use at least one of its tools.
  """
  use ExUnit.Case

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Anubis.Server.Frame
  alias Ectomancer.HTTPClient

  defmodule Invoice do
    use Ecto.Schema

    schema "metadata_invoices" do
      field(:total, :decimal)
      field(:org_id, :integer)
    end
  end

  defmodule Policy do
    @moduledoc false
    def authorize(%{role: :admin}, _action), do: :ok
    def authorize(%{role: :reader}, action) when action in [:list, :get], do: :ok
    def authorize(_actor, _action), do: {:error, "admins only"}

    def active?(actor, _action), do: actor.active
  end

  # As in the README. It raises for clients without an actor.
  defmodule GlobalServer do
    use Ectomancer,
      name: "global",
      version: "1.0.0",
      authorize: fn actor, _action -> actor.role == :admin end

    expose(Invoice)
    expose(Invoice, as: :open, authorize: :none)
    expose(Invoice, as: :open_list, authorize: [all: :none])
    expose(Invoice, as: :one_action_open, authorize: [list: :public])
    expose(Invoice, as: :active, authorize: &Policy.active?/2)
    expose(Invoice, as: :without_tools, actions: [])
    expose(Invoice, as: :stripped, actions: [:create], readonly: true)
  end

  defmodule SchemaServer do
    use Ectomancer, name: "schema", version: "1.0.0"

    expose(Invoice)
    expose(Invoice, as: :policy, actions: [:create, :update], authorize: Policy)
    expose(Invoice, as: :readable, actions: [:create, :list], authorize: [with: Policy])

    expose(Invoice,
      as: :read_rule,
      actions: [],
      authorize: fn _actor, action -> action == :read end
    )

    expose(Invoice,
      as: :last_action,
      actions: [:list, :get, :create],
      authorize: [
        all: fn _actor, _action -> false end,
        create: fn actor, :create -> actor.role == :writer end
      ]
    )
  end

  defmodule ActionServer do
    use Ectomancer,
      name: "action",
      version: "1.0.0",
      authorize: [
        all: fn _actor, _action -> false end,
        get: fn actor, _action -> actor.role == :reader end
      ]

    expose(Invoice)
    expose(Invoice, as: :only_list, actions: [:list])
  end

  defmodule ScopedServer do
    use Ectomancer,
      name: "scoped",
      version: "1.0.0",
      authorize: fn actor, _action ->
        actor != nil and {:ok, :scoped, fn query -> query end}
      end

    expose(Invoice)
  end

  # The names of these functions are also used by resource modules
  defmodule Helpers do
    @moduledoc false
    def read(actor, _action), do: actor.role == :admin
    def field(actor, name), do: Map.get(actor, name)
    def schema(actor), do: actor
    def uri, do: :admin
    def read_metadata(actor), do: actor
  end

  defmodule ImportingServer do
    use Ectomancer, name: "importing", version: "1.0.0"
    import Helpers

    expose(Invoice, as: :captured, authorize: &read/2)

    expose(Invoice,
      as: :called,
      authorize: fn actor, _action ->
        field(schema(read_metadata(actor)), :role) == uri()
      end
    )
  end

  defmodule LoggingServer do
    use Ectomancer, name: "logging", version: "1.0.0"

    # Tools can log without requiring Logger
    expose(Invoice,
      authorize: fn actor, action ->
        Logger.info("policy for #{action}")
        actor.role == :admin
      end
    )
  end

  @moduletag capture_log: true

  # Both define `Resource.Invoice` twice, and the last one wins. The compiler warns, so
  # this happens while the tests run: CI does not accept warnings in test files.
  setup_all do
    clashing =
      quote do
        defmodule unquote(__MODULE__.ClashingServer) do
          use Ectomancer, name: "clashing", version: "1.0.0"

          expose(Invoice, as: :other)
          expose(Invoice, authorize: Policy)

          resource :invoice do
            uri("docs://invoice")
            read(fn _params, _actor -> {:ok, "custom"} end)
          end
        end

        defmodule unquote(__MODULE__.TwiceServer) do
          use Ectomancer, name: "twice", version: "1.0.0"

          expose(Invoice)
          expose(Invoice, actions: [:create], authorize: Policy)
        end
      end

    {_result, warnings} = with_io(:stderr, fn -> Code.eval_quoted(clashing) end)
    %{clash_warnings: warnings}
  end

  defp read(server, resource, actor) do
    module = Module.concat([server, "Resource", resource])

    case module.read(%{}, Frame.new(%{ectomancer_actor: actor})) do
      {:reply, response, _frame} -> {:ok, Jason.decode!(response.contents["text"])}
      {:error, error, _frame} -> {:error, error.code, error.message}
    end
  end

  defp readable?(server, resource, actor) do
    case read(server, resource, actor) do
      {:ok, %{"fields" => [_ | _]}} ->
        true

      {:error, -32_001, "Unauthorized: " <> reason} ->
        refute reason =~ "Invoice"
        false
    end
  end

  defp listed(server, actor) do
    {:ok, %{"schemas" => schemas}} = read(server, "EctomancerSchemas", actor)
    Enum.map(schemas, & &1["name"])
  end

  @admin %{role: :admin, active: true}
  @user %{role: :user, active: true}

  describe "the policy of the server" do
    test "decides who can read the metadata of a schema" do
      assert readable?(GlobalServer, "Invoice", @admin)
      refute readable?(GlobalServer, "Invoice", @user)
    end

    test "refuses clients without an actor when the policy raises for them" do
      log =
        capture_log(fn ->
          refute readable?(GlobalServer, "Invoice", nil)
        end)

      assert [_, _] = String.split(log, "authorization of")
    end

    test "does not apply to a schema that opts out" do
      for resource <- ["Open", "OpenList"], actor <- [@user, nil] do
        assert readable?(GlobalServer, resource, actor)
      end
    end

    test "still applies when the schema only opens one action, as for the tool" do
      assert readable?(GlobalServer, "OneActionOpen", @admin)
      refute readable?(GlobalServer, "OneActionOpen", @user)
    end

    test "applies together with the rule of the schema" do
      assert readable?(GlobalServer, "Active", @admin)
      refute readable?(GlobalServer, "Active", %{@admin | active: false})
      refute readable?(GlobalServer, "Active", @user)
    end

    test "applies to a schema without tools" do
      for resource <- ["WithoutTools", "Stripped"] do
        assert readable?(GlobalServer, resource, @admin)
        refute readable?(GlobalServer, resource, @user)
      end

      assert readable?(SchemaServer, "ReadRule", nil)
    end

    test "can have a rule for one action" do
      assert readable?(ActionServer, "Invoice", %{role: :reader})
      refute readable?(ActionServer, "Invoice", @admin)
      refute readable?(ActionServer, "OnlyList", %{role: :reader})
    end

    test "allows actors whose rows are limited, because metadata has no rows" do
      assert readable?(ScopedServer, "Invoice", @user)
      refute readable?(ScopedServer, "Invoice", nil)
    end
  end

  describe "the rule of a schema" do
    test "decides without a policy for the server" do
      assert readable?(SchemaServer, "Invoice", nil)
      assert readable?(SchemaServer, "Policy", @admin)
      refute readable?(SchemaServer, "Policy", %{role: :reader})
      refute readable?(SchemaServer, "Policy", nil)
    end

    test "allows an actor that can use one of the tools" do
      assert readable?(SchemaServer, "Readable", %{role: :reader})
      refute readable?(SchemaServer, "Readable", @user)
      assert readable?(SchemaServer, "LastAction", %{role: :writer})
      refute readable?(SchemaServer, "LastAction", @admin)
    end
  end

  describe "the code of a policy" do
    test "can call imported functions of any name" do
      for resource <- ["Captured", "Called"] do
        assert readable?(ImportingServer, resource, @admin)
        refute readable?(ImportingServer, resource, @user)
      end
    end

    test "can log, as in a tool" do
      assert readable?(LoggingServer, "Invoice", @admin)
      refute readable?(LoggingServer, "Invoice", @user)
      assert listed(LoggingServer, @admin) == ["invoice"]
    end
  end

  describe "a name that is used twice" do
    test "by a custom resource does not break the list" do
      assert listed(__MODULE__.ClashingServer, @admin) == ["other", "invoice"]
      assert listed(__MODULE__.ClashingServer, nil) == ["other"]
    end

    test "by another expose is reported, and the last one decides", %{clash_warnings: warnings} do
      assert warnings =~ "ectomancer://schemas/invoice is defined twice"
      assert listed(__MODULE__.TwiceServer, @admin) == ["invoice"]
      assert listed(__MODULE__.TwiceServer, nil) == []
      refute readable?(__MODULE__.TwiceServer, "Invoice", nil)
    end
  end

  test "ectomancer://schemas lists the schemas that the actor can read" do
    assert listed(GlobalServer, @admin) == [
             "invoice",
             "open",
             "open_list",
             "one_action_open",
             "active",
             "without_tools",
             "stripped"
           ]

    assert listed(GlobalServer, @user) == ["open", "open_list"]
    assert listed(GlobalServer, nil) == ["open", "open_list"]
    assert listed(ScopedServer, nil) == []
    assert listed(SchemaServer, %{role: :reader}) == ["invoice", "readable", "read_rule"]
  end

  test "a refused read is one telemetry event, and a list is none" do
    test = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:ectomancer, :authorization, :denied],
      fn _event, _measurements, metadata, _config -> send(test, {:denied, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    listed(GlobalServer, @user)
    assert readable?(SchemaServer, "LastAction", %{role: :writer})
    refute_received {:denied, _}

    refute readable?(GlobalServer, "Invoice", @user)
    assert_received {:denied, %{action: :read, actor: @user, handler: handler}}
    assert handler =~ "Invoice"
    refute_received {:denied, _}
  end

  test "clients are refused over HTTP" do
    actor_from = &if Plug.Conn.get_req_header(&1, "x-role") == ["admin"], do: @admin, else: @user
    Application.put_env(:ectomancer, :actor_from, actor_from)
    on_exit(fn -> Application.delete_env(:ectomancer, :actor_from) end)
    start_supervised!({GlobalServer, transport: {:streamable_http, start: true}})

    uri = "ectomancer://schemas/invoice"
    user = HTTPClient.connect(GlobalServer)
    assert HTTPClient.read_resource(user, uri)["error"]["code"] == -32_001

    assert [%{"text" => list}] =
             HTTPClient.read_resource(user, "ectomancer://schemas")["result"]["contents"]

    refute list =~ uri

    admin = HTTPClient.connect(GlobalServer, [{"x-role", "admin"}])
    assert [%{"text" => text}] = HTTPClient.read_resource(admin, uri)["result"]["contents"]
    assert text =~ "org_id"
  end
end
