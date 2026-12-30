# Ectomancer

[![CI](https://github.com/GustavoZiaugra/ectomancer/workflows/CI/badge.svg)](https://github.com/GustavoZiaugra/ectomancer/actions?query=workflow%3ACI)
[![Hex.pm](https://img.shields.io/hexpm/v/ectomancer)](https://hex.pm/packages/ectomancer)
[![Hex Docs](https://img.shields.io/badge/docs-hexpm-blue)](https://hexdocs.pm/ectomancer)
[![Downloads](https://img.shields.io/hexpm/dt/ectomancer)](https://hex.pm/packages/ectomancer)
[![License](https://img.shields.io/hexpm/l/ectomancer)](https://github.com/GustavoZiaugra/ectomancer/blob/main/LICENSE)

**Turn your Ecto schemas into a safe MCP server for Claude.**

Ectomancer exposes selected Ecto schemas as MCP tools, so Claude, Cursor, or any MCP client can query and update your Phoenix app's data using your existing authorization — not a database password.

![Ectomancer Demo](priv/demo.gif)

> 3 Ecto schemas → 15+ MCP tools. No hand-written tool definitions.

```bash
mix igniter.install ectomancer
```

[Try the demo](https://github.com/GustavoZiaugra/ectomancer_demo) · [Read the docs](https://hexdocs.pm/ectomancer) · [Watch the demo](#demo)

## Why Ectomancer

- **Safe by default** — `expose` is read-only (`list`/`get`); mutations require an explicit `authorize:`.
- **Your auth, not DB credentials** — actor threading and scopes flow through every tool call.
- **Ecto-native** — uses your existing schemas and associations. No SQL strings or duplicate models.
- **One command** — the Igniter installer adds the dependency, discovers schemas, patches your router, and wires the supervision tree.
- **Any MCP client** — Claude, Cursor, Codex, or your own client over Streamable HTTP or WebSocket.

## Why not just use a Postgres MCP?

| | Generic Postgres MCP | Hand-written MCP tools | Ectomancer |
|---|---|---|---|
| Access | DB credentials | Custom code | App-level, scoped |
| Auth | DB roles | You build it | Your existing actor/auth |
| Schema semantics | Raw SQL | Manual | Ecto schemas |
| Setup | Connection string | Days | One command |
| Blast radius | Whole database | Whatever you built | Only exposed schemas/actions |

> Don't give Claude your database password. Give it scoped tools that respect your app's authorization.

## Quick start

```elixir
defmodule MyApp.MCP do
  use Ectomancer, name: "myapp-mcp"

  expose MyApp.Accounts.User, actions: [:list, :get]
end
```

Add it to your supervision tree and router:

```elixir
# application.ex
children = [
  Ectomancer.child_spec(MyApp.MCP, transports: [:streamable_http]),
  MyAppWeb.Endpoint
]

# router.ex
forward "/mcp", Ectomancer.Plug, server: MyApp.MCP
```

See [Installation](#installation) for the one-command installer and full setup.

## Who it's for

- Phoenix apps with Ecto/Postgres and an internal admin, support, or analytics use case.
- Teams using Claude, Cursor, Codex, or another MCP client.
- Developers who want scoped app access, not a raw SQL console.

**Not for:** non-Elixir apps, teams that need a generic database MCP, or anyone looking for an unauthenticated public data API.

Using Ectomancer? [Add yourself to ADOPTERS.md](https://github.com/GustavoZiaugra/ectomancer/blob/main/ADOPTERS.md) — it helps other Phoenix developers see what is possible.

<details>
<summary>Full feature list</summary>

- **Schema → MCP tools** — auto-generates CRUD tools from `expose MyApp.Accounts.User`
- **Route introspection** — `expose_routes MyAppWeb.Router` turns HTTP endpoints into callable tools that run your router pipelines and controller plugs
- **Authorization system** — inline functions, policy modules, or action-specific rules
- **Fail-closed by default** — `expose` only enables read-only `list`/`get`; mutating actions require an `:authorize` option or an explicit `authorize: :none` opt-in, enforced at compile time (#139). The same guard covers mutating `expose_routes` routes and `expose_oban_jobs` `retry_job`/`cancel_job` tools
- **Write-time scope enforcement** — `scope:` now covers writes too: created/upserted rows (including nested `create` with `associations:`) are re-selected through the scope and rolled back when not visible, and updated rows are re-checked after the write (#174)
- **OAuth discovery** — `/.well-known/oauth-protected-resource` route helper and RFC 9728 `WWW-Authenticate` challenges for claude.ai custom connectors (#174)
- **Actor threading** — the current user flows through every tool call automatically
- **Custom tools** — `tool :search_users do ... end` with typed params
- **Upsert operations** — `upsert_{resource}` for insert-or-update workflows with conflict target and `on_conflict` control
- **Batch operations** — `batch_create`, `batch_update`, `batch_destroy` for transactional multi-record operations
- **Custom resources** — `resource :system_status do ... end` with URI templates, MIME types, and authorization
- **MCP Prompts** — `prompt :analyze_churn do ... end` for structured, parameterized prompt templates with argument validation
- **Rate limiting** — configurable token bucket per tool or globally
- **Multi-repo support** — expose schemas from different repos simultaneously
- **MCP Resources** — schemas auto-register at `ectomancer://schemas/{name}`, plus custom resources with URI templates, MIME types, and read handlers
- **Browser playground** — zero-dep HTML client at `priv/ectomancer.html`, no build step, [served by your app](#browser-playground)
- **Oban integration** — optional bridge for inspecting queue depth and workers
- **Interactive installer** — `mix ectomancer.setup` auto-discovers schemas and patches your project
- **Igniter installer** — `mix igniter.install ectomancer` auto-configures Ectomancer with schema selection, config files, router routes, and supervision tree

</details>

## Demo

The demo is a full Phoenix app with User, Post, and Comment schemas exposed as MCP tools over the Streamable HTTP transport.

*3 Ecto schemas → 15 MCP tools with zero boilerplate. Replay locally with `asciinema play priv/demo.cast`.*

The demo shows:
- **3 Ecto schemas** → **15+ MCP tools** (list, get, create, update, destroy + batch operations) with zero boilerplate
- **Advanced filtering** — `list_posts(title_contains: "MCP")` with automatic LIKE operators
- **Association support** — create posts linked to users through MCP tool calls
- **Real-time interaction** — query, create, and update records conversationally

Try it yourself:

```bash
git clone https://github.com/GustavoZiaugra/ectomancer_demo
cd ectomancer_demo
mix setup
mix phx.server
# Connect your MCP client to http://localhost:4000/mcp
```

## Installation

Add `ectomancer` to your dependencies:

```elixir
def deps do
  [
    {:ectomancer, "~> 3.0"}
  ]
end
```

Then run one of the installers:

### Option A: Igniter installer (recommended)

```bash
mix igniter.install ectomancer
```

This automatically:
1. Adds the `ectomancer` dependency
2. Checks for required dependencies (Ecto, Plug)
3. Discovers Ecto schemas in your project and prompts you to select which to expose
4. Generates an MCP module (`lib/my_app/mcp.ex`) exposing the selected schemas read-only (`list`/`get` tools); add an `:authorize` option to the generated `expose` calls to enable mutating actions
5. Configures Ectomancer in `config/config.exs`, with the repo of your project
6. Adds the route `/mcp` to your Phoenix router
7. Adds the Anubis supervisor to your application supervision tree

It shows all changes and asks before it writes them. When `ectomancer` is already a
dependency, run `mix ectomancer.install` instead, or `mix ectomancer.install --dry-run`
to only see the changes.

### Option B: Interactive setup

```bash
mix ectomancer.setup
```

An interactive wizard that does the same as above but runs as a standalone Mix task.

Both installers can run again: they add what is missing, and ask before they replace an
MCP module that you changed. When they cannot change a file, they print the code that you
have to add to it.

The generated `list`/`get` tools are public. Add an `:authorize` option or a scope before
you deploy them (see [Authorization](#authorization)). When you include the Oban bridge,
its `retry_job` and `cancel_job` tools refuse every call until you replace their rules.

**Umbrella projects:** add `ectomancer` and `plug` to the application that has your
schemas, and run the installer there (`cd apps/my_app`). It uses the config of the
umbrella and the router of `apps/my_app_web`.

**To remove Ectomancer,** run `mix ectomancer.teardown`. It takes out the route, the
supervisor child, the config, the MCP module (with your changes to it) and the
dependency. While other files still use the MCP module or Ectomancer, it keeps the module
and the dependency, and lists those files.

### Option C: Manual setup

```elixir
defmodule MyApp.MCP do
  use Ectomancer,
    name: "myapp-mcp",
    version: "0.1.0",
    authorize: MyApp.Policies.GlobalPolicy

  expose MyApp.Accounts.User,
    actions: [:list, :get, :create, :update]

  expose MyApp.Blog.Post,
    actions: [:list, :get]

  tool :search_users do
    description "Search users by email"
    param :query, :string, required: true
    param :limit, :integer

    # Optional params that the client did not send are not in the map
    handle fn %{"query" => q} = params, _actor ->
      {:ok, MyApp.Accounts.search_users(q, limit: params["limit"] || 10)}
    end
  end

  resource :system_status do
    description "Current system health metrics"
    uri "metrics://status"
    mime_type "application/json"

    read fn _params, _actor ->
      {uptime_ms, _} = :erlang.statistics(:wall_clock)
      {:ok, Jason.encode!(%{status: "healthy", uptime_ms: uptime_ms})}
    end
  end

  prompt :analyze_churn do
    description "Analyze user churn over a time period"
    argument :days, :integer, required: true, description: "Days to look back"
    argument :threshold, :float, default: 0.05, description: "Churn threshold"

    messages fn args ->
      [
        %{
          role: :user,
          content: %{
            type: :text,
            text: "Using the list_users and get_user tools, analyze churn over the last #{args["days"]} days with threshold #{args["threshold"]}."
          }
        }
      ]
    end
  end
end
```

Then start the MCP server by adding to your Application supervisor:

```elixir
children = [
  # ... other children ...
  {MyApp.MCP, transport: {:streamable_http, start: true}},
  MyAppWeb.Endpoint
]
```

And mount in your router:

```elixir
forward "/mcp", Ectomancer.Plug, server: MyApp.MCP
```

Do not send it through a pipeline with `plug :accepts, ["json"]`, such as the `:api`
pipeline of a new Phoenix app. MCP clients open the stream for server notifications
with `Accept: text/event-stream`, which that plug refuses with a 406.

Finally, tell Ectomancer who is calling. Write a function that gets the `Plug.Conn` and
returns the actor, or `{:error, reason}` to refuse the request:

```elixir
# lib/my_app/mcp_auth.ex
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
```

```elixir
# config/config.exs
config :ectomancer,
  repo: MyApp.Repo,
  actor_from: &MyApp.MCPAuth.actor/1
```

Use a `&Module.function/1` capture, not `fn conn -> ... end`: `mix release` cannot store
anonymous functions from `config/config.exs`, and your structs and `%Plug.Conn{}` are not
available there yet.

Done. Claude can now query your database through natural language at `/mcp`.

## Transports

Ectomancer supports two transport options. Streamable HTTP is the default and recommended transport.

> **Upgrading from 2.x?** The legacy SSE transport was removed in 3.0.
> `anubis_mcp` 2.0 dropped the deprecated HTTP+SSE transport and the MCP
> 2024-11-05 protocol version, so `transport: :sse` now raises. Point your MCP
> clients at the Streamable HTTP endpoint below (MCP 2025-03-26+).

### Transport Comparison

| Feature | Streamable HTTP | WebSocket |
|---------|----------------|-----------|
| MCP protocol | 2025-03-26+ | Any version |
| Status | **Recommended** | Available |
| Endpoints | Single (`forward`) | Phoenix socket |
| Server notifications | Yes (SSE streaming) | Stub (future) |
| Router method | `forward` | `socket` in endpoint |
| Actor extraction | Plug.Conn | map (see below) |

### Streamable HTTP (default)

```elixir
# Supervision
{MyApp.MCP, transport: {:streamable_http, start: true}}

# Router
forward "/mcp", Ectomancer.Plug, server: MyApp.MCP
```

### WebSocket

For bidirectional communication via WebSocket. Requires Phoenix's `socket` macro in your endpoint:

```elixir
# In lib/my_app/endpoint.ex
socket "/mcp/ws", Ectomancer.Plug.WebSocket,
  server: MyApp.MCP,
  websocket: [connect_info: [:x_headers, :uri, :peer_data]]
```

The server module is resolved from application config (not from socket-level options,
which Phoenix does not pass to transport callbacks):

```elixir
# In config/config.exs
config :ectomancer, :ws_server, MyApp.MCP
```

For a WebSocket connection, `actor_from` receives a map instead of a `Plug.Conn`. Add a
clause for it to the module from [Manual setup](#option-c-manual-setup):

```elixir
defmodule MyApp.MCPAuth do
  # HTTP
  def actor(%Plug.Conn{} = conn) do
    conn |> Ectomancer.Plug.extract_bearer_token() |> verify()
  end

  # WebSocket: from the x-mcp-token header, or ?token= for clients that cannot set headers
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
```

Phoenix only passes on headers whose names start with `x-`, so the `authorization` header
is not available here.

When `actor_from` returns `{:error, reason}`, HTTP requests get a 401 and WebSocket
connections are refused with a 403.

A request that takes longer than 30 seconds gets a JSON-RPC error, and the connection stays
open. The tool is not stopped, and the next requests wait for it. Change the limit with
`{MyApp.MCP, transport: {:streamable_http, start: true}, request_timeout: 60_000}` in your
supervision tree. For HTTP, pass `request_timeout:` to `Ectomancer.Plug`.

### Multiple Transports

One transport is supported per server module. `anubis_mcp` registers process
names derived from the server module, so starting two transports for the same
server collides. Use `Ectomancer.child_spec/2` (or a bare `{MyApp.MCP,
transport: {:streamable_http, start: true}}` entry) for a single transport:

```elixir
children = [
  Ectomancer.child_spec(MyApp.MCP, transports: [:streamable_http]),
  MyAppWeb.Endpoint
]
```

To serve multiple transports, define a dedicated server module per transport
and mount each in the router as shown above.

## Authorization

> **Read actions are public by default.** The fail-closed guard above covers
> mutations only: a bare `expose SomeSchema` generates `list_*`/`get_*` tools
> with **no authorization and no scope**, so any caller (including anonymous
> ones, when `actor_from` is unset) can read every row — across tenants, if any.
> Always add `authorize:` and/or `scope:` to every `expose` that touches
> multi-tenant or sensitive data. The installer scaffolds a reminder comment
> into the generated MCP module.

> **Fail-closed by default.** `expose` only generates read-only tools (`list`/`get`).
> Any mutating action (`create`, `update`, `destroy`, `restore`, `upsert`, and the
> batch variants) requires effective authorization: pass an `:authorize` option
> (function, policy module, or per-action rules) at the server or schema level, or
> explicitly opt in to public mutation with `authorize: :none`. If you expose a
> mutating action without either, compilation fails with a clear error — the old
> behavior silently produced an unauthenticated full-CRUD endpoint.
>
> The same guard applies to mutating `expose_routes` routes (everything except
> `GET`/`HEAD`/`OPTIONS`) and the mutating `expose_oban_jobs` tools (`retry_job`, `cancel_job`):
> each requires effective authorization or an explicit `authorize: :none`/`:public`
> opt-in, enforced at compile time. Read-only route and Oban tools are always allowed.

Three strategies, choose what fits:

| Style | Example | Use case |
|-------|---------|----------|
| **Inline** | `authorize fn actor, _ -> actor.role == :admin end` | Quick rules |
| **Policy module** | `authorize with: MyApp.Policies.UserPolicy` | Complex logic, reusable |
| **None** | `authorize :none` | Public endpoints |

An authorization option that Ectomancer does not understand, such as a misspelled
key, raises at compile time. So do two rules for the same thing, such as two
`authorize` in one tool.

Functions and policy modules receive the actor and the action. For `expose` this is
the exposed action (`:list`, `:get`, `:create`, `:destroy`, ...), for `expose_routes`
it follows the HTTP method (`:get`, `:create`, `:update`, `:destroy`), and for Oban
tools it is the name of the rule (`:list_queues`, `:cancel_job`, ...). For custom tools
it comes from the first word of the name: `delete_report` is `:destroy`, and a name
without a known word is `:execute`. See `Ectomancer.Authorization` for the full list.

### Global authorization

Set a policy for all tools of a server — it cascades to all schemas, custom tools, route introspection tools, and Oban tools:

```elixir
use Ectomancer,
  name: "myapp-mcp",
  authorize: fn actor, _ -> actor.role == :admin end
```

You can also use a policy module:

```elixir
use Ectomancer,
  name: "myapp-mcp",
  authorize: MyApp.Policies.GlobalPolicy
```

A schema or custom tool with its own `authorize` must pass both (cascading). When both
return a scope, both scopes are applied. Within a schema, an action-specific rule
replaces the schema's `all:` rule. `authorize: :none` on a schema and `authorize :none`
in a custom tool opt out of the global policy. An `authorize:` option on `expose_routes`
or `expose_oban_jobs` replaces the global policy.

A global policy can have rules per action too. They apply to every tool with that
action: `authorize: [all: MyApp.Policies.GlobalPolicy, get: :public]` also makes `GET`
routes and custom tools named `get_*` public.

> The global policy does **not** cover custom resources and prompts. Give each custom
> `resource` its own `authorize`. Prompts have no authorization.

> The resources at `ectomancer://schemas` describe the exposed schemas: field names and
> types, associations and actions, but no rows. A client can read the ones of the
> schemas whose tools it can use, that is, when the policies allow at least one action.
> When a schema is exposed twice under one name, the last `expose` decides.
> The names of all tools and resources, and the parameters of the tools, are listed for
> every client that can connect. `expose` with `resource: false` leaves a schema out.

> When a policy returns a scope (`{:ok, :scoped, fun}`), the generated CRUD tools apply
> it. Custom tools have to do it themselves: write the handler with three arguments,
> `handle fn params, actor, scope -> ... end`, and pass your query to `scope`, which is
> `nil` when there is none. Route tools, Oban tools and custom resources cannot apply a
> scope, so they refuse the call. Give `expose_routes` and `expose_oban_jobs` their own
> `authorize:` when the global policy returns scopes.

### Per-schema and per-action rules

Schema-level and action-specific rules work too:

```elixir
expose MyApp.Accounts.User,
  actions: [:list, :get, :create, :update],
  authorize: [
    list: :none,
    get: fn actor, _ -> actor != nil end,
    create: [with: MyApp.Policies.AdminPolicy],
    update: MyApp.Policies.UserPolicy
  ]
```

Use `all:` for the actions without a rule of their own. Without `all:` and without a
global policy, `list` and `get` are public unless they have a rule.

Oban tools support the same per-action patterns:

```elixir
expose_oban_jobs authorize: [
  list_queues: :none,
  retry_job: fn actor, _ -> actor.role == :admin end,
  cancel_job: fn actor, _ -> actor.role == :admin end
]
```

> Unlike `expose`, an Oban per-action `:none`/`:public` rule **overrides** a
> server-level policy rather than cascading to it. The macro always emits all five
> tools, so to keep reads public while locking down mutations, deny the mutating
> tools explicitly:
>
> ```elixir
> expose_oban_jobs authorize: [
>   retry_job: fn _actor, _action -> false end,
>   cancel_job: fn _actor, _action -> false end
> ]
> ```

Read-only tools (`list_oban_queues`, `get_queue_depth`, `list_stuck_jobs`) are
always allowed. `retry_job`/`cancel_job` are mutating and require authorization
— or an explicit opt-in:

```elixir
expose_oban_jobs(authorize: :none) # public mutation — explicit
```

`retry_job` and `cancel_job` do what `Oban.retry_all_jobs/2` and `Oban.cancel_job/2` do: a
discarded job gets another attempt, and a running job is stopped and stays in the database
as `cancelled`. Pass the name of your Oban instance if it has one:

```elixir
expose_oban_jobs(name: MyApp.Oban)
```

`expose_routes` guards mutating HTTP methods the same way — add `:authorize`,
or restrict with `methods: ["GET"]` for read-only exposure:

```elixir
expose_routes MyAppWeb.Router, methods: ["GET"] # read-only only

expose_routes MyAppWeb.Router,
  authorize: fn actor, _action -> actor.role == :admin end
```

Each route tool sends its request through your router, so router pipelines and
controller plugs run too and can refuse the call. They find the MCP actor in
`conn.assigns.ectomancer_actor`. The client's own headers, cookies and session are
not passed on, so let your authentication plug accept that assign:

```elixir
def fetch_current_user(conn, _opts) do
  case conn.assigns[:ectomancer_actor] do
    %MyApp.Accounts.User{} = user -> assign(conn, :current_user, user)
    _ -> fetch_current_user_from_session(conn)
  end
end
```

Tools take path parameters by name, query parameters in `query`, and the JSON body
of `POST`/`PUT`/`PATCH` routes in `body`. They return the status and the response
body, cut at `max_response_bytes:` (100,000 by default). A policy that returns a row
scope (`{:ok, :scoped, fun}`) refuses route tools, because a route cannot apply it. See
`Ectomancer.RouteIntrospection` for details.

### OAuth discovery (claude.ai custom connectors)

MCP clients that support OAuth discovery (claude.ai custom connectors) need two
things: an RFC 9728 protected-resource document and a `WWW-Authenticate`
challenge on unauthorized responses.

Serve the discovery document with the bundled plug:

```elixir
# In config/config.exs
config :ectomancer, :oauth_protected_resource, %{
  "resource" => "https://your-app.com/mcp",
  "authorization_servers" => ["https://auth.your-app.com"],
  "scopes_supported" => ["mcp"]
}

# In your router
get "/.well-known/oauth-protected-resource",
    Ectomancer.Plug.OAuthProtectedResource,
    []
```

To make 401 responses point clients at that document, configure the URL:

```elixir
config :ectomancer, :oauth,
  resource_metadata_url: "https://your-app.com/.well-known/oauth-protected-resource"
```

`Ectomancer.Plug` then emits
`WWW-Authenticate: Bearer resource_metadata="https://your-app.com/.well-known/oauth-protected-resource"`
on every 401. Without this config, 401 responses keep the plain JSON body (fine
for Claude Code with a static bearer token).

## Configuration

### Sources

```elixir
config :ectomancer, repo: MyApp.Repo
```

### Query limits

`list` results are capped to `100` rows per call by default. Raise (or lower)
the ceiling globally:

```elixir
config :ectomancer, max_limit: 500
```

A negative `limit` or `offset` counts as `0`.

The effective limit is always reported in the `pagination` metadata of a
paginated `list` response, so clients can see when a request was clamped.

### Actor extraction

```elixir
config :ectomancer, actor_from: &MyApp.MCPAuth.actor/1
```

The function receives the `Plug.Conn` and returns the actor or `{:error, reason}`. See
[Manual setup](#option-c-manual-setup) for an example, and [WebSocket](#websocket) for
WebSocket connections.

### Rate limiting

```elixir
config :ectomancer, :rate_limits,
  enabled: true,
  global: [max_requests: 100, time_window_ms: 60_000],
  per_tool: [search_users: [max_requests: 10, time_window_ms: 60_000]]
```

Add `per_actor: true` to a limit to count each actor separately. `use Ectomancer,
rate_limit: [max_requests: 100, time_window_ms: 60_000]` limits one server. A tool call
must be within every configured limit. Otherwise it gets the error code `-32029`.
Limits are counted in memory, per node. See `Ectomancer.RateLimiter`.

### Telemetry

Ectomancer emits `:telemetry` events for monitoring, observability, and debugging.
Events are enabled by default. Disable by setting `telemetry: false`:

```elixir
config :ectomancer, telemetry: false
```

**Events emitted:**

| Event | When | Measurements | Metadata |
|-------|------|-------------|----------|
| `[:ectomancer, :tool, :start]` | Tool execution begins | `system_time` | `:tool` |
| `[:ectomancer, :tool, :stop]` | Tool execution ends | `duration` | `:tool` |
| `[:ectomancer, :tool, :exception]` | Tool handler raises | `duration` | `:tool` |
| `[:ectomancer, :repo, :start]` | CRUD operation begins | `system_time` | `:action`, `:schema` |
| `[:ectomancer, :repo, :stop]` | CRUD operation ends | `duration` | `:action`, `:schema` |
| `[:ectomancer, :repo, :exception]` | Repo operation raises | `duration` | `:action`, `:schema` |
| `[:ectomancer, :authorization, :denied]` | Auth check fails | (none) | `:actor`, `:action`, `:handler` |
| `[:ectomancer, :rate_limit, :exceeded]` | Rate limit exceeded | (none) | `:key`, `:window_ms` |

**Example: Attaching a handler**

```elixir
:telemetry.attach("ectomancer-logger", [:ectomancer, :tool, :stop], fn _name, measurements, metadata, _config ->
  IO.puts("Tool #{metadata.tool} completed in #{System.convert_time_unit(measurements.duration, :native, :millisecond)}ms")
end, nil)
```

### Multi-repo

```elixir
expose MyApp.OtherSchema, repo: MyApp.ReplicaRepo
```

### Row-level scoping (multi-tenant)

Use the `scope:` option to restrict every generated query to the calling actor's
tenant. The function receives the Ecto query and the authenticated actor and
returns a scoped query:

```elixir
expose MyApp.Accounts.Workspace,
  actions: [:list, :get, :create, :update, :destroy],
  authorize: :none, # or a real authorization handler; required for mutating actions
  scope: fn query, actor ->
    import Ecto.Query
    from(w in query, where: w.distribution_id == ^actor.distribution_id)
  end
```

The scope is applied to **every generated action — reads and writes**:

- `list`/`get` — only rows matching the scope are returned
- `create`/`upsert` (insert path)/`batch_create` — the inserted row is re-selected
  through the scope inside the same transaction and **rolled back** if it is not
  visible (an actor cannot write rows under another tenant by supplying a foreign
  tenant key). This includes nested creation with `associations:` — the parent is
  verified after its children are inserted, and parent and children roll back
  together on a violation
- `update`/`batch_update` — the row is fetched through the scope and re-checked
  after the write; if the update moved the row out of scope, the transaction is
  rolled back (single update) or the original values are restored and the row is
  reported as a failed batch entry
- `destroy`/`restore`/`batch_destroy` — the row is fetched through the scope
  before the operation

A scope violation is reported to clients as `Resource not found` (the same
non-leaky shape as a scoped-out read) or as a per-record `failed` entry with
`errors: "scope_violation"` in batch results.

Two fail-closed guarantees apply when the safety net itself cannot complete:

- If the post-write re-select or the compensating write (rollback/undo/restore)
  raises — DB trigger, constraint, connection loss — the **whole batch** is
  rolled back rather than committing a row that may sit outside the actor's
  scope.
- If a scoped write is executed **inside a caller-managed transaction** (for
  example `Repo.transaction/1` wrapping several tool calls), a scope violation
  aborts that transaction: the offending call returns `Resource not found`, and
  the caller's `Repo.transaction` returns `{:error, :rollback}` with all writes
  rolled back.
- Scoped writes on schemas **without a primary key** cannot be verified (there
  is no key to re-select by), so they are rejected instead of silently allowed.

The scope composes with authorization-policy scopes (`{:ok, :scoped, fn query -> ... end}`)
when both are configured.

> **DX note:** functions passed to `scope:` and `authorize:` are spliced as AST
> into every generated tool module, so they cannot call local helpers of the host
> module. Write host helpers as fully qualified remote calls:

```elixir
# Wrong — generated module fails to compile: undefined function tenant_ids/1
# scope: fn query, actor -> from(w in query, where: w.tenant_id in ^tenant_ids(actor)) end

# Right — remote call into the host module
expose MyApp.Accounts.Workspace,
  scope: fn query, actor ->
    import Ecto.Query
    from(w in query, where: w.tenant_id in ^MyApp.MCP.tenant_ids(actor))
  end
```

### Field filtering on results

`only:` and `except:` control which fields are exposed. In addition to shaping
input params, they also **redact results** — excluded fields are stripped from
every row that a tool returns, and from validation errors and the input that batch
tools echo. They cannot be written with any tool either:

```elixir
# password_hash will never appear in tool output, only in params it is omitted
expose MyApp.Accounts.User, except: [:password_hash, :secret_token]
```

Ordering is restricted to fields the caller can actually see: `order_by` is
resolved against the visible field set, so a field hidden with `except:` cannot
control row ordering — otherwise a client could bisect its values through the
row order.

The same applies to `field_authorize:`, a dynamic callback that strips fields
per actor:

```elixir
expose MyApp.Accounts.User,
  field_authorize: fn actor, field ->
    field != :salary or actor.role == :admin
  end
```

Fields denied to the current actor are stripped from results **and** excluded
from the `order_by` allowlist. Writing them or using them in a filter returns an
error.

The options can be combined: a field is shown only when all of them allow it.
Preloaded associations and embeds follow the same rules by field name:

- a name in `except:` is also hidden in embeds and associated records
- with `only:`, an associated record shows just the fields whose names are in the
  list, for example `only: [:id, :name, :title], preload: [:posts]`; an embed in
  the list is shown whole
- `field_authorize:` is asked about the fields of nested records too

A field with a custom Ecto type is one value to these rules. When the type loads an
embedded schema, results hide its fields like those of an embed, but a client that may
write the field can set everything the type's `cast/1` accepts.

### List filters

`list` tools accept their documented parameters only. An unknown filter, or a value
that the operator does not support, returns an error instead of unfiltered rows.
When a field has a name that ends like an operator, such as `logged_in`, the exact
field name is used first.

## Primary keys

`create` and `upsert` tools have no parameter for a primary key that is generated, by the
schema or by the database (`read_after_writes: true`). Any other key has to come from the
client, so it is a parameter like the other fields:

```elixir
@primary_key {:code, :string, autogenerate: false}
schema "countries" do
  field :name, :string
end

# create_country {"code": "BR", "name": "Brazil"}
```

This includes each field of a composite key. When the schema has a `changeset/2`, it needs
to cast the key too. With `only:`, name the key in the list.

## Embeds

`embeds_one` is an object and `embeds_many` an array of objects:

```
create_customer {"name": "Ann", "address": {"street": "Main St 1"}}
```

A schema with a `changeset/2` needs to call `cast_embed/3`. Without one, Ectomancer casts
the embed, with the `changeset/2` of the embedded schema if it has one. Writing to an embed
that already has a value follows its `on_replace:` option, as always in Ecto. By default,
the client can only change it by sending its `id` along. Use `on_replace: :update` or
`on_replace: :delete` if clients may replace it.

## Nested records

With `associations:`, `create` also inserts the records of `has_many` and `has_one`
associations, in the same transaction:

```elixir
expose MyApp.Blog.Post,
  actions: [:create],
  authorize: :none, # or a real authorization handler; required for mutating actions
  associations: [:comments]

# create_post {"title": "Hello", "comments": [{"body": "First"}, {"body": "Second"}]}
```

`associations: true` stands for all of them. Each record goes through the `changeset/2` of
its own schema, and nothing is written when one of them is invalid. `only:`, `except:` and
`field_authorize:` apply inside the records by field name, so with `only:` the list has to
include the fields of the nested records. `authorize:` and `scope:` are checked for the
parent, not for each nested record.

## Batch operations

Perform multi-record mutations in a single transactional call:

```elixir
expose MyApp.Accounts.User,
  actions: [:list, :get, :batch_create, :batch_update, :batch_destroy],
  authorize: :none, # or a real authorization handler; required for mutating actions
  batch_size: 200
```

| Action | Tool Name | Input | Behavior |
|--------|-----------|-------|----------|
| `batch_create` | `batch_create_users` | `records: [%{...}]` | Validates and inserts each record in a single transaction |
| `batch_update` | `batch_update_users` | `records: [%{id, ...}]` | Fetches and updates each record in a single transaction |
| `batch_destroy` | `batch_destroy_users` | `ids: [...]` | Fetches and deletes each record in a single transaction |

Each record is processed inside the shared transaction, and a database-level
failure on one record is contained by a savepoint so it cannot abort the rest of
the batch. **The batch is best-effort, not atomic** — records that succeed are
committed even when others fail:

```elixir
# Result shape: %{succeeded: [%{status: :ok, record: ...}], failed: [...], total: 3}
```

Partial failures are reported alongside successes so the AI assistant can retry
or report the failed records.

Batch operations respect authorization, scope, soft-delete, and field auth just like single-record operations.

## Upsert

Insert a new record or update an existing one in a single call based on a conflict target:

```elixir
expose MyApp.Products.Product,
  actions: [:upsert],
  authorize: :none, # or a real authorization handler; required for mutating actions
  conflict_target: :sku,
  on_conflict: :replace_all
```

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `conflict_target` | `atom \| [atom]` | (required) | Field(s) to check for existing records |
| `on_conflict` | `:replace_all \| [set: [...]]` | `:replace_all` | Which fields to update when a conflict is found |

Generated tool `upsert_product` accepts all writable fields. If a record matching the `conflict_target` exists, it's updated; otherwise, a new record is inserted.

**Return metadata** — the response indicates whether the record was inserted or updated:

```json
{"record": {"id": 1, "sku": "A-1", "name": "Lamp"}, "status": "inserted"}
{"record": {"id": 1, "sku": "A-1", "name": "Desk lamp"}, "status": "updated"}
```

`Ectomancer.Repo.upsert/3` returns `{:ok, {record, :inserted}}` or
`{:ok, {record, :updated}}`.

**Composite keys** — use a list for multi-field matching:

```elixir
expose MyApp.Inventory.Item,
  actions: [:upsert],
  authorize: :none, # or a real authorization handler; required for mutating actions
  conflict_target: [:org_id, :sku]
```

**Selective updates** — control which fields change on conflict:

```elixir
expose MyApp.Accounts.User,
  actions: [:upsert],
  authorize: :none, # or a real authorization handler; required for mutating actions
  conflict_target: :email,
  on_conflict: [set: [:name, :avatar_url]]
```

Upsert is **soft-delete aware** — upserting onto a soft-deleted record restores it (sets `deleted_at` to `nil`).

## Prompts

Define structured, parameterized prompt templates for LLM clients. Prompts are reusable blueprints that generate messages based on runtime arguments — the AI assistant can request them to kick off common workflows.

```elixir
prompt :summarize_reports do
  description "Summarize recent reports by type"
  argument :report_type, :string,
    required: true,
    description: "Type of report",
    enum: ["sales", "inventory", "employee"]

  messages fn args ->
    report_type = Map.get(args, "report_type", "sales")

    [
      %{
        role: :system,
        content: %{
          type: :text,
          text: "You are a report analyst. Summarize the #{report_type} reports."
        }
      },
      %{
        role: :user,
        content: %{
          type: :text,
          text: "Provide a concise summary of the latest #{report_type} reports."
        }
      }
    ]
  end
end
```

Prompts integrate with the MCP `prompts/list` and `prompts/get` protocol methods via `Anubis.Server.component/2`. Arguments support `required`, `default`, `description`, and `enum` constraints.

MCP clients send prompt arguments as strings. They are cast to the declared type before
`messages` is called, so `"30"` arrives as `30` for an `:integer`. A value that does not fit
the type or the `enum` is refused.

## Pages

| Path | Description |
|------|-------------|
| `/mcp` | MCP endpoint (Streamable HTTP) |
| `/mcp/ws` | WebSocket endpoint (via Phoenix socket) |

### Browser playground

`priv/ectomancer.html` is a visual playground for the Streamable HTTP endpoint — browse tools, fill params, call them, and inspect results. No build step, no npm install, no dependencies.

Serve it from your own app, because browsers do not let a page from another origin or from
disk call your endpoint. In development, for example:

```elixir
# In lib/my_app_web/endpoint.ex, before the router
if Application.compile_env(:my_app, :dev_routes) do
  plug Plug.Static,
    at: "/mcp-playground",
    from: {:ectomancer, "priv"},
    only: ["ectomancer.html"]
end
```

Then open `http://localhost:4000/mcp-playground/ectomancer.html`, enter a bearer token if
your `actor_from` needs one, and connect. The page is public, but tool calls go through your
authorization like those of any other client.

## Documentation

- [HexDocs](https://hexdocs.pm/ectomancer)
- [GitHub Pages](https://gustavoZiaugra.github.io/ectomancer)
- [GitHub](https://github.com/GustavoZiaugra/ectomancer)

## Testing

```bash
mix test
```

The suite runs against in-memory SQLite. Scope-write rollback/undo semantics and
`mode: :savepoint` batch containment are also validated against a real Postgres
(because a failed statement aborts a Postgres transaction, unlike SQLite):

```bash
# any reachable Postgres database works
ECTOMANCER_PG_URL=postgres://postgres:postgres@localhost:5432/ectomancer_test \
  mix test --only postgres
```

The `postgres scope tests` CI job runs the same command against a `postgres:16`
service container.

Zero compiler warnings, full Credo and Dialyzer compliance.

Current version: **3.1.0**

## License

MIT
