if Code.ensure_loaded?(Plug) do
  defmodule Ectomancer.RouteIntrospection.Dispatcher do
    @moduledoc false
    # Sends one in-process request through a Phoenix router and keeps at most
    # `limit` bytes of the response body. Nothing goes over the network.

    @behaviour Plug.Conn.Adapter

    alias Plug.Conn.Adapter

    # The response is kept in the dictionary of the process that runs the request,
    # so it is still known when the action crashes after sending it.
    @response {__MODULE__, :response}

    # Not a loopback address: plugs that trust local requests must not trust these.
    @peer %{address: {0, 0, 0, 0}, port: 0, ssl_cert: nil}

    @host "www.example.com"

    @type response :: %{
            status: Plug.Conn.status(),
            headers: Plug.Conn.headers(),
            body: binary(),
            size: non_neg_integer()
          }

    @doc """
    Builds the request.

    `request_path` must already be percent-encoded. `query` is an encoded query
    string and `body` a map to send as JSON, or `nil`.
    """
    @spec conn(String.t(), String.t(), String.t(), map() | nil, pos_integer()) :: Plug.Conn.t()
    def conn(method, request_path, query, body, limit) do
      {req_body, req_headers} =
        if body, do: {Jason.encode!(body), [{"content-type", "application/json"}]}, else: {"", []}

      body_params = if body, do: Jason.decode!(req_body), else: %{}

      conn =
        Plug.Conn.fetch_query_params(%Plug.Conn{
          adapter: {__MODULE__, %{method: method, req_body: req_body, limit: limit}},
          host: @host,
          method: method,
          path_info: String.split(request_path, "/", trim: true),
          port: 80,
          query_string: query,
          remote_ip: @peer.address,
          req_headers: req_headers,
          request_path: request_path,
          scheme: :http
        })

      %{
        conn
        | body_params: body_params,
          params: Map.merge(conn.query_params, body_params)
      }
    end

    @doc """
    Calls the router in its own process and returns the response it sent.

    The process keeps messages and process state left by the application (locale,
    tenant, CSRF token) away from the MCP session, which serves later calls. It ends
    with the caller, which Anubis stops when the client cancels the call.
    """
    @spec dispatch(Plug.Conn.t(), module()) ::
            {:ok, response()} | :not_sent | {:crash, atom(), term(), Exception.stacktrace()}
    def dispatch(conn, router) do
      parent = self()
      tag = make_ref()
      callers = [parent | Process.get(:"$callers", [])]

      {pid, monitor} =
        spawn_monitor(fn ->
          Process.put(:"$callers", callers)
          stop_with(parent)
          send(parent, {tag, run(conn, router)})
        end)

      receive do
        {^tag, result} ->
          Process.demonitor(monitor, [:flush])
          result

        {:DOWN, ^monitor, :process, ^pid, reason} ->
          {:crash, :exit, reason, []}
      end
    end

    # Not a link, because a crash of the application must not stop the caller
    defp stop_with(parent) do
      request = self()

      spawn(fn ->
        request_monitor = Process.monitor(request)
        parent_monitor = Process.monitor(parent)

        receive do
          {:DOWN, ^request_monitor, :process, _pid, _reason} -> :ok
          {:DOWN, ^parent_monitor, :process, _pid, _reason} -> Process.exit(request, :kill)
        end
      end)
    end

    defp run(conn, router) do
      conn |> router.call(router.init([])) |> send_prepared()

      case Process.get(@response) do
        nil -> :not_sent
        response -> {:ok, response}
      end
    catch
      kind, reason -> crash_result(unwrap(kind, reason, __STACKTRACE__), Process.get(@response))
    end

    # Web servers send a response that was set with resp/3 but not sent
    defp send_prepared(%Plug.Conn{state: :set} = conn), do: Plug.Conn.send_resp(conn)
    defp send_prepared(result), do: result

    defp unwrap(_kind, %Plug.Conn.WrapperError{} = error, _stack),
      do: {error.kind, error.reason, error.stack}

    defp unwrap(kind, reason, stack), do: {kind, reason, stack}

    # The first response stands when the application sends a second one, and when
    # it does not expect that a stream can be closed.
    defp crash_result({:error, %Plug.Conn.AlreadySentError{}, _stack}, %{} = response),
      do: {:ok, response}

    defp crash_result(_crash, %{closed: true} = response), do: {:ok, response}
    defp crash_result({kind, reason, stack}, _response), do: {:crash, kind, reason, stack}

    ## Plug.Conn.Adapter

    @impl true
    def send_resp(payload, status, headers, body) do
      body = IO.iodata_to_binary(body)
      respond(payload, status, headers, take(body, payload.limit), byte_size(body))
    end

    @impl true
    def send_file(payload, status, headers, path, offset, length) do
      available = max(File.stat!(path).size - offset, 0)
      size = if length == :all, do: available, else: min(length, available)

      {:ok, data} =
        File.open!(path, [:read, :binary, :raw], fn device ->
          with :eof <- :file.pread(device, offset, min(size, payload.limit)), do: {:ok, ""}
        end)

      respond(payload, status, headers, data, size)
    end

    @impl true
    def send_chunked(payload, status, headers), do: respond(payload, status, headers, "", 0)

    @impl true
    def chunk(%{limit: limit}, chunk) do
      chunk = IO.iodata_to_binary(chunk)
      %{body: body, size: size} = response = Process.get(@response)
      size = size + byte_size(chunk)
      body = body <> take(chunk, limit - byte_size(body))
      Process.put(@response, %{response | body: body, size: size, closed: size > limit})

      # Like a client that disconnects, so that endless streams end.
      if size > limit, do: {:error, :closed}, else: :ok
    end

    @impl true
    def read_req_body(%{req_body: body} = payload, opts) do
      data = take(body, Keyword.get(opts, :length, 8_000_000))
      rest = binary_part(body, byte_size(data), byte_size(body) - byte_size(data))
      {if(rest == "", do: :ok, else: :more), data, %{payload | req_body: rest}}
    end

    @impl true
    def push(_payload, _path, _headers), do: {:error, :not_supported}

    @impl true
    def inform(_payload, _status, _headers), do: {:error, :not_supported}

    @impl true
    def upgrade(_payload, _protocol, _opts), do: {:error, :not_supported}

    @impl true
    def get_peer_data(_payload), do: @peer

    @impl true
    def get_sock_data(_payload), do: Map.take(@peer, [:address, :port])

    @impl true
    def get_ssl_data(_payload), do: nil

    @impl true
    def get_http_protocol(_payload), do: :"HTTP/1.1"

    defp respond(payload, status, headers, body, size) do
      {body, size} = if payload.method == "HEAD", do: {"", 0}, else: {body, size}
      send(self(), Adapter.already_sent())

      Process.put(@response, %{
        status: status,
        headers: headers,
        body: body,
        size: size,
        closed: false
      })

      {:ok, nil, payload}
    end

    defp take(binary, limit), do: binary_part(binary, 0, min(byte_size(binary), limit))
  end
end
