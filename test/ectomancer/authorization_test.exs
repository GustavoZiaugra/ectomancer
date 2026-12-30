defmodule Ectomancer.AuthorizationTest do
  use ExUnit.Case

  alias Ectomancer.Authorization

  describe "check/3" do
    test "returns :ok for :none authorization" do
      assert :ok = Authorization.check(nil, :list, handler: :none)
      assert :ok = Authorization.check(%{}, :get, handler: nil)
    end

    test "returns :ok for inline function returning true" do
      handler = fn _actor, _action -> true end
      assert :ok = Authorization.check(%{}, :list, handler: handler)
    end

    test "returns error for inline function returning false" do
      handler = fn _actor, _action -> false end

      assert {:error, "Unauthorized access to list"} =
               Authorization.check(%{}, :list, handler: handler)
    end

    test "returns :ok for function returning {:ok, true}" do
      handler = fn _actor, _action -> {:ok, true} end
      assert :ok = Authorization.check(%{}, :list, handler: handler)
    end

    test "returns error for function returning {:ok, false}" do
      handler = fn _actor, _action -> {:ok, false} end

      assert {:error, "Unauthorized access to list"} =
               Authorization.check(%{}, :list, handler: handler)
    end

    test "returns error for function returning {:error, reason}" do
      handler = fn _actor, _action -> {:error, "Custom error"} end
      assert {:error, "Custom error"} = Authorization.check(%{}, :list, handler: handler)
    end

    test "works with policy module implementing authorize/2" do
      defmodule TestPolicy2 do
        def authorize(actor, _action) do
          if actor.role == :admin, do: :ok, else: {:error, "Not admin"}
        end
      end

      assert :ok = Authorization.check(%{role: :admin}, :list, handler: TestPolicy2)

      assert {:error, "Not admin"} =
               Authorization.check(%{role: :user}, :list, handler: TestPolicy2)
    end

    test "works with policy module implementing authorize/3" do
      defmodule TestPolicy3 do
        def authorize(actor, _action, _opts) do
          if actor.role == :admin, do: :ok, else: {:error, "Not admin"}
        end
      end

      assert :ok = Authorization.check(%{role: :admin}, :list, handler: TestPolicy3)

      assert {:error, "Not admin"} =
               Authorization.check(%{role: :user}, :list, handler: TestPolicy3)
    end

    test "returns error for missing policy module" do
      assert {:error, "Policy module NonExistent not found"} =
               Authorization.check(%{}, :list, handler: NonExistent)
    end

    test "returns error for policy without authorize function" do
      defmodule NoAuthPolicy do
      end

      assert {:error, message} = Authorization.check(%{}, :list, handler: NoAuthPolicy)
      assert message =~ "does not implement authorize"
    end

    test "cascades parent authorization" do
      parent_handler = fn actor, _action -> actor.role == :admin end
      child_handler = fn actor, _action -> actor.active == true end

      # Both pass
      assert :ok =
               Authorization.check(%{role: :admin, active: true}, :list,
                 handler: child_handler,
                 parent_auth: [handler: parent_handler]
               )

      # Parent fails
      assert {:error, "Unauthorized access to list"} =
               Authorization.check(%{role: :user, active: true}, :list,
                 handler: child_handler,
                 parent_auth: [handler: parent_handler]
               )

      # Child fails
      assert {:error, "Unauthorized access to list"} =
               Authorization.check(%{role: :admin, active: false}, :list,
                 handler: child_handler,
                 parent_auth: [handler: parent_handler]
               )
    end

    test "enforces every level for each combination of results" do
      scope = fn name -> fn _, _ -> {:ok, :scoped, &(&1 ++ [name])} end end
      allow = fn _, _ -> true end
      deny = fn _, _ -> {:error, "no"} end

      check = fn parent, child ->
        case Authorization.check(nil, :list, handler: child, parent_auth: [handler: parent]) do
          {:ok, :scoped, scope} -> {:scoped, scope.([])}
          result -> result
        end
      end

      assert check.(allow, allow) == :ok
      assert check.(allow, scope.(:child)) == {:scoped, [:child]}
      assert check.(allow, deny) == {:error, "no"}

      assert check.(scope.(:parent), nil) == {:scoped, [:parent]}
      assert check.(scope.(:parent), allow) == {:scoped, [:parent]}
      assert check.(scope.(:parent), scope.(:child)) == {:scoped, [:parent, :child]}
      assert check.(scope.(:parent), deny) == {:error, "no"}

      assert check.(deny, allow) == {:error, "no"}
      assert check.(deny, scope.(:child)) == {:error, "no"}
      assert check.(deny, deny) == {:error, "no"}
    end

    test "enforces more than two levels" do
      levels = [handler: fn _, _ -> true end, parent_auth: [handler: fn _, _ -> false end]]

      assert {:error, _} =
               Authorization.check(nil, :list, handler: fn _, _ -> true end, parent_auth: levels)
    end

    test "a policy module only allows with :ok or a scope" do
      defmodule AnyResultPolicy do
        def authorize(actor, _action), do: actor.result
      end

      check = &Authorization.check(%{result: &1}, :list, handler: AnyResultPolicy)

      assert check.(:ok) == :ok
      assert {:ok, :scoped, _} = check.({:ok, :scoped, & &1})

      for result <- [true, false, nil, {:ok, false}, {:ok, :scoped, :no_function}, :other] do
        assert {:error, _} = check.(result)
      end
    end

    test "returns :ok when parent authorization passes and no child" do
      parent_handler = fn actor, _action -> actor.role == :admin end

      assert :ok =
               Authorization.check(%{role: :admin}, :list,
                 handler: nil,
                 parent_auth: [handler: parent_handler]
               )
    end

    test "returns error for invalid handler type" do
      assert {:error, message} = Authorization.check(%{}, :list, handler: "string")
      assert message =~ "Invalid authorization handler"
    end
  end

  describe "enabled?/1" do
    test "returns false for nil handler" do
      refute Authorization.enabled?(handler: nil)
    end

    test "returns false for :none handler" do
      refute Authorization.enabled?(handler: :none)
    end

    test "returns true for function handler" do
      assert Authorization.enabled?(handler: fn _, _ -> true end)
    end

    test "returns true for module handler" do
      assert Authorization.enabled?(handler: SomeModule)
    end

    test "returns true when parent auth is enabled" do
      refute Authorization.enabled?(handler: nil, parent_auth: [handler: nil])
      assert Authorization.enabled?(handler: nil, parent_auth: [handler: fn _, _ -> true end])
    end
  end

  describe "any_allowed?/3" do
    defp any_allowed?(handlers) do
      checks = Enum.map(handlers, &{[:list], [handler: &1]})
      Ectomancer.Authorization.any_allowed?(:actor, checks, "a test")
    end

    @tag capture_log: true
    test "refuses when a policy raises, throws or exits, and still tries the others" do
      for handler <- [
            fn _, _ -> raise "oops" end,
            fn _, _ -> throw(:oops) end,
            fn _, _ -> exit(:noproc) end
          ] do
        refute any_allowed?([handler])
        assert any_allowed?([handler, fn _, _ -> true end])
      end

      refute any_allowed?([])
    end
  end

  test "a function that returns :ok, as many calls do by accident, refuses" do
    assert {:error, _} = Ectomancer.Authorization.check(1, :list, handler: fn _, _ -> :ok end)
  end

  test "the denied event names the handler that refused" do
    test = self()
    id = make_ref()
    event = [:ectomancer, :authorization, :denied]
    notify = fn _event, _, metadata, _ -> send(test, {:denied, metadata.handler}) end
    :telemetry.attach(id, event, notify, nil)
    on_exit(fn -> :telemetry.detach(id) end)

    refuse = fn _, _ -> false end
    allow = fn _, _ -> true end
    scope = fn _, _ -> {:ok, :scoped, & &1} end

    for {opts, handler} <- [
          {[handler: allow, parent_auth: [handler: refuse]], refuse},
          {[handler: refuse, parent_auth: [handler: allow]], refuse},
          {[handler: scope, scopes: false], scope}
        ] do
      assert {:error, _} = Ectomancer.Authorization.check(1, :list, opts)
      assert_received {:denied, name}
      assert name == inspect(handler)
      refute_received {:denied, _}
    end
  end
end
