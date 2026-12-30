defmodule Ectomancer.Installer.TemplateRenderer do
  @moduledoc """
  Renders the code that the Ectomancer installers add to a project.

  Generates:
  - MCP module with exposed schemas
  - Config entry snippets
  - Router route snippets
  """

  alias Ectomancer.Installer.Patches
  alias Ectomancer.Installer.Source

  @doc """
  Generates MCP module with exposed schemas.

  An existing file with other code is kept, unless `overwrite: true` is given.

  ## Arguments

    * `opts` - Keyword list with options:
      * `:schemas` - List of schema info maps
      * `:mcp_name` - MCP server name (default: "my-app-mcp")
      * `:mcp_version` - MCP server version (default: "1.0.0")
      * `:namespace` - Tool namespace (default: nil)
      * `:include_oban` - Whether to include Oban bridge
      * `:output_path` - Where to save the file
      * `:module_name` - Module name for the generated MCP module (default: "MyApp.MCP")
      * `:overwrite` - Whether to replace a file that has other code (default: false)

  ## Returns

    * `{:ok, message}` when the file was written
    * `:not_modified` when the file has the same code already
    * `:error` when the file has other code, for example your changes
  """
  @spec generate_mcp_module(keyword()) :: {:ok, String.t()} | :not_modified | :error
  def generate_mcp_module(opts \\ []) do
    schemas = Keyword.get(opts, :schemas, [])
    mcp_name = Keyword.get(opts, :mcp_name, "my-app-mcp")
    mcp_version = Keyword.get(opts, :mcp_version, "1.0.0")
    namespace = Keyword.get(opts, :namespace, nil)
    include_oban = Keyword.get(opts, :include_oban, false)
    output_path = Keyword.get(opts, :output_path, "lib/my_app/mcp.ex")
    module_name = Keyword.get(opts, :module_name, "MyApp.MCP")

    generated_content =
      generate_mcp_module_content(schemas, mcp_name, mcp_version, namespace, include_oban,
        module_name: module_name
      )

    case compare(output_path, generated_content) do
      :same ->
        :not_modified

      status ->
        if status == :new or Keyword.get(opts, :overwrite, false) do
          File.mkdir_p!(Path.dirname(output_path))
          File.write!(output_path, generated_content)
          {:ok, "Generated MCP module at #{output_path}"}
        else
          :error
        end
    end
  end

  @doc false
  # `mix format` and comments do not make a difference
  @spec compare(String.t(), String.t()) :: :new | :same | :different
  def compare(path, generated_content) do
    case File.read(path) do
      {:ok, content} ->
        if Source.same_code?(content, generated_content), do: :same, else: :different

      _ ->
        :new
    end
  end

  @doc """
  Generates config entry for Ectomancer.
  """
  @spec generate_config_entry(keyword()) :: String.t()
  def generate_config_entry(opts \\ []) do
    repo = Keyword.get(opts, :repo, "MyApp.Repo")

    """

    # Ectomancer MCP Server Configuration
    #{Patches.config_code(repo)}

    """
  end

  @doc """
  Generates router route for Ectomancer.

  Takes the MCP module as the option `:server` (default: "MyApp.MCP").
  """
  @spec generate_router_entry(keyword()) :: String.t()
  def generate_router_entry(opts \\ []) do
    """

    # Ectomancer MCP
    #{Patches.route_code(Keyword.get(opts, :server, "MyApp.MCP"))}

    """
  end

  @doc """
  Generates complete MCP module content with default namespace and no oban.
  """
  @spec generate_mcp_module_content(list(map()), String.t(), String.t()) :: String.t()
  def generate_mcp_module_content(schemas, mcp_name, mcp_version) do
    generate_mcp_module_content(schemas, mcp_name, mcp_version, nil, false)
  end

  @doc """
  Generates complete MCP module content.
  """
  @spec generate_mcp_module_content(
          list(map()),
          String.t(),
          String.t(),
          String.t() | nil,
          boolean(),
          keyword()
        ) :: String.t()
  def generate_mcp_module_content(
        schemas,
        mcp_name,
        mcp_version,
        namespace,
        include_oban,
        opts \\ []
      ) do
    module_name = Keyword.get(opts, :module_name, "MyApp.MCP")
    namespace = normalize_namespace(namespace)

    expose_lines =
      Enum.map_join(schemas, "\n\n", fn schema ->
        generate_expose_line(schema, schema_namespace(schema, schemas, namespace))
      end)

    oban_lines = if include_oban, do: "\n\n" <> generate_oban_lines(namespace), else: ""

    """
    defmodule #{module_name} do
      use Ectomancer,
        name: "#{mcp_name}",
        version: "#{mcp_version}"

      # SECURITY: generated list/get tools are PUBLIC unless you add
      # authorization and/or a row-level scope. Recommended:
      #
      #   authorize: fn actor, _action -> actor != nil end
      #   scope: fn query, actor ->
      #     import Ecto.Query
      #     from(r in query, where: r.tenant_id == ^actor.tenant_id)
      #   end
      #
      # See the Ectomancer README ("Authorization") for details.

    #{expose_lines}#{oban_lines}
    end
    """
  end

  defp generate_expose_line(schema, namespace) do
    actions = determine_actions(schema)
    namespace_opt = if namespace, do: ",\n    namespace: #{atom(namespace)}", else: ""

    "  expose #{inspect(schema.module)},\n    actions: #{actions}#{namespace_opt}"
  end

  defp determine_actions(_schema), do: "[:list, :get]"

  # Tools are named after the last part of the module, so `Accounts.User` and
  # `Admin.User` need something to tell them apart
  defp schema_namespace(schema, schemas, namespace) do
    if Enum.count(schemas, &(tool_name(&1) == tool_name(schema))) > 1 do
      parents = schema.module |> Module.split() |> Enum.drop(1) |> Enum.drop(-1)
      parts = Enum.reject([namespace | parents], &is_nil/1)
      normalize_namespace(Enum.join(parts, "_"))
    else
      namespace
    end
  end

  defp tool_name(schema), do: schema.module |> Module.split() |> List.last()

  defp generate_oban_lines(namespace) do
    namespace_opt = if namespace, do: "namespace: #{atom(namespace)},\n    ", else: ""

    """
      # Nobody can retry or cancel jobs until you replace these rules, for example with
      # `fn actor, _action -> actor != nil and actor.role == :admin end`. The other
      # tools show queues, and running jobs with their arguments. They are PUBLIC unless
      # you add a rule for them: `all: fn actor, _action -> ... end`.
      expose_oban_jobs(
        #{namespace_opt}authorize: [
          retry_job: fn _actor, _action -> false end,
          cancel_job: fn _actor, _action -> false end
        ]
      )\
    """
  end

  # The namespace is free text, and has to be a prefix for tool names
  defp normalize_namespace(namespace) when is_binary(namespace) do
    normalized =
      namespace
      |> Macro.underscore()
      |> String.replace(~r/[^a-z0-9_]+/, "_")
      |> String.replace(~r/_+/, "_")
      |> String.trim("_")

    if normalized == "", do: nil, else: normalized
  end

  defp normalize_namespace(_none), do: nil

  defp atom(name), do: name |> String.to_atom() |> inspect()
end
