defmodule Mix.Tasks.Ectomancer.Setup do
  @moduledoc """
  Interactive setup tool for Ectomancer.

  This Mix task provides an interactive workflow to configure Ectomancer in
  your Phoenix/Ecto project. It automatically discovers Ecto schemas, generates
  the necessary configuration, and updates your project files.

  ## Usage

      mix ectomancer.setup

  ## Workflow

  1. Checks for required dependencies (ecto, plug)
  2. Scans for Ecto schemas in the project
  3. Prompts user to select which schemas to expose
  4. Asks about optional features (Oban bridge, custom namespace)
  5. Generates the MCP module with read-only tools
  6. Adds the repo to config.exs, the `/mcp` route to the router, and the MCP server
     to the supervision tree in application.ex
  7. Provides next steps for the user, with the code to add for each file that it
     could not change

  You can run it again. It adds what is missing, and asks before it replaces an MCP
  module with other code.

  ## Umbrella projects

  Run it in the application that has your schemas (`cd apps/my_app`), or in the web
  application that depends on it. It uses the config of the umbrella, and finds the
  router in `apps/my_app_web`. The application needs `ectomancer` and `plug` in its own
  `mix.exs`.

  ## Examples

      $ mix ectomancer.setup
      🔍 Scanning for Ecto schemas...
      Found 3 schemas:
        ✓ MyApp.Accounts.User
        ✓ MyApp.Blog.Post
        ✓ MyApp.Blog.Comment

      ? Select schemas to expose (comma-separated numbers, e.g., 1,2,3)
      > 1,2
      ? Include Oban bridge? (y/N)
      > n
      ? Tool namespace? (e.g., 'MyApp', leave empty for none)
      >

  ## Return Codes

  - `0` - Success
  - `1` - No schemas found or no schemas selected
  - `2` - `lib/my_app/mcp.ex` exists and is not an Ectomancer server
  - `3` - Missing required dependencies
  """

  use Mix.Task

  alias Ectomancer.Installer.ConfigUpdater
  alias Ectomancer.Installer.DependencyChecker
  alias Ectomancer.Installer.Patches
  alias Ectomancer.Installer.Project
  alias Ectomancer.Installer.SchemaDiscovery
  alias Ectomancer.Installer.TemplateRenderer

  @impl Mix.Task
  def run(_args) do
    if Mix.Project.umbrella?() do
      Mix.raise(
        "Cannot set up Ectomancer in the root of an umbrella project. " <>
          "Run the task in the application that has your schemas, for example in apps/my_app."
      )
    end

    Mix.Task.run("compile")
    Mix.shell().info("\n🚀 Setting up Ectomancer...")

    app_name = detect_app_name()

    check_dependencies!()
    check_mcp_file!(app_name)
    schemas = discover_schemas!()
    selected_schemas = select_schemas!(schemas)

    optional_deps = DependencyChecker.check_optional()
    include_oban = if :oban in optional_deps, do: prompt_for_oban_bridge(), else: false
    namespace = prompt_for_namespace()
    repo = select_repo(app_name)

    mcp_path = generate_mcp_module(selected_schemas, include_oban, namespace, app_name)
    server = mcp_module_name(app_name)
    results = update_configuration_files(app_name, repo, server)
    manual_steps = manual_steps(results, repo, server)
    print_summary(selected_schemas, include_oban, namespace, mcp_path, manual_steps)

    :ok
  end

  defp check_mcp_file!(app_name) do
    if Project.existing_server(app_name) == :other do
      Mix.shell().error("\n❌ #{other_file_message(app_name)}")
      Mix.shell().info("   Exiting...")
      exit({:shutdown, 2})
    end
  end

  @doc false
  def other_file_message(app_name) do
    "#{Project.mcp_path(app_name)} exists, but it is not a module with `use Ectomancer`. " <>
      "Move it to another path, or set up Ectomancer by hand (see its README)."
  end

  defp check_dependencies! do
    case DependencyChecker.check_required() do
      :ok ->
        Mix.shell().info("   ✓ Required dependencies found")

      {:error, missing} ->
        Mix.shell().error("\n❌ Missing required dependencies!")
        Mix.shell().error(DependencyChecker.missing_deps_message(missing))
        Mix.shell().info("   Exiting...")
        exit({:shutdown, 3})
    end
  end

  defp discover_schemas! do
    Mix.shell().info("\n🔍 Scanning for Ecto schemas...")
    schemas = SchemaDiscovery.discover()

    unless Enum.any?(schemas) do
      Mix.shell().error("\n❌ No Ecto schemas found!")

      Mix.shell().error(
        "   Make sure you have Ecto schemas with 'use Ecto.Schema' in your project."
      )

      Mix.shell().info("   Exiting...")
      exit({:shutdown, 1})
    end

    Mix.shell().info("\n📦 Found #{length(schemas)} schema(s):")

    Enum.each(schemas, fn schema ->
      Mix.shell().info("   ✓ #{inspect(schema.module)}")
    end)

    schemas
  end

  defp select_schemas!(schemas) do
    selected_schemas = prompt_for_schema_selection(schemas)

    if selected_schemas == [] do
      Mix.shell().error("\n❌ No schemas selected!")
      Mix.shell().info("   Exiting...")
      exit({:shutdown, 1})
    end

    selected_schemas
  end

  defp generate_mcp_module(selected_schemas, include_oban, namespace, app_name) do
    Mix.shell().info("\n📝 Generating MCP module...")

    mcp_path = get_mcp_module_path(app_name)
    module_name = mcp_module_name(app_name)

    opts = [
      schemas: selected_schemas,
      output_path: mcp_path,
      include_oban: include_oban,
      namespace: namespace,
      module_name: module_name,
      mcp_name: mcp_server_name(app_name)
    ]

    with :error <- TemplateRenderer.generate_mcp_module(opts),
         true <- overwrite?(mcp_path) do
      TemplateRenderer.generate_mcp_module([overwrite: true] ++ opts)
    end
    |> print_mcp_module_result(mcp_path)

    mcp_path
  end

  defp print_mcp_module_result({:ok, message}, _path), do: Mix.shell().info("   ✓ #{message}")

  defp print_mcp_module_result(:not_modified, _path),
    do: Mix.shell().info("   ℹ️  MCP module already exists and is up to date")

  defp print_mcp_module_result(false, path),
    do: Mix.shell().info("   ℹ️  Kept #{path} as it is")

  @doc false
  def overwrite?(path) do
    Mix.shell().info("? #{path} already exists with other code. Replace it? (y/N)")
    yes?()
  end

  defp update_configuration_files(app_name, repo, server) do
    Mix.shell().info("\n⚙️  Updating configuration files...")

    # The task is only available when Ectomancer is a dependency. In an umbrella it can
    # be one of another application, and a second entry could conflict with it
    mix_path = if DependencyChecker.dep_exists?(:ectomancer), do: nil, else: "mix.exs"

    config = [
      mix_path: mix_path,
      config_path: if(repo, do: Project.config_path()),
      router_path: find_router_path(app_name),
      application_path: Project.application_path(app_name),
      repo: repo,
      server: server
    ]

    results = ConfigUpdater.update_files(config)

    print_config_update_results(results)
    results
  end

  @doc false
  # The code to add for every file that is missing or could not be changed
  def manual_steps(results, repo, server) do
    steps = [
      {:mix_exs, "the deps in mix.exs", Patches.dependency_code()},
      {:config_exs, "config/config.exs, in place of any other repo for Ectomancer",
       Patches.config_code(repo || "MyApp.Repo")},
      {:router_exs,
       "your Phoenix router, outside of any scope, in place of any other route for Ectomancer",
       Patches.route_code(server)},
      {:application_ex, "the children in your application.ex, before the endpoint",
       Patches.child_code(server)}
    ]

    for {file, place, code} <- steps, missing?(file, results[file]), do: {place, code}
  end

  defp missing?(:mix_exs, nil), do: false
  defp missing?(_file, result), do: result in [nil, :error]

  @doc false
  def print_summary(selected_schemas, include_oban, namespace, mcp_path, manual_steps \\ []) do
    tool_count = count_tools(selected_schemas)

    if manual_steps == [],
      do: Mix.shell().info("\n✅ Setup complete!"),
      else: Mix.shell().info("\n⚠️  Setup is not finished. See the steps below.")

    Mix.shell().info("\n📋 Summary:")
    Mix.shell().info("   • Added #{length(selected_schemas)} schema(s)")
    Mix.shell().info("   • Generated #{tool_count} tool(s)")
    Mix.shell().info("   • Oban bridge: #{if include_oban, do: "enabled", else: "disabled"}")
    Mix.shell().info("   • Namespace: #{namespace || "none"}")
    Mix.shell().info("   • MCP module: #{Path.basename(mcp_path)}")

    print_manual_steps(manual_steps)

    Mix.shell().info("\n📝 Next steps:")
    Mix.shell().info("   1. Run: mix deps.get")
    Mix.shell().info("   2. Start server: mix phx.server")
    Mix.shell().info("   3. Test at: http://localhost:4000/mcp")

    Mix.shell().info("\n💡 Tip: You can modify #{mcp_path} to customize the exposed schemas.")
  end

  @doc false
  def print_manual_steps([]), do: :ok

  def print_manual_steps(manual_steps) do
    Mix.shell().info("\n🔧 Ectomancer does not work until you make these changes:")

    Enum.each(manual_steps, fn {place, code} ->
      Mix.shell().info("\n   Add to #{place}:\n")
      Mix.shell().info("       " <> String.replace(code, "\n", "\n       "))
    end)
  end

  @doc false
  def print_config_update_results(results) do
    Enum.each(results, fn {file, result} ->
      case result do
        {:ok, message} -> Mix.shell().info("   ✓ #{message}")
        :not_modified -> Mix.shell().info("   ℹ️  #{file} already up to date")
        :error -> Mix.shell().error("   ❌ Failed to update #{file}")
        nil -> :ok
      end
    end)
  end

  @doc false
  def prompt_for_schema_selection(schemas) do
    schemas
    |> Enum.with_index(1)
    |> Enum.each(fn {schema, index} ->
      Mix.shell().info("   [#{index}] #{inspect(schema.module)}")
    end)

    Mix.shell().info("")

    selections = prompt_for_selections(schemas)

    Enum.map(selections, fn index ->
      Enum.at(schemas, index)
    end)
  end

  @doc false
  def prompt_for_selections(schemas) do
    Mix.shell().info("? Select schemas to expose (comma-separated numbers, e.g., 1,2,3)")

    input = get_input()

    input
    |> String.trim()
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&(&1 != ""))
    |> Enum.map(&parse_selection/1)
    |> Enum.filter(&(&1 != nil))
    |> Enum.uniq()
    |> Enum.filter(fn index ->
      index >= 0 and index < length(schemas)
    end)
  end

  @doc false
  def parse_selection(input) do
    case Integer.parse(input) do
      {num, ""} -> num - 1
      _ -> nil
    end
  end

  @doc false
  def prompt_for_oban_bridge do
    Mix.shell().info("? Include Oban bridge? (y/N)")
    yes?()
  end

  defp yes?, do: (get_input() |> String.trim() |> String.downcase()) in ["y", "yes"]

  @doc false
  def prompt_for_namespace do
    Mix.shell().info("? Tool namespace? (e.g., 'MyApp', leave empty for none)")

    case get_input() |> String.trim() do
      "" -> nil
      value -> value
    end
  end

  @doc false
  # The name of the repo to configure, or nil when the user does not give one
  def select_repo(app_name) do
    case Project.repos(app_name) do
      [repo] -> inspect(repo)
      [] -> prompt_for_repo()
      repos -> prompt_for_repo(repos)
    end
  end

  defp prompt_for_repo do
    Mix.shell().info("? Which Ecto repo should the tools use? (e.g., MyApp.Repo)")
    name = get_input() |> String.trim()
    if name =~ ~r/\A[A-Z]\w*(\.[A-Z]\w*)*\z/, do: name
  end

  defp prompt_for_repo(repos) do
    repos
    |> Enum.with_index(1)
    |> Enum.each(fn {repo, index} -> Mix.shell().info("   [#{index}] #{inspect(repo)}") end)

    Mix.shell().info("? Which Ecto repo should the tools use? (number)")

    case get_input() |> String.trim() |> parse_selection() do
      index when is_integer(index) and index in 0..(length(repos) - 1)//1 ->
        repos |> Enum.at(index) |> inspect()

      _ ->
        nil
    end
  end

  defp get_input do
    case IO.gets("> ") do
      :eof -> ""
      {:error, _} -> ""
      input -> input
    end
  end

  @doc false
  def count_tools(schemas) do
    # The generated module exposes `list` and `get`
    length(schemas) * 2
  end

  @doc false
  def get_mcp_module_path(app_name), do: Project.mcp_path(app_name)

  @doc false
  def mcp_module_name(app_name), do: Project.mcp_module(app_name)

  @doc false
  def mcp_server_name(app_name), do: String.replace(app_name, "_", "-") <> "-mcp"

  @doc false
  def detect_app_name, do: Project.app_name()

  @doc false
  def find_router_path(app_name), do: Project.router_path(app_name)
end
