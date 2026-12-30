defmodule Ectomancer.FieldAuthTest do
  use Ectomancer.DataCase,
    schemas: [Ectomancer.FieldAuthTest.User]

  alias Ectomancer.TestRepo

  defmodule User do
    use Ecto.Schema

    schema "field_auth_users" do
      field(:email, :string)
      field(:name, :string)
      field(:password_hash, :string)
      field(:salary, :integer)
      timestamps()
    end
  end

  defmodule AdminMCP do
    use Ectomancer, name: "field-auth-admin", version: "1.0.0"

    expose(User,
      actions: [:list, :get],
      field_authorize: fn _actor, _field -> true end
    )
  end

  defmodule UserMCP do
    use Ectomancer, name: "field-auth-user", version: "1.0.0"

    expose(User,
      actions: [:list, :get],
      field_authorize: fn actor, field ->
        if field in [:password_hash, :salary] do
          actor.role == :admin
        else
          true
        end
      end
    )
  end

  setup do
    Application.put_env(:ectomancer, :repo, TestRepo)
    Ectomancer.DataCase.create_table_for_schema!(User)

    Ectomancer.DataCase.insert!(User, %{
      email: "admin@test.com",
      name: "Admin User",
      password_hash: "admin_secret",
      salary: 100_000
    })

    Ectomancer.DataCase.insert!(User, %{
      email: "user@test.com",
      name: "Regular User",
      password_hash: "user_secret",
      salary: 50_000
    })

    on_exit(fn ->
      Application.delete_env(:ectomancer, :repo)
    end)

    :ok
  end

  describe "Ectomancer.FieldAuth.filter_fields/3" do
    test "returns all fields when auth_fn returns true for all" do
      user = %User{email: "a@b.com", name: "Test", password_hash: "secret", salary: 100}
      result = Ectomancer.FieldAuth.filter_fields(user, %{}, fn _, _ -> true end)
      assert result.email == "a@b.com"
      assert result.password_hash == "secret"
      assert result.salary == 100
    end

    test "filters out sensitive fields" do
      user = %User{email: "a@b.com", name: "Test", password_hash: "secret", salary: 100}

      result =
        Ectomancer.FieldAuth.filter_fields(user, %{role: :user}, fn actor, field ->
          if field in [:password_hash, :salary], do: actor.role == :admin, else: true
        end)

      assert result.email == "a@b.com"
      assert result.name == "Test"
      refute Map.has_key?(result, :password_hash)
      refute Map.has_key?(result, :salary)
    end

    test "admin sees all fields" do
      user = %User{email: "a@b.com", name: "Test", password_hash: "secret", salary: 100}

      result =
        Ectomancer.FieldAuth.filter_fields(user, %{role: :admin}, fn actor, field ->
          if field in [:password_hash, :salary], do: actor.role == :admin, else: true
        end)

      assert result.email == "a@b.com"
      assert result.password_hash == "secret"
      assert result.salary == 100
    end

    test "works with lists" do
      users = [
        %User{email: "a@b.com", password_hash: "s1", salary: 100},
        %User{email: "c@d.com", password_hash: "s2", salary: 200}
      ]

      result =
        Ectomancer.FieldAuth.filter_fields(users, %{role: :user}, fn actor, field ->
          if field in [:password_hash, :salary], do: actor.role == :admin, else: true
        end)

      assert length(result) == 2

      Enum.each(result, fn u ->
        assert u.email
        refute Map.has_key?(u, :password_hash)
        refute Map.has_key?(u, :salary)
      end)
    end

    test "nil auth_fn returns data unchanged" do
      user = %User{email: "a@b.com"}
      assert Ectomancer.FieldAuth.filter_fields(user, %{}, nil) == user
    end

    test "invalid auth_fn (not arity-2 function) raises" do
      user = %User{email: "a@b.com"}

      for invalid <- [fn x -> x end, :not_a_fn, false] do
        assert_raise ArgumentError, fn ->
          Ectomancer.FieldAuth.filter_fields(user, %{}, invalid)
        end

        assert_raise ArgumentError, fn ->
          Ectomancer.FieldAuth.field_allowed?(%{}, :email, invalid)
        end
      end
    end

    test "filters batch results and nested records" do
      user = %User{email: "a@b.com", salary: 100}
      batch = %{succeeded: [%{status: :ok, record: user}], failed: [], total: 1}

      result = Ectomancer.FieldAuth.filter_fields(batch, %{}, fn _, field -> field == :email end)
      assert result == %{batch | succeeded: [%{status: :ok, record: %{email: "a@b.com"}}]}
    end

    test "filters the input and errors of failed batch records" do
      failed = %{
        status: :error,
        input: %{"email" => "a", "salary" => 1, "address" => %{"salary" => 1, "email" => "b"}},
        errors: %{email: ["is invalid"], salary: ["is invalid"], base: ["is odd"]}
      }

      batch = %{succeeded: [], failed: [failed, %{failed | errors: :not_found}], total: 2}

      assert %{failed: [first, second]} =
               Ectomancer.FieldAuth.filter_fields(batch, %{}, fn _, field -> field != :salary end)

      assert first.input == %{"email" => "a", "address" => %{"email" => "b"}}
      assert first.errors == %{email: ["is invalid"], base: ["is odd", "is invalid"]}
      assert second.errors == :not_found
    end

    test "plain map returns data unchanged" do
      map = %{email: "a@b.com", secret: "x"}
      assert Ectomancer.FieldAuth.filter_fields(map, %{}, fn _, _ -> false end) == map
    end

    test "primitives return data unchanged" do
      assert Ectomancer.FieldAuth.filter_fields("string", %{}, fn _, _ -> false end) == "string"
      assert Ectomancer.FieldAuth.filter_fields(42, %{}, fn _, _ -> false end) == 42
      assert Ectomancer.FieldAuth.filter_fields(nil, %{}, fn _, _ -> false end) == nil
    end
  end

  describe "expose macro with field_authorize" do
    test "admin MCP generates tools with field_authorize" do
      assert {:module, _} = Code.ensure_loaded(AdminMCP.Tool.ListUsers)
      assert {:module, _} = Code.ensure_loaded(AdminMCP.Tool.GetUser)
    end

    test "user MCP generates tools with field_authorize" do
      assert {:module, _} = Code.ensure_loaded(UserMCP.Tool.ListUsers)
      assert {:module, _} = Code.ensure_loaded(UserMCP.Tool.GetUser)
    end
  end

  describe "tool execution with field_authorize" do
    test "admin sees sensitive fields" do
      frame = %{assigns: %{ectomancer_actor: %{role: :admin}}}
      {:reply, response, _frame} = UserMCP.Tool.GetUser.execute(%{"id" => 1}, frame)
      text = response.content |> List.first() |> Map.get("text")
      assert text =~ "password_hash"
      assert text =~ "salary"
    end

    test "regular user does not see sensitive fields" do
      frame = %{assigns: %{ectomancer_actor: %{role: :user}}}
      {:reply, response, _frame} = UserMCP.Tool.GetUser.execute(%{"id" => 1}, frame)
      text = response.content |> List.first() |> Map.get("text")
      refute text =~ "password_hash"
      refute text =~ "salary"
      assert text =~ "admin@test.com"
    end

    test "list respects field_authorize" do
      frame = %{assigns: %{ectomancer_actor: %{role: :user}}}
      {:reply, response, _frame} = UserMCP.Tool.ListUsers.execute(%{}, frame)
      text = response.content |> List.first() |> Map.get("text")
      refute text =~ "password_hash"
      refute text =~ "salary"
      assert text =~ "user@test.com"
      assert text =~ "admin@test.com"
    end
  end
end
