if Code.ensure_loaded?(Igniter) do
  defmodule Ectomancer.Igniter do
    @moduledoc """
    Igniter installer for Ectomancer.

    This module provides the installer callback used by `mix igniter.install ectomancer`.
    It makes the same changes as `mix ectomancer.setup`, but through Igniter: you see
    them before they are applied, and `--dry-run` applies none.

    > Igniter handles adding `:ectomancer` to `mix.exs` automatically —
    > this installer focuses on the remaining setup steps.

    ## Usage

        mix igniter.install ectomancer

    The installer will:
    1. Check for required dependencies (Ecto, Plug)
    2. Discover Ecto schemas in your project
    3. Prompt you to select which schemas to expose
    4. Generate an MCP module exposing the selected schemas
    5. Configure Ectomancer in `config/config.exs`
    6. Add the MCP route to your Phoenix router
    7. Add the MCP server to your application supervision tree

    When it cannot change a file, it shows the code to add instead.
    """

    alias Ectomancer.Installer.DependencyChecker
    alias Ectomancer.Installer.Patches
    alias Ectomancer.Installer.Project
    alias Ectomancer.Installer.SchemaDiscovery
    alias Ectomancer.Installer.TemplateRenderer
    alias Mix.Tasks.Ectomancer.Setup, as: SetupTask

    @doc """
    Igniter installer callback.

    Called by `mix igniter.install ectomancer` after the dependency is added.
    Returns a modified `%Igniter{}` struct with accumulated changes.
    """
    @spec install(Igniter.t(), keyword()) :: Igniter.t()
    def install(igniter, _opts) do
      Mix.shell().info("\n🚀 Installing Ectomancer...")

      app_name = detect_app_name()
      check_dependencies!()
      check_mcp_file!(app_name)
      selected_schemas = select_schemas!(discover_schemas!())
      optional_deps = DependencyChecker.check_optional()

      include_oban =
        if :oban in optional_deps, do: SetupTask.prompt_for_oban_bridge(), else: false

      namespace = SetupTask.prompt_for_namespace()
      transport = prompt_for_transport()
      repo = SetupTask.select_repo(app_name)
      server = mcp_module_name(app_name)

      if transport == :websocket, do: print_websocket_setup_instructions(app_name, server)

      igniter
      |> add_mcp_module(
        get_mcp_module_path(app_name),
        TemplateRenderer.generate_mcp_module_content(
          selected_schemas,
          SetupTask.mcp_server_name(app_name),
          "1.0.0",
          namespace,
          include_oban,
          module_name: server
        )
      )
      |> patch_files(app_name, repo, server)
    end

    defp check_dependencies! do
      case DependencyChecker.check_required() do
        :ok ->
          Mix.shell().info("   ✓ Required dependencies found")

        {:error, missing} ->
          Mix.shell().error("\n❌ Missing required dependencies!")
          Mix.shell().error(DependencyChecker.missing_deps_message(missing))
          Mix.raise("Cannot install Ectomancer: missing required dependencies")
      end
    end

    defp check_mcp_file!(app_name) do
      if Project.existing_server(app_name) == :other do
        Mix.raise("Cannot install Ectomancer: #{SetupTask.other_file_message(app_name)}")
      end
    end

    defp discover_schemas! do
      Mix.shell().info("\n🔍 Scanning for Ecto schemas...")
      Mix.Task.run("compile")
      schemas = SchemaDiscovery.discover()

      if Enum.empty?(schemas) do
        Mix.shell().error("\n❌ No Ecto schemas found!")
        Mix.raise("Cannot install Ectomancer: no Ecto schemas found in your project")
      end

      Mix.shell().info("\n📦 Found #{length(schemas)} schema(s):")
      Enum.each(schemas, &Mix.shell().info("   ✓ #{inspect(&1.module)}"))
      schemas
    end

    defp select_schemas!(schemas) do
      selected = SetupTask.prompt_for_schema_selection(schemas)

      if selected == [] do
        Mix.shell().error("\n❌ No schemas selected!")
        Mix.raise("Cannot install Ectomancer: no schemas selected")
      end

      selected
    end

    defp add_mcp_module(igniter, path, content) do
      case TemplateRenderer.compare(path, content) do
        :new ->
          Igniter.create_new_file(igniter, path, content)

        :same ->
          igniter

        :different ->
          if SetupTask.overwrite?(path),
            do: Igniter.create_new_file(igniter, path, content, on_exists: :overwrite),
            else: igniter
      end
    end

    defp patch_files(igniter, app_name, repo, server) do
      files = [
        config_exs: {repo && Project.config_path(), &Patches.add_config(&1, repo)},
        router_exs: {find_router_path(app_name), &Patches.add_route(&1, server)},
        application_ex: {Project.application_path(app_name), &Patches.add_child(&1, server)}
      ]

      {igniter, results} =
        Enum.reduce(files, {igniter, %{}}, fn {file, {path, patch}}, {igniter, results} ->
          {igniter, result} = patch_file(igniter, path, patch)
          {igniter, Map.put(results, file, result)}
        end)

      for {place, code} <- SetupTask.manual_steps(results, repo, server), reduce: igniter do
        igniter ->
          Igniter.add_warning(
            igniter,
            "Ectomancer does not work until you add this to #{place}:\n\n#{code}"
          )
      end
    end

    defp patch_file(igniter, nil, _patch), do: {igniter, nil}

    defp patch_file(igniter, path, patch) do
      igniter = Igniter.include_existing_file(igniter, path)

      with {:ok, source} <- Rewrite.source(igniter.rewrite, path),
           {:ok, updated} <- source |> Rewrite.Source.get(:content) |> patch.() do
        update = &Rewrite.Source.update(&1, :content, updated)
        {Igniter.update_file(igniter, path, update), :ok}
      else
        :not_modified -> {igniter, :not_modified}
        _ -> {igniter, :error}
      end
    end

    defp prompt_for_transport do
      Mix.shell().info("? Transport type?")
      Mix.shell().info("  1. Streamable HTTP (recommended)")
      Mix.shell().info("  2. Streamable HTTP and WebSocket (requires manual endpoint config)")

      case IO.gets("> ") do
        input when is_binary(input) -> if String.trim(input) == "2", do: :websocket
        _ -> nil
      end
    end

    defp print_websocket_setup_instructions(app_name, server) do
      Mix.shell().info("""

      📋 WebSocket requires additional manual setup:

        1. Add to your endpoint (lib/#{app_name}_web/endpoint.ex):

             socket "/mcp/ws", Ectomancer.Plug.WebSocket,
               server: #{server},
               websocket: [connect_info: [:x_headers, :uri, :peer_data]]

        2. Add to config/config.exs:

             config :ectomancer, :ws_server, #{server}

        WebSocket connections use the MCP server that is added to your supervision tree.
      """)
    end

    @doc false
    defdelegate print_config_update_results(results), to: SetupTask

    @doc false
    defdelegate detect_app_name, to: SetupTask

    @doc false
    defdelegate get_mcp_module_path(app_name), to: SetupTask

    @doc false
    defdelegate mcp_module_name(app_name), to: SetupTask

    @doc false
    defdelegate find_router_path(app_name), to: SetupTask
  end
else
  defmodule Ectomancer.Igniter do
    @moduledoc false
  end
end
