defmodule Ectomancer.Installer.SchemaDiscovery do
  @moduledoc """
  Discovers Ecto schemas in a Phoenix/Elixir project.

  Supports two discovery methods:
  1. Module introspection: Asks the compiled modules of the application, and of the
     applications in the same umbrella that it depends on
  2. File scanning: Scans lib/**/*.ex files for `use Ecto.Schema`

  Only schemas with a table count. Embedded schemas have no rows to list.

  ## Usage

      schemas = Ectomancer.Installer.SchemaDiscovery.discover()

      # Returns: [
      #   %{
      #     module: MyApp.Accounts.User,
      #     table: "users",
      #     context: "Accounts",
      #     associations: [:posts],
      #     writable_fields: [:email, :name]
      #   },
      #   ...
      # ]
  """

  alias Ectomancer.Installer.Project
  alias Ectomancer.Installer.Source

  @doc """
  Discovers all Ecto schemas in the current project.

  Tries module introspection first, then falls back to file scanning for any
  missed schemas.
  """
  @spec discover() ::
          list(%{
            module: module(),
            table: String.t() | nil,
            context: String.t() | nil,
            associations: [atom()],
            writable_fields: [atom()]
          })
  def discover do
    (module_introspection() ++ file_discovery())
    |> Enum.filter(& &1.table)
    |> Enum.uniq_by(& &1.module)
  end

  @doc """
  Discovers schemas using module introspection.

  Finds all schemas of the compiled application, however they are defined. Leaves out
  embedded schemas.
  """
  @spec module_introspection() :: list(map())
  def module_introspection do
    Project.app_name()
    |> Project.apps()
    |> Enum.flat_map(&app_modules/1)
    |> Enum.sort()
    |> schemas()
  end

  defp app_modules(app) do
    Application.load(app)
    Application.spec(app, :modules) || []
  end

  defp schemas(modules) do
    for module <- modules,
        ecto_schema_module?(module),
        info = analyze_module(module),
        is_binary(info.table),
        do: Map.merge(info, %{module: module, context: extract_context(module)})
  end

  @doc """
  Discovers schemas by scanning source files.

  Useful for finding schemas that haven't been compiled yet.
  """
  @spec file_discovery() :: list(map())
  def file_discovery do
    lib_path = Path.join([File.cwd!(), "lib"])

    if File.exists?(lib_path) do
      Path.wildcard(Path.join([lib_path, "**/*.ex"]))
      |> Enum.filter(&contains_ecto_schema?/1)
      |> Enum.flat_map(&extract_schemas_from_file/1)
    else
      []
    end
  end

  @doc """
  Analyzes a single schema module and extracts metadata.
  """
  @spec analyze_module(module()) :: %{
          table: String.t() | nil,
          associations: [atom()],
          writable_fields: [atom()]
        }
  def analyze_module(module) do
    table = module.__schema__(:source)
    associations = module.__schema__(:associations)
    writable_fields = Ectomancer.SchemaIntrospection.writable_fields(module)

    %{
      table: table,
      associations: associations,
      writable_fields: writable_fields
    }
  rescue
    _ -> %{table: nil, associations: [], writable_fields: []}
  end

  @doc false
  def ecto_schema_module?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :__schema__, 1)
  end

  @doc false
  def contains_ecto_schema?(file_path) do
    case File.read(file_path) do
      {:ok, content} ->
        String.contains?(content, "use Ecto.Schema") or
          String.contains?(content, "use Ecto.Schema,")

      _ ->
        false
    end
  end

  @doc false
  def extract_schemas_from_file(file_path) do
    with {:ok, content} <- File.read(file_path),
         {:ok, ast} <- Source.parse(content) do
      ast |> modules_in(nil) |> schemas()
    else
      _ -> []
    end
  end

  # All modules in the file, with the full names of nested ones
  defp modules_in(ast, parent) do
    ast
    |> Source.expressions()
    |> Enum.flat_map(fn
      {:defmodule, _, [name | _]} = definition ->
        case Source.alias_name(name) do
          nil ->
            []

          name ->
            module = Module.concat(Enum.reject([parent, name], &is_nil/1))
            [module | definition |> Source.do_block() |> nested_modules(module)]
        end

      _other ->
        []
    end)
  end

  defp nested_modules(nil, _parent), do: []
  defp nested_modules(body, parent), do: Enum.flat_map(body, &modules_in(&1, parent))

  @doc false
  def extract_context(full_module_name) when is_atom(full_module_name) do
    full_module_name
    |> Module.split()
    |> extract_context_from_parts()
  end

  @doc false
  def extract_context(full_module_name) when is_binary(full_module_name) do
    parts = String.split(full_module_name, ".")
    extract_context_from_parts(parts)
  end

  defp extract_context_from_parts(parts) do
    case parts do
      [_, context, _] -> context
      _ -> nil
    end
  end
end
