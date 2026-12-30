defmodule Ectomancer.PolicyModuleTest do
  @moduledoc """
  Policy modules in every place that accepts an authorization option, written
  as aliases the way the documentation shows them.

  The servers are compiled inside the tests, so that a form that stops compiling
  fails its own test.
  """
  use Ectomancer.DataCase

  alias Ectomancer.HTTPClient

  defmodule AdminPolicy do
    @behaviour Ectomancer.Authorization.Policy

    @impl true
    def authorize(actor, _action, _opts \\ []) do
      case actor do
        %{role: :admin} -> :ok
        _ -> {:error, "admins only"}
      end
    end
  end

  # Macros of an app that shorten its rules
  defmodule Guards do
    defmacro admins_only do
      quote do: authorize(with: Ectomancer.PolicyModuleTest.AdminPolicy)
    end

    defmacro described_admins_only(text) do
      quote do
        description(unquote(text))
        admins_only()
      end
    end
  end

  defmodule Person do
    use Ecto.Schema

    schema "policy_people" do
      field(:name, :string)
    end
  end

  defmodule PageController do
    def index(conn, _params), do: %{conn | status: 200}
    def delete(conn, _params), do: %{conn | status: 200}
  end

  defmodule Router do
    def __routes__ do
      [
        %{path: "/pages", plug: PageController, plug_opts: :index, verb: :get},
        %{path: "/pages/:id", plug: PageController, plug_opts: :delete, verb: :delete}
      ]
    end
  end

  @moduletag schemas: [Person], capture_log: true

  setup do
    Application.put_env(:ectomancer, :repo, TestRepo)
    on_exit(fn -> Application.delete_env(:ectomancer, :repo) end)
    insert!(Person, %{id: 1, name: "Ann"})
    :ok
  end

  describe "tool" do
    test "authorize with: Policy" do
      server =
        compile("""
          tool :secret do
            authorize with: AdminPolicy
            handle fn _params, _actor -> {:ok, "protected"} end
          end
        """)

      assert_admin_only(server, "Secret")
    end

    test "authorize with: Policy, in parentheses, with the full name or __MODULE__" do
      server =
        compile("""
          defmodule Policy do
            def authorize(actor, action), do: AdminPolicy.authorize(actor, action)
          end

          tool :full do
            authorize(with: Ectomancer.PolicyModuleTest.AdminPolicy)
            handle(fn _params, _actor -> {:ok, "protected"} end)
          end

          tool :nested do
            authorize(with: __MODULE__.Policy)
            handle(fn _params, _actor -> {:ok, "protected"} end)
          end
        """)

      assert_admin_only(server, "Full")
      assert_admin_only(server, "Nested")
    end

    test "a rule that comes from a macro of the app" do
      server =
        compile("""
          tool :local do
            admins_only()
            handle fn _params, _actor -> {:ok, "protected"} end
          end

          tool :remote do
            Guards.admins_only()
            handle fn _params, _actor -> {:ok, "protected"} end
          end

          tool :nested do
            described_admins_only "Several lines"
            handle fn _params, _actor -> {:ok, "protected"} end
          end
        """)

      for tool <- ~w(Local Remote Nested), do: assert_admin_only(server, tool)
      assert Module.concat(server, "Tool.Nested").description() == "Several lines"
    end

    test "is refused over HTTP" do
      server =
        compile("""
          tool :secret do
            authorize with: AdminPolicy
            handle fn _params, _actor -> {:ok, "protected"} end
          end
        """)

      put_role_actor()
      start_supervised!({server, transport: {:streamable_http, start: true}})

      response =
        server |> HTTPClient.connect([{"x-role", "user"}]) |> HTTPClient.call_tool("secret")

      assert response["error"]["code"] == -32_001
      refute inspect(response) =~ "protected"

      response =
        server |> HTTPClient.connect([{"x-role", "admin"}]) |> HTTPClient.call_tool("secret")

      assert [%{"text" => "protected"}] = response["result"]["content"]
    end
  end

  test "a denial with a reason that is not text is still an authorization error" do
    server =
      compile("""
        tool :t do
          authorize fn _actor, _action -> {:error, {:forbidden, %{secret: "details"}}} end
          handle fn _params, _actor -> {:ok, "protected"} end
        end

        resource :r do
          uri "a://b"
          authorize fn _actor, _action -> {:error, %{secret: "details"}} end
          read fn _params, _actor -> {:ok, "protected"} end
        end
      """)

    assert {:error, %{code: -32_001} = error, _} = call(server, "T", :admin, %{})
    refute error.message =~ "details"

    assert {:error, %{code: -32_001} = error, _} =
             Module.concat(server, "Resource.R").read(%{}, frame(:admin))

    refute error.message =~ "details"
  end

  describe "resource" do
    test "a rule that comes from a macro of the app" do
      server =
        compile("""
          resource :metrics do
            uri "admin://metrics"
            admins_only()
            read fn _params, _actor -> {:ok, "protected"} end
          end
        """)

      resource = Module.concat(server, "Resource.Metrics")
      assert {:error, %{code: -32_001}, _} = resource.read(%{}, frame(:user))
      assert {:reply, _, _} = resource.read(%{}, frame(:admin))
    end

    test "authorize with: Policy" do
      server =
        compile("""
          resource :metrics do
            uri "admin://metrics"
            authorize with: AdminPolicy
            read fn _params, _actor -> {:ok, "protected"} end
          end
        """)

      resource = Module.concat(server, "Resource.Metrics")
      assert {:error, %{code: -32_001}, _} = resource.read(%{}, frame(:user))
      assert {:reply, response, _} = resource.read(%{}, frame(:admin))
      assert [%{"text" => "protected"}] = response.content
    end

    test "a policy that returns a scope is refused, because a resource cannot apply it" do
      server =
        compile("""
          resource :metrics do
            uri "admin://metrics"
            authorize fn _actor, _action -> {:ok, :scoped, fn query -> query end} end
            read fn _params, _actor -> {:ok, "protected"} end
          end
        """)

      resource = Module.concat(server, "Resource.Metrics")
      assert {:error, %{code: -32_001}, _} = resource.read(%{}, frame(:admin))
    end
  end

  describe "expose" do
    for {name, option} <- [
          {"authorize: Policy", "AdminPolicy"},
          {"authorize: [with: Policy]", "[with: AdminPolicy]"},
          {"authorize: [all: Policy]", "[all: AdminPolicy]"},
          {"per-action rules",
           "[list: AdminPolicy, get: [with: AdminPolicy], destroy: AdminPolicy]"}
        ] do
      test name do
        server =
          compile("""
            expose Person, actions: [:list, :get, :destroy], authorize: #{unquote(option)}
          """)

        for tool <- ["ListPeople", "GetPerson", "DestroyPerson"] do
          assert_admin_only(server, tool, %{"id" => 1})
        end
      end
    end

    test "other options do not weaken a denied action" do
      server = compile("expose Person, actions: [:destroy], authorize: [with: AdminPolicy]")

      assert {:error, %{code: -32_001}, _} = call(server, "DestroyPerson", :user, %{"id" => 1})
      assert count(Person) == 1
    end
  end

  describe "use Ectomancer" do
    for {name, option} <- [
          {"authorize: Policy", "AdminPolicy"},
          {"authorize: [with: Policy]", "[with: AdminPolicy]"},
          {"authorize: [all: Policy]", "[all: AdminPolicy]"}
        ] do
      test name do
        server =
          compile(
            """
              expose Person, actions: [:list, :destroy]
              expose_routes Router
              expose_oban_jobs()

              tool :custom do
                handle fn _params, _actor -> {:ok, "protected"} end
              end
            """,
            "authorize: #{unquote(option)}"
          )

        for tool <- ~w(ListPeople DestroyPerson GetPages DeletePage Custom) do
          assert_admin_only(server, tool, %{"id" => 1})
        end

        assert {:error, %{code: -32_001}, _} = call(server, "CancelJob", :user, %{"job_id" => 1})
      end
    end
  end

  describe "expose_routes" do
    for {name, option} <- [
          {"authorize: Policy", "AdminPolicy"},
          {"authorize: [with: Policy]", "[with: AdminPolicy]"}
        ] do
      test name do
        server = compile("expose_routes Router, authorize: #{unquote(option)}")
        assert_admin_only(server, "GetPages")
        assert_admin_only(server, "DeletePage", %{"id" => "1"})
      end
    end

    test "authorize: nil keeps the server-level policy" do
      server =
        compile(
          ~s(expose_routes Router, methods: ["GET"], authorize: nil),
          "authorize: AdminPolicy"
        )

      assert_admin_only(server, "GetPages")
    end
  end

  describe "expose_oban_jobs" do
    for {name, option} <- [
          {"authorize: Policy", "AdminPolicy"},
          {"authorize: [with: Policy]", "[with: AdminPolicy]"},
          {"per-action rules", "[all: AdminPolicy, cancel_job: [with: AdminPolicy]]"}
        ] do
      test name do
        server = compile("expose_oban_jobs authorize: #{unquote(option)}")

        for tool <- ~w(ListObanQueues GetQueueDepth ListStuckJobs RetryJob CancelJob) do
          arguments = %{"job_id" => 1, "queue_name" => "default"}
          assert {:error, %{code: -32_001}, _} = call(server, tool, :user, arguments)
          refute match?({:error, %{code: -32_001}, _}, call(server, tool, :admin, arguments))
        end
      end
    end
  end

  describe "options that cannot be understood do not compile" do
    for {name, body} <- [
          {"tool: list without a rule", "tool :t do authorize do: AdminPolicy end"},
          {"tool: empty list", "tool :t do authorize [] end"},
          {"tool: list of modules", "tool :t do authorize [AdminPolicy] end"},
          {"tool: per-action rules", "tool :t do authorize list: AdminPolicy end"},
          {"tool: policy with options", "tool :t do authorize with: {AdminPolicy, []} end"},
          {"tool: a rule and an unknown option",
           "tool :t do authorize fn _, _ -> false end, unknown: true end"},
          {"tool: not a policy", "tool :t do authorize with: :admin_only end"},
          {"tool: a rule inside a condition",
           "tool :t do if true do authorize with: AdminPolicy end end"},
          {"tool: two rules",
           "tool :t do authorize with: AdminPolicy; authorize fn _, _ -> true end end"},
          {"tool: a rule and an opt-out",
           "tool :t do authorize with: AdminPolicy; authorize :none end"},
          {"tool: two rules, one from a macro", "tool :t do admins_only(); authorize :none end"},
          {"tool: misspelled authorize", "tool :t do authorise with: AdminPolicy end"},
          {"outside of a tool", "authorize with: AdminPolicy"},
          {"resource: two rules",
           ~s(resource :r do uri "a://b"; authorize with: AdminPolicy; authorize :none end)},
          {"resource: misspelled authorize",
           ~s(resource :r do uri "a://b"; authorized with: AdminPolicy end)},
          {"resource: empty list", ~s(resource :r do uri "a://b"; authorize [] end)},
          {"resource: unknown option",
           ~s(resource :r do uri "a://b"; authorize wth: AdminPolicy end)},
          {"prompt", "prompt :p do authorize with: AdminPolicy end"},
          {"prompt: a rule from a macro", "prompt :p do admins_only() end"},
          {"expose: misspelled authorize", "expose Person, authorise: AdminPolicy"},
          {"expose: authorize twice", "expose Person, authorize: :none, authorize: AdminPolicy"},
          {"expose: two rules for an action",
           "expose Person, authorize: [list: AdminPolicy, list: :none]"},
          {"expose_routes: misspelled authorize",
           ~s(expose_routes Router, methods: ["GET"], authorization: AdminPolicy)},
          {"expose_oban_jobs: misspelled authorize",
           "expose_oban_jobs authorise: AdminPolicy, authorize: :none"},
          {"expose: misspelled option", "expose Person, authorize: [wth: AdminPolicy]"},
          {"expose: unknown action", "expose Person, authorize: [lst: AdminPolicy]"},
          {"expose: list of modules", "expose Person, authorize: [AdminPolicy]"},
          {"expose: two defaults",
           "expose Person, authorize: [with: AdminPolicy, all: fn _, _ -> true end]"},
          {"expose: not a policy", "expose Person, authorize: [list: :admin_only]"},
          {"expose: boolean", "expose Person, authorize: false"},
          {"expose: boolean default", "expose Person, authorize: [all: false]"},
          {"expose_routes: per-action rules",
           ~s(expose_routes Router, methods: ["GET"], authorize: [index: AdminPolicy])},
          {"expose_oban_jobs: unknown action",
           "expose_oban_jobs authorize: [all: AdminPolicy, list_oban_queues: AdminPolicy]"}
        ] do
      test name do
        assert_raise ArgumentError, ~r/authoriz/i, fn -> compile(unquote(body)) end
      end
    end

    for option <- ["false", "[wth: AdminPolicy]", ":admin_only", "[]", "[lst: AdminPolicy]"] do
      test "use Ectomancer, authorize: #{option}" do
        assert_raise ArgumentError, ~r/authoriz/i, fn ->
          compile("", "authorize: #{unquote(option)}")
        end
      end
    end

    test "use Ectomancer, with authorize misspelled or given twice" do
      for options <- ["authorise: AdminPolicy", "authorize: :none, authorize: AdminPolicy"] do
        assert_raise ArgumentError, ~r/authoriz/i, fn -> compile("", options) end
      end
    end
  end

  # Compiles a server with the given body and `use Ectomancer` options.
  defp compile(body, use_options \\ "version: \"1.0.0\"") do
    server = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
    on_exit(fn -> Ectomancer.delete_global_auth(server) end)

    Code.eval_string("""
    defmodule #{inspect(server)} do
      alias Ectomancer.PolicyModuleTest.{AdminPolicy, Guards, Person, Router}
      _ = {AdminPolicy, Person, Router}
      import Guards, warn: false
      use Ectomancer, name: "policy-test", #{use_options}
      #{body}
    end
    """)

    server
  end

  defp assert_admin_only(server, tool, arguments \\ %{}) do
    assert {:error, %{code: -32_001, message: message}, _} = call(server, tool, :user, arguments)
    assert message =~ "admins only"
    assert {:reply, _, _} = call(server, tool, :admin, arguments)
  end

  defp call(server, tool, role, arguments) do
    Module.concat(server, "Tool.#{tool}").execute(arguments, frame(role))
  end

  defp frame(role), do: %Anubis.Server.Frame{assigns: %{ectomancer_actor: %{role: role}}}

  defp put_role_actor do
    Application.put_env(:ectomancer, :actor_from, fn conn ->
      case Plug.Conn.get_req_header(conn, "x-role") do
        ["admin"] -> %{role: :admin}
        _ -> %{role: :user}
      end
    end)

    on_exit(fn -> Application.delete_env(:ectomancer, :actor_from) end)
  end
end
