defmodule Ectomancer.DataLayerTest do
  @moduledoc """
  What the generated tools write and return for the kinds of schemas that the
  documentation supports. Calls go through Anubis' own `tools/call` dispatch.
  """
  use Ectomancer.DataCase

  alias Anubis.Server.Frame
  alias Anubis.Server.Handlers.Tools
  alias Ecto.Adapters.SQL
  alias Ectomancer.TestRepo

  @moduletag capture_log: true

  # `status` and `record` are also keys of an upsert result.
  defmodule Product do
    use Ecto.Schema

    schema "dl_products" do
      field(:sku, :string)
      field(:name, :string)
      field(:status, :string)
      field(:record, :string)
      field(:secret, :string)
      field(:cost, :integer)
    end
  end

  defmodule TrashUtc do
    use Ecto.Schema

    schema "dl_trash_utc" do
      field(:name, :string)
      field(:deleted_at, :utc_datetime)
    end
  end

  defmodule TrashUtcUsec do
    use Ecto.Schema

    schema "dl_trash_utc_usec" do
      field(:name, :string)
      field(:deleted_at, :utc_datetime_usec)
    end
  end

  defmodule TrashNaive do
    use Ecto.Schema

    schema "dl_trash_naive" do
      field(:name, :string)
      field(:deleted_at, :naive_datetime)
    end
  end

  defmodule TrashNaiveUsec do
    use Ecto.Schema

    schema "dl_trash_naive_usec" do
      field(:name, :string)
      field(:archived_at, :naive_datetime_usec)
    end
  end

  defmodule Person do
    use Ecto.Schema

    schema "dl_people" do
      field(:name, :string)
      field(:secret, :string)
      has_many(:posts, Ectomancer.DataLayerTest.Post, foreign_key: :author_id)
      has_many(:reviewed, Ectomancer.DataLayerTest.Post, foreign_key: :reviewer_id)
      has_many(:comments, through: [:posts, :comments])
      has_one(:profile, Ectomancer.DataLayerTest.Profile)
      many_to_many(:groups, Ectomancer.DataLayerTest.Category, join_through: "dl_none")
      belongs_to(:boss, __MODULE__)
    end
  end

  defmodule Post do
    use Ecto.Schema

    schema "dl_posts" do
      field(:title, :string)
      field(:published_on, :date)
      field(:approved, :boolean, default: false)
      field(:secret, :string)
      field(:salary, :integer)
      belongs_to(:author, Person)
      belongs_to(:reviewer, Person)
      has_many(:comments, Ectomancer.DataLayerTest.Comment)
      timestamps()
    end

    # Does not cast `approved`, and casts more than a client may choose.
    def changeset(post, attrs) do
      post
      |> Ecto.Changeset.cast(attrs, [:id, :title, :published_on, :secret, :salary])
      |> Ecto.Changeset.cast(attrs, [:author_id, :inserted_at])
      |> Ecto.Changeset.validate_required([:title])
    end
  end

  defmodule Comment do
    use Ecto.Schema

    schema "dl_comments" do
      field(:body, :string)
      belongs_to(:post, Post)
    end
  end

  defmodule Profile do
    use Ecto.Schema

    schema "dl_profiles" do
      field(:bio, :string)
      field(:secret, :string)
      belongs_to(:person, Person)
    end
  end

  defmodule Category do
    use Ecto.Schema

    schema "dl_categories" do
      field(:name, :string)
      belongs_to(:parent, __MODULE__)
      has_many(:children, __MODULE__, foreign_key: :parent_id)
    end
  end

  defmodule Basket do
    use Ecto.Schema

    schema "dl_baskets" do
      field(:amount, :float)
      field(:nums, {:array, :integer})
      field(:tags, {:array, :string})
    end
  end

  defmodule Country do
    use Ecto.Schema

    @primary_key {:code, :string, autogenerate: false}
    schema "dl_countries" do
      field(:name, :string)
      field(:email, :string)
    end
  end

  # Like `Country`, with a changeset that casts the key.
  defmodule Currency do
    use Ecto.Schema

    @primary_key {:code, :string, autogenerate: false}
    schema "dl_currencies" do
      field(:name, :string)
      field(:email, :string)
    end

    def changeset(currency, attrs) do
      currency
      |> Ecto.Changeset.cast(attrs, [:code, :name, :email])
      |> Ecto.Changeset.validate_required([:code])
    end
  end

  defmodule Member do
    use Ecto.Schema

    @primary_key false
    schema "dl_members" do
      field(:org_id, :integer, primary_key: true)
      field(:user_id, :integer, primary_key: true)
      field(:role, :string)
    end
  end

  # The key comes from the database.
  defmodule Token do
    use Ecto.Schema

    @primary_key {:id, :binary_id, read_after_writes: true}
    schema "dl_tokens" do
      field(:name, :string)
    end
  end

  defmodule Address do
    use Ecto.Schema

    embedded_schema do
      field(:street, :string)
      field(:secret, :string)
      field(:salary, :integer)
    end

    def changeset(address, attrs) do
      address
      |> Ecto.Changeset.cast(attrs, [:street, :secret, :salary])
      |> Ecto.Changeset.validate_length(:street, min: 3)
    end
  end

  # `size` has no changeset/2 either.
  defmodule PlainDoc do
    use Ecto.Schema

    schema "dl_plain_docs" do
      field(:title, :string)

      embeds_one :size, Size, on_replace: :update do
        field(:width, :integer)
        field(:secret, :string)
        embeds_many(:marks, Address)
      end

      embeds_many(:addresses, Address, on_replace: :delete)
      embeds_one(:origin, Address)
    end
  end

  defmodule Doc do
    use Ecto.Schema

    schema "dl_docs" do
      field(:title, :string)
      field(:blob, :binary)
      embeds_one(:address, Address, on_replace: :update)
      embeds_many(:addresses, Address, on_replace: :delete)
    end

    def changeset(doc, attrs) do
      doc
      |> Ecto.Changeset.cast(attrs, [:title])
      |> Ecto.Changeset.cast_embed(:address)
      |> Ecto.Changeset.cast_embed(:addresses)
    end
  end

  defmodule Val do
    use Ecto.Schema

    schema "dl_vals" do
      field(:email, :string)
      field(:status, Ecto.Enum, values: [:draft, :live])
      field(:tags, {:array, :string})
      field(:amount, :integer)
    end

    def changeset(val, attrs) do
      val
      |> Ecto.Changeset.cast(attrs, [:email, :status, :tags, :amount])
      |> Ecto.Changeset.validate_number(:amount, less_than: 10)
      |> Ecto.Changeset.unsafe_validate_unique([:email], TestRepo)
    end
  end

  # `price` and `prices` have a type of their own, `scores` a typed map.
  defmodule Sheet do
    use Ecto.Schema

    schema "dl_sheets" do
      field(:price, :decimal)
      field(:prices, {:array, :decimal})
      field(:scores, {:map, :integer})
    end
  end

  # The changeset does not know about soft delete.
  defmodule Note do
    use Ecto.Schema

    schema "dl_notes" do
      field(:title, :string)
      field(:body, :string)
      field(:deleted_at, :utc_datetime)
    end

    def changeset(note, attrs) do
      note
      |> Ecto.Changeset.cast(attrs, [:title, :body])
      |> Ecto.Changeset.validate_length(:body, max: 5)
    end
  end

  @moduletag schemas: [
               Product,
               Sheet,
               Note,
               TrashUtc,
               TrashUtcUsec,
               TrashNaive,
               TrashNaiveUsec,
               Person,
               Post,
               Comment,
               Profile,
               Category,
               Basket,
               Country,
               Currency,
               Token,
               PlainDoc,
               Doc,
               Val
             ]

  defmodule UpsertMCP do
    use Ectomancer, name: "upsert", version: "1.0.0"

    expose(Product, actions: [:upsert], authorize: :none, conflict_target: :sku)

    expose(Product,
      as: :guarded,
      actions: [:upsert],
      authorize: :none,
      conflict_target: :sku,
      except: [:secret, :status],
      field_authorize: fn _actor, field -> field != :cost end
    )

    expose(Note,
      actions: [:upsert, :list, :destroy, :restore],
      authorize: :none,
      conflict_target: :title,
      soft_delete: true
    )
  end

  defmodule SheetMCP do
    use Ectomancer, name: "sheets", version: "1.0.0"
    expose(Sheet, actions: [:list, :create, :update], authorize: :none)
  end

  defmodule TrashMCP do
    use Ectomancer, name: "trash", version: "1.0.0"
    expose(TrashUtc, actions: [:destroy, :batch_destroy], soft_delete: true, authorize: :none)
    expose(TrashUtcUsec, actions: [:destroy, :batch_destroy], soft_delete: true, authorize: :none)
    expose(TrashNaive, actions: [:destroy, :batch_destroy], soft_delete: true, authorize: :none)

    expose(TrashNaiveUsec,
      actions: [:destroy, :batch_destroy],
      soft_delete: true,
      authorize: :none
    )
  end

  defmodule ListMCP do
    use Ectomancer, name: "lists", version: "1.0.0"
    expose(Basket, actions: [:list, :create, :batch_destroy], authorize: :none)
    expose(Country, actions: [:batch_destroy], authorize: :none)
  end

  defmodule KeyMCP do
    use Ectomancer, name: "keys", version: "1.0.0"

    expose(Country,
      actions: [:list, :create, :upsert, :batch_create],
      authorize: :none,
      conflict_target: :email
    )

    expose(Currency,
      actions: [:list, :create, :upsert, :batch_create],
      authorize: :none,
      conflict_target: :email
    )

    expose(Currency, as: :hidden_key, actions: [:create], authorize: :none, only: [:name])
    expose(Member, actions: [:create, :batch_create], authorize: :none)
    expose(Token, actions: [:create], authorize: :none)
    expose(Doc, actions: [:create, :upsert], authorize: :none, conflict_target: :title)
    expose(Basket, actions: [:create], authorize: :none)
  end

  defmodule EmbedMCP do
    use Ectomancer, name: "embeds", version: "1.0.0"

    expose(PlainDoc, actions: [:create, :update, :batch_create], authorize: :none)

    expose(Doc,
      actions: [:list, :get, :create, :update, :upsert],
      authorize: :none,
      conflict_target: :title
    )

    expose(Doc,
      as: :guarded,
      actions: [:create, :update, :upsert],
      authorize: :none,
      conflict_target: :title,
      except: [:secret],
      field_authorize: fn _actor, field -> field != :salary end
    )

    expose(PlainDoc,
      as: :guarded_plain,
      actions: [:create, :update],
      authorize: :none,
      except: [:secret],
      field_authorize: fn _actor, field -> field != :salary end
    )
  end

  defmodule ValMCP do
    use Ectomancer, name: "vals", version: "1.0.0"
    expose(Val, actions: [:create, :batch_create], authorize: :none)
  end

  setup do
    Application.put_env(:ectomancer, :repo, TestRepo)
    on_exit(fn -> Application.delete_env(:ectomancer, :repo) end)

    SQL.query!(TestRepo, """
    CREATE TABLE dl_members (
      org_id INTEGER, user_id INTEGER, role TEXT, PRIMARY KEY (org_id, user_id)
    )
    """)

    :ok
  end

  defp call(server, tool, args) do
    request = %{"params" => %{"name" => tool, "arguments" => args}}

    case Tools.handle_call(request, Frame.new(%{ectomancer_actor: nil}), server) do
      {:reply, %{"content" => [%{"text" => text}]}, _} -> {:ok, Jason.decode!(text)}
      {:reply, %{content: [%{"text" => text}]}, _} -> {:ok, Jason.decode!(text)}
      {:error, error, _} -> {:error, error}
    end
  end

  defp properties(server, tool) do
    Module.concat([server, Tool, Macro.camelize(tool)]).input_schema()["properties"]
  end

  describe "upsert" do
    test "returns the record and whether it was inserted or updated" do
      assert {:ok, %{"record" => record, "status" => "inserted"} = result} =
               call(UpsertMCP, "upsert_product", %{"sku" => "a", "name" => "A", "status" => "new"})

      assert map_size(result) == 2
      assert %{"id" => 1, "sku" => "a", "name" => "A", "status" => "new"} = record

      assert {:ok, %{"record" => %{"id" => 1, "name" => "A2"}, "status" => "updated"}} =
               call(UpsertMCP, "upsert_product", %{"sku" => "a", "name" => "A2"})
    end

    test "leaves hidden fields out of the record, and keeps the status" do
      TestRepo.insert!(%Product{sku: "a", secret: "S1", status: "new", cost: 5})

      for {sku, status} <- [{"a", "updated"}, {"b", "inserted"}] do
        assert {:ok, %{"record" => record, "status" => ^status}} =
                 call(UpsertMCP, "upsert_guarded", %{"sku" => sku, "name" => "N", "record" => "R"})

        assert %{"name" => "N", "record" => "R"} = record
        assert Map.keys(record) -- ["id", "sku", "name", "record"] == []
      end

      assert {:error, %{code: -32_602}} =
               call(UpsertMCP, "upsert_guarded", %{"sku" => "a", "cost" => 1})
    end

    test "restores a soft-deleted record whose changeset does not cast the field" do
      TestRepo.insert!(%Note{title: "a", body: "old", deleted_at: ~U[2026-01-01 00:00:00Z]})

      assert {:error, %{code: -32_602}} =
               call(UpsertMCP, "upsert_note", %{"title" => "a", "body" => "too long"})

      assert {:ok, []} = call(UpsertMCP, "list_notes", %{})

      assert {:ok, %{"record" => %{"deleted_at" => nil, "body" => "new"}, "status" => "updated"}} =
               call(UpsertMCP, "upsert_note", %{"title" => "a", "body" => "new"})

      assert {:ok, [%{"id" => 1, "body" => "new"}]} = call(UpsertMCP, "list_notes", %{})
    end

    test "a restore action that is also listed gives one tool" do
      names = for tool <- UpsertMCP.__components__(:tool), do: tool.name
      assert Enum.count(names, &(&1 == "restore_note")) == 1
    end
  end

  describe "typed fields" do
    test "lists of decimals accept numbers and numeric strings, and keep all digits" do
      assert {:ok, %{"prices" => ["1", "2.5", "0.12345678901234567890"]}} =
               call(SheetMCP, "create_sheet", %{
                 "price" => 10,
                 "prices" => [1, 2.5, "0.12345678901234567890"]
               })

      TestRepo.insert!(%Sheet{price: Decimal.new(11)})

      for prices <- [[10], ["10.0"], [10.0, 3]] do
        assert {:ok, [%{"id" => 1}]} =
                 call(SheetMCP, "list_sheets", %{"price_in" => prices})
      end

      for wrong <- ["x", "NaN", true] do
        assert {:error, %{code: -32_602}} =
                 call(SheetMCP, "create_sheet", %{"prices" => [wrong]})
      end

      assert properties(SheetMCP, "create_sheet")["prices"]["items"] == %{"type" => "number"}
    end

    test "null clears decimal fields and lists" do
      TestRepo.insert!(%Sheet{price: Decimal.new(1), prices: [Decimal.new(2)]})

      assert {:ok, %{"price" => nil, "prices" => nil}} =
               call(SheetMCP, "update_sheet", %{"id" => 1, "price" => nil, "prices" => nil})
    end

    test "maps with a value type are objects" do
      assert properties(SheetMCP, "create_sheet")["scores"] == %{"type" => "object"}

      assert {:ok, %{"scores" => %{"a" => 1}}} =
               call(SheetMCP, "create_sheet", %{"scores" => %{"a" => 1}})

      assert {:error, %{code: -32_602, message: "Invalid value for field(s)"}} =
               call(SheetMCP, "create_sheet", %{"scores" => %{"a" => "x"}})
    end
  end

  describe "soft delete" do
    for {name, schema, field} <- [
          {"trash_utc", TrashUtc, :deleted_at},
          {"trash_utc_usec", TrashUtcUsec, :deleted_at},
          {"trash_naive", TrashNaive, :deleted_at},
          {"trash_naive_usec", TrashNaiveUsec, :archived_at}
        ] do
      test "destroy and batch_destroy set the field of #{name}" do
        for title <- ["a", "b"], do: TestRepo.insert!(struct(unquote(schema), name: title))

        assert {:ok, _} = call(TrashMCP, "destroy_#{unquote(name)}", %{"id" => 1})

        assert {:ok, %{"succeeded" => [_], "failed" => []}} =
                 call(TrashMCP, "batch_destroy_#{Plurality.pluralize(unquote(name))}", %{
                   "ids" => ["2"]
                 })

        rows = TestRepo.all(unquote(schema))
        assert length(rows) == 2

        for row <- rows do
          deleted_at = row |> Map.fetch!(unquote(field)) |> to_string() |> String.slice(0, 10)
          assert deleted_at == Date.to_string(Date.utc_today())
        end
      end
    end
  end

  defmodule NestedMCP do
    use Ectomancer, name: "nested", version: "1.0.0"
    expose(Person, actions: [:create], authorize: :none, associations: true)

    expose(Person,
      as: :writer,
      actions: [:create, :update, :batch_create],
      authorize: :none,
      associations: [:posts]
    )

    expose(Category, actions: [:create], authorize: :none, associations: [:children])

    expose(Person,
      as: :guarded,
      actions: [:create],
      authorize: :none,
      associations: true,
      except: [:secret, :reviewed],
      field_authorize: fn _actor, field -> field != :salary end
    )

    expose(Person,
      as: :narrow,
      actions: [:create],
      authorize: :none,
      associations: [:posts],
      only: [:name, :title]
    )
  end

  describe "associations:" do
    test "offers has_many and has_one, and not the other kinds" do
      assert %{
               "posts" => %{"type" => "array", "items" => %{"type" => "object"}},
               "reviewed" => %{"type" => "array"},
               "profile" => %{"type" => "object"}
             } = person = properties(NestedMCP, "create_person")

      for name <- ["comments", "groups", "boss"], do: refute(Map.has_key?(person, name))

      writer = properties(NestedMCP, "create_writer")
      assert Map.has_key?(writer, "posts")
      refute Map.has_key?(writer, "reviewed")
      refute Map.has_key?(properties(NestedMCP, "create_guarded"), "reviewed")
      refute Map.has_key?(properties(NestedMCP, "update_writer"), "posts")
    end

    test "does not compile with a name that cannot be created with the record" do
      for name <- [:comments, :boss, :nonsense] do
        assert_raise ArgumentError, ~r/#{name}/, fn ->
          Code.eval_quoted(
            quote do
              defmodule unquote(Module.concat(__MODULE__, "Bad#{name}")) do
                use Ectomancer, name: "bad", version: "1.0.0"

                expose(Ectomancer.DataLayerTest.Person,
                  actions: [:create],
                  authorize: :none,
                  associations: [unquote(name)]
                )
              end
            end
          )
        end
      end
    end

    test "links the records through the association that was named" do
      assert {:ok, %{"id" => id, "name" => "Ann"}} =
               call(NestedMCP, "create_person", %{
                 "name" => "Ann",
                 "posts" => [%{"title" => "P1", "published_on" => "2020-01-01"}],
                 "reviewed" => [%{"title" => "R1"}, %{"title" => "R2"}],
                 "profile" => %{"bio" => "Hi"}
               })

      assert [
               %{title: "P1", author_id: ^id, reviewer_id: nil, published_on: ~D[2020-01-01]},
               %{title: "R1", author_id: nil, reviewer_id: ^id},
               %{title: "R2", author_id: nil, reviewer_id: ^id}
             ] = TestRepo.all(Post)

      assert [%{bio: "Hi", person_id: ^id}] = TestRepo.all(Profile)

      assert {:ok, %{"id" => root}} =
               call(NestedMCP, "create_category", %{
                 "name" => "root",
                 "children" => [%{"name" => "kid"}]
               })

      assert [%{parent_id: nil}, %{name: "kid", parent_id: ^root}] = TestRepo.all(Category)
    end

    test "writes only what the changeset of the record accepts" do
      assert {:ok, %{"id" => id}} =
               call(NestedMCP, "create_person", %{
                 "name" => "Ann",
                 "posts" => [
                   %{
                     "id" => 77,
                     "title" => "P1",
                     "approved" => true,
                     "author_id" => 99,
                     "inserted_at" => "2001-01-01T00:00:00",
                     "comments" => [%{"body" => "x"}]
                   }
                 ]
               })

      assert [%{id: 1, approved: false, author_id: ^id} = post] = TestRepo.all(Post)
      assert post.inserted_at.year > 2001
      assert TestRepo.all(Comment) == []
    end

    test "creates nothing when one of the records is invalid" do
      assert {:error, %{code: -32_602, data: %{errors: [%{field: "Title"}]}}} =
               call(NestedMCP, "create_person", %{
                 "name" => "Ann",
                 "posts" => [%{"title" => "P1"}, %{"title" => ""}]
               })

      assert TestRepo.all(Person) == []
      assert TestRepo.all(Post) == []
    end

    test "keeps to the field rules inside the records" do
      assert {:ok, person} =
               call(NestedMCP, "create_guarded", %{
                 "name" => "Ann",
                 "posts" => [%{"title" => "P1", "secret" => "PWN"}],
                 "profile" => %{"bio" => "Hi", "secret" => "PWN"}
               })

      refute inspect(person) =~ "PWN"
      assert [%{title: "P1", secret: nil}] = TestRepo.all(Post)
      assert [%{bio: "Hi", secret: nil}] = TestRepo.all(Profile)

      assert {:error, %{code: -32_602, message: message}} =
               call(NestedMCP, "create_guarded", %{
                 "name" => "Bob",
                 "posts" => [%{"title" => "P2", "salary" => 9}]
               })

      assert message =~ "salary"
      assert [%{name: "Ann"}] = TestRepo.all(Person)

      assert {:ok, _} =
               call(NestedMCP, "create_narrow", %{
                 "name" => "Cy",
                 "posts" => [%{"title" => "P3", "salary" => 9, "secret" => "PWN"}]
               })

      assert %{salary: nil, secret: nil} = TestRepo.get_by!(Post, title: "P3")
    end

    test "has no effect on the other tools" do
      records = [%{"name" => "Ann", "posts" => [%{"title" => "P1"}]}]

      assert {:ok, %{"succeeded" => [_]}} =
               call(NestedMCP, "batch_create_writers", %{"records" => records})

      args = %{"id" => 1, "name" => "Bo", "posts" => [%{"title" => "P1"}]}
      assert {:ok, %{"name" => "Bo"}} = call(NestedMCP, "update_writer", args)
      assert TestRepo.all(Post) == []
    end

    test "Repo.create accepts the names as atoms and as strings" do
      associations = [%{field: :posts, cardinality: :many, related: Post, type: :has_many}]

      for attrs <- [
            %{name: "Ann", posts: [%{title: "P1"}]},
            %{"name" => "Ann", "posts" => [%{"title" => "P1"}]}
          ] do
        assert {:ok, %{id: id}} =
                 Ectomancer.Repo.create(Person, attrs, associations: associations)

        assert [%{title: "P1"}] = Post |> TestRepo.all() |> Enum.filter(&(&1.author_id == id))
      end
    end
  end

  describe "lists" do
    setup do
      for amount <- [1.5, 2.5, 3.5], do: TestRepo.insert!(%Basket{amount: amount, nums: [1]})
      :ok
    end

    test "accept the type of the field, and strings" do
      for ids <- [[1, 2], ["1", "2"]] do
        assert {:ok, [%{"id" => 1}, %{"id" => 2}]} =
                 call(ListMCP, "list_baskets", %{"id_in" => ids})
      end

      for amounts <- [[1.5], ["1.5"]] do
        assert {:ok, [%{"id" => 1}]} = call(ListMCP, "list_baskets", %{"amount_in" => amounts})
      end

      for nums <- [[4, 5], ["4", "5"]] do
        assert {:ok, %{"nums" => [4, 5], "tags" => ["a"]}} =
                 call(ListMCP, "create_basket", %{"nums" => nums, "tags" => ["a"]})
      end

      assert {:ok, %{"succeeded" => [_, _], "failed" => []}} =
               call(ListMCP, "batch_destroy_baskets", %{"ids" => [1, "2"]})

      assert {:error, %{code: -32_602}} =
               call(ListMCP, "batch_destroy_baskets", %{"ids" => [true]})

      assert {:error, %{code: -32_602}} = call(ListMCP, "create_basket", %{"tags" => [1]})
    end

    test "publish the type of their items" do
      assert properties(ListMCP, "batch_destroy_baskets")["ids"] ==
               %{"type" => "array", "items" => %{"type" => "integer"}}

      list = properties(ListMCP, "list_baskets")
      assert list["id_in"]["items"] == %{"type" => "integer"}
      assert list["amount_in"]["items"] == %{"type" => "number"}
      assert list["nums"]["items"] == %{"type" => "integer"}
      assert list["tags"]["items"] == %{"type" => "string"}
      ids = properties(ListMCP, "batch_destroy_countries")["ids"]
      assert ids["items"] == %{"type" => "string"}
    end
  end

  describe "a primary key that nothing generates" do
    test "can be chosen on create, upsert and batch_create" do
      for {one, many} <- [{"country", "countries"}, {"currency", "currencies"}] do
        assert {:ok, %{"code" => "BR", "name" => "B"}} =
                 call(KeyMCP, "create_#{one}", %{"code" => "BR", "name" => "B"})

        assert {:ok, %{"record" => %{"code" => "LT"}, "status" => "inserted"}} =
                 call(KeyMCP, "upsert_#{one}", %{"code" => "LT", "email" => "lt@x"})

        records = [%{"code" => "PT", "name" => "P"}]

        assert {:ok, %{"succeeded" => [%{"record" => %{"code" => "PT"}}]}} =
                 call(KeyMCP, "batch_create_#{many}", %{"records" => records})

        assert {:ok, rows} = call(KeyMCP, "list_#{many}", %{"order_by" => "code"})
        assert Enum.map(rows, & &1["code"]) == ["BR", "LT", "PT"]
      end
    end

    test "can have several fields" do
      assert %{"org_id" => %{"type" => "integer"}, "user_id" => _, "role" => _} =
               properties(KeyMCP, "create_member")

      assert {:ok, %{"org_id" => 1, "user_id" => 2, "role" => "r"}} =
               call(KeyMCP, "create_member", %{"org_id" => 1, "user_id" => 2, "role" => "r"})

      records = [%{"org_id" => 1, "user_id" => 3}]

      assert {:ok, %{"succeeded" => [_]}} =
               call(KeyMCP, "batch_create_members", %{"records" => records})
    end

    test "is not changed when an upsert updates the record" do
      for {name, schema} <- [{"country", Country}, {"currency", Currency}] do
        TestRepo.insert!(struct(schema, code: "BR", email: "br@x"))
        args = %{"code" => "XX", "email" => "br@x", "name" => "B"}

        assert {:ok, %{"record" => %{"code" => "BR", "name" => "B"}, "status" => "updated"}} =
                 call(KeyMCP, "upsert_#{name}", args)

        assert [%{code: "BR"}] = TestRepo.all(schema)
      end
    end

    test "is only offered when the client has to choose it" do
      assert Map.has_key?(properties(KeyMCP, "create_country"), "code")
      assert Map.has_key?(properties(KeyMCP, "upsert_country"), "code")
      refute Map.has_key?(properties(KeyMCP, "create_doc"), "id")
      refute Map.has_key?(properties(KeyMCP, "upsert_doc"), "id")
      refute Map.has_key?(properties(KeyMCP, "create_token"), "id")
      # `only:` without the key
      refute Map.has_key?(properties(KeyMCP, "create_hidden_key"), "code")

      assert {:error, error} =
               call(KeyMCP, "create_hidden_key", %{"code" => "BR", "name" => "B"})

      assert [%{field: "Base"}] = error.data.errors
      assert TestRepo.all(Currency) == []
    end

    test "is not written when the schema generates it" do
      for tool <- ["create_doc", "create_basket"] do
        assert {:ok, %{"id" => 1}} = call(KeyMCP, tool, %{"id" => 50})
      end
    end
  end

  describe "embeds" do
    test "are published as objects" do
      doc = properties(EmbedMCP, "create_doc")
      assert doc["address"] == %{"type" => "object"}
      assert doc["addresses"] == %{"type" => "array", "items" => %{"type" => "object"}}
    end

    test "are written by the changeset of the schema" do
      assert {:ok, %{"id" => id, "address" => %{"street" => "Main"}, "addresses" => [_, _]}} =
               call(EmbedMCP, "create_doc", %{
                 "title" => "a",
                 "address" => %{"street" => "Main"},
                 "addresses" => [%{"street" => "Elm"}, %{"street" => "Oak"}]
               })

      assert {:ok, %{"address" => %{"street" => "High"}}} =
               call(EmbedMCP, "update_doc", %{"id" => id, "address" => %{"street" => "High"}})

      assert {:ok, %{"record" => %{"address" => %{"street" => "Low"}}}} =
               call(EmbedMCP, "upsert_doc", %{"title" => "a", "address" => %{"street" => "Low"}})
    end

    test "can only be filtered on being absent" do
      call(EmbedMCP, "create_doc", %{"title" => "a", "address" => %{"street" => "Main"}})
      call(EmbedMCP, "create_doc", %{"title" => "b"})

      assert {:ok, [%{"title" => "b"}]} = call(EmbedMCP, "list_docs", %{"address" => nil})

      for filter <- [%{"address" => %{"street" => "Main"}}, %{"addresses" => []}] do
        [name] = Map.keys(filter)

        assert {:error, %{code: -32_602, data: %{filter: ^name}}} =
                 call(EmbedMCP, "list_docs", filter)
      end
    end

    test "can be written without a changeset/2" do
      assert {:ok, %{"title" => "x", "size" => nil, "addresses" => []}} =
               call(EmbedMCP, "create_plain_doc", %{"title" => "x"})

      assert {:ok, %{"id" => id} = doc} =
               call(EmbedMCP, "create_plain_doc", %{
                 "title" => "y",
                 "size" => %{"width" => 3, "marks" => [%{"street" => "Mark"}]},
                 "addresses" => [%{"street" => "Main"}]
               })

      assert %{"width" => 3, "marks" => [%{"street" => "Mark"}]} = doc["size"]
      assert [%{"street" => "Main"}] = doc["addresses"]

      assert {:ok, %{"size" => %{"width" => 4, "marks" => [_]}, "title" => "z"}} =
               call(EmbedMCP, "update_plain_doc", %{
                 "id" => id,
                 "title" => "z",
                 "size" => %{"width" => 4}
               })

      records = [%{"size" => %{"width" => 5}}]

      assert {:ok, %{"succeeded" => [%{"record" => %{"size" => %{"width" => 5}}}]}} =
               call(EmbedMCP, "batch_create_plain_docs", %{"records" => records})

      assert {:error, %{code: -32_602, data: %{errors: [%{field: "Size.width"}]}}} =
               call(EmbedMCP, "create_plain_doc", %{"size" => %{"width" => "wide"}})
    end

    test "are not replaced when on_replace: does not allow it" do
      args = %{"origin" => %{"street" => "Main"}}

      assert {:ok, %{"id" => id, "origin" => %{"id" => origin_id}}} =
               call(EmbedMCP, "create_plain_doc", args)

      for origin <- [%{"street" => "High"}, nil] do
        assert {:error, %{code: -32_602, data: %{errors: [%{field: "Origin"}]}}} =
                 call(EmbedMCP, "update_plain_doc", %{"id" => id, "origin" => origin})
      end

      origin = %{"id" => origin_id, "street" => "High"}

      assert {:ok, %{"origin" => %{"id" => ^origin_id, "street" => "High"}}} =
               call(EmbedMCP, "update_plain_doc", %{"id" => id, "origin" => origin})
    end

    test "report their validation errors" do
      assert {:error, %{code: -32_602, data: %{errors: errors}}} =
               call(EmbedMCP, "create_doc", %{
                 "address" => %{"street" => "x"},
                 "addresses" => [%{"street" => "Main"}, %{"street" => "y"}]
               })

      assert [
               %{field: "Address.street", message: "should be at least 3 character(s)"},
               %{field: "Addresses.1.street", message: "should be at least 3 character(s)"}
             ] = Enum.sort_by(errors, & &1.field)
    end

    test "keep to the field rules" do
      assert {:ok, %{"id" => id, "address" => address}} =
               call(EmbedMCP, "create_guarded", %{
                 "title" => "a",
                 "address" => %{"street" => "Main", "secret" => "PWN"},
                 "addresses" => [%{"street" => "Main", "secret" => "PWN"}]
               })

      assert Map.keys(address) == ["id", "street"]
      assert %{address: %{secret: nil}, addresses: [%{secret: nil}]} = TestRepo.get(Doc, id)

      for {tool, args} <- [
            {"create_guarded", %{}},
            {"update_guarded", %{"id" => id}},
            {"upsert_guarded", %{"title" => "a"}}
          ],
          embed <- [
            %{"address" => %{"street" => "Main", "salary" => 9}},
            %{"addresses" => [%{"street" => "Main", "salary" => 9}]}
          ] do
        assert {:error, %{code: -32_602, message: message}} =
                 call(EmbedMCP, tool, Map.merge(args, embed))

        assert message =~ "salary"
      end

      assert [%{address: %{street: "Main", salary: nil}}] = TestRepo.all(Doc)
    end

    test "keep to the field rules without a changeset/2" do
      marks = [%{"street" => "Mark", "secret" => "PWN"}]
      size = %{"width" => 1, "secret" => "PWN", "marks" => marks}

      assert {:ok, %{"id" => id}} =
               call(EmbedMCP, "create_guarded_plain", %{"size" => size})

      assert %{size: %{width: 1, secret: nil, marks: [%{street: "Mark", secret: nil}]}} =
               TestRepo.get(PlainDoc, id)

      size = %{"marks" => [%{"salary" => 9}]}

      for {tool, args} <- [
            {"create_guarded_plain", %{"size" => size}},
            {"update_guarded_plain", %{"id" => id, "size" => size}}
          ] do
        assert {:error, %{code: -32_602, message: message}} = call(EmbedMCP, tool, args)
        assert message =~ "salary"
      end
    end
  end

  describe "validation errors" do
    test "are reported for enum, array and unique errors" do
      assert {:ok, _} = call(ValMCP, "create_val", %{"email" => "a@x"})

      for {args, field, message} <- [
            {%{"status" => "nope"}, "status", "is invalid"},
            {%{"email" => "a@x"}, "email", "has already been taken"},
            {%{"amount" => 11}, "amount", "must be less than 10"}
          ] do
        title = String.capitalize(field)
        assert {:error, %{code: -32_602} = error} = call(ValMCP, "create_val", args)
        assert [%{field: ^title, message: ^message}] = error.data.errors

        assert {:ok, %{"failed" => [%{"errors" => errors}]}} =
                 call(ValMCP, "batch_create_vals", %{"records" => [args]})

        assert errors == %{field => [message]}
      end

      assert {:ok, %{"failed" => [%{"errors" => %{"tags" => ["is invalid"]}}]}} =
               call(ValMCP, "batch_create_vals", %{"records" => [%{"tags" => [1]}]})
    end

    test "fill in the placeholders of the message only" do
      changeset =
        %Val{}
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.add_error(:amount, "is %{a}, %{b}, %{c} and %{missing}",
          a: Decimal.new("1.5"),
          b: [:x],
          c: {:y, 1},
          d: {:unused}
        )

      assert Ectomancer.Tool.map_changeset_errors(changeset) ==
               %{amount: ["is 1.5, [:x], {:y, 1} and %{missing}"]}
    end
  end

  test "a binary that is not text is returned as Base64" do
    TestRepo.insert!(%Doc{title: "text", blob: "plain"})
    TestRepo.insert!(%Doc{title: "bin", blob: <<255, 1>>})

    assert {:ok, [%{"blob" => "plain"}, %{"blob" => "/wE="}]} = call(EmbedMCP, "list_docs", %{})
    assert {:ok, %{"blob" => "/wE="}} = call(EmbedMCP, "get_doc", %{"id" => 2})
    assert Ectomancer.Output.encode!("text") == "text"
  end

  describe "contains and icontains" do
    test "find text with characters that are special in LIKE" do
      for title <- ["Bob_x 100%", ~S(C:\dir), "wow!", "Bobax 1000", "Éric", "éva"] do
        TestRepo.insert!(%Doc{title: title})
      end

      for {text, title} <- [
            {"b_x", "Bob_x 100%"},
            {"100%", "Bob_x 100%"},
            {~S(\d), ~S(C:\dir)},
            {"w!", "wow!"}
          ],
          operator <- ["contains", "icontains"] do
        assert {:ok, [%{"title" => ^title}]} =
                 call(EmbedMCP, "list_docs", %{"title_#{operator}" => text})
      end

      for {text, title} <- [{"B_X", "Bob_x 100%"}, {"Éric", "Éric"}, {"ÉVA", "éva"}] do
        assert {:ok, [%{"title" => ^title}]} =
                 call(EmbedMCP, "list_docs", %{"title_icontains" => text})
      end
    end
  end
end
