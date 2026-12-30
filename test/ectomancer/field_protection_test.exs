# credo:disable-for-this-file Credo.Check.Design.AliasUsage
defmodule Ectomancer.FieldProtectionTest.Servers do
  @moduledoc false

  defmacro defserver(name, opts) do
    opts =
      [
        actions:
          [:list, :get, :create, :update, :upsert, :destroy] ++
            [:batch_create, :batch_update, :batch_destroy],
        authorize: :none,
        conflict_target: :email
      ] ++ opts

    quote do
      defmodule unquote(name) do
        use Ectomancer, name: "field-protection", version: "1.0.0"
        expose(Ectomancer.FieldProtectionTest.User, unquote(opts))
        expose(Ectomancer.FieldProtectionTest.Account, unquote(opts))
      end
    end
  end
end

defmodule Ectomancer.FieldProtectionTest do
  @moduledoc """
  `only:`, `except:` and `field_authorize:` hold, alone and together, for every
  generated action. Calls go through Anubis' own `tools/call` dispatch.
  """
  use Ectomancer.DataCase

  import Ecto.Query, only: [select: 3]

  alias Anubis.Server.Frame
  alias Anubis.Server.Handlers.Tools
  alias Ectomancer.TestRepo

  @moduletag capture_log: true

  defmodule Address do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field(:street, :string)
      field(:secret, :string)
      field(:salary, :integer)
    end

    def changeset(address, attrs) do
      address
      |> Ecto.Changeset.cast(attrs, [:street, :secret, :salary])
      |> Ecto.Changeset.validate_length(:secret, min: 3)
      |> Ecto.Changeset.validate_length(:street, min: 3)
    end
  end

  defmodule User do
    use Ecto.Schema

    schema "fp_users" do
      field(:name, :string)
      field(:email, :string)
      field(:secret, :string)
      field(:salary, :integer)
      field(:logged_in, :boolean)
      field(:is_not, :string)
      has_many(:posts, Ectomancer.FieldProtectionTest.Post)
    end
  end

  defmodule Post do
    use Ecto.Schema

    schema "fp_posts" do
      field(:title, :string)
      field(:secret, :string)
      field(:salary, :integer)
      belongs_to(:user, User)
    end
  end

  # Has a changeset that casts every field, and an embed.
  defmodule Account do
    use Ecto.Schema

    schema "fp_accounts" do
      field(:name, :string)
      field(:email, :string)
      field(:secret, :string)
      field(:salary, :integer)
      embeds_one(:address, Address, on_replace: :update)
      embeds_many(:others, Address, on_replace: :delete)
    end

    def changeset(account, attrs) do
      account
      |> Ecto.Changeset.cast(attrs, [:name, :email, :secret, :salary])
      |> Ecto.Changeset.cast_embed(:address)
      |> Ecto.Changeset.cast_embed(:others)
      |> Ecto.Changeset.validate_length(:name, min: 2)
      |> check_secret()
    end

    defp check_secret(changeset) do
      if Ecto.Changeset.get_field(changeset, :name) == "no-secret" do
        Ecto.Changeset.add_error(changeset, :secret, "must not be S1")
      else
        changeset
      end
    end
  end

  # The key is chosen by the client.
  defmodule Country do
    use Ecto.Schema

    @primary_key {:code, :string, autogenerate: false}
    schema "fp_countries" do
      field(:name, :string)
    end
  end

  defmodule Trash do
    use Ecto.Schema

    schema "fp_trash" do
      field(:name, :string)
      field(:removed_at, :naive_datetime)
    end
  end

  # A field that holds an embedded schema without being an embed.
  defmodule AddressType do
    use Ecto.Type

    def type, do: :map
    def cast(%Address{} = address), do: {:ok, address}
    def cast(_), do: :error
    def load(map), do: {:ok, %Address{street: map["street"], secret: map["secret"]}}
    def dump(address), do: {:ok, %{"street" => address.street, "secret" => address.secret}}
  end

  # `tags` is a hidden field here, and an association of the preloaded orders.
  defmodule Customer do
    use Ecto.Schema

    schema "fp_customers" do
      field(:name, :string)
      field(:tags, :string)
      field(:secret, :string)
      field(:password, :string, virtual: true)
      field(:contact, AddressType)
      has_many(:orders, Ectomancer.FieldProtectionTest.Order)
    end

    def changeset(customer, attrs) do
      changeset = Ecto.Changeset.cast(customer, attrs, [:name, :secret])

      case Ecto.Changeset.get_field(changeset, :name) do
        "orders" -> Ecto.Changeset.add_error(changeset, :orders, "are still open")
        "password" -> Ecto.Changeset.add_error(changeset, :password, "can't be blank")
        _ -> changeset
      end
    end
  end

  defmodule Order do
    use Ecto.Schema

    schema "fp_orders" do
      field(:title, :string)
      belongs_to(:customer, Customer)
      has_many(:tags, Ectomancer.FieldProtectionTest.Tag)
    end
  end

  defmodule Tag do
    use Ecto.Schema

    schema "fp_tags" do
      field(:label, :string)
      belongs_to(:order, Order)
    end
  end

  @moduletag schemas: [User, Post, Account, Country, Customer, Order, Tag]

  defmodule Rules do
    def salary(actor, field), do: field != :salary or actor.role == :admin
    def rule, do: &__MODULE__.salary/2
    def no_rule, do: nil
  end

  alias __MODULE__.Servers
  require Servers

  Servers.defserver(ExceptMCP, except: [:secret])

  Servers.defserver(AuthMCP,
    field_authorize: fn actor, field -> field != :salary or actor.role == :admin end
  )

  Servers.defserver(BothMCP,
    except: [:secret],
    field_authorize: &Ectomancer.FieldProtectionTest.Rules.salary/2
  )

  Servers.defserver(OnlyBothMCP,
    only: [:id, :name, :email, :salary, :address, :others],
    field_authorize: Ectomancer.FieldProtectionTest.Rules.rule()
  )

  Servers.defserver(OnlyExceptMCP,
    only: [:id, :name, :email, :secret, :address, :others],
    except: [:secret, :salary]
  )

  setup do
    Application.put_env(:ectomancer, :repo, TestRepo)
    on_exit(fn -> Application.delete_env(:ectomancer, :repo) end)

    for schema <- [User, Account] do
      TestRepo.insert!(struct(schema, name: "Ann", email: "a@x", secret: "S1", salary: 100))
      TestRepo.insert!(struct(schema, name: "Bob", email: "b@x", secret: "S2", salary: 200))
    end

    :ok
  end

  @user %{role: :user}
  @admin %{role: :admin}

  defp call(server, tool, args, actor \\ @user) do
    request = %{"params" => %{"name" => tool, "arguments" => args}}
    frame = Frame.new(%{ectomancer_actor: actor})

    case Tools.handle_call(request, frame, server) do
      {:reply, %{"content" => [%{"text" => text}]}, _} -> {:ok, Jason.decode!(text)}
      {:reply, %{content: [%{"text" => text}]}, _} -> {:ok, Jason.decode!(text)}
      {:error, error, _} -> {:error, error}
    end
  end

  # Every key anywhere in a decoded result.
  defp keys(map) when is_map(map) do
    Enum.flat_map(map, fn {key, value} -> [key | keys(value)] end)
  end

  defp keys(list) when is_list(list), do: Enum.flat_map(list, &keys/1)
  defp keys(_), do: []

  defp refute_keys(data, hidden) do
    found = data |> keys() |> Enum.filter(&(&1 in hidden))
    assert found == [], "#{inspect(found)} in #{inspect(data)}"
  end

  defp server(name), do: Module.concat(__MODULE__, name)

  @hidden %{
    ExceptMCP: ["secret"],
    AuthMCP: ["salary"],
    BothMCP: ["secret", "salary"],
    OnlyBothMCP: ["secret", "salary"],
    OnlyExceptMCP: ["secret", "salary"]
  }

  for {name, hidden} <- @hidden, resource <- ["user", "account"] do
    describe "#{name} #{resource}" do
      @describetag server: name, hidden: hidden, resource: resource

      test "results leave out hidden fields for every action", ctx do
        server = server(ctx.server)
        one = ctx.resource
        many = one <> "s"

        results = [
          call(server, "list_#{many}", %{}),
          call(server, "list_#{many}", %{"limit" => 1}),
          call(server, "get_#{one}", %{"id" => 1}),
          call(server, "create_#{one}", %{"name" => "New", "email" => "n@x"}),
          call(server, "update_#{one}", %{"id" => 1, "name" => "Ann2"}),
          call(server, "batch_create_#{many}", %{
            "records" => [%{"name" => "Batch", "email" => "c@x"}]
          }),
          call(server, "batch_update_#{many}", %{"records" => [%{"id" => 1, "name" => "Ann3"}]}),
          call(server, "destroy_#{one}", %{"id" => 1})
        ]

        for result <- results do
          assert {:ok, data} = result
          assert "name" in keys(data)
          refute_keys(data, ctx.hidden)
          refute "__meta__" in keys(data)
        end

        # Strings are accepted for integer keys, too.
        assert {:ok, %{"succeeded" => [%{"record" => %{"name" => "Bob"}}]} = data} =
                 call(server, "batch_destroy_#{many}", %{"ids" => ["2"]})

        refute_keys(data, ctx.hidden)
      end

      test "hidden fields cannot be written in a batch", ctx do
        server = server(ctx.server)
        schema = if ctx.resource == "user", do: User, else: Account

        attrs = %{"name" => "Eve", "email" => "e@x", "nonsense" => 1}
        hidden = Map.take(%{"secret" => "PWN", "salary" => 999}, ctx.hidden)

        for {tool, record} <- [
              {"batch_create", attrs},
              {"batch_update", Map.put(attrs, "id", 1)}
            ] do
          assert {:ok, data} =
                   call(server, "#{tool}_#{ctx.resource}s", %{
                     "records" => [Map.merge(record, hidden)]
                   })

          refute_keys(data, ctx.hidden)
        end

        rows = TestRepo.all(schema)
        assert length(rows) in [2, 3]

        for key <- ctx.hidden, value <- ["PWN", 999] do
          refute value in Enum.map(rows, &Map.fetch!(&1, String.to_existing_atom(key)))
        end
      end
    end
  end

  describe "writes to fields denied by field_authorize" do
    test "are refused by create, update and upsert" do
      for args <- [
            {"create_user", %{"name" => "Eve", "salary" => 999}},
            {"update_user", %{"id" => 1, "salary" => 999}},
            {"upsert_user", %{"email" => "a@x", "salary" => 999}},
            {"upsert_user", %{"email" => "new@x", "salary" => 999}}
          ],
          {tool, params} = args do
        assert {:error, %{code: -32_602, message: message}} = call(server(:BothMCP), tool, params)
        assert message =~ "salary"
      end

      assert TestRepo.all(User) |> Enum.map(& &1.salary) == [100, 200]
    end

    test "are refused per record in a batch, and the rest is written" do
      assert {:ok, %{"succeeded" => [_], "failed" => [failed]}} =
               call(server(:BothMCP), "batch_update_users", %{
                 "records" => [
                   %{"id" => 1, "salary" => 999, "name" => "X"},
                   %{"id" => 2, "name" => "Bobby"}
                 ]
               })

      assert failed["input"] == %{"id" => 1, "name" => "X"}
      assert %{"base" => [message]} = failed["errors"]
      assert message =~ "salary"
      assert %{name: "Ann", salary: 100} = TestRepo.get(User, 1)
      assert %{name: "Bobby"} = TestRepo.get(User, 2)
    end

    test "are accepted from an actor who may see the field" do
      assert {:ok, %{"salary" => 300}} =
               call(server(:BothMCP), "update_user", %{"id" => 1, "salary" => 300}, @admin)

      assert {:ok, %{"succeeded" => [%{"record" => %{"salary" => 301}}]}} =
               call(
                 server(:BothMCP),
                 "batch_update_users",
                 %{"records" => [%{"id" => 1, "salary" => 301}]},
                 @admin
               )
    end
  end

  test "upsert writes the visible fields only" do
    call(server(:ExceptMCP), "upsert_account", %{
      "email" => "a@x",
      "name" => "Up",
      "secret" => "P"
    })

    assert %{name: "Up", secret: "S1"} = TestRepo.get(Account, 1)
  end

  test "the {record, action} result of an upsert is filtered" do
    access =
      struct!(Ectomancer.FieldAccess,
        schema: User,
        fields: [:id, :name],
        except: [:secret],
        creatable: [:name]
      )

    assert {:ok, result} = Ectomancer.Repo.upsert(User, %{"name" => "N"}, access: access)

    assert Ectomancer.FieldAccess.redact(access, result) ==
             {%{id: 3, name: "N"}, :inserted}
  end

  describe "errors and echoed input" do
    test "validation errors do not name hidden fields" do
      args = %{"name" => "no-secret", "email" => "z@x"}

      assert {:error, error} = call(server(:ExceptMCP), "create_account", args)
      assert [%{field: "Base", message: "is invalid"}] = error.data.errors
      refute inspect(error) =~ ~r/secret|S1/i

      assert {:error, error} =
               call(server(:ExceptMCP), "update_account", %{"id" => 1, "name" => "no-secret"})

      refute inspect(error) =~ ~r/secret|S1/i
      assert {:error, error} = call(server(:ExceptMCP), "upsert_account", args)
      refute inspect(error) =~ ~r/secret|S1/i
    end

    test "batch errors and input leave out hidden fields" do
      assert {:ok, %{"failed" => [created]}} =
               call(server(:ExceptMCP), "batch_create_accounts", %{
                 "records" => [%{"name" => "no-secret", "secret" => "S1"}]
               })

      assert created["errors"] == %{"base" => ["is invalid"]}
      assert created["input"] == %{"name" => "no-secret"}

      assert {:ok, %{"failed" => [missing]}} =
               call(server(:ExceptMCP), "batch_update_accounts", %{
                 "records" => [
                   %{
                     "id" => 99,
                     "name" => "A",
                     "secret" => "S1",
                     "address" => %{"street" => "Main", "secret" => "S1"}
                   }
                 ]
               })

      assert missing["input"] == %{
               "id" => 99,
               "name" => "A",
               "address" => %{"street" => "Main"}
             }
    end

    test "errors on visible fields are still reported" do
      assert {:error, error} =
               call(server(:BothMCP), "create_account", %{"name" => "A", "email" => "z@x"})

      assert [%{field: "Name"}] = error.data.errors
    end
  end

  describe "embeds" do
    setup do
      address = %Address{street: "Main", secret: "S1", salary: 100}

      Account
      |> TestRepo.get(1)
      |> Ecto.Changeset.change(%{address: address, others: [address]})
      |> TestRepo.update!()

      :ok
    end

    test "keep their own fields, without the hidden ones" do
      for {name, address} <- [
            ExceptMCP: %{"street" => "Main", "salary" => 100},
            AuthMCP: %{"street" => "Main", "secret" => "S1"},
            BothMCP: %{"street" => "Main"},
            OnlyExceptMCP: %{"street" => "Main"}
          ] do
        assert {:ok, account} = call(server(name), "get_account", %{"id" => 1})
        assert account["address"] == address
        assert account["others"] == [address]
      end
    end

    test "hidden fields inside an embed cannot be written" do
      records = [%{"id" => 1, "address" => %{"street" => "Elm", "secret" => "PWN"}}]

      assert {:ok, %{"succeeded" => [%{"record" => record}]}} =
               call(server(:ExceptMCP), "batch_update_accounts", %{"records" => records})

      assert record["address"] == %{"street" => "Elm", "salary" => 100}
      assert %{street: "Elm", secret: "S1"} = TestRepo.get(Account, 1).address

      records = [%{"id" => 1, "others" => [%{"street" => "Elm", "salary" => 999}]}]

      assert {:ok, %{"succeeded" => [], "failed" => [failed]}} =
               call(server(:BothMCP), "batch_update_accounts", %{"records" => records})

      assert failed["input"] == %{"id" => 1, "others" => [%{"street" => "Elm"}]}
      assert [%{salary: 100}] = TestRepo.get(Account, 1).others
    end

    test "hidden fields cannot be written with records in a map" do
      # Ecto takes the values as the records and ignores keys that are not numbers.
      for key <- ["0", "x", "street"] do
        others = %{key => %{"street" => "Elm", "secret" => "PWN"}}
        records = [%{"id" => 1, "others" => others}]

        assert {:ok, %{"succeeded" => [_]}} =
                 call(server(:ExceptMCP), "batch_update_accounts", %{"records" => records})

        assert [%{street: "Elm", secret: nil}] = TestRepo.get(Account, 1).others

        others = %{key => %{"street" => "Oak", "salary" => 999}}
        records = [%{"id" => 1, "others" => others}]

        assert {:ok, %{"succeeded" => [], "failed" => [failed]}} =
                 call(server(:BothMCP), "batch_update_accounts", %{"records" => records})

        assert failed["input"] == %{"id" => 1, "others" => %{key => %{"street" => "Oak"}}}
        assert [%{street: "Elm", salary: nil}] = TestRepo.get(Account, 1).others
      end
    end

    test "errors inside an embed leave out hidden fields" do
      records = [%{"id" => 1, "address" => %{"street" => "E"}}]

      Account
      |> TestRepo.get(1)
      |> Ecto.Changeset.change(%{address: %{secret: "S"}})
      |> TestRepo.update!()

      assert {:ok, %{"failed" => [%{"errors" => errors}]}} =
               call(server(:ExceptMCP), "batch_update_accounts", %{"records" => records})

      assert %{"address" => %{"street" => [_]}} = errors
      refute_keys(errors, ["secret"])
    end
  end

  defmodule PreloadExceptMCP do
    use Ectomancer, name: "preload-except", version: "1.0.0"
    expose(User, preload: [:posts], except: [:secret])
    expose(User, as: :writer, preload: [posts: :user], except: [:secret])
    expose(User, as: :reader, preload: [:posts], except: [:secret, :posts])
  end

  defmodule PreloadOnlyMCP do
    use Ectomancer, name: "preload-only", version: "1.0.0"
    expose(User, preloadable: [:posts], only: [:id, :name, :posts, :title])
    expose(User, as: :writer, preloadable: true, only: [:id, :name])
  end

  defmodule PreloadAuthMCP do
    use Ectomancer, name: "preload-auth", version: "1.0.0"

    expose(User,
      preload: [:posts],
      except: [:secret],
      field_authorize: fn actor, field -> field != :salary or actor.role == :admin end
    )
  end

  describe "preloaded associations" do
    setup do
      TestRepo.insert!(%Post{title: "T", secret: "PS", salary: 5, user_id: 1})
      :ok
    end

    test "stay in the result with except:, without the excluded fields" do
      assert {:ok, user} = call(PreloadExceptMCP, "get_user", %{"id" => 1})
      assert [%{"title" => "T", "salary" => 5} = post] = user["posts"]
      refute_keys(post, ["secret"])

      assert {:ok, [writer]} = call(PreloadExceptMCP, "list_writers", %{"name" => "Ann"})
      assert [%{"user" => %{"name" => "Ann"}}] = writer["posts"]
      refute_keys(writer, ["secret"])

      assert {:ok, reader} = call(PreloadExceptMCP, "get_reader", %{"id" => 1})
      refute_keys(reader, ["secret", "posts"])
    end

    test "only show fields named in only:" do
      args = %{"id" => 1, "include" => ["posts"]}
      assert {:ok, user} = call(PreloadOnlyMCP, "get_user", args)

      assert user == %{
               "id" => 1,
               "name" => "Ann",
               "posts" => [%{"id" => 1, "title" => "T"}]
             }

      assert {:ok, %{"posts" => [%{"id" => 1} = post]}} = call(PreloadOnlyMCP, "get_writer", args)
      assert map_size(post) == 1

      assert {:ok, user} = call(PreloadOnlyMCP, "get_user", %{"id" => 1})
      assert user == %{"id" => 1, "name" => "Ann"}
    end

    test "are filtered by field_authorize" do
      assert {:ok, %{"posts" => [%{"title" => "T"}]} = user} =
               call(PreloadAuthMCP, "get_user", %{"id" => 1})

      refute_keys(user, ["secret", "salary"])

      assert {:ok, %{"posts" => [%{"salary" => 5}], "salary" => 100}} =
               call(PreloadAuthMCP, "get_user", %{"id" => 1}, @admin)
    end
  end

  defmodule CustomerMCP do
    use Ectomancer, name: "customer", version: "1.0.0"

    expose(Customer, as: :nested, only: [:id, :name, :contact], preload: [orders: :tags])

    expose(Customer,
      as: :plain,
      except: [:secret],
      field_authorize: fn _actor, field -> field != :tags end,
      scope: fn query, _actor -> select(query, [c], map(c, [:id, :name, :secret, :tags])) end
    )

    expose(Customer, as: :writer, actions: [:create], authorize: :none, except: [:secret])
  end

  describe "a schema with other kinds of fields" do
    setup do
      contact = %Address{street: "Main", secret: "S1"}
      TestRepo.insert!(%Customer{name: "Cy", tags: "T1", secret: "S1", contact: contact})
      TestRepo.insert!(%Order{title: "O", customer_id: 1})
      TestRepo.insert!(%Tag{label: "L", order_id: 1})
      :ok
    end

    test "a preloaded association does not reveal a field with the same name" do
      assert {:ok, customer} = call(CustomerMCP, "get_nested", %{"id" => 1})
      assert customer["orders"] == [%{"id" => 1, "tags" => [%{"id" => 1}]}]
      refute Map.has_key?(customer, "tags")
    end

    test "an embedded schema from a custom type is part of the row" do
      assert {:ok, %{"contact" => %{"street" => "Main"}}} =
               call(CustomerMCP, "get_nested", %{"id" => 1})
    end

    test "rows that a scope selects as plain maps are filtered" do
      row = %{"id" => 1, "name" => "Cy"}
      assert {:ok, [^row]} = call(CustomerMCP, "list_plains", %{})
      assert {:ok, %{"data" => [^row]}} = call(CustomerMCP, "list_plains", %{"limit" => 1})
      assert {:ok, ^row} = call(CustomerMCP, "get_plain", %{"id" => 1})
    end

    test "errors on virtual fields and associations are still reported with except:" do
      for {name, message} <- [{"orders", "are still open"}, {"password", "can't be blank"}] do
        field = String.capitalize(name)
        assert {:error, error} = call(CustomerMCP, "create_writer", %{"name" => name})
        assert [%{field: ^field, message: ^message}] = error.data.errors
      end
    end
  end

  defmodule CountryMCP do
    use Ectomancer, name: "country", version: "1.0.0"
    expose(Country, actions: [:batch_create, :batch_update], authorize: :none)
  end

  test "batch_create still accepts a key that the client chooses" do
    assert {:ok, %{"total" => 1}} =
             call(CountryMCP, "batch_create_countries", %{
               "records" => [%{"code" => "LT", "name" => "Lithuania"}]
             })
  end

  describe "filters" do
    setup do
      TestRepo.query!("UPDATE fp_users SET logged_in = 1, is_not = 'x' WHERE id = 1")
      TestRepo.query!("UPDATE fp_users SET logged_in = 0, is_not = 'y' WHERE id = 2")
      TestRepo.insert!(%User{name: "Nil"})
      :ok
    end

    defp names(result) do
      assert {:ok, rows} = result
      Enum.map(rows, & &1["name"])
    end

    test "a field whose name ends like an operator is matched exactly" do
      server = server(:ExceptMCP)
      assert names(call(server, "list_users", %{"logged_in" => true})) == ["Ann"]
      assert names(call(server, "list_users", %{"logged_in_not" => true})) == ["Bob"]
      assert names(call(server, "list_users", %{"is_not" => "x"})) == ["Ann"]
      assert names(call(server, "list_users", %{"is_not_not" => "x"})) == ["Bob"]
      assert names(call(server, "list_users", %{"is_not_in" => ["y"]})) == ["Bob"]
      assert names(call(server, "list_users", %{"name_in" => ["Ann"]})) == ["Ann"]
    end

    test "on a field denied by field_authorize are refused" do
      for args <- [%{"salary_gt" => 150}, %{"salary" => 200}, %{"salary_in" => ["200"]}] do
        assert {:error, %{code: -32_602, message: message}} =
                 call(server(:AuthMCP), "list_users", args)

        assert message =~ "salary"
        assert {:error, _} = call(server(:BothMCP), "list_users", args)
      end

      assert names(call(server(:AuthMCP), "list_users", %{"salary_gt" => 150}, @admin)) == ["Bob"]
    end

    test "that cannot be applied are refused instead of returning every row" do
      server = server(:ExceptMCP)

      for args <- [
            %{"secret" => "S1"},
            %{"secret_contains" => "S"},
            %{"nam" => "Ann"},
            %{"logged_in_gt" => true},
            %{"include_deleted" => true},
            %{"include" => ["posts"]}
          ] do
        assert {:error, %{code: -32_602}} = call(server, "list_users", args)

        frame = Frame.new(%{ectomancer_actor: @user})

        unless Map.has_key?(args, "include_deleted") or Map.has_key?(args, "logged_in_gt") do
          tool = Module.concat(server, Tool.ListUsers)
          assert {:error, %{code: -32_602}, _} = tool.execute(args, frame)
        end
      end
    end

    test "with a value the operator does not support are refused" do
      for args <- [
            %{"id_in" => "1"},
            %{"id_in" => nil},
            %{"name_contains" => nil},
            %{"name_icontains" => []},
            %{"salary_gt" => nil},
            %{"nonsense" => 1},
            %{"nonsense_gt" => 1}
          ] do
        [{key, _}] = Map.to_list(args)
        assert Ectomancer.Repo.list(User, args) == {:error, {:invalid_filter, key}}
      end
    end
  end

  describe "limits" do
    setup do
      TestRepo.insert_all(User, for(i <- 1..120, do: %{name: "u#{i}"}))
      :ok
    end

    test "are never negative or above the maximum" do
      for {limit, count} <- [{-1, 0}, {0, 0}, {5, 5}, {1000, 100}] do
        assert {:ok, %{"data" => data, "pagination" => pagination}} =
                 call(server(:ExceptMCP), "list_users", %{"limit" => limit, "offset" => -5})

        assert length(data) == count
        assert %{"limit" => ^count, "offset" => 0} = pagination
      end

      assert {:ok, rows} = Ectomancer.Repo.list(User, %{})
      assert length(rows) == 100
      assert {:ok, %{data: []}} = Ectomancer.Repo.list(User, %{}, limit: -1)
      assert {:ok, %{data: rows}} = Ectomancer.Repo.list(User, %{}, limit: nil)
      assert length(rows) == 100
    end

    test "hold when max_limit is not a number" do
      on_exit(fn -> Application.delete_env(:ectomancer, :max_limit) end)

      for value <- [nil, :infinity, "500", -1] do
        Application.put_env(:ectomancer, :max_limit, value)
        assert {:ok, %{data: rows}} = Ectomancer.Repo.list(User, %{"limit" => 1000})
        assert length(rows) == 100
      end
    end

    test "hold for batches when batch_size is not a number" do
      ids = Enum.map(1..101, &(&1 + 1000))

      for size <- [nil, :infinity, -1] do
        assert {:error, {:batch_size_exceeded, 100}} =
                 Ectomancer.Repo.batch_destroy(User, %{"ids" => ids}, batch_size: size)
      end
    end
  end

  describe "options that cannot be understood" do
    defp compile_expose(schema \\ User, opts) do
      Code.eval_quoted(
        quote do
          defmodule unquote(Module.concat(__MODULE__, "M#{System.unique_integer([:positive])}")) do
            use Ectomancer, name: "bad", version: "1.0.0"
            @rule &Rules.salary/2
            _ = @rule
            expose(unquote(schema), unquote(opts))
          end
        end
      )
    end

    test "do not compile" do
      for opts <- [
            [field_authorize: false],
            [field_authorize: :admin],
            [field_authorize: quote(do: Ectomancer.FieldProtectionTest.Rules)],
            [field_authorize: quote(do: fn field -> field != :salary end)],
            [field_authorize: quote(do: &Ectomancer.FieldProtectionTest.Rules.salary/3)],
            [field_authorize: quote(do: @rule)],
            [field_authorize: {Ectomancer.FieldProtectionTest.Rules, :salary}],
            [field_authorize: quote(do: {Ectomancer.FieldProtectionTest.Rules, :salary, []})],
            [field_authorize: quote(do: %{salary: false})],
            [except: ["secret"]],
            [only: ["name"]],
            [except: :secret],
            [soft_delete: true],
            [soft_delete: :name],
            [soft_delete: :removed_at]
          ] do
        assert_raise ArgumentError, fn -> compile_expose(opts) end
      end
    end

    test "soft_delete: does not accept a field that destroy would ignore" do
      for opts <- [
            [actions: [:list, :destroy], authorize: :none, soft_delete: :removed_at],
            [actions: [:list, :destroy], authorize: :none, soft_delete: true]
          ] do
        assert_raise ArgumentError, ~r/deleted_at/, fn -> compile_expose(Trash, opts) end
      end

      assert compile_expose(Trash, actions: [:list], soft_delete: false)
    end

    defmodule NoRuleMCP do
      use Ectomancer, name: "no-rule", version: "1.0.0"
      expose(User, field_authorize: Ectomancer.FieldProtectionTest.Rules.no_rule())
    end

    test "fail the call when they are only known at runtime" do
      assert {:error, %{message: "Tool execution failed"}} = call(NoRuleMCP, "list_users", %{})
      assert {:error, _} = call(NoRuleMCP, "get_user", %{"id" => 1})
    end
  end
end
