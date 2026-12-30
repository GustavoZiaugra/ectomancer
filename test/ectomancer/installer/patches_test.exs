defmodule Ectomancer.Installer.PatchesTest do
  use ExUnit.Case, async: true

  alias Ectomancer.Installer.Patches

  # Files as `mix phx.new alpha --database sqlite3` (phx_new 1.8.19) generates them
  defp phx_new(name), do: File.read!("test/fixtures/phx_new/#{name}.txt")

  defp parses?(code), do: match?({:ok, _}, Code.string_to_quoted(code))

  # The lines of `updated` that are not in `original`
  defp added(original, updated), do: String.split(updated, "\n") -- String.split(original, "\n")

  defp count(text, part), do: length(String.split(text, part)) - 1

  describe "add_route/2" do
    test "adds one route, at the top level of the router" do
      for file <- ["router.ex", "router_without_mailer.ex"] do
        router = phx_new(file)
        assert {:ok, updated} = Patches.add_route(router, "Alpha.MCP")

        assert count(updated, "Ectomancer.Plug") == 1
        assert updated =~ ~s(\n  forward "/mcp", Ectomancer.Plug, server: Alpha.MCP\n)
        assert "forward" in top_level_calls(updated)
        assert parses?(updated)

        # In front of the first scope, so that no other route takes the requests
        [before, _] = String.split(updated, "forward \"/mcp\"")
        refute before =~ ~r/^\s*scope/m
        assert before =~ "pipeline :api"
      end
    end

    test "adds the route to a router without other routes" do
      router = "defmodule AlphaWeb.Router do\n  use Phoenix.Router\nend\n"
      assert {:ok, updated} = Patches.add_route(router, "Alpha.MCP")
      assert "forward" in top_level_calls(updated)
    end

    test "keeps Windows line endings" do
      router = String.replace(phx_new("router.ex"), "\n", "\r\n")
      assert {:ok, updated} = Patches.add_route(router, "Alpha.MCP")
      assert String.replace(updated, "\r\n", "") |> String.contains?("\n") == false
    end

    test "leaves a working route alone" do
      {:ok, router} = Patches.add_route(phx_new("router.ex"), "Alpha.MCP")
      assert Patches.add_route(router, "Alpha.MCP") == :not_modified
    end

    test "reports a route without a server, which older installers wrote" do
      router = """
      defmodule AlphaWeb.Router do
        use Phoenix.Router
        forward "/mcp", Ectomancer.Plug
      end
      """

      assert Patches.add_route(router, "Alpha.MCP") == :error
    end

    test "reports a router where /mcp is taken, and code that is no router" do
      taken = "defmodule R do\n  use Phoenix.Router\n  get \"/mcp\", Page, :index\nend\n"
      assert Patches.add_route(taken, "Alpha.MCP") == :error
      assert Patches.add_route("x = 1", "Alpha.MCP") == :error
      assert Patches.add_route("defmodule R do", "Alpha.MCP") == :error
    end
  end

  describe "remove_route/1" do
    test "restores the router" do
      for file <- ["router.ex", "router_without_mailer.ex"] do
        router = phx_new(file)
        {:ok, updated} = Patches.add_route(router, "Alpha.MCP")
        assert Patches.remove_route(updated) == {:ok, router}
      end
    end

    test "removes a route with options, over several lines, and older ones" do
      for route <- [
            ~s(forward "/mcp", Ectomancer.Plug, server: Alpha.MCP),
            ~s(forward "/mcp", Ectomancer.Plug,\n    server: Alpha.MCP,\n    request_timeout: 5_000),
            ~s(forward "/mcp", Ectomancer.Plug, [server: Alpha.MCP]),
            ~s[forward("/mcp", Ectomancer.Plug, server: Alpha.MCP)],
            ~s(forward "/mcp", Ectomancer.Plug)
          ] do
        router = """
        defmodule AlphaWeb.Router do
          use Phoenix.Router

          #{route}

          get "/", Page, :home
        end
        """

        assert Patches.remove_route(router) ==
                 {:ok,
                  """
                  defmodule AlphaWeb.Router do
                    use Phoenix.Router

                    get "/", Page, :home
                  end
                  """}
      end
    end

    test "removes the scope of the README, but not a scope with other routes" do
      router = """
      defmodule AlphaWeb.Router do
        use Phoenix.Router

        scope "/mcp" do
          pipe_through :api
          forward "/", Ectomancer.Plug, server: Alpha.MCP
        end

        scope "/tools" do
          forward "/mcp", Ectomancer.Plug, server: Alpha.MCP
          get "/", Page, :tools
        end
      end
      """

      assert {:ok, updated} = Patches.remove_route(router)
      refute updated =~ "Ectomancer"
      refute updated =~ ~s(scope "/mcp")
      assert updated =~ ~s(  scope "/tools" do\n    get "/", Page, :tools\n  end)
      assert parses?(updated)
    end
  end

  describe "add_config/2" do
    test "adds the repo before the import at the end" do
      config = phx_new("config.exs")
      assert {:ok, updated} = Patches.add_config(config, "Alpha.Repo")

      assert added(config, updated) == [
               "# Ectomancer MCP Server Configuration",
               "config :ectomancer,",
               "  repo: Alpha.Repo",
               ""
             ]

      assert [_, "\"\#{config_env()}.exs\"\n"] = String.split(updated, "\nimport_config ")
      assert Patches.add_config(updated, "Alpha.Repo") == :not_modified
      assert Patches.remove_config(updated) == {:ok, config}
    end

    test "adds the repo to other options that are there" do
      config = "import Config\n\nconfig :ectomancer, actor_from: &Alpha.Auth.actor/1\n"
      assert {:ok, updated} = Patches.add_config(config, "Alpha.Repo")
      assert updated =~ "repo: Alpha.Repo"

      for config <- ["config :ectomancer, repo: A.Repo", "config :ectomancer, :repo, A.Repo"] do
        assert Patches.add_config(config, "Alpha.Repo") == :not_modified
      end
    end

    test "reports the repo that older installers wrote into every project" do
      config = "import Config\nconfig :ectomancer,\n  repo: MyApp.Repo\n"
      assert Patches.add_config(config, "Alpha.Repo") == :error
      assert Patches.add_config(config, "MyApp.Repo") == :not_modified
    end
  end

  describe "remove_config/1" do
    test "removes everything about Ectomancer and nothing else" do
      config = """
      import Config

      # Ours
      config :alpha, key: 1

      config :ectomancer,
        repo: Alpha.Repo,
        actor_from: fn conn ->
          conn.assigns[:user]
        end

      config :ectomancer, :ws_server, Alpha.MCP

      # Theirs
      config :other, key: 1
      """

      assert Patches.remove_config(config) ==
               {:ok,
                """
                import Config

                # Ours
                config :alpha, key: 1

                # Theirs
                config :other, key: 1
                """}
    end
  end

  describe "add_child/2" do
    test "adds the server before the endpoint" do
      application = phx_new("application.ex")
      assert {:ok, updated} = Patches.add_child(application, "Alpha.MCP")

      assert added(application, updated) == [
               "      {Alpha.MCP, transport: {:streamable_http, start: true}},"
             ]

      assert [_, after_server] = String.split(updated, "{Alpha.MCP, transport")
      assert after_server =~ "AlphaWeb.Endpoint\n"
      assert parses?(updated)

      assert Patches.add_child(updated, "Alpha.MCP") == :not_modified
      assert Patches.remove_child(updated, "Alpha.MCP") == {:ok, application}
    end

    test "adds the server as the last child when there is no endpoint" do
      application = phx_new("umbrella_application.ex")
      assert {:ok, updated} = Patches.add_child(application, "Umb.MCP")
      assert updated =~ "PubSub, name: Umb.PubSub},\n      {Umb.MCP, transport"
      assert parses?(updated)
      assert Patches.remove_child(updated, "Umb.MCP") == {:ok, application}
    end

    test "handles lists on one line and empty lists" do
      for {children, expected} <- [
            {"[]", "[CHILD]"},
            {"[A.Repo]", "[A.Repo, CHILD]"},
            {"[A.Repo, AWeb.Endpoint]", "[A.Repo, CHILD, AWeb.Endpoint]"},
            {"[A.Repo] ++ more()", "[A.Repo, CHILD] ++ more()"},
            {"[child]", "[CHILD, child]"}
          ] do
        expected = String.replace(expected, "CHILD", Patches.child_code("A.MCP"))

        assert Patches.add_child("children = " <> children, "A.MCP") ==
                 {:ok, "children = " <> expected}

        assert Patches.remove_child("children = " <> expected, "A.MCP") ==
                 {:ok, "children = " <> children}
      end
    end

    test "recognizes the documented ways to write the child" do
      for child <- [
            "{A.MCP, transport: {:streamable_http, start: true}}",
            "{A.MCP, [transport: {:streamable_http, [start: true]}]}",
            "Ectomancer.child_spec(A.MCP, transports: [:streamable_http])",
            "{Anubis.Server.Supervisor, {A.MCP, transport: {:streamable_http, start: true}}}",
            "A.MCP"
          ] do
        code = "children = [\n  A.Repo,\n  #{child},\n  # The web\n  AWeb.Endpoint\n]\n"
        assert Patches.add_child(code, "A.MCP") == :not_modified

        assert Patches.remove_child(code, "A.MCP") ==
                 {:ok, "children = [\n  A.Repo,\n  # The web\n  AWeb.Endpoint\n]\n"}
      end
    end

    test "reports a supervision tree that it does not understand" do
      assert Patches.add_child("Supervisor.start_link(children(), [])", "A.MCP") == :error
    end
  end

  describe "add_dependency/1" do
    test "adds the installed version to the mix.exs of phx.new" do
      mix_exs = phx_new("mix.exs")
      assert {:ok, updated} = Patches.add_dependency(mix_exs)

      [major, minor | _] =
        :ectomancer |> Application.spec(:vsn) |> to_string() |> String.split(".")

      assert added(mix_exs, updated) == [~s(      {:ectomancer, "~> #{major}.#{minor}"},)]
      assert parses?(updated)

      assert Patches.add_dependency(updated) == :not_modified
      assert Patches.remove_dependency(updated) == {:ok, mix_exs}
    end

    test "handles lists on one line, empty lists and deps written in project/0" do
      dependency = Patches.dependency_code()

      for {code, expected} <- [
            {"def deps, do: 1", :error},
            {"defp deps do\n  []\nend", "defp deps do\n  [DEP]\nend"},
            {"defp deps() do\n  [{:a, \">= 0.0.0\"}]\nend",
             "defp deps() do\n  [DEP, {:a, \">= 0.0.0\"}]\nend"},
            {"[app: :a, deps: [{:a, \">= 0.0.0\"}]]",
             "[app: :a, deps: [DEP, {:a, \">= 0.0.0\"}]]"}
          ] do
        case expected do
          :error ->
            assert Patches.add_dependency(code) == :error

          _ ->
            assert Patches.add_dependency(code) ==
                     {:ok, String.replace(expected, "DEP", dependency)}
        end
      end
    end
  end

  describe "remove_dependency/1" do
    test "removes the dependency wherever it is and whatever its options" do
      for dependency <- [
            ~s({:ectomancer, "~> 3.0"}),
            ~s({:ectomancer, path: "../ectomancer"}),
            ~s({:ectomancer, "~> 3.0", only: :dev}),
            ~s({:ectomancer,\n     github: "GustavoZiaugra/ectomancer"})
          ] do
        assert Patches.remove_dependency("[\n  #{dependency},\n  {:b, \"1.0\"}\n]") ==
                 {:ok, "[\n  {:b, \"1.0\"}\n]"}

        assert Patches.remove_dependency("[\n  {:b, \"1.0\"},\n  #{dependency}\n]") ==
                 {:ok, "[\n  {:b, \"1.0\"}\n]"}

        assert Patches.remove_dependency("[{:é, \"1.0\"}, #{dependency}]") ==
                 {:ok, "[{:é, \"1.0\"}]"}

        assert Patches.remove_dependency("[#{dependency}]") == {:ok, "[]"}
      end
    end
  end

  test "references/2 finds the code that would not compile without Ectomancer" do
    code = """
    defmodule AlphaWeb.Endpoint do
      # Ectomancer in a comment
      alias Alpha.{Accounts, MCP}
      alias Alpha.MCPTools
      socket "/mcp/ws", Ectomancer.Plug.WebSocket
      def tool, do: Alpha.MCP.Tool.ListUsers
    end
    """

    assert Patches.references(code, "Alpha.MCP") == [3, 5, 6]
  end

  defp top_level_calls(router) do
    {:ok, {:defmodule, _, [_name, [do: {:__block__, _, body}]]}} = Code.string_to_quoted(router)
    for {name, _, _} <- body, do: to_string(name)
  end
end
