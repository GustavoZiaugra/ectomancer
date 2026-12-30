defmodule Ectomancer.McpProtocolTest do
  @moduledoc """
  Sends MCP requests through `Ectomancer.Plug` and checks what a client gets back
  for resources, prompts and tool arguments.
  """
  use Ectomancer.DataCase

  alias Ectomancer.HTTPClient
  alias Ectomancer.ParamType

  @moduletag capture_log: true

  defmodule Product do
    use Ecto.Schema

    schema "protocol_products" do
      field(:name, :string)
      field(:price, :decimal)
      field(:ratio, :float)
      field(:secret_cost, :decimal)
      belongs_to(:owner, __MODULE__)
      belongs_to(:secret_supplier, __MODULE__)
    end
  end

  defmodule Server do
    use Ectomancer, name: "protocol", version: "1.0.0"

    @levels [1, 2.5]

    expose(Product,
      actions: [:list, :create, :update],
      authorize: :none,
      except: [:secret_cost, :secret_supplier, :secret_supplier_id]
    )

    expose(Product, as: :short_product, only: [:id, :name], preload: [:owner])

    tool :echo do
      description("Shows the arguments")
      param(:float, :float)
      param(:floats, {:array, :float})
      param(:decimal, :decimal)
      param(:decimals, {:array, :decimal})
      handle(fn params, _actor -> {:ok, inspect(params)} end)
    end

    resource :system_status do
      description("Current system health metrics")
      uri("metrics://status")
      mime_type("application/json")
      read(fn _params, _actor -> {:ok, ~s({"status":"healthy"})} end)
    end

    # Has the name of the generated list of schemas
    resource :schemas do
      description("Database schemas")
      uri("db://schemas")
      read(fn _params, _actor -> {:ok, "public"} end)
    end

    resource :documentation do
      description("Project documentation files")
      uri("docs://{path}")
      mime_type("text/markdown")
      read(fn %{"path" => path}, _actor -> {:ok, "# #{path}"} end)
    end

    prompt :arguments do
      description("Shows the arguments")
      argument(:days, :integer, description: "Days to look back")
      argument(:threshold, :float, default: -0.5)
      argument(:verbose, :boolean, default: false)
      argument(:ids, {:array, :integer})
      argument(:tags, :list)
      argument(:options, :map)
      messages(fn args -> [%{role: :user, content: %{type: :text, text: inspect(args)}}] end)
    end

    prompt :report do
      argument(:type, :string, required: true, enum: ~w(sales inventory))
      argument(:format, :string, enum: [:short, :long])
      argument(:level, :float, enum: @levels)
      argument(:regions, {:array, :string}, enum: ["north", "south"])
      messages(fn args -> [%{role: :user, content: %{type: :text, text: inspect(args)}}] end)
    end
  end

  @moduletag schemas: [Product]

  setup do
    Application.put_env(:ectomancer, :repo, TestRepo)
    on_exit(fn -> Application.delete_env(:ectomancer, :repo) end)

    start_supervised!({Server, transport: {:streamable_http, start: true}})
    %{client: HTTPClient.connect(Server)}
  end

  describe "resources" do
    test "resources/read returns the content of a custom resource", %{client: client} do
      assert HTTPClient.read_resource(client, "metrics://status")["result"]["contents"] == [
               %{
                 "uri" => "metrics://status",
                 "mimeType" => "application/json",
                 "text" => ~s({"status":"healthy"})
               }
             ]

      assert [%{"text" => "# readme", "mimeType" => "text/markdown"}] =
               HTTPClient.read_resource(client, "docs://readme")["result"]["contents"]
    end

    test "resources/read returns the metadata of an exposed schema", %{client: client} do
      schema = read_json(client, "ectomancer://schemas/product")

      assert schema["name"] == "product"
      assert "price" in Enum.map(schema["fields"], & &1["name"])
    end

    test "schema metadata leaves out hidden fields and associations", %{client: client} do
      schema = read_json(client, "ectomancer://schemas/product")

      assert Enum.map(schema["associations"], & &1["name"]) == ["owner"]
      refute inspect(schema) =~ "secret"

      short = read_json(client, "ectomancer://schemas/short_product")
      assert Enum.map(short["fields"], & &1["name"]) == ["id", "name"]
      assert Enum.map(short["associations"], & &1["name"]) == ["owner"]
    end

    test "a custom resource can be called schemas", %{client: client} do
      assert [%{"text" => "public"}] =
               HTTPClient.read_resource(client, "db://schemas")["result"]["contents"]
    end

    test "the list of schemas is registered", %{client: client} do
      resources = HTTPClient.request(client, "resources/list")["result"]["resources"]
      assert "ectomancer://schemas" in Enum.map(resources, & &1["uri"])

      assert %{"schemas" => schemas} = read_json(client, "ectomancer://schemas")

      assert Enum.map(schemas, & &1["uri"]) == [
               "ectomancer://schemas/product",
               "ectomancer://schemas/short_product"
             ]
    end
  end

  describe "prompts/list" do
    test "describes arguments of every type without internal keys", %{client: client} do
      assert %{"result" => %{"prompts" => prompts}} = HTTPClient.request(client, "prompts/list")
      assert Enum.map(prompts, & &1["name"]) == ["arguments", "report"]

      arguments = Enum.flat_map(prompts, & &1["arguments"])

      assert %{"name" => "days", "description" => "Days to look back", "required" => false} in arguments

      assert arguments |> Enum.flat_map(&Map.keys/1) |> Enum.uniq() |> Enum.sort() ==
               ["default", "description", "enum", "name", "required"]

      # The session is still there
      assert %{"result" => _} = HTTPClient.request(client, "prompts/list")
    end
  end

  describe "prompts/get" do
    test "casts the strings that MCP clients send", %{client: client} do
      assert prompt_text(client, "arguments", %{
               "days" => "30",
               "threshold" => "1",
               "verbose" => "true",
               "ids" => ~s([1, "2"]),
               "tags" => ~s(["a"]),
               "options" => ~s({"a": 1})
             }) ==
               inspect(%{
                 "days" => 30,
                 "threshold" => 1.0,
                 "verbose" => true,
                 "ids" => [1, 2],
                 "tags" => ["a"],
                 "options" => %{"a" => 1}
               })
    end

    test "accepts JSON values too", %{client: client} do
      arguments = %{"days" => 30, "threshold" => 0.1, "verbose" => true, "ids" => [1, 2]}
      assert prompt_text(client, "arguments", arguments) == inspect(arguments)

      assert prompt_text(client, "arguments", %{"threshold" => 1, "verbose" => true}) ==
               inspect(%{"threshold" => 1.0, "verbose" => true})
    end

    test "refuses values that do not match the type", %{client: client} do
      for {name, value} <- [
            {"days", "abc"},
            {"days", "1.5"},
            {"threshold", "0.1x"},
            {"verbose", "yes"},
            {"ids", "1,2"},
            {"ids", ~s(["x"])},
            {"options", "[]"}
          ] do
        assert %{"code" => -32_602, "data" => %{"message" => message}} =
                 get_prompt(client, "arguments", %{name => value})["error"]

        assert message =~ name
      end
    end

    test "applies defaults, also false", %{client: client} do
      assert prompt_text(client, "arguments", %{}) ==
               inspect(%{"threshold" => -0.5, "verbose" => false})
    end

    test "accepts only the values of an enum", %{client: client} do
      arguments = %{"type" => "sales", "format" => "short", "regions" => ["north"]}
      assert prompt_text(client, "report", arguments) == inspect(arguments)

      for {value, level} <- [{"1", 1.0}, {1, 1.0}, {"2.5", 2.5}] do
        assert prompt_text(client, "report", %{"type" => "sales", "level" => value}) ==
                 inspect(%{"type" => "sales", "level" => level})
      end

      for refused <- [
            %{"type" => "bogus"},
            %{"type" => "sales", "format" => "medium"},
            %{"type" => "sales", "level" => "2"},
            %{"type" => "sales", "regions" => ["north", "west"]}
          ] do
        assert get_prompt(client, "report", refused)["error"]["code"] == -32_602
      end
    end
  end

  describe "tool arguments" do
    test "float parameters accept whole numbers and handlers get floats", %{client: client} do
      assert call(client, "echo", %{"float" => 1}) == inspect(%{"float" => 1.0})
      assert call(client, "echo", %{"float" => 1.5}) == inspect(%{"float" => 1.5})
      assert call(client, "echo", %{"floats" => [1, 2.5]}) == inspect(%{"floats" => [1.0, 2.5]})

      for refused <- ["1", true] do
        response = HTTPClient.call_tool(client, "echo", %{"float" => refused})
        assert response["error"]["code"] == -32_602
        assert response["error"]["data"]["message"] =~ "float: expected a number"
      end
    end

    test "whole numbers beyond the range of a float are refused" do
      huge = Integer.pow(10, 400)
      assert {:error, "expected a number" <> _, _} = ParamType.number(huge)
      assert ParamType.cast(:float, huge) == huge
    end

    test "decimal parameters accept numbers and numeric strings", %{client: client} do
      assert call(client, "echo", %{"decimals" => [1, "2.50", 3.5]}) ==
               inspect(%{"decimals" => ["1", "2.50", "3.5"]})

      for {sent, received} <- [
            {10, "10"},
            {10.5, "10.5"},
            {"10.50", "10.50"},
            {"-1e3", "-1e3"},
            {"0.12345678901234567890123", "0.12345678901234567890123"}
          ] do
        assert call(client, "echo", %{"decimal" => sent}) == inspect(%{"decimal" => received})
      end

      for refused <- ["", "ten", "NaN", "Infinity", "1e999999999", "1.5x", true, [1]] do
        response = HTTPClient.call_tool(client, "echo", %{"decimal" => refused})
        assert response["error"]["code"] == -32_602
      end
    end

    test "exposed decimal and float fields accept whole numbers and decimal strings", %{
      client: client
    } do
      call(client, "create_product", %{"name" => "whole", "price" => 10, "ratio" => 2})
      call(client, "create_product", %{"name" => "part", "price" => 10.5, "ratio" => 2.5})
      call(client, "create_product", %{"name" => "text", "price" => "10.75"})

      assert names(client, %{"price_gt" => 10}) == ["part", "text"]
      assert names(client, %{"price_gt" => "10.5"}) == ["text"]
      assert names(client, %{"price" => 10}) == ["whole"]
      assert names(client, %{"ratio_lte" => 2}) == ["whole"]
      assert names(client, %{"ratio" => 2}) == ["whole"]

      %{"id" => id} = client |> list(%{"name" => "text"}) |> hd()
      call(client, "update_product", %{"id" => id, "price" => 20})
      assert names(client, %{"price_gte" => 20}) == ["text"]

      call(client, "update_product", %{"id" => id, "price" => nil})
      assert names(client, %{"price" => nil}) == ["text"]
    end
  end

  defp read_json(client, uri) do
    assert %{"result" => %{"contents" => [%{"uri" => ^uri, "text" => text}]}} =
             HTTPClient.read_resource(client, uri)

    Jason.decode!(text)
  end

  defp get_prompt(client, name, arguments) do
    HTTPClient.request(client, "prompts/get", %{"name" => name, "arguments" => arguments})
  end

  defp prompt_text(client, name, arguments) do
    assert %{"result" => %{"messages" => [%{"content" => %{"text" => text}}]}} =
             get_prompt(client, name, arguments)

    text
  end

  defp call(client, name, arguments) do
    assert %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} =
             HTTPClient.call_tool(client, name, arguments)

    case Jason.decode(text) do
      {:ok, value} -> value
      {:error, _} -> text
    end
  end

  defp list(client, filters), do: call(client, "list_products", filters)

  defp names(client, filters),
    do: client |> list(filters) |> Enum.map(& &1["name"]) |> Enum.sort()
end
