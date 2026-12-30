defmodule Ectomancer.Installer.Project do
  @moduledoc false

  # What the installers have to know about the project in the current directory.

  alias Ectomancer.Installer.Source

  @default_module "MyApp"

  @doc "The name of the application, or `nil`."
  @spec app_name() :: String.t() | nil
  def app_name do
    if current_project?() do
      case Mix.Project.config()[:app] do
        nil -> nil
        app -> Atom.to_string(app)
      end
    else
      app_name_from_file()
    end
  end

  defp current_project? do
    is_binary(Mix.Project.project_file()) and
      Path.expand(Mix.Project.project_file()) == Path.expand("mix.exs")
  end

  defp app_name_from_file do
    with {:ok, content} <- File.read("mix.exs"),
         [_, app_name] <- Regex.run(~r/app:\s*:(\w+)/, content) do
      app_name
    else
      _ -> nil
    end
  end

  @doc """
  The module that the modules of the project are in.

  It is not always the camelized application name: `mix phx.new shop --module MyShop`
  stores the difference as `config :shop, namespace: MyShop`.
  """
  @spec base_module(String.t() | nil) :: String.t()
  def base_module(nil), do: @default_module

  def base_module(app_name) do
    app = String.to_atom(app_name)

    case Application.get_env(app, :namespace) do
      nil -> from_application_module(app) || Macro.camelize(app_name)
      namespace -> inspect(namespace)
    end
  end

  defp from_application_module(app) do
    Application.load(app)

    with {module, _args} <- Application.spec(app, :mod),
         [_ | _] = parts <- module |> inspect() |> String.split("."),
         {[_ | _] = base, ["Application"]} <- Enum.split(parts, -1) do
      Enum.join(base, ".")
    else
      _ -> nil
    end
  end

  @doc """
  The path of the MCP module.

  Igniter moves new modules to where their names say, which is another directory when
  the project has a custom base module.
  """
  @spec mcp_path(String.t() | nil) :: String.t()
  def mcp_path(app_name) do
    path = "lib/#{app_name || "my_app"}/mcp.ex"
    moved = "lib/#{app_name |> base_module() |> Macro.underscore()}/mcp.ex"

    if File.exists?(moved) and not File.exists?(path), do: moved, else: path
  end

  @doc """
  The module of the MCP server: the one in `mcp_path/1` when it exists.
  """
  @spec mcp_module(String.t() | nil) :: String.t()
  def mcp_module(app_name) do
    case existing_server(app_name) do
      {:ok, module} -> module
      _ -> base_module(app_name) <> ".MCP"
    end
  end

  @doc """
  Reads the module name of the MCP server in `mcp_path/1`.

  Returns `:other` when the file is something else, and `:none` without a file.
  """
  @spec existing_server(String.t() | nil) :: {:ok, String.t()} | :other | :none
  def existing_server(app_name) do
    case File.read(mcp_path(app_name)) do
      {:ok, content} -> server_in(content)
      _ -> :none
    end
  end

  defp server_in(content) do
    with {:ok, ast} <- Source.parse(content),
         [{:defmodule, _, [name | _]} | _] <- Source.find_all(ast, &server?/1),
         name when is_binary(name) <- Source.alias_name(name) do
      {:ok, name}
    else
      _ -> :other
    end
  end

  defp server?({:defmodule, _, _} = module) do
    Enum.any?(Source.do_block(module) || [], fn
      {:use, _, [used | _]} -> Source.alias_name(used) == "Ectomancer"
      _ -> false
    end)
  end

  defp server?(_node), do: false

  @doc "The path of config.exs, which is outside of the application in an umbrella."
  @spec config_path() :: String.t()
  def config_path do
    if current_project?(),
      do: Mix.Project.config()[:config_path] || "config/config.exs",
      else: "config/config.exs"
  end

  @doc """
  Finds the Phoenix router, also in the web application of an umbrella.
  """
  @spec router_path(String.t() | nil) :: String.t() | nil
  def router_path(nil), do: nil

  def router_path(app_name) do
    sibling =
      if umbrella_child?(), do: ["../#{app_name}_web/lib/#{app_name}_web/router.ex"], else: []

    Enum.find(
      ["lib/#{app_name}_web/router.ex", "lib/#{app_name}/router.ex" | sibling],
      &File.exists?/1
    )
  end

  @doc "Finds the file with the supervision tree."
  @spec application_path(String.t() | nil) :: String.t() | nil
  def application_path(nil), do: nil

  def application_path(app_name) do
    Enum.find(["lib/#{app_name}/application.ex", "lib/#{app_name}.ex"], fn path ->
      case File.read(path) do
        {:ok, content} -> content =~ ~r/^\s*use Application\b/m
        _ -> false
      end
    end)
  end

  # Mix only knows the umbrella when the task starts in its root
  @spec umbrella_child?() :: boolean()
  def umbrella_child? do
    case File.read("../../mix.exs") do
      {:ok, content} -> content =~ ~r/^\s*apps_path:/m
      _ -> false
    end
  end

  @doc """
  The application and those of the same umbrella that it depends on.
  """
  @spec apps(String.t() | nil) :: [atom()]
  def apps(nil), do: []

  def apps(app_name) do
    [String.to_atom(app_name) | if(current_project?(), do: umbrella_deps(), else: [])]
  end

  defp umbrella_deps do
    for dep <- Mix.Project.config()[:deps] || [],
        options = dep |> Tuple.to_list() |> List.last(),
        is_list(options) and options[:in_umbrella] == true,
        do: elem(dep, 0)
  end

  @doc """
  The Ecto repos of the project, or only the one that Ectomancer has already.
  """
  @spec repos(String.t() | nil) :: [module()]
  def repos(app_name) do
    configured = Application.get_env(:ectomancer, :repo)

    if current_project?() and is_atom(configured) and Code.ensure_loaded?(configured) do
      [configured]
    else
      app_name
      |> apps()
      |> Enum.flat_map(&(Application.get_env(&1, :ecto_repos) || []))
      |> Enum.uniq()
    end
  end
end
