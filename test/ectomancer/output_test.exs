defmodule Ectomancer.OutputTest do
  use ExUnit.Case, async: true

  alias Ectomancer.Output

  # Optional dependencies' structs are matched by name, which the compiler does
  # not check, so a typo would only show up as wrong output.
  test "encodes decimals as strings" do
    for number <- ["1.50", "-0.001", "1E+10", "NaN"] do
      decimal = Decimal.new(number)
      assert Jason.decode!(Output.encode!(%{n: decimal})) == %{"n" => Decimal.to_string(decimal)}
    end
  end

  test "drops Ecto metadata and associations that are not loaded" do
    data = %{
      meta: %Ecto.Schema.Metadata{},
      posts: %Ecto.Association.NotLoaded{__field__: :posts},
      name: "Ada"
    }

    assert Jason.decode!(Output.encode!(data)) == %{
             "meta" => nil,
             "posts" => nil,
             "name" => "Ada"
           }

    assert Output.filter_fields(data, [:name]).posts == nil
  end

  defmodule DoubleSendController do
    def show(conn, _params) do
      conn |> Plug.Conn.send_resp(200, "first") |> Plug.Conn.send_resp(200, "second")
    end
  end

  test "a controller that sends twice is reported as sent" do
    assert Ectomancer.RouteIntrospection.execute_route(
             "GET",
             "/",
             DoubleSendController,
             :show,
             %{}
           ) ==
             {:ok, "Response sent"}
  end
end
