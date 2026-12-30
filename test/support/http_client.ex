defmodule Ectomancer.HTTPClient do
  @moduledoc """
  Drives an Ectomancer server through `Ectomancer.Plug`, the way an MCP client does.

  Start the server first, with
  `start_supervised!({server, transport: {:streamable_http, start: true}})`.
  """

  import Plug.Conn
  import Plug.Test

  @doc "Initializes a session. Request headers are sent with every request."
  def connect(server, headers \\ []) do
    client = %{
      opts: Ectomancer.Plug.init(server: server),
      headers: headers,
      session_id: nil
    }

    conn =
      post(client, %{
        "jsonrpc" => "2.0",
        "id" => 0,
        "method" => "initialize",
        "params" => %{
          "protocolVersion" => "2025-03-26",
          "capabilities" => %{},
          "clientInfo" => %{"name" => "ex_unit", "version" => "0.1"}
        }
      })

    [session_id] = get_resp_header(conn, "mcp-session-id")
    client = %{client | session_id: session_id}
    post(client, %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})
    client
  end

  @doc "Calls a tool and returns the decoded JSON-RPC response."
  def call_tool(client, name, arguments \\ %{}) do
    request(client, "tools/call", %{"name" => name, "arguments" => arguments})
  end

  @doc "Reads a resource and returns the decoded JSON-RPC response."
  def read_resource(client, uri), do: request(client, "resources/read", %{"uri" => uri})

  @doc "Sends any request and returns the decoded JSON-RPC response."
  def request(client, method, params \\ %{}) do
    message = %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}
    client |> post(message) |> Map.fetch!(:resp_body) |> decode()
  end

  # The response is plain JSON or a stream with one event
  defp decode("{" <> _ = json), do: Jason.decode!(json)

  defp decode(stream) do
    [_, json] = Regex.run(~r/^data: (.+)$/m, stream)
    Jason.decode!(json)
  end

  defp post(client, body) do
    session = if client.session_id, do: [{"mcp-session-id", client.session_id}], else: []

    :post
    |> conn("/mcp", Jason.encode!(body))
    |> put_headers([
      {"content-type", "application/json"},
      {"accept", "application/json, text/event-stream"}
      | session ++ client.headers
    ])
    |> Ectomancer.Plug.call(client.opts)
  end

  defp put_headers(conn, headers) do
    Enum.reduce(headers, conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
  end
end
