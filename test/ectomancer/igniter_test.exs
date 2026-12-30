defmodule Ectomancer.IgniterTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO, only: [with_io: 2]

  alias Ectomancer.Igniter
  alias Elixir.Igniter.Test, as: IgniterProject
  alias Mix.Tasks.Ectomancer.Install

  setup do
    original_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(original_shell)
    end)

    :ok
  end

  describe "install/2" do
    test "raises when required dependencies are missing" do
      in_tmp(fn ->
        File.write!("mix.exs", ~s(defmodule Dummy.MixProject do
  use Mix.Project
  def project do
    [app: :dummy, version: "0.1.0", deps: []]
  end
end))

        File.mkdir_p!("config")
        File.write!("config/config.exs", "import Config\n")

        igniter = build_igniter()

        assert_raise Mix.Error, ~r/missing required dependencies/i, fn ->
          Igniter.install(igniter, [])
        end
      end)
    end

    test "raises when no schemas found" do
      in_tmp(fn ->
        File.write!("mix.exs", ~s(defmodule Dummy.MixProject do
  use Mix.Project
  def project do
    [app: :dummy, version: "0.1.0", deps: [{:ecto, "~> 3.0"}, {:plug, "~> 1.0"}]]
  end
end))

        File.mkdir_p!("config")
        File.write!("config/config.exs", "import Config\n")
        File.mkdir_p!("lib")

        igniter = build_igniter()

        assert_raise Mix.Error, ~r/no Ecto schemas found/i, fn ->
          Igniter.install(igniter, [])
        end
      end)
    end
  end

  describe "install/2 in a project with schemas" do
    test "generates the MCP module, updates config and router, and supervises the server" do
      in_tmp(fn ->
        write_phoenix_project!()
        {igniter, _io} = with_io("\n", fn -> Igniter.install(test_project(), []) end)

        mcp = File.read!("lib/dummy/mcp.ex")
        assert {:ok, _ast} = Code.string_to_quoted(mcp)
        assert mcp =~ "defmodule Dummy.MCP do"
        assert mcp =~ "expose Dummy.Accounts.User"

        config = File.read!("config/config.exs")
        assert {:ok, _ast} = Code.string_to_quoted(config)
        assert config =~ "config :ectomancer"

        router = File.read!("lib/dummy_web/router.ex")
        assert {:ok, _ast} = Code.string_to_quoted(router)
        assert router =~ "Ectomancer.Plug"

        application = application_source(igniter)
        assert {:ok, _ast} = Code.string_to_quoted(application)
        assert application =~ "Dummy.MCP"
        assert application =~ "streamable_http"
      end)
    end

    test "leaves the project unchanged when run twice" do
      in_tmp(fn ->
        write_phoenix_project!()
        with_io("\n", fn -> Igniter.install(test_project(), []) end)
        first = snapshot()

        with_io("\n", fn -> Igniter.install(test_project(), []) end)
        assert snapshot() == first
      end)
    end

    test "is reachable through the ectomancer.install task" do
      in_tmp(fn ->
        write_phoenix_project!()

        {igniter, _io} =
          with_io("\n", fn -> Install.igniter(test_project()) end)

        assert application_source(igniter) =~ "Dummy.MCP"
      end)
    end
  end

  describe "detect_app_name/0" do
    test "reads app name from mix.exs" do
      in_tmp(fn ->
        File.write!("mix.exs", ~s(defmodule Dummy.MixProject do
  use Mix.Project
  def project do
    [app: :my_app, version: "0.1.0"]
  end
end))
        assert Igniter.detect_app_name() == "my_app"
      end)
    end

    test "returns nil when no mix.exs" do
      in_tmp(fn ->
        assert Igniter.detect_app_name() == nil
      end)
    end

    test "returns nil when app not parseable" do
      in_tmp(fn ->
        File.write!("mix.exs", "not valid")
        assert Igniter.detect_app_name() == nil
      end)
    end
  end

  describe "mcp_module_name/1" do
    test "returns default when name is nil" do
      assert Igniter.mcp_module_name(nil) == "MyApp.MCP"
    end

    test "builds module name from app name" do
      assert Igniter.mcp_module_name("my_app") == "MyApp.MCP"
      assert Igniter.mcp_module_name("blog") == "Blog.MCP"
    end
  end

  describe "get_mcp_module_path/1" do
    test "builds path for given app name" do
      assert Igniter.get_mcp_module_path("my_app") == "lib/my_app/mcp.ex"
    end

    test "uses fallback when nil" do
      assert Igniter.get_mcp_module_path(nil) == "lib/my_app/mcp.ex"
    end
  end

  describe "find_router_path/1" do
    test "returns nil when app_name is nil" do
      assert Igniter.find_router_path(nil) == nil
    end

    test "finds router in _web suffix" do
      in_tmp(fn ->
        File.mkdir_p!("lib/my_app_web")
        File.write!("lib/my_app_web/router.ex", "# router")
        assert Igniter.find_router_path("my_app") == "lib/my_app_web/router.ex"
      end)
    end

    test "finds router without _web suffix" do
      in_tmp(fn ->
        File.mkdir_p!("lib/my_app")
        File.write!("lib/my_app/router.ex", "# router")
        assert Igniter.find_router_path("my_app") == "lib/my_app/router.ex"
      end)
    end

    test "returns nil when no router found" do
      in_tmp(fn ->
        assert Igniter.find_router_path("my_app") == nil
      end)
    end
  end

  describe "print_config_update_results/1" do
    test "handles ok results" do
      Igniter.print_config_update_results(config_exs: {:ok, "Added config"})
      assert_received {:mix_shell, :info, [msg]}
      assert msg =~ "Added config"
    end

    test "handles not_modified results" do
      Igniter.print_config_update_results(config_exs: :not_modified)
      assert_received {:mix_shell, :info, [msg]}
      assert msg =~ "already up to date"
    end

    test "handles error results" do
      Igniter.print_config_update_results(config_exs: :error)
      assert_received {:mix_shell, :error, [msg]}
      assert msg =~ "Failed to update"
    end

    test "handles nil results" do
      Igniter.print_config_update_results(router_exs: nil)
      assert true
    end
  end

  defp build_igniter do
    igniter_mod = Module.concat(["Igniter"])

    if Code.ensure_loaded?(igniter_mod) do
      struct(igniter_mod)
    else
      %{}
    end
  end

  defp test_project, do: IgniterProject.test_project(app_name: :dummy)

  defp application_source(igniter) do
    igniter.rewrite
    |> Rewrite.source!("lib/dummy/application.ex")
    |> Rewrite.Source.get(:content)
  end

  defp snapshot do
    for path <- ["lib/dummy/mcp.ex", "config/config.exs", "lib/dummy_web/router.ex"] do
      {path, File.read!(path)}
    end
  end

  defp write_phoenix_project! do
    File.mkdir_p!("config")
    File.mkdir_p!("lib/dummy/accounts")
    File.mkdir_p!("lib/dummy_web")
    File.write!("config/config.exs", "import Config\n")

    File.write!("mix.exs", """
    defmodule Dummy.MixProject do
      use Mix.Project

      def project do
        [app: :dummy, version: "0.1.0", deps: [{:ecto, "~> 3.12"}, {:plug, "~> 1.20"}]]
      end
    end
    """)

    # The installer compiles the project before it looks for schemas
    schema = """
    defmodule Dummy.Accounts.User do
      use Ecto.Schema

      schema "users" do
        field :email, :string
      end
    end
    """

    File.write!("lib/dummy/accounts/user.ex", schema)
    unless Code.ensure_loaded?(Dummy.Accounts.User), do: Code.compile_string(schema)

    File.write!("lib/dummy_web/router.ex", """
    defmodule DummyWeb.Router do
      use Phoenix.Router

      pipeline :api do
        plug :accepts, ["json"]
      end

      scope "/", DummyWeb do
        pipe_through :api
      end
    end
    """)
  end

  defp in_tmp(fun) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ectomancer_igniter_test_#{System.unique_integer([:positive])}"
      )

    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    File.cd!(dir, fn ->
      try do
        fun.()
      after
        File.rm_rf!(dir)
      end
    end)
  end
end
