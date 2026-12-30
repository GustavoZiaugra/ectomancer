defmodule Ectomancer.Installer.TemplateRendererTest do
  use ExUnit.Case, async: true
  alias Ectomancer.Installer.TemplateRenderer

  describe "generate_mcp_module_content/3" do
    test "generates MCP module with expose annotations" do
      schemas = [
        %{
          module: MyApp.Accounts.User,
          table: "users",
          context: "Accounts",
          associations: [:posts],
          writable_fields: [:email, :name]
        }
      ]

      content = TemplateRenderer.generate_mcp_module_content(schemas, "test-mcp", "1.0.0")

      assert String.contains?(content, "defmodule MyApp.MCP")
      assert String.contains?(content, "use Ectomancer")
      assert String.contains?(content, "expose")
      assert String.contains?(content, "MyApp.Accounts.User")
    end

    test "generates read-only expose for schemas with writable fields" do
      schemas = [
        %{
          module: MyApp.Accounts.User,
          table: "users",
          context: "Accounts",
          associations: [:posts],
          writable_fields: [:email, :name]
        }
      ]

      content = TemplateRenderer.generate_mcp_module_content(schemas, "test-mcp", "1.0.0")

      expose_line =
        content
        |> String.split("\n")
        |> Enum.find(&String.contains?(&1, "actions:"))

      assert expose_line =~ "actions: [:list, :get]"
      refute expose_line =~ ":create"
      refute expose_line =~ ":destroy"
    end

    test "generates multiple expose annotations" do
      schemas = [
        %{
          module: MyApp.Accounts.User,
          table: "users",
          context: "Accounts",
          associations: [],
          writable_fields: [:email]
        },
        %{
          module: MyApp.Blog.Post,
          table: "posts",
          context: "Blog",
          associations: [],
          writable_fields: [:title]
        }
      ]

      content = TemplateRenderer.generate_mcp_module_content(schemas, "test-mcp", "1.0.0")

      assert String.contains?(content, "MyApp.Accounts.User")
      assert String.contains?(content, "MyApp.Blog.Post")
      assert String.match?(content, ~r/expose.*MyApp\.Accounts\.User/)
      assert String.match?(content, ~r/expose.*MyApp\.Blog\.Post/)
    end

    test "includes oban section when enabled" do
      schemas = [
        %{
          module: MyApp.Accounts.User,
          table: "users",
          context: "Accounts",
          associations: [],
          writable_fields: []
        }
      ]

      content =
        TemplateRenderer.generate_mcp_module_content(schemas, "test-mcp", "1.0.0", false, true)

      assert String.contains?(content, "expose_oban_jobs")
    end

    test "excludes oban section when disabled" do
      schemas = [
        %{
          module: MyApp.Accounts.User,
          table: "users",
          context: "Accounts",
          associations: [],
          writable_fields: []
        }
      ]

      content =
        TemplateRenderer.generate_mcp_module_content(schemas, "test-mcp", "1.0.0", false, false)

      refute String.contains?(content, "expose_oban_jobs")
    end
  end

  describe "the generated module" do
    defmodule Accounts.User do
      use Ecto.Schema
      schema("users", do: field(:email, :string))
    end

    defp tools(namespace, include_oban) do
      name = "Ectomancer.TemplateRendererTest.MCP#{System.unique_integer([:positive])}"
      schemas = [%{module: Accounts.User}]

      TemplateRenderer.generate_mcp_module_content(schemas, "a", "1.0.0", namespace, include_oban,
        module_name: name
      )
      |> Code.compile_string()

      tools = Module.concat([name]).__components__(:tool)
      tools |> Enum.map(& &1.name) |> Enum.sort()
    end

    test "compiles with any namespace" do
      for {namespace, prefix} <- [
            {"my-app", "my_app_"},
            {"My App", "my_app_"},
            {"MyApp", "my_app_"},
            {"My.App", "my_app_"},
            {":admin", "admin_"},
            {"1st", "1st_"},
            {"\"]) x", "x_"},
            {"!!", ""},
            {"", ""},
            {nil, ""}
          ] do
        assert tools(namespace, false) == [prefix <> "get_user", prefix <> "list_users"]
      end
    end

    test "compiles with Oban, and lets nobody retry or cancel jobs" do
      assert "retry_job" in tools(nil, true)
      assert "my_app_cancel_job" in tools("my-app", true)

      content = TemplateRenderer.generate_mcp_module_content([], "a", "1.0.0", nil, true)
      assert content =~ "retry_job: fn _actor, _action -> false end"
      assert content =~ "cancel_job: fn _actor, _action -> false end"
    end
  end

  describe "generate_mcp_module/1" do
    @describetag :tmp_dir

    test "keeps a file with other code, unless told to overwrite it", %{tmp_dir: dir} do
      path = Path.join(dir, "mcp.ex")
      opts = [schemas: [%{module: Accounts.User}], output_path: path]
      assert {:ok, _} = TemplateRenderer.generate_mcp_module(opts)

      # What `mix format` and comments change does not matter
      formatted = path |> File.read!() |> Code.format_string!() |> IO.iodata_to_binary()
      File.write!(path, "# Mine\n" <> formatted)
      assert TemplateRenderer.generate_mcp_module(opts) == :not_modified

      File.write!(path, "defmodule Mine do\nend\n")
      assert TemplateRenderer.generate_mcp_module(opts) == :error
      assert File.read!(path) == "defmodule Mine do\nend\n"

      assert {:ok, _} = TemplateRenderer.generate_mcp_module([overwrite: true] ++ opts)
      assert File.read!(path) =~ "expose"
    end
  end

  describe "generate_config_entry/1" do
    test "generates config with default repo" do
      content = TemplateRenderer.generate_config_entry()
      assert String.contains?(content, "config :ectomancer")
      assert String.contains?(content, "repo: MyApp.Repo")
    end

    test "generates config with custom repo" do
      content = TemplateRenderer.generate_config_entry(repo: "MyApp.CustomRepo")
      assert String.contains?(content, "repo: MyApp.CustomRepo")
    end
  end

  describe "generate_router_entry/1" do
    test "generates router forward route" do
      content = TemplateRenderer.generate_router_entry()
      assert String.contains?(content, ~s|forward "/mcp", Ectomancer.Plug, server: MyApp.MCP|)

      content = TemplateRenderer.generate_router_entry(server: "Shop.MCP")
      assert String.contains?(content, ~s|forward "/mcp", Ectomancer.Plug, server: Shop.MCP|)
    end
  end
end
