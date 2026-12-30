defmodule Ectomancer.Installer.ConfigUpdater do
  @moduledoc """
  Updates project configuration files for Ectomancer integration.

  Handles:
  - Adding dependency to mix.exs
  - Adding repo config to config/config.exs
  - Adding Plug route to router file
  - Adding the MCP server to the supervision tree in application.ex

  A file is only written when the result is valid Elixir. The functions return `:error`
  and leave the file alone when they cannot tell where the change belongs.
  """

  alias Ectomancer.Installer.Patches
  alias Ectomancer.Installer.Project

  @type result :: {:ok, String.t()} | :not_modified | :error

  @doc """
  Updates all necessary configuration files for Ectomancer.

  ## Arguments

    * `opts` - Keyword list with options:
      * `:mix_path` - Path to mix.exs (default: "mix.exs"). `nil` skips it
      * `:config_path` - Path to config/config.exs (default: "config/config.exs").
        `nil` skips it
      * `:router_path` - Path to router file (skipped without it)
      * `:application_path` - Path to application.ex (skipped without it)
      * `:repo` - Ecto repo for the config (default: the repo of the current project)
      * `:server` - MCP module for the route and the supervision tree (default: the
        one of the current project)

  ## Returns

    Map with status of each update:
    %{
      mix_exs: {:ok, "added dependency"} | :not_modified | :error,
      config_exs: {:ok, "added config"} | :not_modified | :error,
      router_exs: {:ok, "added route"} | :not_modified | :error,
      application_ex: {:ok, "added child"} | :not_modified | :error
    }

    Files that were skipped have `nil`.
  """
  @spec update_files(keyword()) :: map()
  def update_files(opts \\ []) do
    mix_path = Keyword.get(opts, :mix_path, "mix.exs")
    config_path = Keyword.get(opts, :config_path, "config/config.exs")
    router_path = Keyword.get(opts, :router_path, nil)
    application_path = Keyword.get(opts, :application_path, nil)

    %{
      mix_exs: if(mix_path, do: update_mix_exs(mix_path)),
      config_exs: if(config_path, do: update_config_exs(config_path, opts)),
      router_exs: if(router_path, do: update_router_exs(router_path, opts)),
      application_ex: if(application_path, do: update_application_ex(application_path, opts))
    }
  end

  @doc """
  Updates mix.exs to add Ectomancer dependency.
  """
  @spec update_mix_exs(String.t()) :: result()
  def update_mix_exs(path) do
    update(path, &Patches.add_dependency/1, "Added #{Patches.dependency_code()} to mix.exs")
  end

  @doc """
  Updates config/config.exs with Ectomancer repo configuration.

  Takes the option `:repo`, see `update_files/1`.
  """
  @spec update_config_exs(String.t(), keyword()) :: result()
  def update_config_exs(path, opts \\ []) do
    repo = module_name(opts[:repo]) || default_repo()
    update(path, &Patches.add_config(&1, repo), "Added Ectomancer config to config/config.exs")
  end

  @doc """
  Updates router file with Ectomancer Plug route.

  Takes the option `:server`, see `update_files/1`.
  """
  @spec update_router_exs(String.t(), keyword()) :: result()
  def update_router_exs(path, opts \\ []) do
    update(path, &Patches.add_route(&1, server(opts)), "Added MCP route to router")
  end

  @doc """
  Adds the MCP server to the `children` in application.ex.

  Takes the option `:server`, see `update_files/1`.
  """
  @spec update_application_ex(String.t(), keyword()) :: result()
  def update_application_ex(path, opts \\ []) do
    server = server(opts)
    update(path, &Patches.add_child(&1, server), "Added #{server} to the supervision tree")
  end

  defp update(path, patch, message) do
    with {:ok, content} <- File.read(path),
         {:ok, updated} <- patch.(content) do
      File.write!(path, updated)
      {:ok, message}
    else
      :not_modified -> :not_modified
      _ -> :error
    end
  end

  defp server(opts), do: module_name(opts[:server]) || Project.mcp_module(Project.app_name())

  defp default_repo do
    case Project.repos(Project.app_name()) do
      [repo | _] -> inspect(repo)
      [] -> "MyApp.Repo"
    end
  end

  defp module_name(nil), do: nil
  defp module_name(name) when is_binary(name), do: name
  defp module_name(module) when is_atom(module), do: inspect(module)
end
