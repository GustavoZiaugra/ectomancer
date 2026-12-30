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

    tool :slow do
      description("Takes a while")
      param(:ms, :integer, required: true)

      handle(fn %{"ms" => ms}, _actor ->
        Process.sleep(ms)
        {:ok, "slept"}
      end)
    end
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :ectomancer

    socket("/mcp/ws", Ectomancer.Plug.WebSocket, websocket: [check_origin: false])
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
    assert tools |> Enum.map(& &1["name"]) |> Enum.sort() == ["broken", "slow", "whoami"]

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

  test "refuses the connection when actor_from returns an error" do
    Application.put_env(:ectomancer, :actor_from, &actor_from_token/1)

    assert WebSocket.connect(%{params: %{}}) == {:error, :unauthorized}
    assert {:ok, %{actor: %{id: 1}}} = WebSocket.connect(%{params: %{"token" => "valid"}})
  end

  test "the endpoint answers 403 when actor_from returns an error" do
    Application.put_env(:ectomancer, :actor_from, &actor_from_token/1)
    Application.put_env(:ectomancer, Endpoint, server: false)
    on_exit(fn -> Application.delete_env(:ectomancer, Endpoint) end)
    start_supervised!(Endpoint)

    refused = upgrade("/mcp/ws/websocket")
    assert refused.status == 403
    refute refused.state == :upgraded

    assert upgrade("/mcp/ws/websocket?token=valid").state == :upgraded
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

  test "answers a tool call that takes too long with an error and keeps the session" do
    state = %{open_session() | timeout: 50}
    response = request(state, 2, "tools/call", %{name: "slow", arguments: %{ms: 300}})

    assert %{"id" => 2, "error" => %{"code" => -32_603, "data" => %{"message" => text}}} =
             response

    assert text =~ "50 ms"

    assert %{"message" => "hi"} = call_whoami(%{state | timeout: 5_000}, 3)
    refute_received _late_reply
  end

  test "still ends the connection when the session is gone" do
    state = open_session()
    GenServer.stop(state.session_pid)
    message = ~s({"jsonrpc":"2.0","id":2,"method":"ping"})

    assert {:noproc, _} = catch_exit(WebSocket.handle_in({message, opcode: :text}, state))
  end

  test "answers messages it cannot accept with a JSON-RPC error" do
    state = open_session()

    for {message, code, id} <- [
          {~s({"jsonrpc":"2.0","id":7,"method":"no/such"}), -32_601, 7},
          {~s({"jsonrpc":"2.0","id":"abc","method":"no/such"}), -32_601, "abc"},
          {~s({"jsonrpc":"2.0","id":8,"method":"tools/call","params":{}}), -32_600, 8},
          {~s({"id":9,"method":"tools/list"}), -32_600, 9},
          {~s({"jsonrpc":"2.0","id":{"a":1},"method":"ping"}), -32_600, nil},
          {~s([{"jsonrpc":"2.0","id":10,"method":"ping"}]), -32_600, nil},
          {"42", -32_600, nil},
          {"{nope", -32_700, nil}
        ] do
      assert %{"jsonrpc" => "2.0", "error" => error, "id" => ^id} = send_frame(state, message)
      assert %{"code" => ^code, "message" => text} = error
      assert is_binary(text)
    end

    assert %{"message" => "hi"} = call_whoami(state, 11)
  end

  test "does not answer notifications or responses" do
    state = open_session()

    for message <- [
          ~s({"jsonrpc":"2.0","method":"notifications/initialized"}),
          ~s({"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":99}}),
          ~s({"jsonrpc":"2.0","method":"notifications/no_such"}),
          ~s({"jsonrpc":"2.0","id":99,"result":{}}),
          ~s({"jsonrpc":"2.0","id":99,"error":{"code":-32603,"message":"failed"}})
        ] do
      assert WebSocket.handle_in({message, opcode: :text}, state) == {:ok, state}
    end

    refute_received {:mcp_notification, _}
    assert %{"message" => "hi"} = call_whoami(state, 2)
  end

  test "hands notifications to the session" do
    state = open_session()
    :erlang.trace(state.session_pid, true, [:receive])

    message = ~s({"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":99}})
    WebSocket.handle_in({message, opcode: :text}, state)

    assert_receive {:trace, _, :receive,
                    {:"$gen_cast",
                     {:mcp_notification, %{"method" => "notifications/cancelled"}, _context}}}
  end

  test "answers every request in a frame" do
    state = open_session()
    frame = Enum.map_join(2..4, "\n", &~s({"jsonrpc":"2.0","id":#{&1},"method":"ping"}))

    assert %{"id" => 2, "result" => %{}} = send_frame(state, frame)

    for id <- 3..4 do
      assert_received {:mcp_notification, _} = message
      assert {:push, {:text, body}, ^state} = WebSocket.handle_info(message, state)
      assert %{"id" => ^id, "result" => %{}} = Jason.decode!(body)
    end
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

  defp actor_from_token(%{params: %{"token" => "valid"}}), do: %{id: 1}
  defp actor_from_token(_info), do: {:error, :unauthorized}

  defp upgrade(path) do
    conn = Plug.Test.conn(:get, path)

    headers = [
      {"host", "www.example.com"},
      {"connection", "upgrade"},
      {"upgrade", "websocket"},
      {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="},
      {"sec-websocket-version", "13"}
    ]

    Endpoint.call(%{conn | req_headers: headers}, Endpoint.init([]))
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
    assert WebSocket.handle_in({notification, opcode: :text}, state) == {:ok, state}
    state
  end

  defp call_whoami(state, id) do
    response = request(state, id, "tools/call", %{name: "whoami", arguments: %{message: "hi"}})
    [%{"text" => text}] = response["result"]["content"]
    Jason.decode!(text)
  end

  defp request(state, id, method, params \\ %{}) do
    send_frame(state, Jason.encode!(%{jsonrpc: "2.0", id: id, method: method, params: params}))
  end

  defp send_frame(state, frame) do
    assert {:reply, :ok, {:text, response}, ^state} =
             WebSocket.handle_in({frame, opcode: :text}, state)

    Jason.decode!(response)
  end
end
