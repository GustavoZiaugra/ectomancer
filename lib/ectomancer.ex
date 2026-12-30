defmodule Ectomancer do
  @moduledoc """
  Ectomancer - Add an AI brain to your Phoenix app.

  Automatically exposes your Ecto schemas as MCP (Model Context Protocol) tools,
  making your Phoenix app conversationally operable by Claude and other LLMs.

  ## Quick Start

  1. Create your MCP module:

      defmodule MyApp.MCP do
        use Ectomancer,
          name: "my-app-mcp",
          version: "1.0.0"

        # Expose Ecto schemas as MCP tools
        expose MyApp.Accounts.User,
          actions: [:list, :get, :create, :update],
          authorize: fn actor, _action ->
            actor != nil && actor.role == :admin
          end

        # Custom tools with authorization
        tool :admin_stats do
          description "Get admin statistics"
          
          authorize fn actor, _action ->
            actor != nil && actor.role == :admin
          end

          handle fn _params, _actor ->
            {:ok, %{users: 100, revenue: 5000}}
          end
        end

        # Expose Phoenix routes as MCP tools (read-only GET routes).
        # Your router pipelines and controller plugs run for every call.
        expose_routes MyAppWeb.Router, methods: ["GET"]
        # Generates: get_users, get_user, etc.

        # Mutating routes (POST/PUT/PATCH/DELETE) require authorization:
        expose_routes MyAppWeb.Router,
          methods: ["POST", "PUT", "PATCH", "DELETE"],
          authorize: fn actor, _action -> actor != nil && actor.role == :admin end
        # Generates: post_users, put_user, delete_user, etc.
      end

  2. Add to your router:

      forward "/mcp", Ectomancer.Plug, server: MyApp.MCP

  3. Configure actor extraction:

      # config/config.exs
      config :ectomancer,
        repo: MyApp.Repo,
        actor_from: &MyApp.MCPAuth.actor/1

  `MyApp.MCPAuth` is a module of your app, see [Actor Extraction](#module-actor-extraction).

  ## Available Macros

  - `tool/2` - Define custom MCP tools with params and authorization
  - `expose/2` - Auto-generate CRUD tools from Ecto schemas
  - `expose_routes/1` - Auto-generate tools from Phoenix router routes
  - `expose_oban_jobs/0` - Auto-generate Oban job management tools (requires Oban)
  - `resource/2` - Define custom MCP resources with URI templates, MIME types, and handlers
  - `prompt/2` - Define MCP prompt templates with typed arguments and message callbacks
  - `authorize/1` - Add authorization to tools and resources (use inside their block)

  ## Authorization

  Ectomancer provides flexible authorization:

  ### Inline Function
      authorize fn actor, action ->
        actor != nil && actor.role == :admin
      end

  ### Policy Module
      authorize with: MyApp.Policies.UserPolicy

  ### Whole Server
      use Ectomancer, authorize: MyApp.Policies.GlobalPolicy

  This applies to schemas and their metadata, custom tools, routes and Oban tools. It
  does not apply to custom resources and prompts: give each resource its own
  `authorize`. Prompts have no authorization. Anubis components that you write and register yourself have to
  check the actor themselves.

  ### Public Access
      authorize :none

  ## Actor Access in Tools

  The handler of a `tool` receives the actor as its second argument. Anubis components
  that you write yourself find it in frame.assigns:

      defmodule MyApp.MCP.MyTool do
        def execute(params, frame) do
          actor = frame.assigns[:ectomancer_actor]
          # Use actor for authorization...
        end
      end

  ## Actor Extraction

  Ectomancer extracts the actor (the user/entity making the request) from the Plug
  connection and threads it through the system automatically. Here's how it flows:

  ### 1. Configuration

  Write a function that receives the `Plug.Conn` struct and returns the actor (or
  `{:error, reason}` to reject), and point `actor_from` to it:

      defmodule MyApp.MCPAuth do
        def actor(%Plug.Conn{} = conn) do
          conn |> Ectomancer.Plug.extract_bearer_token() |> verify()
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

  Use a `&Module.function/1` capture, not `fn conn -> ... end`: `mix release` cannot
  store anonymous functions from `config/config.exs`, and structs such as `%Plug.Conn{}`
  are not available there.

  If no `actor_from` is configured, the actor defaults to `nil` (unauthenticated).

  ### 2. Extraction (Plug layer)

  `Ectomancer.Plug.extract_actor/1` calls your `actor_from` function on every
  incoming request. If the function returns `{:error, reason}`, the request is
  rejected with HTTP 401 before reaching any MCP tools.

  ### 3. Threading (MCP frame)

  The extracted actor is placed into `conn.assigns[:ectomancer_actor]`. Anubis MCP
  propagates this into `frame.assigns[:ectomancer_actor]` for every tool call
  within that session — you never need to re-extract it.

  ### 4. Authorization

  Tool handlers and expose-generated CRUD tools receive the actor automatically:

      # Custom tool
      tool :my_tool do
        authorize fn actor, action -> actor != nil end

        handle fn params, actor, scope ->
          # actor is the user/entity from actor_from
          {:ok, %{message: "Hello, \#{actor.name}"}}
        end
      end

      # Exposed schema (authorization configured separately)
      expose MyApp.User, authorize: fn actor, action ->
        actor.role == :admin
      end

  ### Extraction Flow Summary

  | Layer | Location | What happens |
  |-------|----------|-------------|
  | Config | `config :ectomancer, actor_from: ...` | User provides extraction function |
  | Plug | `Ectomancer.Plug.call/2` | Calls `extract_actor(conn)` |
  | Assigns | `conn.assigns[:ectomancer_actor]` | Actor stored in connection |
  | Frame | `frame.assigns[:ectomancer_actor]` | Anubis propagates to tool context |
  | Tool | `execute(params, frame)` | Actor accessible via `frame.assigns` |
  | Handler | `handle(params, actor, scope)` | Actor passed as 2nd argument |
  | Authorization | `Authorization.check/3` | Actor + action checked against policy |
  """

  @doc """
  Returns the version of Ectomancer.
  """
  def version do
    Application.spec(:ectomancer, :vsn) |> to_string()
  end

  @doc """
  Generates the child specification for the Anubis transport supervisor.

  Use in your application's supervision tree to start the transport backend
  required by the Ectomancer plug:

      # In your application.ex
      children = [
        Ectomancer.child_spec(MyApp.MCP, transports: [:streamable_http]),
        MyAppWeb.Endpoint
      ]

  ## Options

    * `:transports` — a single transport atom or a one-element list (required).
      Supported values: `:streamable_http`.

  One transport is supported per server module. `anubis_mcp` registers
  process names derived from the server module, so starting two transports for
  the same server collides. Use a dedicated server module per transport when
  you need to serve multiple transports.
  """
  @spec child_spec(module(), keyword()) :: {module(), keyword()}
  def child_spec(server, opts) do
    case Keyword.get(opts, :transports) do
      nil ->
        raise ArgumentError,
              "Ectomancer.child_spec/2 requires the :transports option, " <>
                "e.g. `Ectomancer.child_spec(MyApp.MCP, transports: [:streamable_http])`"

      transports when is_list(transports) and length(transports) > 1 ->
        raise ArgumentError,
              "Ectomancer.child_spec/2 supports a single transport per server module. " <>
                "anubis_mcp 1.14+ starts one transport supervisor per server and registers " <>
                "process names derived from the server module, so two transports for the " <>
                "same server collide. Use a dedicated server module per transport, e.g. " <>
                "`Ectomancer.child_spec(MyApp.MCP, transports: [:streamable_http])`."

      transports when is_list(transports) ->
        case transports do
          [transport] -> child_spec_for_transport(server, transport)
          [] -> raise ArgumentError, "Ectomancer.child_spec/2 :transports must not be empty."
        end

      transport ->
        child_spec_for_transport(server, transport)
    end
  end

  defp child_spec_for_transport(server, :streamable_http) do
    {server, transport: {:streamable_http, start: true}}
  end

  defp child_spec_for_transport(_server, :sse) do
    raise ArgumentError,
          "The :sse transport was removed in Ectomancer 3.0. " <>
            "anubis_mcp 2.0 dropped the deprecated HTTP+SSE transport " <>
            "(MCP 2024-11-05). Use :streamable_http instead, e.g. " <>
            "`Ectomancer.child_spec(MyApp.MCP, transports: [:streamable_http])`."
  end

  defp child_spec_for_transport(_server, transport) do
    raise ArgumentError,
          "Unsupported transport #{inspect(transport)} in Ectomancer.child_spec/2. " <>
            "Supported transports: :streamable_http."
  end

  @doc false
  defmacro __using__(opts) do
    global_auth =
      opts |> Ectomancer.Authorization.expand_option(__CALLER__) |> Keyword.get(:authorize)

    # Raises for options it does not understand, also when no tool uses them
    Ectomancer.Authorization.parse_server_config(global_auth)
    Ectomancer.store_global_auth(__CALLER__.module, global_auth)

    quote do
      # Has to run before the hook of `Anubis.Server`, which collects the components
      @before_compile Ectomancer

      use Anubis.Server,
        name: Keyword.get(unquote(opts), :name, "ectomancer-server"),
        version: Keyword.get(unquote(opts), :version, "0.1.0"),
        capabilities: [:tools, :resources, :prompts]

      Module.register_attribute(__MODULE__, :ectomancer_resources, accumulate: true)

      @after_compile Ectomancer

      @ectomancer_rate_limit Ectomancer.RateLimiter.parse_limit!(
                               unquote(Keyword.get(opts, :rate_limit))
                             )

      @doc false
      def __ectomancer_rate_limit__, do: @ectomancer_rate_limit

      import Ectomancer.Tool, only: [tool: 2, authorize: 1]
      import Ectomancer.Resource, only: [resource: 2]
      import Ectomancer.Prompt, only: [prompt: 2]
      import Ectomancer.Expose, only: [expose: 1, expose: 2]
      import Ectomancer.RouteIntrospection, only: [expose_routes: 1, expose_routes: 2]
      import Ectomancer.ObanBridge, only: [expose_oban_jobs: 0, expose_oban_jobs: 1]
    end
  end

  @doc false
  def store_global_auth(module, auth) do
    :persistent_term.put({:ectomancer_global_auth, module}, auth)
  end

  @doc false
  def fetch_global_auth(module) do
    :persistent_term.get({:ectomancer_global_auth, module}, nil)
  end

  @doc false
  def delete_global_auth(module) do
    :persistent_term.erase({:ectomancer_global_auth, module})
  end

  @doc false
  defmacro __before_compile__(env) do
    resources = Module.get_attribute(env.module, :ectomancer_resources)

    if resources == [] do
      quote do
        :ok
      end
    else
      # The same schema can be exposed twice, with different actions
      resources = resources |> Enum.uniq() |> Enum.reverse()

      quote do
        # Not `Resource.Schemas`, which is the module of a custom `resource :schemas`
        defmodule Resource.EctomancerSchemas do
          use Anubis.Server.Component,
            type: :resource,
            uri: "ectomancer://schemas",
            name: "schemas",
            mime_type: "application/json"

          @moduledoc "Available Schemas"

          def description, do: "Lists the schemas in this Ectomancer server that you can use"

          def read(_params, frame) do
            actor = frame.assigns[:ectomancer_actor]

            schemas_list =
              for {access, entry} <- unquote(Macro.escape(resources)),
                  access.allowed?(actor),
                  do: entry

            {:reply,
             %Anubis.Server.Response{
               type: :resource,
               contents: %{"text" => Jason.encode!(%{"schemas" => schemas_list})}
             }, frame}
          end
        end

        Anubis.Server.component(Resource.EctomancerSchemas)
      end
    end
  end

  @doc false
  def __after_compile__(env, _bytecode) do
    Ectomancer.delete_global_auth(env.module)
  end
end
