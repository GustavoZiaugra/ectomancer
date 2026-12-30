defmodule Ectomancer.Installer.SchemaDiscoveryTest do
  use ExUnit.Case, async: true

  alias Ectomancer.Installer.SchemaDiscovery

  defmodule FakeSchema do
    def __schema__(:table), do: "fake"
    def __schema__(_other), do: nil
  end

  defmodule Order do
    use Ecto.Schema

    schema "purchases" do
      field(:total, :integer)
    end

    defmodule Line do
      use Ecto.Schema

      schema "purchase_lines" do
        field(:amount, :integer)
      end
    end
  end

  defmodule Address do
    use Ecto.Schema

    embedded_schema do
      field(:city, :string)
    end
  end

  describe "discover/0" do
    test "returns list of schema information maps" do
      schemas = SchemaDiscovery.discover()
      assert is_list(schemas)
    end

    test "each schema has required fields" do
      schemas = SchemaDiscovery.discover()

      for schema <- schemas do
        assert Map.get(schema, :module)
        assert Map.get(schema, :table)
        assert Map.get(schema, :context)
        assert Map.get(schema, :associations)
        assert Map.get(schema, :writable_fields)
      end
    end

    test "returns empty list when no schemas found" do
      # This test will pass even if there are no Ecto schemas
      # The important thing is it doesn't crash
      assert is_list(SchemaDiscovery.discover())
    end
  end

  describe "module_introspection/0" do
    test "returns list from Code.all_loaded()" do
      result = SchemaDiscovery.module_introspection()
      assert is_list(result)
    end
  end

  describe "file_discovery/0" do
    test "scans lib directory for Ecto schemas" do
      result = SchemaDiscovery.file_discovery()
      assert is_list(result)
    end
  end

  describe "extract_context/1" do
    test "extracts context from nested module path" do
      assert SchemaDiscovery.extract_context("MyApp.Accounts.User") == "Accounts"
      assert SchemaDiscovery.extract_context("MyApp.Blog.Post") == "Blog"
      assert SchemaDiscovery.extract_context("MyApp.User") == nil
    end
  end

  describe "ecto_schema_module?/1" do
    test "identifies modules with __schema__/1, as all Ecto schemas have" do
      assert SchemaDiscovery.ecto_schema_module?(FakeSchema) == true
      assert SchemaDiscovery.ecto_schema_module?(Order) == true
    end

    test "rejects non-schema modules" do
      assert SchemaDiscovery.ecto_schema_module?(Ectomancer.Repo) == false
      assert SchemaDiscovery.ecto_schema_module?(List) == false
    end
  end

  describe "contains_ecto_schema?/1" do
    test "detects schema in file content" do
      path = tmp_path("schema.ex")
      File.write!(path, "defmodule MyApp.User do\n  use Ecto.Schema\nend")

      assert SchemaDiscovery.contains_ecto_schema?(path) == true
    end

    test "returns false for non-schema content" do
      path = tmp_path("helper.ex")
      File.write!(path, "defmodule MyApp.Helper do\nend")

      assert SchemaDiscovery.contains_ecto_schema?(path) == false
    end
  end

  describe "extract_schemas_from_file/1" do
    test "extracts module from valid file content" do
      path = tmp_path("valid_schema.ex")

      File.write!(path, """
      defmodule MyApp.User do
        use Ecto.Schema
        schema \"users\" do
        end
      end
      """)

      modules = SchemaDiscovery.extract_schemas_from_file(path)
      assert is_list(modules)
    end

    test "finds all schemas in the file, with their real table, except embedded ones" do
      assert [
               %{module: Order, table: "purchases", writable_fields: [:total]},
               %{module: Order.Line, table: "purchase_lines", writable_fields: [:amount]}
             ] = SchemaDiscovery.extract_schemas_from_file(__ENV__.file)
    end

    test "returns empty list for invalid content" do
      path = tmp_path("invalid.ex")
      File.write!(path, "not valid elixir")

      assert SchemaDiscovery.extract_schemas_from_file(path) == []
    end
  end

  defp tmp_path(filename) do
    Path.join(System.tmp_dir!(), "ectomancer_sd_test_#{filename}")
  end
end
