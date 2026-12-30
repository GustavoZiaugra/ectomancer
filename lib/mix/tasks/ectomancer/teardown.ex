defmodule Mix.Tasks.Ectomancer.Teardown do
  @moduledoc """
  Removes Ectomancer configuration from your Phoenix/Ecto project.

  This Mix task provides an interactive workflow to undo what `mix ectomancer.setup`
  does. It removes the generated MCP module, dependency, configuration entries,
  and router route.

  ## Usage

      mix ectomancer.teardown

  ## Workflow

  1. Detects app name from mix.exs
  2. Prompts for confirmation before making changes
  3. Removes Ectomancer Plug route from router
  4. Removes the MCP server from the supervision tree in application.ex
  5. Removes Ectomancer config from config/config.exs
  6. Removes the generated MCP module (`lib/my_app/mcp.ex`), with your changes to it
  7. Removes Ectomancer dependency from mix.exs
  8. Prints summary of what was removed

  Your project still has to compile and start afterwards. When other files in `lib` or
  `config` use Ectomancer or the MCP module, the task lists them, and keeps the
  dependency and the MCP module until you have changed them and run it again.

  ## Return Codes

  - `0` - Success (everything cleaned up, or the rest is listed)
  - `1` - Nothing to clean up
  - `2` - Operation cancelled by user
  """

  use Mix.Task

  alias Ectomancer.Installer.Patches
  alias Ectomancer.Installer.Project

  @impl Mix.Task
  def run(_args) do
    if Mix.Project.umbrella?() do
      Mix.raise(
        "Cannot tear down Ectomancer in the root of an umbrella project. " <>
          "Run the task in the application where you set it up, for example in apps/my_app."
      )
    end

    Mix.Task.run("compile")

    unless Mix.env() == :test do
      Mix.shell().info("\n🧹 Tearing down Ectomancer...")
    end

    app_name = detect_app_name()

    unless anything_to_cleanup?(app_name) do
      unless Mix.env() == :test do
        Mix.shell().info("\n✅ Nothing to clean up — Ectomancer is not installed.")
      end

      exit({:shutdown, 1})
    end

    unless confirm_teardown!(app_name) do
      Mix.shell().info("\n   Teardown cancelled.")
      exit({:shutdown, 2})
    end

    app_name |> teardown() |> print_results()
    :ok
  end

  defp teardown(app_name) do
    # The name is in the file that is about to go
    server = Project.mcp_module(app_name)

    results = [
      router_exs: remove_router_route(app_name),
      application_ex: remove_supervisor_child(app_name, server),
      config_exs: remove_ectomancer_config()
    ]

    references = references(app_name, server)

    results ++
      [
        mcp_module: remove_mcp_module(app_name, server, references),
        mix_exs: remove_mix_dependency(references)
      ]
  end

  # Where the rest of the project uses Ectomancer or the MCP module, as "file:line"
  defp references(app_name, server) do
    umbrella = if Project.umbrella_child?(), do: ["../*/lib/**/*.{ex,heex}"], else: []

    (["lib/**/*.{ex,heex}", Path.join(Path.dirname(Project.config_path()), "*.exs")] ++ umbrella)
    |> Enum.flat_map(&Path.wildcard/1)
    |> Enum.uniq_by(&Path.expand/1)
    |> Enum.reject(&(Path.expand(&1) == Path.expand(mcp_module_path(app_name))))
    |> Enum.flat_map(fn path ->
      path |> File.read!() |> Patches.references(server) |> Enum.map(&"#{path}:#{&1}")
    end)
  end

  @doc false
  def anything_to_cleanup?(app_name) do
    mcp_path = mcp_module_path(app_name)

    File.exists?(mcp_path) ||
      has_dependency?() ||
      has_config?() ||
      (router_path(app_name) && has_route?(router_path(app_name)))
  end

  defp confirm_teardown!(app_name) do
    Mix.shell().info(
      "\n⚠️  This will remove Ectomancer files and configuration from your project."
    )

    if match?({:ok, _server}, Project.existing_server(app_name)) do
      Mix.shell().info(
        "   It deletes #{mcp_module_path(app_name)}, with any changes you made to it."
      )
    end

    Mix.shell().info("\n? Proceed with teardown? (y/N)")

    case IO.gets("> ") do
      input when is_binary(input) -> String.downcase(String.trim(input)) in ["y", "yes"]
      _ -> false
    end
  end

  @doc false
  def mcp_module_path(app_name), do: Project.mcp_path(app_name)

  defp remove_mcp_module(app_name, server, references) do
    path = mcp_module_path(app_name)

    case Project.existing_server(app_name) do
      :none ->
        :not_found

      :other ->
        {:skipped, "Left #{path} alone, because it is not a module with `use Ectomancer`"}

      {:ok, _server} when references != [] ->
        {:kept, "#{path}, because the project still uses Ectomancer or #{server}", references}

      {:ok, _server} ->
        delete_mcp_module(path)
    end
  end

  defp delete_mcp_module(path) do
    File.rm!(path)
    parent = Path.dirname(path)
    if dir_empty?(parent), do: File.rmdir!(parent)

    {:ok, "Removed #{path}"}
  end

  @doc false
  def has_dependency? do
    case File.read("mix.exs") do
      {:ok, content} -> String.contains?(content, "{:ectomancer,")
      _ -> false
    end
  end

  defp remove_mix_dependency(references) do
    case File.read("mix.exs") do
      {:ok, content} ->
        cond do
          not String.contains?(content, "{:ectomancer,") -> :not_found
          references != [] -> {:kept, "the dependency in mix.exs, for the same reason", []}
          true -> remove_mix_dependency_content(content)
        end

      _ ->
        :error
    end
  end

  @doc false
  def remove_mix_dependency_content(content) do
    write(
      "mix.exs",
      Patches.remove_dependency(content),
      "Removed Ectomancer dependency from mix.exs"
    )
  end

  # The callers only pass files that have something to remove
  defp write(path, {:ok, updated}, message) do
    File.write!(path, updated)
    {:ok, message}
  end

  defp write(_path, _not_changed, _message), do: :error

  @doc false
  def has_config? do
    case File.read(Project.config_path()) do
      {:ok, content} -> String.contains?(content, "config :ectomancer,")
      _ -> false
    end
  end

  defp remove_ectomancer_config do
    path = Project.config_path()

    case File.read(path) do
      {:ok, content} ->
        if String.contains?(content, "config :ectomancer,") do
          remove_ectomancer_config_content(path, content)
        else
          :not_found
        end

      _ ->
        :error
    end
  end

  @doc false
  def remove_ectomancer_config_content(path, content) do
    write(
      path,
      Patches.remove_config(content),
      "Removed Ectomancer config from config/config.exs"
    )
  end

  defp remove_supervisor_child(app_name, server) do
    with path when is_binary(path) <- Project.application_path(app_name),
         {:ok, content} <- File.read(path),
         {:ok, updated} <- Patches.remove_child(content, server) do
      write(path, {:ok, updated}, "Removed #{server} from the supervision tree")
    else
      :error -> :error
      _ -> :not_found
    end
  end

  @doc false
  def router_path(app_name), do: Project.router_path(app_name)

  @doc false
  def has_route?(path) do
    case File.read(path) do
      {:ok, content} -> String.contains?(content, "Ectomancer.Plug")
      _ -> false
    end
  end

  defp remove_router_route(app_name) do
    case router_path(app_name) do
      nil ->
        :not_found

      path ->
        remove_router_route_path(path)
    end
  end

  defp remove_router_route_path(path) do
    with {:ok, content} <- File.read(path),
         result when result != :not_modified <- Patches.remove_route(content) do
      write(path, result, route_message(path))
    else
      :not_modified -> :not_found
      _ -> :error
    end
  end

  defp route_message(path), do: "Removed Ectomancer route from #{Path.basename(path)}"

  @doc false
  def remove_router_route_content(path, content) do
    write(path, Patches.remove_route(content), route_message(path))
  end

  @doc false
  def detect_app_name, do: Project.app_name()

  @doc false
  def dir_empty?(dir) do
    case File.ls!(dir) do
      [] -> true
      _ -> false
    end
  end

  @doc false
  def print_results(results) do
    removed = Enum.count(results, fn {_, v} -> match?({:ok, _}, v) end)
    errors = Enum.count(results, fn {_, v} -> v == :error end)
    kept = Enum.count(results, fn {_, v} -> match?({:kept, _, _}, v) end)

    Mix.shell().info("\n📋 Teardown summary:")
    Enum.each(results, &print_result/1)

    if errors + kept == 0 do
      Mix.shell().info("\n✅ Teardown complete! Removed #{removed} item(s).")
    else
      Mix.shell().error(
        "\n⚠️  Teardown is not finished. Removed #{removed} item(s), kept #{kept}, and " <>
          "#{errors} error(s) occurred. Change the files above, and run the task again."
      )
    end
  end

  defp print_result({key, result}) do
    label = key |> Atom.to_string() |> String.replace("_", " ") |> String.upcase()

    case result do
      {:ok, message} ->
        Mix.shell().info("   ✓ #{message}")

      {:kept, message, references} ->
        Mix.shell().error("   ⚠️  Kept #{message}")
        Enum.each(references, &Mix.shell().error("        #{&1}"))

      {:skipped, message} ->
        Mix.shell().info("   ℹ️  #{message}")

      :not_found ->
        Mix.shell().info("   ℹ️  #{label}: not found (already removed?)")

      :error ->
        Mix.shell().error("   ❌ #{label}: failed to remove")
    end
  end
end
