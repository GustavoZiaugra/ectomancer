defmodule Mix.Tasks.Ectomancer.SetupTest do
  use ExUnit.Case, async: false

  alias Ectomancer.Installer.TemplateRenderer
  alias Ectomancer.PhoenixProject
  alias Mix.Tasks.Ectomancer.Setup

  setup do
    original_shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(original_shell)
    end)

    :ok
  end

  describe "run/1" do
    test "exits gracefully when no schemas found in empty project" do
      in_tmp(fn ->
        File.write!("mix.exs", ~s(defmodule Dummy.MixProject do
  use Mix.Project
  def project do
    [
      app: :dummy,
      version: "0.1.0",
      deps: [{:ecto, "~> 3.0"}, {:plug, "~> 1.0"}]
    ]
  end
end))

        File.mkdir_p!("lib/dummy")
        File.mkdir_p!("config")
        File.write!("config/config.exs", "import Config\n")

        assert catch_exit(Setup.run([])) == {:shutdown, 1}
      end)
    end

    test "exits when required dependencies are missing" do
      mix_exs = String.replace(PhoenixProject.default("mix.exs"), ~r/\{:(phoenix|ecto_).*/, "")

      project =
        PhoenixProject.create!(%{
          "mix.exs" => mix_exs,
          "lib/APP/repo.ex" => nil,
          "lib/APP/application.ex" => nil,
          "lib/APP/accounts/user.ex" => nil,
          "lib/APP_web/endpoint.ex" => nil,
          "lib/APP_web/router.ex" => nil,
          "lib/APP.ex" => "defmodule MODULE do\nend\n"
        })

      {_, output} =
        PhoenixProject.run(project, "", fn ->
          assert catch_exit(Setup.run([])) == {:shutdown, 3}
        end)

      assert output =~ "{:ecto, "
      assert output =~ "{:plug, "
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
        assert Setup.detect_app_name() == "my_app"
      end)
    end

    test "returns nil when no mix.exs" do
      in_tmp(fn ->
        assert Setup.detect_app_name() == nil
      end)
    end

    test "returns nil when app not parseable" do
      in_tmp(fn ->
        File.write!("mix.exs", "not valid")
        assert Setup.detect_app_name() == nil
      end)
    end
  end

  describe "count_tools/1" do
    test "counts the tools that the generated module has" do
      schemas = for module <- [Demo.User, Demo.Post], do: %{module: module, writable_fields: [:a]}
      content = TemplateRenderer.generate_mcp_module_content(schemas, "demo-mcp", "1.0.0")

      assert length(Regex.scan(~r/actions: \[:list, :get\]/, content)) == 2
      assert Setup.count_tools(schemas) == 4
    end
  end

  test "mcp_server_name/1 has the name of the application" do
    assert Setup.mcp_server_name("my_shop") == "my-shop-mcp"
  end

  describe "mcp_module_name/1" do
    test "returns default when name is nil" do
      assert Setup.mcp_module_name(nil) == "MyApp.MCP"
    end

    test "builds module name from app name" do
      assert Setup.mcp_module_name("my_app") == "MyApp.MCP"
      assert Setup.mcp_module_name("blog") == "Blog.MCP"
    end
  end

  describe "get_mcp_module_path/1" do
    test "builds path for given app name" do
      assert Setup.get_mcp_module_path("my_app") == "lib/my_app/mcp.ex"
    end

    test "uses fallback when nil" do
      assert Setup.get_mcp_module_path(nil) == "lib/my_app/mcp.ex"
    end
  end

  describe "find_router_path/1" do
    test "returns nil when app_name is nil" do
      assert Setup.find_router_path(nil) == nil
    end

    test "finds router in _web suffix" do
      in_tmp(fn ->
        File.mkdir_p!("lib/my_app_web")
        File.write!("lib/my_app_web/router.ex", "# router")

        assert Setup.find_router_path("my_app") == "lib/my_app_web/router.ex"
      end)
    end

    test "finds router without _web suffix" do
      in_tmp(fn ->
        File.mkdir_p!("lib/my_app")
        File.write!("lib/my_app/router.ex", "# router")

        assert Setup.find_router_path("my_app") == "lib/my_app/router.ex"
      end)
    end

    test "returns nil when no router found" do
      in_tmp(fn ->
        assert Setup.find_router_path("my_app") == nil
      end)
    end
  end

  describe "parse_selection/1" do
    test "parses integer input (1-indexed → 0-indexed)" do
      assert Setup.parse_selection("1") == 0
      assert Setup.parse_selection("3") == 2
    end

    test "returns nil for non-integer input" do
      assert Setup.parse_selection("abc") == nil
      assert Setup.parse_selection("1.5") == nil
      assert Setup.parse_selection("") == nil
    end
  end

  describe "print_summary/4" do
    setup do
      original_shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)

      on_exit(fn ->
        Mix.shell(original_shell)
      end)

      :ok
    end

    test "prints summary with schemas" do
      schema = %{writable_fields: [:email]}
      Setup.print_summary([schema], false, nil, "lib/test/mcp.ex")

      assert_received {:mix_shell, :info, [msg]}
      assert msg =~ "Setup complete"
    end

    test "prints summary with oban bridge and namespace" do
      schema = %{writable_fields: [:email, :name]}

      Setup.print_summary([schema], true, "admin", "lib/my_app/mcp.ex")

      assert_received {:mix_shell, :info, [msg]}
      assert msg =~ "Setup complete"
    end
  end

  describe "manual_steps/3" do
    test "lists the code for files that are missing or were not changed" do
      results = %{mix_exs: nil, config_exs: :error, router_exs: nil, application_ex: :error}

      assert [
               {"config/config.exs, in place of any other repo for Ectomancer",
                "config :ectomancer,\n  repo: A.Repo"},
               {_, "forward \"/mcp\", Ectomancer.Plug, server: A.MCP"},
               {_, "{A.MCP, transport: {:streamable_http, start: true}}"}
             ] = steps = Setup.manual_steps(results, "A.Repo", "A.MCP")

      Setup.print_summary([%{writable_fields: []}], false, nil, "lib/a/mcp.ex", steps)
      assert_received {:mix_shell, :info, [message]}
      assert message =~ "not finished"
    end

    test "is empty when everything is in place" do
      results = %{config_exs: {:ok, ""}, router_exs: :not_modified, application_ex: {:ok, ""}}
      assert Setup.manual_steps(results, "A.Repo", "A.MCP") == []
    end
  end

  describe "print_config_update_results/1" do
    setup do
      original_shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)

      on_exit(fn ->
        Mix.shell(original_shell)
      end)

      :ok
    end

    test "prints results for :ok, :not_modified, and :error" do
      results = [
        mix_exs: {:ok, "Updated mix.exs"},
        config: :not_modified,
        router: :error
      ]

      Setup.print_config_update_results(results)
      # Should not crash — just verify it runs
      assert true
    end

    test "handles nil results" do
      Setup.print_config_update_results(file_a: nil)
      assert true
    end
  end

  defp in_tmp(fun) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ectomancer_setup_test_#{System.unique_integer([:positive])}"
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
