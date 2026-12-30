defmodule Ectomancer.PostgresDataTest do
  @moduledoc """
  Postgres-only: column types, casts and LIKE patterns that SQLite is lenient about.
  See `Ectomancer.PostgresScopeTest` for how to run it.
  """

  use ExUnit.Case, async: false

  @moduletag :postgres

  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox
  alias Ectomancer.PostgresRepo

  defmodule Doc do
    use Ecto.Schema

    @primary_key {:code, :string, autogenerate: false}
    schema "pg_data_docs" do
      field(:title, :string)
      field(:nums, {:array, :integer})
      field(:blob, :binary)
      field(:price, :decimal)
      field(:prices, {:array, :decimal})
      field(:ratio, :float)
      field(:deleted_at, :utc_datetime_usec)

      embeds_one :address, Address, on_replace: :update do
        field(:street, :string)
      end

      has_many(:notes, Ectomancer.PostgresDataTest.Note, foreign_key: :doc_code)
    end
  end

  defmodule Note do
    use Ecto.Schema

    schema "pg_data_notes" do
      field(:body, :string)
      field(:doc_code, :string)
    end
  end

  defmodule MCP do
    use Ectomancer, name: "pg-data-mcp", version: "1.0.0"

    expose(Doc,
      actions: [:list, :create, :upsert, :destroy, :batch_create],
      authorize: :none,
      conflict_target: :title,
      associations: true,
      soft_delete: true
    )

    expose(Note, actions: [:list, :batch_destroy], authorize: :none)
  end

  setup do
    :ok = Sandbox.checkout(PostgresRepo)

    SQL.query!(PostgresRepo, """
    CREATE TABLE pg_data_docs (
      code TEXT PRIMARY KEY, title VARCHAR(255), nums INTEGER[], blob BYTEA,
      price NUMERIC, prices NUMERIC[], ratio DOUBLE PRECISION,
      deleted_at TIMESTAMP, address JSONB
    )
    """)

    SQL.query!(PostgresRepo, """
    CREATE TABLE pg_data_notes (
      id BIGSERIAL PRIMARY KEY, body TEXT, doc_code TEXT REFERENCES pg_data_docs (code)
    )
    """)

    Application.put_env(:ectomancer, :repo, PostgresRepo)
    on_exit(fn -> Application.delete_env(:ectomancer, :repo) end)
    :ok
  end

  defp call(tool, params) do
    tool = Module.concat([MCP, Tool, Macro.camelize(tool)])
    {:ok, params} = tool.mcp_schema(params)

    assert {:reply, %{content: [%{"text" => text}]}, _} =
             tool.execute(params, %{assigns: %{ectomancer_actor: nil}})

    Jason.decode!(text)
  end

  test "whole numbers and numeric strings fit decimal and float columns" do
    assert %{"price" => "10.50", "prices" => ["1", "2.25"], "ratio" => 2.0} =
             call("create_doc", %{
               "code" => "d",
               "price" => "10.50",
               "prices" => [1, "2.25"],
               "ratio" => 2
             })

    for filter <- [
          %{"price_gt" => 10},
          %{"price_lte" => "10.5"},
          %{"price_in" => [3, "10.5"]},
          %{"prices" => [1, 2.25]},
          %{"ratio_in" => [2, "3.5"]},
          %{"ratio_gte" => 2}
        ] do
      assert [%{"code" => "d"}] = call("list_docs", filter)
    end
  end

  test "contains and icontains find special characters" do
    for {title, index} <-
          Enum.with_index(["Bob_x 100%", ~S(C:\dir), "wow!", "Bobax 1000", "Éric"]) do
      PostgresRepo.insert!(%Doc{code: "#{index}", title: title})
    end

    for {operator, text, title} <- [
          {"contains", "b_x", "Bob_x 100%"},
          {"contains", "100%", "Bob_x 100%"},
          {"contains", ~S(\d), ~S(C:\dir)},
          {"contains", "w!", "wow!"},
          {"icontains", "B_X", "Bob_x 100%"},
          {"icontains", ~S(\D), ~S(C:\dir)},
          {"icontains", "éRIC", "Éric"}
        ] do
      assert [%{"title" => ^title}] = call("list_docs", %{"title_#{operator}" => text})
    end
  end

  test "keys, lists, embeds, nested records and binaries are written and read" do
    assert %{"code" => "a", "nums" => [1, 2], "address" => %{"street" => "Main"}} =
             call("create_doc", %{
               "code" => "a",
               "title" => "A",
               "nums" => [1, 2],
               "address" => %{"street" => "Main"},
               "notes" => [%{"body" => "n1"}, %{"body" => "n2"}, %{"body" => "n3"}]
             })

    assert %{"record" => %{"code" => "a", "nums" => [3]}, "status" => "updated"} =
             call("upsert_doc", %{"title" => "A", "nums" => ["3"]})

    assert [%{"id" => first, "doc_code" => "a"}, %{"id" => second}, %{"id" => third}] =
             call("list_notes", %{"order_by" => "id"})

    assert [%{"id" => ^first}, %{"id" => ^third}] =
             call("list_notes", %{"id_in" => [first, to_string(third)], "order_by" => "id"})

    assert %{"succeeded" => [_, _], "failed" => []} =
             call("batch_destroy_notes", %{"ids" => [first, to_string(second)]})

    PostgresRepo.insert!(%Doc{code: "b", blob: <<255, 1>>})
    assert [%{"blob" => "/wE="}] = call("list_docs", %{"code" => "b"})

    assert %{"deleted_at" => <<_::binary-size(19), ".", _::binary>>} =
             call("destroy_doc", %{"code" => "b"})

    # Without a savepoint, the error would abort the rest of the batch.
    records = [%{"code" => "a"}, %{"code" => "c", "address" => %{"street" => "Elm"}}]

    assert %{"succeeded" => [%{"record" => %{"code" => "c"}}], "failed" => [_]} =
             call("batch_create_docs", %{"records" => records})
  end
end
