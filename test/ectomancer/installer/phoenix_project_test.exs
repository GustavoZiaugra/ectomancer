defmodule Ectomancer.Installer.PhoenixProjectTest do
  @moduledoc """
  Runs the installers in a project on disk, compiles and starts it, and calls /mcp.
  """

  use ExUnit.Case, async: false

  alias Ectomancer.Installer.SchemaDiscovery
  alias Ectomancer.PhoenixProject, as: Project
  alias Mix.Tasks.Ectomancer.Install
  alias Mix.Tasks.Ectomancer.Setup
  alias Mix.Tasks.Ectomancer.Teardown

  setup do
    repo = Application.get_env(:ectomancer, :repo)
    Application.delete_env(:ectomancer, :repo)

    on_exit(fn ->
      if repo,
        do: Application.put_env(:ectomancer, :repo, repo),
        else: Application.delete_env(:ectomancer, :repo)
    end)
  end

  test "setup leaves an app that answers on /mcp" do
    project = Project.create!()
    {:ok, output} = Project.run(project, "1\n\n", fn -> Setup.run([]) end)

    assert output =~ "Setup complete!"
    assert Project.read!(project, "mix.exs") =~ "{:ectomancer, "

    child = Project.fill("{MODULE.MCP, transport: {:streamable_http, start: true}}", project)
    assert Project.read!(project, "lib/APP/application.ex") =~ child
    assert ["get_user", "list_users"] = tools(project)

    before = Project.snapshot(project)
    {:ok, output} = Project.run(project, "1\n\n", fn -> Setup.run([]) end)
    assert output =~ "Setup complete!"
    assert Project.snapshot(project) == before
  end

  test "the Igniter installer leaves an app that answers on /mcp" do
    project = Project.create!()
    before = Project.snapshot(project)

    Project.run(project, "1\n\n1\n", fn -> Install.run(["--dry-run"]) end)
    assert Project.snapshot(project) == before

    Project.run(project, "1\n\n1\n", fn -> Install.run(["--yes"]) end)
    assert ["get_user", "list_users"] = tools(project)

    installed = Project.snapshot(project)
    Project.run(project, "1\n\n1\n", fn -> Install.run(["--yes"]) end)
    assert Project.snapshot(project) == installed
  end

  test "teardown removes a route with options, and keeps the router valid" do
    route = "  # Ectomancer MCP\n  forward \"/mcp\", Ectomancer.Plug, server: MODULE.MCP\n"
    router = "defmodule MODULEWeb.Router do\n  use Phoenix.Router\n\n#{route}end\n"
    code = teardown_with_server("lib/APP_web/router.ex", router)
    assert {:ok, _} = Code.string_to_quoted(code), code
    refute code =~ "MCP"
  end

  test "teardown removes the supervisor child, so that the application can start" do
    application = """
    defmodule MODULE.Application do
      use Application

      def start(_type, _args) do
        children = [MODULE.Repo, {MODULE.MCP, [transport: {:streamable_http, start: true}]}]
        Supervisor.start_link(children, strategy: :one_for_one)
      end
    end
    """

    code = teardown_with_server("lib/APP/application.ex", application)
    assert {:ok, _} = Code.string_to_quoted(code), code
    refute code =~ "MCP"
  end

  defp teardown_with_server(path, content) do
    server = ~s(defmodule MODULE.MCP do\n  use Ectomancer, name: "a"\nend\n)
    project = Project.create!(%{"lib/APP/mcp.ex" => server, path => content})
    Project.run(project, "y\n", fn -> Teardown.run([]) end)
    refute File.exists?(Project.path(project, "lib/APP/mcp.ex"))
    Project.read!(project, path)
  end

  test "teardown restores the project" do
    project = Project.create!()
    before = Project.snapshot(project)
    Project.run(project, "1\n\n", fn -> Setup.run([]) end)
    assert Project.snapshot(project) != before

    {:ok, output} = Project.run(project, "y\n", fn -> Teardown.run([]) end)
    assert output =~ "Teardown complete!"
    assert Project.snapshot(project) == before
  end

  test "both installers offer all schemas that have a table, and no others" do
    files = %{
      "lib/APP/schema.ex" => """
      defmodule MODULE.Schema do
        defmacro __using__(_opts), do: quote(do: use(Ecto.Schema))
      end
      """,
      "lib/APP/billing/invoice.ex" => """
      defmodule MODULE.Billing.Invoice do
        use MODULE.Schema

        schema "bills" do
          field :total, :integer
        end
      end
      """,
      "lib/APP/sales.ex" => """
      defmodule MODULE.Sales.Cart do
        use Ecto.Schema
        schema "carts", do: field(:total, :integer)

        defmodule Line do
          use Ecto.Schema
          schema "cart_lines", do: field(:total, :integer)
        end
      end

      defmodule MODULE.Sales.User do
        use Ecto.Schema
        schema "sales_users", do: field(:name, :string)
      end
      """,
      "lib/APP/accounts/address.ex" => """
      defmodule MODULE.Accounts.Address do
        use Ecto.Schema

        embedded_schema do
          field :city, :string
        end
      end
      """
    }

    project = Project.create!(files)

    {schemas, _output} =
      Project.run(project, "", fn ->
        Mix.Task.run("compile")
        SchemaDiscovery.discover()
      end)

    assert Enum.map(schemas, &{inspect(&1.module), &1.table}) == [
             {Project.fill("MODULE.Accounts.User", project), "users"},
             {Project.fill("MODULE.Billing.Invoice", project), "bills"},
             {Project.fill("MODULE.Sales.Cart", project), "carts"},
             {Project.fill("MODULE.Sales.Cart.Line", project), "cart_lines"},
             {Project.fill("MODULE.Sales.User", project), "sales_users"}
           ]

    # Two schemas are called User, so their tools need different names
    Project.run(project, "1,2,3,4,5\n\n", fn -> Setup.run([]) end)

    assert ~w(accounts_get_user accounts_list_users get_cart get_invoice get_line list_carts) ++
             ~w(list_invoices list_lines sales_get_user sales_list_users) ==
             tools(project, "accounts_list_users")
  end

  test "the Oban bridge compiles, and nobody can change jobs" do
    project =
      Project.create!(%{
        "mix.exs" =>
          Project.default("mix.exs")
          |> String.replace("{:phoenix,", "{:oban, \">= 0.0.0\"},\n      {:phoenix,")
      })

    Project.run(project, "1\ny\nmy-app\n", fn -> Setup.run([]) end)
    tools = tools(project, "my_app_list_users")
    assert "my_app_list_oban_queues" in tools

    for tool <- [:MyAppRetryJob, :MyAppCancelJob] do
      frame = %{assigns: %{ectomancer_actor: %{role: :admin}}}
      module = Module.concat([Project.module(project, "MCP"), Tool, tool])
      assert {:error, %{code: -32_001}, _frame} = module.execute(%{"job_id" => 1}, frame)
    end
  end

  test "installers never replace a changed MCP module without asking" do
    for {task, answers} <- [{Setup, "1\n\n"}, {Install, "1\n\n1\n"}] do
      server = """
      defmodule MODULE.Tools do
        use Ectomancer, name: "mine"
      end
      """

      project = Project.create!(%{"lib/APP/mcp.ex" => server})
      Project.run(project, answers <> "\n", fn -> task.run(["--yes"]) end)
      assert Project.read!(project, "lib/APP/mcp.ex") == Project.fill(server, project)

      # The rest is set up for the module that is there
      for path <- ["lib/APP_web/router.ex", "lib/APP/application.ex"] do
        assert Project.read!(project, path) =~ Project.fill("MODULE.Tools", project)
      end

      Project.run(project, answers <> "y\n", fn -> task.run(["--yes"]) end)
      assert Project.read!(project, "lib/APP/mcp.ex") =~ "Accounts.User"
    end
  end

  test "installers and teardown leave a file alone that is not theirs" do
    project = Project.create!(%{"lib/APP/mcp.ex" => "defmodule MODULE.MCP do\nend\n"})
    before = Project.snapshot(project)

    Project.run(project, "1\n\n", fn -> assert catch_exit(Setup.run([])) == {:shutdown, 2} end)

    Project.run(project, "1\n\n1\n", fn ->
      assert_raise Mix.Error, ~r/not a module with/, fn -> Install.run(["--yes"]) end
    end)

    {:ok, output} = Project.run(project, "y\n", fn -> Teardown.run([]) end)
    assert output =~ "is not a module with `use Ectomancer`"
    assert Project.snapshot(project) == before
  end

  test "installers do not change a project without Ecto" do
    mix_exs = String.replace(Project.default("mix.exs"), ~r/,\s*\{:ecto_sqlite3.*\}/, "")
    files = %{"mix.exs" => mix_exs, "lib/APP/repo.ex" => nil, "lib/APP/accounts/user.ex" => nil}
    project = Project.create!(files)
    before = Project.snapshot(project)

    {_, output} =
      Project.run(project, "", fn -> assert catch_exit(Setup.run([])) == {:shutdown, 3} end)

    assert output =~ ~s({:ecto, "~> 3.12"})
    refute output =~ "{:plug,"

    Project.run(project, "", fn ->
      assert_raise Mix.Error, ~r/missing required dependencies/, fn -> Install.run(["--yes"]) end
    end)

    assert Project.snapshot(project) == before
  end

  test "installers show the code for the files that they could not change" do
    project =
      Project.create!(%{
        "lib/APP_web/router.ex" => nil,
        "lib/APP_web/endpoint.ex" => nil,
        "lib/APP/application.ex" => nil
      })

    Application.put_env(project.app, :ecto_repos, [])

    route = Project.fill(~s(forward "/mcp", Ectomancer.Plug, server: MODULE.MCP), project)
    child = Project.fill("{MODULE.MCP, transport: {:streamable_http, start: true}}", project)

    {:ok, output} = Project.run(project, "1\n\n\n", fn -> Setup.run([]) end)
    refute output =~ "Setup complete!"
    refute Project.read!(project, "config/config.exs") =~ "ectomancer"
    for code <- [route, child, "repo: MyApp.Repo"], do: assert(output =~ code)

    {_, output} = Project.run(project, "1\n\n1\n\n", fn -> Install.run(["--yes"]) end)
    for code <- [route, child, "repo: MyApp.Repo"], do: assert(output =~ code)
  end

  test "setup asks which repo to use when there are several" do
    project = Project.create!()
    Application.put_env(project.app, :ecto_repos, [A.Repo, B.Repo])
    Project.run(project, "1\n\n2\n", fn -> Setup.run([]) end)
    assert Project.read!(project, "config/config.exs") =~ "repo: B.Repo"
  end

  test "setup and the Igniter installer find the config and the router of an umbrella" do
    for {task, answers} <- [{Setup, "1\n\n"}, {Install, "1\n\n1\n"}] do
      mix_exs =
        "mix.exs"
        |> Project.default()
        |> String.replace(
          "deps: deps()",
          ~s(config_path: "../../config/config.exs",\n deps: deps\(\))
        )

      project =
        Project.create!(
          %{
            "mix.exs" => mix_exs,
            "../../mix.exs" => "[\n  apps_path: \"apps\"\n]\n",
            "config/config.exs" => nil,
            "../../config/config.exs" => Project.default("config/config.exs"),
            "lib/APP_web/router.ex" => nil,
            "lib/APP_web/endpoint.ex" => nil,
            "../APP_web/lib/APP_web/router.ex" => Project.default("lib/APP_web/router.ex")
          },
          umbrella: true
        )

      paths = ["../../config/config.exs", "../APP_web/lib/APP_web/router.ex"]
      before = Enum.map(paths, &Project.read!(project, &1))
      Project.run(project, answers, fn -> task.run(["--yes"]) end)

      assert Project.read!(project, "../../config/config.exs") =~ "config :ectomancer"

      assert Project.read!(project, "../APP_web/lib/APP_web/router.ex") =~
               Project.fill("Ectomancer.Plug, server: MODULE.MCP", project)

      {:ok, output} = Project.run(project, "y\n", fn -> Teardown.run([]) end)
      assert output =~ "Teardown complete!"
      assert Enum.map(paths, &Project.read!(project, &1)) == before
    end
  end

  test "teardown keeps what the rest of the project still needs" do
    project = Project.create!()
    Project.run(project, "1\n\n", fn -> Setup.run([]) end)

    other = Project.path(project, "lib/APP/other.ex")

    File.write!(
      other,
      Project.fill("defmodule MODULE.Other do\n  def server, do: MODULE.MCP\nend\n", project)
    )

    {:ok, output} = Project.run(project, "y\n", fn -> Teardown.run([]) end)
    assert output =~ "Teardown is not finished"
    assert output =~ Project.fill("lib/APP/other.ex:2", project)
    assert File.exists?(Project.path(project, "lib/APP/mcp.ex"))
    assert Project.read!(project, "mix.exs") =~ "{:ectomancer,"
    refute Project.read!(project, "lib/APP_web/router.ex") =~ "Ectomancer"

    File.rm!(other)
    {:ok, output} = Project.run(project, "y\n", fn -> Teardown.run([]) end)
    assert output =~ "Teardown complete!"
    refute File.exists?(Project.path(project, "lib/APP/mcp.ex"))
  end

  # Compiles the installed files, starts the application and asks for its tools
  defp tools(project, list_users \\ "list_users") do
    web = Module.concat(["#{project.module}Web"])
    config = Config.Reader.read!(Project.path(project, "config/config.exs"))
    Application.put_all_env(config)
    Application.put_env(project.app, Module.concat(web, Endpoint), server: false)

    for path <- ["lib/APP/mcp.ex", "lib/APP_web/router.ex", "lib/APP/application.ex"] do
      compile!(Project.path(project, path))
    end

    {:ok, supervisor} = Project.module(project, "Application").start(:normal, [])
    repo = Project.module(project, "Repo")
    repo.query!("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT)")
    repo.query!("INSERT INTO users (email) VALUES ('ana@example.com')")
    endpoint = Module.concat(web, Endpoint)

    {_, session} =
      post(endpoint, nil, "initialize", %{
        protocolVersion: "2025-06-18",
        capabilities: %{},
        clientInfo: %{name: "test", version: "1"}
      })

    post(endpoint, session, "notifications/initialized", nil)
    {%{"result" => %{"tools" => tools}}, _} = post(endpoint, session, "tools/list", %{})

    call = %{name: list_users, arguments: %{}}
    {%{"result" => result}, _} = post(endpoint, session, "tools/call", call)
    assert [%{"text" => text}] = result["content"]
    assert [%{"email" => "ana@example.com"}] = Jason.decode!(text)

    Supervisor.stop(supervisor)
    tools |> Enum.map(& &1["name"]) |> Enum.sort()
  end

  defp compile!(path) do
    options = Code.compiler_options(ignore_module_conflict: true)

    try do
      Code.compile_file(path)
    after
      Code.compiler_options(options)
    end
  end

  defp post(endpoint, session, method, params) do
    body = %{jsonrpc: "2.0", method: method}
    body = if params, do: Map.merge(body, %{id: 1, params: params}), else: body

    conn =
      Plug.Test.conn(:post, "/mcp", Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("accept", "application/json, text/event-stream")

    conn = if session, do: Plug.Conn.put_req_header(conn, "mcp-session-id", session), else: conn
    conn = endpoint.call(conn, endpoint.init([]))
    assert conn.status in [200, 202]

    {response(conn.resp_body),
     conn |> Plug.Conn.get_resp_header("mcp-session-id") |> List.first()}
  end

  defp response(""), do: nil

  defp response(body) do
    json = body |> String.split("\n") |> Enum.find(body, &String.starts_with?(&1, "data: "))
    json |> String.replace_prefix("data: ", "") |> Jason.decode!()
  end
end
