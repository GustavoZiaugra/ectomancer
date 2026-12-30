if Code.ensure_loaded?(Phoenix.Socket.Transport) do
  defmodule Ectomancer.Plug.WebSocket do
    @moduledoc """
    WebSocket transport for Ectomancer via `Phoenix.Socket.Transport`.

    Provides bidirectional JSON-RPC communication over WebSocket, with
    Anubis session management for tool execution and actor propagation.

    ## Phoenix Router Integration

    In your endpoint:

        socket "/mcp/ws", Ectomancer.Plug.WebSocket,
          server: MyApp.MCP,
          websocket: [connect_info: [:x_headers, :uri, :peer_data, :user_agent]]

    The `connect_info` option controls what HTTP request metadata is available
    during the WebSocket handshake for actor extraction.

    ## Actor Extraction

    Actor extraction for WebSocket differs from HTTP — there is no `Plug.Conn`.
    The configured `actor_from` function receives a map with the following keys
    when invoked from a WebSocket connection:

      - `:params` — query params from the WebSocket URL
      - `:connect_info` — configured connection info (`:x_headers`, `:uri`, etc.)

    Example of a module that handles both HTTP and WebSocket:

        defmodule MyApp.MCPAuth do
          def actor(%Plug.Conn{} = conn) do
            conn |> Ectomancer.Plug.extract_bearer_token() |> verify()
          end

          # From the x-mcp-token header, or ?token= for clients that cannot set headers
          def actor(%{params: params, connect_info: connect_info}) do
            headers = Map.new(connect_info[:x_headers] || [])
            verify(headers["x-mcp-token"] || params["token"])
          end

          defp verify(nil), do: {:error, :unauthorized}

          defp verify(token) do
            case MyApp.Auth.verify_token(token) do
              {:ok, user} -> user
              _ -> {:error, :unauthorized}
            end
          end
        end

        # config/config.exs
        config :ectomancer, actor_from: &MyApp.MCPAuth.actor/1

    `:x_headers` only contains headers whose names start with `x-`, so the
    `authorization` header is not available.

    If no `actor_from` is configured, the actor defaults to `nil`.

    ## Rejecting connections

    When `actor_from` returns `{:error, reason}`, the connection is refused with
    HTTP 403 before any MCP message is processed. Any other value is the actor.

    ## Timeouts

    A request that takes longer than 30 seconds is answered with a JSON-RPC error, and the
    connection stays open. The tool is not stopped, and the next requests wait for it. The
    `:request_timeout` option of the server changes the limit:

        {MyApp.MCP, transport: {:streamable_http, start: true}, request_timeout: 60_000}
    """

    @behaviour Phoenix.Socket.Transport

    require Anubis.MCP.Message
    require Logger

    alias Anubis.MCP.Error
    alias Anubis.MCP.ID
    alias Anubis.MCP.Message
    alias Anubis.Server.Supervisor, as: ServerSupervisor

    @doc false
    @impl Phoenix.Socket.Transport
    def child_spec(_opts), do: :ignore

    @doc false
    @impl Phoenix.Socket.Transport
    def drainer_spec(_opts), do: :ignore

    @impl Phoenix.Socket.Transport
    def connect(state) do
      server = resolve_server(state)

      if is_nil(server) do
        Logger.error(
          "Ectomancer.Plug.WebSocket requires a server module. " <>
            "Configure it via config :ectomancer, :ws_server, MyApp.MCP"
        )

        {:error, :missing_server_option}
      else
        case extract_actor(state) do
          # Phoenix answers 403 instead of opening the socket
          {:error, reason} -> {:error, reason}
          actor -> {:ok, initial_state(server, actor, state)}
        end
      end
    end

    defp initial_state(server, actor, state) do
      %{
        server: server,
        actor: actor,
        session_pid: nil,
        timeout: 30_000,
        params: Map.get(state, :params) || %{},
        connect_info: Map.get(state, :connect_info) || %{}
      }
    end

    @impl Phoenix.Socket.Transport
    def init(state) do
      session_id = ID.generate_session_id()
      session_config = ServerSupervisor.get_session_config(state.server)

      session_opts = [
        session_id: session_id,
        server_module: state.server,
        # Not an atom: one per connection would eventually fill the atom table
        name: {:via, Registry, {Ectomancer.SessionRegistry, {state.server, session_id}}},
        transport: session_config.transport,
        session_idle_timeout: session_config.session_idle_timeout || 1_800_000,
        timeout: session_config.timeout || 30_000,
        task_supervisor: session_config.task_supervisor,
        task_store: Map.get(session_config, :task_store)
      ]

      case Anubis.Server.Supervisor.start_session(state.server, session_opts) do
        {:ok, pid} ->
          timeout = session_config.timeout || 30_000
          {:ok, %{state | session_pid: pid, timeout: timeout}}

        {:error, {:already_started, pid}} ->
          timeout = session_config.timeout || 30_000
          {:ok, %{state | session_pid: pid, timeout: timeout}}

        {:error, reason} ->
          Logger.error("Ectomancer.WebSocket: failed to start session: #{inspect(reason)}")
          {:stop, reason, state}
      end
    end

    @impl Phoenix.Socket.Transport
    def handle_in({message, opts}, state) when is_binary(message) and is_list(opts) do
      case Message.decode(message) do
        {:ok, messages} -> messages |> Enum.flat_map(&dispatch(&1, state)) |> reply(state)
        {:error, reason} -> message |> decode_error(reason) |> reply(state)
      end
    end

    # Returns the frames to send back. Only requests are answered: JSON-RPC does
    # not allow a reply to a notification or to a response.
    defp dispatch(decoded, state) when Message.is_request(decoded) do
      request = {:mcp_request, decoded, build_context(state)}

      case GenServer.call(state.session_pid, request, state.timeout) do
        {:ok, response} when is_binary(response) -> [response]
        {:ok, nil} -> []
        {:error, error} -> [encode_error(error, decoded["id"])]
      end
    catch
      # The session goes on: it finishes the call and then handles the next messages
      :exit, {:timeout, _call} ->
        [timeout_error(state.timeout, decoded["id"])]
    end

    defp dispatch(decoded, state) do
      type = if Message.is_notification(decoded), do: :mcp_notification, else: :mcp_response
      GenServer.cast(state.session_pid, {type, decoded, build_context(state)})
      []
    end

    defp decode_error(message, reason) do
      case Jason.decode(message) do
        {:ok, %{"method" => _} = notification} when not is_map_key(notification, "id") -> []
        {:ok, %{"id" => id}} when is_binary(id) or is_integer(id) -> [encode_error(reason, id)]
        _ -> [encode_error(reason, nil)]
      end
    end

    defp reply([], state), do: {:ok, state}

    defp reply([frame | rest], state) do
      # A callback can only return one frame; handle_info/2 pushes the others
      Enum.each(rest, &send(self(), {:mcp_notification, &1}))
      {:reply, :ok, {:text, frame}, state}
    end

    @impl Phoenix.Socket.Transport
    def handle_info({:mcp_notification, message}, state) do
      {:push, {:text, message}, state}
    end

    def handle_info(_message, state) do
      {:ok, state}
    end

    @impl Phoenix.Socket.Transport
    def terminate(_reason, %{session_pid: pid}) when is_pid(pid) do
      # Otherwise the session would stay up until its idle timeout
      GenServer.stop(pid, :normal, 5_000)
      :ok
    catch
      :exit, _reason -> :ok
    end

    def terminate(_reason, _state), do: :ok

    defp resolve_server(_state) do
      Application.get_env(:ectomancer, :ws_server)
    end

    defp extract_actor(state) do
      case Application.get_env(:ectomancer, :actor_from) do
        nil ->
          nil

        fun when is_function(fun, 1) ->
          info = %{
            params: Map.get(state, :params) || %{},
            connect_info: Map.get(state, :connect_info) || %{},
            transport: :websocket
          }

          fun.(info)

        _ ->
          nil
      end
    end

    defp build_context(state) do
      %{
        assigns: %{ectomancer_actor: state.actor},
        type: :websocket,
        req_headers: [],
        query_params: state.params || %{},
        auth: nil
      }
    end

    defp timeout_error(timeout, id) do
      Logger.warning("Ectomancer.WebSocket: a request took more than #{timeout} ms")
      message = "The request took more than #{timeout} ms"

      :internal_error
      |> Error.protocol(%{message: message})
      |> Error.build_json_rpc(id)
      |> Jason.encode!()
    end

    defp encode_error(reason, id) do
      error =
        if reason in [:parse_error, :invalid_request, :method_not_found],
          do: Error.protocol(reason),
          else: Error.wrap_reason(reason)

      error |> Error.build_json_rpc(id) |> Jason.encode!()
    end
  end
end
