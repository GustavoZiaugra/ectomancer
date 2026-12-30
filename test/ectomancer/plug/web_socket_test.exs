defmodule Ectomancer.Plug.WebSocketTest do
  @moduledoc """
  Runs MCP conversations through the WebSocket transport callbacks against a
  real Anubis supervisor, so changes in `anubis_mcp` or `phoenix` that break
  the session handshake are caught here.
  """
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias Ectomancer.Plug.WebSocket

  defmodule SocketMCP do
    use Ectomancer, name: "socket-mcp", version: "1.0.0"

    tool :whoami do
      description("Return the message and the current actor")
      param(:message, :string, required: true)

      handle(fn %{"message" => message}, actor ->
        {:ok, %{message: message, actor: actor && actor.id}}
      end)
    end

    tool :broken do
      description("Always fails")
      handle(fn _params, _actor -> {:error, "it broke"} end)
    end
  end

  setup do
    previous =
      for key <- [:ws_server, :actor_from], do: {key, Application.fetch_env(:ectomancer, key)}

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:ectomancer, key, value)
        {key, :error} -> Application.delete_env(:ectomancer, key)
      end)
    end)

    Application.put_env(:ectomancer, :ws_server, SocketMCP)
    Application.delete_env(:ectomancer, :actor_from)
    start_supervised!(Ectomancer.child_spec(SocketMCP, transports: [:streamable_http]))
    :ok
  end

  test "initializes a session, lists tools and calls one" do
    state = open_session()

    assert %{"tools" => tools} = request(state, 2, "tools/list")["result"]
    assert tools |> Enum.map(& &1["name"]) |> Enum.sort() == ["broken", "whoami"]

    assert %{"message" => "hi", "actor" => nil} = call_whoami(state, 3)
  end

  test "passes the actor from the connection to the tool" do
    Application.put_env(:ectomancer, :actor_from, fn info ->
      send(self(), {:actor_from, info})
      %{id: info.params["user"]}
    end)

    state = open_session(params: %{"user" => "42"}, connect_info: %{user_agent: "test"})

    assert_received {:actor_from, info}

    assert info == %{
             params: %{"user" => "42"},
             connect_info: %{user_agent: "test"},
             transport: :websocket
           }

    assert %{"actor" => "42"} = call_whoami(state, 2)
  end

  test "keeps the actors of concurrent connections apart" do
    Application.put_env(:ectomancer, :actor_from, fn info -> %{id: info.params["user"]} end)

    alice = open_session(params: %{"user" => "alice"})
    bob = open_session(params: %{"user" => "bob"})

    refute alice.session_pid == bob.session_pid
    assert %{"actor" => "alice"} = call_whoami(alice, 2)
    assert %{"actor" => "bob"} = call_whoami(bob, 2)
  end

  test "answers failed and unknown tool calls without ending the session" do
    state = open_session()

    for {id, name} <- [{2, "broken"}, {3, "no_such_tool"}] do
      response = request(state, id, "tools/call", %{name: name, arguments: %{}})
      assert %{"id" => ^id, "error" => %{"code" => code}} = response
      assert is_integer(code)
    end

    assert %{"message" => "hi"} = call_whoami(state, 4)
  end

  test "answers invalid JSON with an error frame" do
    state = open_session()

    assert {:reply, :ok, {:text, body}, ^state} =
             WebSocket.handle_in({"{nope", opcode: :text}, state)

    assert %{"error" => "Invalid JSON", "id" => nil} = Jason.decode!(body)
  end

  test "pushes server notifications and ignores other messages" do
    state = open_session()

    assert WebSocket.handle_info({:mcp_notification, "{}"}, state) ==
             {:push, {:text, "{}"}, state}

    assert WebSocket.handle_info(:unrelated, state) == {:ok, state}
    assert WebSocket.terminate(:closed, state) == :ok
  end

  test "stops the session when the socket closes" do
    state = open_session()
    ref = Process.monitor(state.session_pid)

    assert WebSocket.terminate(:closed, state) == :ok
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}

    # The session may already be gone, or may never have started
    assert WebSocket.terminate(:closed, state) == :ok
    assert WebSocket.terminate(:closed, %{state | session_pid: nil}) == :ok
  end

  test "does not create atoms for each connection" do
    # The first connections load modules, which creates atoms
    for _ <- 1..3, do: open_session()
    before = :erlang.system_info(:atom_count)
    for _ <- 1..50, do: open_session()

    # Leaves room for unrelated processes; one atom per connection would add 50
    assert :erlang.system_info(:atom_count) - before < 25
  end

  defp open_session(connection \\ []) do
    {:ok, state} = connection |> Map.new() |> WebSocket.connect()
    {:ok, state} = WebSocket.init(state)

    response =
      request(state, 1, "initialize", %{
        protocolVersion: "2025-06-18",
        capabilities: %{},
        clientInfo: %{name: "test", version: "1.0.0"}
      })

    assert response["result"]["serverInfo"]["name"] == "socket-mcp"

    notification = Jason.encode!(%{jsonrpc: "2.0", method: "notifications/initialized"})
    WebSocket.handle_in({notification, opcode: :text}, state)
    state
  end

  defp call_whoami(state, id) do
    response = request(state, id, "tools/call", %{name: "whoami", arguments: %{message: "hi"}})
    [%{"text" => text}] = response["result"]["content"]
    Jason.decode!(text)
  end

  defp request(state, id, method, params \\ %{}) do
    message = Jason.encode!(%{jsonrpc: "2.0", id: id, method: method, params: params})

    {:reply, :ok, {:text, response}, ^state} =
      WebSocket.handle_in({message, opcode: :text}, state)

    Jason.decode!(response)
  end
end
