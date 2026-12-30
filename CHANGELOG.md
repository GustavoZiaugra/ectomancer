# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- **`expose_oban_jobs(name: MyApp.Oban)`** for Oban instances with a name.
- **`mix ectomancer.setup` adds the MCP server to `application.ex`**, as the Igniter
  installer does. Without it, every request failed.
- **The installers ask which repo to use** when the project has several, and ask before
  they replace an MCP module that has other code.

### Changed

- `param :name, :decimal` in a custom tool also accepts numbers, and its input schema says
  `"number"` instead of `"string"`. The handler still gets a string. Text that is not a
  number is refused.
- The metadata of an exposed schema leaves out associations that `only:` or `except:`
  hide.
- `upsert` tools answer `{"record": {...}, "status": "inserted"}`, or `"updated"`.
  `Ectomancer.Repo.upsert/3` still returns a tuple.
- `create` and `upsert` tools have a parameter for a primary key that neither the schema
  nor the database generates. `batch_create` no longer writes one that is declared with
  `read_after_writes: true`, because the database generates it.
- `upsert` does not change the primary key of an existing record.
- The input schema of list parameters says what their items are.
- Embeds are objects, or arrays of objects, in the input schema of a tool.
- `associations:` raises at compile time for names that are not `has_many` or `has_one`
  associations of the schema.
- **The Oban `cancel_job` tool keeps the job as `cancelled`**, as Oban does. It used to
  delete the row. It returns an error for jobs that are already completed, cancelled or
  discarded.
- **The installers and `mix ectomancer.teardown` stop in the root of an umbrella**, and
  tell you to run them in one of its applications.
- **`mix ectomancer.setup` and the Igniter installer refuse to touch `lib/my_app/mcp.ex`
  when it is not an Ectomancer server.**

### Fixed

#### Tools

- Whole numbers are accepted for `:float` parameters and for `:float` and `:decimal`
  fields and their filters, for example `{"price": 10}`. The input schema says
  `"type": "number"`, but only `10.5` or `10.0` worked. Handlers of `:float` parameters
  still get floats.
- `:decimal` fields and their filters accept strings such as `"10.50"`, so that no digits
  are lost.
- `batch_destroy`, `_in` filters and array fields accept numbers and booleans when the
  field has that type, such as `ids: [1, 2]`. Only strings were accepted, which still
  work.
- `create`, `upsert` and `batch_create` work for schemas with a natural or composite
  primary key.
- Embeds can be written. Their parameters were published and checked as strings. Without
  a `changeset/2`, a schema with an embed could not be written at all.
- `upsert` tools return their result. They wrote the record and then answered
  `Tool execution failed`.
- `upsert` restores a soft-deleted record, as documented, also when the `changeset/2` of the
  schema does not cast the soft-delete field. The record was updated, but stayed deleted.
- `destroy` and `batch_destroy` work with a soft-delete field of type `:utc_datetime`,
  `:utc_datetime_usec` or `:naive_datetime_usec`. Only `:naive_datetime` did.
- `expose` compiles with `associations:`, and `create` tools write the nested records.
- Nested records are linked through the association that was named. With several
  associations between two schemas, or one that refers to its own schema, the wrong key
  was set. What a client sends for them goes through their `changeset/2` only, and
  `Ectomancer.Repo.create/3` accepts string keys for them.
- `_contains` and `_icontains` filters find text with `%`, `_` or `\` on SQLite.
  `_icontains` also finds letters outside of ASCII there, when the case is the same.
- Validation errors on `Ecto.Enum` and array fields and errors from
  `unsafe_validate_unique` name the field. They were `Tool execution failed`, or
  `internal_error` in a batch.
- A value that is not valid UTF-8, such as an image in a `:binary` field, is returned as
  Base64. One such row made the whole call fail.
- Fields of type `{:map, type}` are objects in the input schema. They were strings, which
  the field then refused.
- `actions: [:restore]` together with `soft_delete: true` generates one `restore` tool. It
  was listed twice.

- A `list` filter on an embed names the filter in its error. `null`, which finds the records
  without the embed, still works.

#### Resources, prompts and transports

- **Resources can be read.** `resources/read` failed with `Tool execution crashed` for
  every custom resource and for the generated `ectomancer://schemas/{name}` resources.
- The `ectomancer://schemas` resource, which lists the exposed schemas, is registered. It
  was generated but never appeared in `resources/list`.
- The generated `ectomancer://schemas` resources follow the authorization of the server and
  of each schema. An actor can read the metadata of the schemas whose tools it can use.
- A custom `resource :schemas` is no longer replaced by that list.
- The metadata of a schema only calls a field required when it is a primary key that the
  client has to choose. It said so about fields that cannot be written.
- **Prompt arguments accept the strings that MCP clients send.** `"30"` is cast for an
  `:integer` argument, and likewise for `:float`, `:boolean`, lists, maps and arrays. Only
  raw JSON numbers and booleans worked, which the MCP specification does not allow.
- A prompt with an `{:array, type}` argument no longer breaks `prompts/list` and the
  session. `prompts/get` accepts arrays for it.
- `prompts/list` no longer sends the internal keys `_type` and `_name`.
- The `enum` of a prompt argument is enforced, as documented. Other values used to be
  passed to the prompt.
- `default: false` works for prompt arguments. So do `default:` and `enum:` values that
  are expressions, such as `-1`, `~w(a b)` or a module attribute.
- A tool call over WebSocket that takes longer than the request timeout (30 seconds by
  default) gets a JSON-RPC error with the request `id`. It used to close the connection.
- `Ectomancer.Server.get_actor/1` works with a real `Anubis.Server.Frame`. It raised.
- The browser playground (`priv/ectomancer.html`) works again. It still used the HTTP+SSE
  transport that 3.0 removed. It now speaks Streamable HTTP, can send a bearer token, and
  no longer inserts text from the server into the page as HTML. The README shows how to
  serve it from your app, which browsers require.

#### Installers

- **The installers work in a new Phoenix project.** They stopped with "Missing required
  dependencies: ecto, plug", because `mix phx.new` only adds these through `ecto_sql` and
  `phoenix`.
- **The generated route works.** It had no `server:`, so every request returned HTTP 500.
  With the default Phoenix router it was also placed in the `/dev` scope, which does not
  exist in production, and without one it could be added twice. It is now at `/mcp`,
  outside of any scope. **If you installed Ectomancer with an earlier version, check your
  router.**
- **The config has the repo of your project** instead of `MyApp.Repo`, and stays above
  `import_config`.
- **The module compiles when you include the Oban bridge.** Its `retry_job` and
  `cancel_job` tools refuse every call until you replace their rules.
- **The module compiles with any namespace.** `my-app` and `My App` become `my_app`.
- **Two schemas with the same name, such as `Accounts.User` and `Admin.User`, get
  different tool names.** They used to clash.
- **The installers find all schemas**: also those that use a shared `MyApp.Schema`, that
  share a file, or that are nested. The table name is the real one, and embedded schemas
  are no longer offered.
- The MCP server is named after your application instead of `my-app-mcp`, and the summary
  counts the tools that are really generated.
- **`mix ectomancer.install --dry-run` does not write files.** All changes of the Igniter
  installer are now shown before they are applied.
- **`mix ectomancer.setup` cannot break `mix.exs`.** It dropped the end of the list of
  dependencies and added version 1.0. Files are only written if they are valid Elixir.
- **Umbrella projects are supported.** The installers use the config of the umbrella and
  the router of the web application. Setup says that it is not finished when it could not
  change a file, and prints the code to add.
- **`mix ectomancer.teardown` leaves a project that compiles and starts.** It broke the
  router when the route had options, and left the deleted MCP module in the supervision
  tree. While other files use the MCP module or Ectomancer, it keeps the module and the
  dependency, and lists those files.

#### Oban

- **The `retry_job` tool runs discarded jobs again.** It reported success, but the job had
  no attempts left, so Oban never ran it.
- **The `cancel_job` tool stops a running job.** It reported success while the job ran to
  its end. Without a running Oban instance on the node it returns an error for such jobs.
- **The `list_oban_queues` tool includes configured queues without jobs.**

### Documentation

- The `actor_from` examples use a function capture, `&MyApp.MCPAuth.actor/1`. The
  anonymous functions shown before broke `mix release`, and the WebSocket example stopped
  every `mix` command.
- The WebSocket example reads the token from the `x-mcp-token` header. Phoenix does not
  pass on the `authorization` header, which it used before.
- The router examples no longer use `pipe_through :api`. Its `plug :accepts, ["json"]`
  refuses the stream for server notifications.
- The examples of custom tools, resources and prompts work as written: optional
  parameters, string keys for URI variables and prompt arguments, and no call to a
  `System` function that does not exist. The test suite now runs them.

## [3.1.0] - 2026-12-29

### Security

Upgrading is recommended for everyone, above all if you use authorization, `scope:`,
`only:`/`except:`, `field_authorize:`, `expose_routes`, WebSocket, or rate limits.
Several documented options were ignored or only partly enforced. They are enforced now,
so some calls that used to succeed will be refused, and some options that used to be
ignored no longer compile. Please check the list below against your server.

#### Authorization

- **Policy modules are enforced.** `authorize with: MyPolicy` in tools and resources
  and `authorize: [with: MyPolicy]` in `expose` had no effect. The other documented
  forms, such as `authorize: MyPolicy` in `expose`, `expose_routes`,
  `expose_oban_jobs`, `use Ectomancer` and per-action rules, did not compile. All of
  them work now.
- **Authorization options that Ectomancer does not understand raise at compile time**
  instead of being ignored. Examples are unknown keys or actions in a list of rules,
  an empty list, atoms that are not modules, `authorize` inside a condition or outside
  of a tool or resource, and `authorize` in a prompt, which prompts do not support.
  Misspelled names such as `authorise` and `authorized` raise too, and so do two rules
  for the same thing, where only one of them counted.
- **Rules that come from a macro are enforced.** A tool or resource ignored a macro of
  your app that expands to `authorize ...`. Such macros now work in tools, resources
  and prompts, also for `description`, `param` and the others.
- **Authorization functions and policies receive the real action.** Generated tools
  passed `:execute` for almost everything, so rules such as
  `action in [:list, :get]` or `action != :destroy` did not work. `expose` now passes
  the exposed action, `expose_routes` an action for the HTTP method, `expose_oban_jobs`
  the name of the rule, and custom tools the action their name starts with
  (`delete_report`, `delete-report` and `deleteReport` are `:destroy`). **Review rules
  that compare with `:execute`.**
- **The policy of `use Ectomancer, authorize: ...` applies to custom tools**, as
  documented. Custom tools without `authorize` were public. Use `authorize :none` in a
  tool that should stay public. A custom tool with its own `authorize` must pass both.
- **Per-action rules of the server-level policy also apply to custom tools, routes and
  Oban tools.** This works in both directions: with `get: :public`, `GET` routes and
  custom tools named `get_*` are public too.
- **Schema rules are enforced when the server-level policy returns a scope.** The
  scope used to end the check. When both levels return a scope, both are applied.
- **Route tools, Oban tools and resources refuse the call when the policy returns a row
  scope** (`{:ok, :scoped, fun}`), because they cannot apply it. Routes and Oban tools
  used to ignore it. Pass `expose_routes` or `expose_oban_jobs` its own `authorize:` if
  your server-level policy returns scopes. Custom tools have to apply the scope
  themselves, in a handler with three arguments.
- **`Ectomancer.Plug.WebSocket` refuses the connection when `actor_from` returns
  `{:error, reason}`**, with HTTP 403. It used to accept it, with the error as the actor.

#### Routes

- **Tools generated by `expose_routes` send their request through the Phoenix router.**
  Router pipelines, controller plugs and `action_fallback` run for every call and can
  refuse it. Before, the controller action was called directly, so authentication and
  authorization plugs in the application did not run, whatever `authorize:` was set to.

  After upgrading, tools for routes behind an authentication pipeline are refused
  until that pipeline accepts the MCP actor, which it finds in
  `conn.assigns.ectomancer_actor`. The client's headers, cookies and session are not
  passed on. `Ectomancer.RouteIntrospection` has an example.
- A route tool only runs its own route. Path parameters are percent-encoded, and
  values that are empty, contain `.` or `..` segments, or lead to another route are
  refused.
- `expose_routes` requires authorization for routes with custom HTTP methods too, such
  as `match :purge`. Only `GET`, `HEAD` and `OPTIONS` routes compile without it.

#### Fields, filters and soft delete

- `only:`/`except:` and `field_authorize:` now both apply when they are used
  together. Before, `field_authorize:` turned the other options off for results.
  `only:` and `except:` can be combined as well.
- `field_authorize:` applies to batch results, embeds, and preloaded associations.
- Fields hidden with `only:` or `except:` are left out of validation errors and of
  the input that batch tools echo.
- The same rules apply to rows that a `scope:` selects as plain maps.
- `batch_create` and `batch_update` write the same fields as `create` and `update`.
  Hidden and unknown fields are dropped, also inside embeds.
- Fields that `field_authorize:` denies to the actor cannot be used in filters or
  written.
- A filter that cannot be applied returns an error. It used to be ignored, so the
  tool returned rows that the caller had asked to leave out.
- `field_authorize:` must be a function with two arguments, and `only:`/`except:` lists
  of atoms. Other values used to be ignored; now they do not compile.
- `soft_delete:` no longer compiles when the schema has no field that soft delete can
  use. `destroy` used to delete such rows for good.

#### Limits and errors

- **Rate limits are enforced.** Counters were lost after each call, and
  `config :ectomancer, :rate_limits` and `use Ectomancer, rate_limit: ...` were not
  read. All documented options work now, including limits per tool, and concurrent
  calls no longer crash. **Limits that you already have in your config will start to
  apply.** An invalid limit raises when the application starts.
- `limit` and `offset` are never negative, and `max_limit` and `batch_size` fall
  back to 100 when they are not a valid number. The limit of the Oban tool
  `list_stuck_jobs` follows `max_limit`.
- **Exceptions in a custom resource are no longer sent to the client.** The client gets
  `Resource read failed`, and the exception is logged.

### Changed

- `expose_routes` with `authorize: nil` uses the server-level policy, like `expose`.
- Denials by policy modules emit `[:ectomancer, :authorization, :denied]`. Only denials
  by functions did.
- A denial whose reason is not a string or an atom answers `-32001` with a general
  message. It used to crash the call. So did a resource whose policy returns a scope.
- `expose_routes` tools return the response: the status, the `location` of a
  redirect, and the body. They used to return only `Status: 200 - Request processed
  successfully`. The body is cut at 100,000 bytes, which the new
  `:max_response_bytes` option changes. Binary bodies are described instead.
- Responses of a route with a status from 400 are tool errors (`isError: true`). An
  action that sends no response is an error too.
- Path parameters are required in the input schema of route tools.
- When several routes had the same tool name, only the last one could be called, for
  example `/series` and `/series/:id`, or a nested `index` and `show`. Each now has
  its own tool, with the path parameters as a suffix: `get_series` and
  `get_series_by_id`. Names that only one route had stay the same.
- Only routes with an action name become tools. Forwards, LiveViews and plugs with
  other options are left out. Their tools always failed.
- Routes in a scope with a `host:` other than `www.example.com` are refused.
- Clients get an error when they write or filter on a field that `field_authorize:`
  denies, and when they send a `list` tool an argument it does not have. The input
  schema of `list` tools says so with `"additionalProperties": false`.
- `field_authorize:` callbacks are also asked about fields of embeds and preloaded
  associations. A callback that only allows certain names has to include theirs.
- `batch_create` and `batch_update` no longer write timestamps or generated primary
  keys that a client sends.
- `Ectomancer.Repo.list/3` returns `{:error, {:invalid_filter, name}}` for unknown
  filters and unsupported values.
- `Ectomancer.FieldAuth.filter_fields/3` and `field_allowed?/3` raise when the callback
  is not a function with two arguments, and leave out `__meta__`.
- `per_actor` rate limits tell actors with an `:id` apart by their struct and `:id`
  instead of by all their fields.
- `Ectomancer.RateLimiter.init/0` no longer creates the table itself. The `:ectomancer`
  application does when it starts.

### Fixed

- `expose_routes` tools accept query parameters (`query`) and a JSON body for `POST`,
  `PUT` and `PATCH` (`body`). Both used to be dropped silently.
- `expose_routes` works with actions that use `render/3`, the session or flash
  messages, including controllers from `mix phx.gen.json` and `mix phx.gen.html`.
- `expose_routes MyAppWeb.Router` compiles when `Ectomancer.Plug` is mounted in the same
  router.
- Glob parameters (`*path`) reach the controller as a list of segments, and the
  request path contains the values of all parameters.
- `expose_routes` compiles with routes that contain an escaped colon, such as
  `/books\\:batchGet`. The tool is named `get_books_batchGet`.
- `expose_routes` warns when a route tool replaces another tool of the same server.
- Embeds and preloaded associations are no longer emptied or removed from results by
  `only:` and `except:`. With `only:`, associated records show the fields whose names
  are in the list.
- Filters on fields whose names end like an operator, such as `logged_in`, work.
- `Ectomancer.Plug.WebSocket` answers messages it cannot accept with JSON-RPC
  errors that carry the request `id`: `-32601` for an unknown method, `-32600` for
  an invalid request, and `-32700` for invalid JSON. All of them used to get
  `"error": "Invalid JSON"` with a `null` id.
- `Ectomancer.Plug.WebSocket` no longer answers notifications, and passes them to
  the session. Each one, including `notifications/initialized`, used to be dropped
  and answered with an error that was not a JSON-RPC message.
- When one WebSocket frame contains several requests, all of them are answered
  instead of only the first.

## [3.0.6] - 2026-12-29

### Fixed

- Ectomancer now compiles in projects without Ecto or Plug. Both are optional,
  but some modules used their structs unconditionally, so compilation failed when
  either was missing. Projects with both, such as Phoenix apps with Ecto, were not
  affected.
- The README links to `ADOPTERS.md` on GitHub, so the link also works on Hex and
  HexDocs.

### Testing

- CI installs Ectomancer in new projects with and without Ecto and Plug.

No public API changes.

## [3.0.5] - 2026-12-29

### Security

- Require `mint >= 1.12.2`, fixing CVE-2026-144982 (CRITICAL, hostname check
  bypass), CVE-2026-140329 (HIGH), CVE-2026-134902, CVE-2026-142018,
  CVE-2026-143856, CVE-2026-144881, and CVE-2026-155482.
- Require `plug >= 1.20.5`, fixing CVE-2026-130409 and CVE-2026-135639 (HIGH).
  The lockfile uses 1.21.0, which also fixes CVE-2026-155471 (LOW).
- Require `phoenix` 1.7.26+ or 1.8.18+, fixing CVE-2026-121807 (HIGH).
- Updated the lockfile for advisories in `db_connection` 2.10.3 (HIGH),
  `decimal` 3.2.1, `hpax` 1.1.1, and `postgrex` 0.23.1.
- `Ectomancer.Plug.WebSocket` no longer creates two atoms per connection. Atoms
  are never freed, so enough connections could stop the VM.

### Fixed

- `Ectomancer.Plug.WebSocket` stops its MCP session when the socket closes.
  Sessions used to stay up until their idle timeout (30 minutes by default).

### Changed

- `igniter` 0.9 is now supported alongside 0.8.4+.
- Updated dependencies: `ecto` 3.15.0, `ecto_sqlite3` 0.27.0, `finch` 0.25.0,
  and `oban` 2.24.3.

### Testing

- MCP conversations over the WebSocket transport and complete installer runs
  against a sample Phoenix project are now covered.

No public API changes.

### Upgrade notes

- Plug 1.21 lowers the default `Plug.Parsers` limit for JSON and multipart
  bodies from 8MB to 1MB. If you upgrade to it and send large tool arguments,
  set `:length` in your endpoint. Ectomancer itself accepts Plug 1.20.5+.

## [3.0.4] - 2026-11-23

### Security

- Updated `phoenix` to 1.8.17, fixing EEF-CVE-2026-128361 and
  EEF-CVE-2026-129344 (HIGH).

### Changed

- Updated dependencies: `ecto` 3.14.3, `plug` 1.20.4, `telemetry` 1.4.3,
  `websock_adapter` 0.7.2, `dialyxir` 1.4.9, `ex_doc` 0.40.5, and
  `makeup` 1.2.3.

No public API changes.

## [3.0.3] - 2026-10-28

### Security

- Require `plug_crypto >= 2.2.1` and update the lockfile to 2.2.1, fixing
  CVE-2026-105963 (secret key base exposure in stack trace arguments on
  wrong-typed `Plug.Crypto` arguments).

### Changed

- Updated dependencies and CI tooling: `anubis_mcp` 2.2.0, `ecto_sqlite3` 0.26,
  `phoenix` 1.8.16, and `req` 0.7.5, plus `actions/checkout` v7 and
  `actions/cache` v6.
- Removed the unused `:inflex` entry from `mix.lock`.

No public API changes.

### Upgrade notes

- `plug_crypto >= 2.2.1` is required. Applications using encrypted cookie
  sessions should apply the Plug.Crypto 2.x key-length migration
  (`key_length: 32`); values of `16` or `24` now raise when a session is
  written.

## [3.0.2] - 2026-10-16

> **Upgrading from 3.0.x: writes now honor `scope:`.** Rows created or moved
> outside the actor's scope are rolled back and reported as `Resource not
> found` (single tools) or `scope_violation` (batch); scoped writes on
> pk-less schemas are rejected. `order_by` ignores `except:`-hidden and
> actor-denied fields, and `/.well-known/oauth-protected-resource` is
> available for OAuth-aware MCP clients.

### Added

- **Write-time `scope:` enforcement.** `scope:` was only applied to reads and to
  the fetch/conflict-selection queries of writes, so a scoped actor could create
  rows under another tenant, move its own row out of scope with an update, or
  bypass the scope on the upsert insert path. Now:
  - `create`/`upsert` (insert path)/`batch_create` re-select the inserted row
    through the scope inside the same transaction and roll it back when it is not
    visible (`create`, single upsert) or delete it and report the row as a failed
    batch entry (`batch_create`)
  - `update`/`batch_update` re-check the row after the write; a single update is
    rolled back, a batch update restores the original values and reports the row
    as failed
  - violations surface as `Resource not found` for single tools and
    `errors: "scope_violation"` in batch results (#174)
  - fail-closed: if the verification re-select or the compensating write
    (rollback/undo/restore) itself raises — DB trigger, constraint, connection
    loss — the whole batch is rolled back instead of risking an out-of-scope
    row being committed. Scoped writes executed inside a caller-managed
    transaction abort that transaction (`{:error, :rollback}`) on violation,
    and scoped writes on pk-less schemas are rejected because the written row
    cannot be re-selected for verification.
- **OAuth discovery surface for MCP clients** (`claude.ai` custom connectors).
  `Ectomancer.Plug` now emits an RFC 9728 `WWW-Authenticate: Bearer
  resource_metadata="..."` challenge on 401 responses when
  `config :ectomancer, :oauth, resource_metadata_url:` is set, and the new
  `Ectomancer.Plug.OAuthProtectedResource` plug serves the
  `/.well-known/oauth-protected-resource` document from
  `config :ectomancer, :oauth_protected_resource` (#174).
- `.formatter.exs` now exports `locals_without_parens` for the Ectomancer DSL
  (`expose`, `tool`, `prompt`, `resource`, `expose_routes`, `expose_oban_jobs`,
  `description`, `param`, `authorize`, `handle`), so consumers using
  `import_deps: [:ectomancer]` no longer have `mix format` rewrite
  `expose Foo` into `expose(Foo)` (#174).

### Changed

- **Comment cleanup across `lib/`.** Removed section-marker, boilerplate, and
  code-restating comments (e.g. leftover `mix new` placeholders, "Tool N:"
  markers, stale "now enabled" notes). Public behavior documentation stays in
  `@moduledoc`/`@doc`; remaining inline comments are limited to rationale the
  code cannot express (scope verification, atom-table exhaustion, Anubis
  `mcp_schema/1` wiring, batch restore semantics).

### Fixed

- **`order_by` no longer sorts by `except:`-hidden fields.** Ordering is now
  resolved against the exposed/filterable field allowlist instead of every
  schema field, closing an ordering-leak on redacted columns (#174).
- **`batch_update` restore now undoes every field the changeset writes.** The
  compensating restore only snapshotted the fields present in the caller's
  attrs, so a schema's custom `changeset/2` could change a scope field the
  caller never sent (e.g. re-derive `tenant_id`) that the restore never
  reverted — the row stayed outside the actor's scope while the batch
  committed and reported it as failed. The restore is now based on the built
  changeset's changed fields (#174).
- **`create` with `associations:` now enforces `scope:`.** The scope re-check on
  the association-create path was dead code — `insert_associations/4` returned
  the bare struct, so the `{:ok, record}` match never fired and the check was
  skipped. A scoped actor could pass a foreign `tenant_id` with nested
  `associations:` and commit the parent row under another tenant. The parent row
  is now re-selected through the scope after the children are inserted, and the
  whole transaction (parent and children) is rolled back on violation (#174).
- **`order_by` respects `field_authorize`.** The `order_by` allowlist was static
  (`result_fields`), so a field denied to the actor by the dynamic
  `field_authorize` callback could still control row ordering and leak relative
  values through the row order. The allowlist is now narrowed per-actor with the
  same callback that filters result fields (#174).
- **Anonymous reads are now documented loudly.** A bare `expose` still generates
  public read tools, but the README, `Ectomancer.Expose` docs, and the installer
  template now warn that `list`/`get` need explicit `authorize:`/`scope:` for
  multi-tenant data (#174).
- **`scope:`/`authorize:` DX.** Documented that these functions are spliced as
  AST into generated tool modules and must call host helpers as fully qualified
  remote calls (#174).

### Testing

- **Postgres-only scope integration suite.** `test/ectomancer/postgres_scope_test.exs`
  (run with `ECTOMANCER_PG_URL=... mix test --only postgres`) validates
  rollback/undo/restore semantics and `mode: :savepoint` batch containment
  against a real Postgres, which SQLite cannot exercise (a failed statement
  aborts a Postgres transaction but not a SQLite one). New CI job
  `postgres scope tests` runs it against a `postgres:16` service.
- New SQLite coverage: upsert insert/update scope paths, association-create
  scope enforcement (parent + children rolled back together), `order_by` vs
  `field_authorize`, custom-changeset batch restore, batch safety-net failure
  paths (trigger-blocked undo and restore abort the whole batch),
  caller-managed transaction semantics (`{:error, :rollback}`), and fail-closed
  rejection of scoped writes on pk-less schemas.

## [3.0.1] - 2026-10-13

> **Read this if you're on 3.0.0 and `anubis_mcp` 2.1+.** 3.0.0 dropped every
> tool and prompt argument on `anubis_mcp` 2.1.0: the library's `~> 2.0`
> requirement allowed 2.1, which builds the input validator from a new
> `mcp_schema/1` callback that Ectomancer did not export. Bump to 3.0.1.

### Fixed

- **Tool and prompt arguments are no longer dropped on `anubis_mcp` 2.1+.**
  Generated tool and prompt modules now export `mcp_schema/1`, which anubis
  uses to build the component's input validator. On 3.0.0 + anubis 2.1.0 every
  `tools/call` argument was discarded before the handler ran: `get_*` failed
  with "Missing one or more required primary key fields", `create_*` failed
  with "can't be blank", `limit`/filters/`order_by` were ignored, and custom
  tool handlers with pattern-matched params raised `FunctionClauseError` (#174).
- **Batch operations no longer crash after committing valid records.**
  Failed batch entries held raw `Ecto.Changeset` structs, which are not
  JSON-encodable — a single invalid record made the whole call return `-32603`
  after the valid records were already committed, so a retry duplicated them.
  Per-record errors are now returned as `%{field => [messages]}` and the valid
  records are reported in `succeeded` (#174).
- **Internal error details no longer leak to clients.** Tool and prompt
  crashes, repository exceptions, route controller failures, Oban bridge
  query errors, and database constraint details previously appeared in
  `error.data` or tool results (`inspect/1` output, exception messages,
  stacktraces). Clients now receive generic messages; details are logged
  server-side (#174).
- **No more `DBConnection.ConnectionError` compile warnings in Ecto-only
  apps.** The Repo rescue clauses now classify exceptions via `__struct__`
  instead of `%DBConnection.ConnectionError{}` patterns, so consumers that
  depend on Ecto without `db_connection` no longer get 10 warnings (or
  `--warnings-as-errors` failures) when compiling their app.

### Changed

- Updated lockfile to `anubis_mcp` 2.1.0, `peri` 0.11.3, `finch` 0.24.x (with
  transitive `mint`/`decimal` bumps). Ectomancer remains compatible with
  `anubis_mcp` 2.0.
- Added a CI job that updates `anubis_mcp` to the latest allowed 2.x before
  running the suite, so a future minor release cannot silently break the
  integration again.
- New regression tests cover the anubis component dispatch contract, batch
  error encoding, and error redaction — including a full Streamable HTTP
  JSON-RPC flow test (`initialize` → `tools/call` → `prompts/get`) that
  drives the plug in-process and fails if tool or prompt arguments are
  dropped.

## [3.0.0] - 2026-09-26

> **Read this if you're upgrading.** The legacy `:sse` transport was removed,
> and `anubis_mcp` is now 2.x — the MCP protocol floor is 2025-03-26. If you
> used `transport: :sse`, switch to `:streamable_http` (the default), and
> upgrade any MCP clients pinned to protocol 2024-11-05.

### Removed

- **BREAKING: dropped the legacy `:sse` transport.**
  `anubis_mcp` 2.0 removed `Anubis.Server.Transport.SSE.Plug` and the MCP
  2024-11-05 protocol version. `Ectomancer.Plug.SSE` is deleted, and
  `transport: :sse` now raises a migration error from both `Ectomancer.Plug`
  and `Ectomancer.child_spec/2`. Use the default `:streamable_http` transport
  (MCP 2025-03-26+); MCP clients pinned to 2024-11-05 must be upgraded.

### Changed

- Bumped `anubis_mcp` to `~> 2.0`

## [2.0.1] - 2026-09-26

### Security

- Raised dependency security floors so consumers cannot resolve vulnerable
  versions:
  - `mint` floor `>= 1.10.1` — fixes GHSA-g83f-2j6r-q6m4 (HIGH, unbounded
    status-line/chunk-extension buffering), GHSA-7p8w-j234-7qc8 and
    GHSA-rj5m-69wp-cxq9 (HTTP/1 chunk parsing DoS/smuggling)
  - `phoenix` floor `>= 1.7.24` — fixes GHSA-6983-jfq8-485w (HIGH, unbounded
    channel joins per connection) and GHSA-63mc-hw7g-86rr (presence key
    prototype collision)
  - `igniter` floor `~> 0.8.4` — fixes GHSA-cj7w-j579-gc42 (terminal escape
    sequence injection in install prompt)

### Changed

- Updated lockfile: `mint` 1.10.1, `phoenix` 1.8.15, `igniter` 0.8.4,
  `ecto` 3.14.2, `oban` 2.24.1, `ecto_sqlite3` 0.25.0, `ex_doc` 0.40.4,
  `dialyxir` 1.4.8

## [2.0.0] - 2026-09-07

> **Read this if you're upgrading.** `expose` now fails closed on authorization.
> The default `:actions` is read-only (`[:list, :get]`), and any mutating action
> without effective authorization is a **compile-time error**. Previously
> `expose Foo` with no options generated an unauthenticated full-CRUD endpoint
> (including `destroy`), which an anonymous caller could exploit to create and
> hard-delete rows (#139). This is a breaking change — version bumped to 2.0.0.

### Upgrading to 2.0.0

**1. Bump the dependency**

```elixir
{:ectomancer, "~> 2.0"}
```

**2. Compile.** The fail-closed guard turns the old silent vulnerability into a
compile-time error, so `mix compile` now tells you exactly which `expose` needs
attention. Match your setup against the cases below:

- **Bare `expose Foo` (no options).** Previously this generated anonymous full
  CRUD. It now generates only the read-only `list_foos` / `get_foo` tools.
  Want read-only? Nothing to do. Want writes? Say so explicitly and add
  authorization:

  ```elixir
  expose Foo,
    actions: [:list, :get, :create, :update, :destroy],
    authorize: fn actor, _action -> actor.role == :admin end
  ```

- **`expose Foo, actions: [:create, ...]` with no `:authorize`.** Compilation
  raises, listing the unprotected mutating actions. Either add a real handler
  (function, policy module, per-action rules) at the server or schema level, or
  explicitly opt in to public mutation:

  ```elixir
  expose Foo, actions: [:create], authorize: :none
  ```

- **Server-level auth already set.** If you already pass `authorize: ...` to
  `use Ectomancer`, every `expose` inherits it — nothing to change.

- **`expose_oban_jobs` and `expose_routes` mutating tools/routes.** The same
  fail-closed guard now applies to Oban `retry_job`/`cancel_job` and to
  `POST`/`PUT`/`PATCH`/`DELETE` (and catch-all `*`) routes. Add an `:authorize`
  option or opt in explicitly:

  ```elixir
  expose_oban_jobs(authorize: :none)                          # public mutation
  expose_oban_jobs(authorize: fn actor, _ -> actor.role == :admin end)

  expose_routes(MyAppWeb.Router, methods: ["GET"])            # read-only only
  expose_routes(MyAppWeb.Router, authorize: :none)            # public mutation
  ```

  Read-only Oban tools and `GET` routes are unaffected and compile as before.
  Note: there is no read-only-only mode for the Oban bridge — it always emits all
  five tools. To keep reads public while locking down mutations, deny the
  mutating tools with per-action rules (`retry_job`/`cancel_job: fn _actor, _
  -> false end`) or pass a real `:authorize`. Also note that Oban per-action
  `:none`/`:public` rules override a server-level policy (they do not cascade,
  unlike `expose`).

Quick guide:

| Current config | What happens now | Action needed |
|---|---|---|
| `[:list, :get]` / `readonly: true` | unchanged | none |
| bare `expose Foo`, read-only is fine | tools become read-only | none |
| bare `expose Foo`, writes required | only `list`/`get` tools compile | add `actions:` + `authorize:` |
| mutating actions with a real `:authorize` (fn, module, global) | unchanged | none |
| mutating actions, intentionally public | **compile error** | add `authorize: :none` |
| bare `expose_oban_jobs()` (no auth) | **compile error** (`retry_job`, `cancel_job`) | add `:authorize` or `authorize: :none` |
| `expose_oban_jobs(authorize: fn ...)` | unchanged | none |
| `expose_routes` with mutating routes, no auth | **compile error** | add `:authorize`, `authorize: :none`, or `methods: ["GET"]` |
| `expose_routes` with only `GET` routes | unchanged | none |

### Breaking
- **`expose/2` defaults to read-only `[:list, :get]`** instead of
  `[:list, :get, :create, :update, :destroy]` (#139).
- **Mutating actions fail closed at compile time** (#139). Exposing `:create`,
  `:update`, `:destroy`, `:restore`, `:upsert`, `:batch_create`,
  `:batch_update`, or `:batch_destroy` without effective authorization now
  raises. Provide an `:authorize` option (function, policy module, or per-action
  rules) at the server or schema level, or explicitly opt in to public mutation
  with `authorize: :none`.
- **`expose_oban_jobs` mutating tools fail closed.** `retry_job`/`cancel_job`
  previously defaulted to public. Without effective authorization (an
  `:authorize` option, per-action rules, or server-level auth) and without an
  explicit `authorize: :none` opt-in, compilation now raises. Read-only Oban
  tools (`list_oban_queues`, `get_queue_depth`, `list_stuck_jobs`) are unaffected.
- **`expose_routes` mutating routes fail closed.** `POST`/`PUT`/`PATCH`/`DELETE`
  (and catch-all `*`) routes previously defaulted to public tools that invoke
  controllers. Without effective authorization (`:authorize` option or
  server-level auth) and without an explicit `authorize: :none` opt-in,
  compilation now raises. Read-only `GET` routes are unaffected.

### Security

- **Fixed: default `expose` created an unauthenticated full-CRUD endpoint (#139).**
  With no `:authorize` option and `actor_from` unset, `expose Foo` emitted
  `authorize(:none)` on every generated tool, letting an anonymous caller list,
  read, create, update, and hard-delete rows. The default is now read-only, and
  mutating actions without effective authorization no longer compile.
- **Fixed: `expose_oban_jobs` and `expose_routes` exposed anonymous mutating
  tools by default.** Oban `retry_job`/`cancel_job` could delete or requeue jobs,
  and mutating route tools could invoke controllers that change data — both
  without any authorization unless the caller configured it. Mutating Oban tools
  and mutating route tools now require effective authorization or an explicit
  public opt-in, enforced at compile time.
- **`authorize: nil` no longer bypasses server-level authorization.** A
  schema-level `authorize: nil` was previously treated as an explicit public
  opt-out, skipping the `use Ectomancer, authorize: ...` global handler and
  emitting public tools. It now falls through to the effective server-level
  handler. Use `authorize: :none` to opt in to public access explicitly.

### Changed
- **Installers generate read-only `expose` by default.** `mix ectomancer.setup`
  and `mix igniter.install ectomancer` no longer emit `[:list, :get, :create,
  :update, :destroy]` for schemas with writable fields. Generated modules expose
  only `[:list, :get]`, so they keep compiling under the fail-closed default;
  add an `:authorize` option to enable mutating actions.
- Default `:actions` for `expose/2` narrowed to `[:list, :get]`; read-only
  configs are unaffected, mutating configs must add `:authorize` or
  `authorize: :none`.
- **`authorize: :public` now means public for `expose_oban_jobs` and
  `expose_routes`.** It previously resolved to a `:public` "policy module"
  reference that denied every call at runtime. It now behaves like
  `authorize: :none`, matching `expose` semantics.

### Testing
- New tests: default actions are list-only; mutating action without authorization
  raises at compile time (including `restore` auto-added by soft-delete); explicit
  `authorize: :none`, real `authorize` functions, per-action rules, `readonly: true`,
  and server-level global auth all bypass the raise; `authorize: nil` still
  enforces server-level global auth.
- New tests: `expose_oban_jobs` raises without auth for `retry_job`/`cancel_job`
  and accepts real `:authorize`, `authorize: :none`, `authorize: :public`,
  `[all: :none]`, per-action rules, and server-level auth; partial per-action
  coverage raises naming the uncovered tool. `expose_routes` raises for mutating
  routes without auth (including `DELETE`) and accepts `:authorize`,
  `authorize: :none`, pure `GET`-only routers, `methods: ["GET"]`, and
  server-level auth.

### Issues Closed
- #139 — [Critical] Default `expose` creates unauthenticated full CRUD endpoint (incl. destroy)

## [1.7.1] - 2026-09-07

### Changed
- **CI matrix and local toolchain updated to Elixir 1.20.4** (OTP 29). The lint job previously pinned `1.20.0`; it now exercises the current `1.20.x` patch release. Verified locally on Elixir 1.20.4 / OTP 29: `mix test` (873 passed), `mix compile --warnings-as-errors`, `mix format --check-formatted`, and `mix credo --strict` all clean.

### Security

- **Raised the minimum `plug` constraint to `>= 1.19.2`** (was `~> 1.16`, now `>= 1.19.2 and < 2.0.0`). The old floor allowed downstream apps to resolve `plug` 1.16.0–1.19.1, which are vulnerable to an unbounded multipart header buffer accumulation DoS (CVE-2026-8468, GHSA-468c-vq7p-gh64). Fixed in `plug` 1.19.2.
- **Raised the minimum `phoenix` constraint to `>= 1.7.22`** (was `>= 1.7.0`). The old floor allowed downstream apps to resolve `phoenix` 1.7.0–1.7.21, which are vulnerable to a long-poll NDJSON body splitting memory allocation issue (CVE-2026-32689, GHSA-628h-q48j-jr6q). Fixed in `phoenix` 1.7.22 (1.8.x fixed in 1.8.6).
- **Dependency vulnerability audit** — cross-referenced all locked dependencies against the GitHub Advisory Database (erlang ecosystem) and `mix hex.audit`. No locked version is vulnerable: `plug` 1.20.3, `phoenix` 1.8.8, `mint` 1.9.3, `req` 0.6.3, `decimal` 3.1.1, and `ecto` 3.14.1 are all at or past the versions that patch their known CVEs. The constraint floors above close the gap where downstream apps could still resolve vulnerable versions.

## [1.7.0] - 2026-07-31

> **Read this if you're upgrading.** This release fixes the defects found in a
> real-world integration shakedown of 1.6.0. The headline changes:
>
> - **Tool responses are now JSON** instead of `inspect/1` output (no more Elixir
>   struct syntax, no more silently truncated lists).
> - **Batch operations actually work** over MCP (previously they silently reported
>   `total: 0`), and `include`/`preloadable` actually preloads.
> - **Remote callers can no longer exhaust the BEAM atom table** via `order_by`
>   or filter parameters.
> - **The documented supervision snippet boots.** `anubis_mcp` is now pinned to
>   `~> 1.14`, `Ectomancer.child_spec/2` produces a working entry, and
>   `forward "/mcp", Ectomancer.Plug, ...` compiles in routers.
> - **`only:`/`except:` redact read results.** Excluded fields no longer leak in
>   `list`/`get`/batch output.
> - **New `scope:` option** for multi-tenant row-level scoping.
>
> No breaking changes in this release.

### Added
- **`scope:` option for `expose`** — row-level scoping for multi-tenant apps. The function receives the query and the authenticated actor (`fn query, actor -> query end`) and is applied to every generated CRUD query. Composes with authorization-policy scopes (#140).
- **Configurable query limit ceiling** — `config :ectomancer, max_limit: N` (default `100`). The effective `limit` is reported in pagination metadata so clamping is visible (#150).

### Changed
- **anubis_mcp requirement tightened to `~> 1.14`** (was `~> 1.5`). The old range resolved the current release anyway; the constraint now reflects what is actually tested.
- **`Ectomancer.child_spec/2` produces a working supervision entry.** The old output `{Anubis.Server.Supervisor, {server, transport: ...}}` called the non-existent `start_link/1` and failed at boot (#143, #148). It now returns a single `{server, transport: {transport, start: true}}` entry — resolved through the server module's own `child_spec/1` — so `children = [Ectomancer.child_spec(MyApp.MCP, transports: [:streamable_http]), MyAppWeb.Endpoint]` boots as documented. One transport per server module is supported; requesting two raises a clear error.
- **Router mounting works on anubis 1.14.** `Ectomancer.Plug.init/1` passes an escapable `subscriber_metadata` remote capture so `forward "/mcp", Ectomancer.Plug, ...` compiles in Phoenix/Plug routers instead of failing with "cannot inject attribute @plug_forward_opts" (#143).
- README + `Ectomancer.Plug` docs updated to the working supervision form.

### Fixed
- **Tool results are now JSON, not `inspect/1` output** (#147). Responses are serialized through a sanitizer that converts Ecto structs to plain maps, drops `__meta__`, replaces `NotLoaded` with `null`, and renders datetimes as ISO-8601. `inspect/1`'s silent 50-row truncation is gone, and error responses no longer echo full stacktraces.
- **Batch operations no longer silently no-op** (#145). Anubis delivers params with atom keys; the batch handlers read string keys, so `batch_create` reported `total: 0`. Param keys are now normalized once at the tool-execution funnel, and `Repo.batch_*` read both key shapes.
- **`include`/`preloadable` actually preloads** (#146). The `include` param is honored after the key-normalization fix, and `validate_includes/3` no longer crashes on string allowlists (removed the dead `:all` clause that also did unbounded `String.to_atom`).
- **Batch operations isolate per-record failures** (#153). Each per-item write runs in a savepoint so a database-level constraint violation cannot poison the surrounding transaction; the documented partial-failure semantics are kept and the README no longer claims batches are atomic.
- **No unbounded atom creation from remote input** (#142). `order_by`, filter keys, and param names were `String.to_atom`'d from caller-influenced strings before the allowlist check, letting an unauthenticated client exhaust the BEAM atom table. Filtering now resolves against the schema's field allowlist by string comparison and only ever references existing atoms.
- **`expose` compiles on schemas with `has_through` associations** (#144). `get_associations/1` read `assoc.related` unconditionally, but `Ecto.Association.HasThrough` has no `:related` key — any schema with a `has_many/has_one ... :through` failed at compile time with `KeyError`. Falls back to the owning schema.
- **Correct plural tool names** (#149). `list`/batch tool names appended a literal `"s"`, producing `list_studys`, `list_statuss`. They now use `Plurality.pluralize/1` (`list_studies`, `list_statuses`, `list_news`).
- **README/docs `authorize: with:` syntax errors fixed** (#151). `use Ectomancer, authorize: with: Module` and `expose ..., authorize: with: Module` are invalid Elixir; the docs now show `authorize: Module`.
- **Playground + demo assets ship in the hex package** (#152). `priv/` (playground HTML, demo GIF, demo cast) was missing from `mix.exs` `files:`, so README references were broken for hex installs.
- **`only:`/`except:` now redact read results** — excluded fields are stripped from every row returned by `list`, `get`, and batch tools (previously they only affected input params and resource metadata) (#141).
- **Tool name pluralization** — `singularize_resource/1` now uses `Plurality` for noun inflection and keeps already-singular words ending in "s" intact. Tool names for `status`, `analysis`, `business`, `series`, `class`, `address`, and `news` are no longer truncated (`get_status` instead of `get_statu`, etc.) (#128)
- **Compile warnings** — grouped `build_assoc_params/1` clauses and silenced the unused `assoc` parameter in `child_fk/3` so the lint CI job (`--warnings-as-errors`) passes.

### Testing
- 874 tests across CRUD, filtering, batch, preload, scope, redaction, auth, supervision, and atom-safety suites.
- Verified end-to-end: fresh Phoenix 1.8.9 app (SQLite, Elixir 1.20/OTP 29) installing from git, mounted at `/mcp`, driven over MCP Streamable HTTP — scope isolation, `except:` redaction, JSON output, batch/include, plural tool names, and boot with the documented supervision pattern all confirmed.
- CI matrix: Elixir 1.18.4–1.20.0 / OTP 26–29, with format, Credo, and Dialyzer on the lint job.

### Issues Closed
- #140 — No tenant scoping by default (fixed via `scope:` option)
- #141 — `except:` does not redact read results
- #142 — Remote unbounded atom creation via `order_by`
- #143 — Documented supervision child spec cannot boot
- #144 — `expose` won't compile on schemas with `has_through`
- #145 — Batch operations silently no-op
- #146 — `include`/`preloadable` silently ignored
- #147 — Tool results are `inspect/1` output, not JSON
- #148 — `Ectomancer.child_spec/2` returns a bare list
- #149 — Broken pluralization in tool names
- #150 — `limit` silently hard-capped at 100
- #151 — README `authorize: with:` syntax errors
- #152 — Playground + demo assets not shipped in the hex package
- #153 — Batch operations not atomic despite "transactional"/"atomically" claims

## [1.6.0] - 2026-07-20

### Added
- **MCP Prompts** — `prompt/2` macro for structured, parameterized prompt templates with argument validation (#122)

  Define prompts alongside your tools:
  ```elixir
  prompt :analyze_churn do
    description "Analyze user churn risk"
    argument :cohort, :string, required: true, description: "User cohort"
    messages fn args ->
      [%{role: :user, content: %{type: :text, text: "Analyze churn for #{args["cohort"]}"}}]
    end
  end
  ```

  Supports `:string`, `:integer`, `:float`, `:boolean`, `:list`, and `:map` argument types with `required`, `description`, `default`, and `enum` options. Arguments are validated by Anubis before the messages callback runs. Registered automatically as MCP prompts — visible via `prompts/list` and callable via `prompts/get`.

- **Upsert operations** — `:upsert` action for insert-or-update workflows with configurable conflict target and `on_conflict` control (#117)

  ```elixir
  expose MyApp.Products.Product,
    actions: [:upsert],
    conflict_target: :sku,
    on_conflict: :replace_all
  ```

  Returns `{:ok, {record, :inserted | :updated}}`. Supports composite conflict targets (`conflict_target: [:org_id, :sku]`) and selective `on_conflict: [set: [:name, :avatar_url]]`. Automatically restores soft-deleted records. `conflict_target` is required at compile time.

- **Batch operations** — `batch_create`, `batch_update`, `batch_destroy` for transactional multi-record operations (#116)

  ```elixir
  expose MyApp.Accounts.User,
    actions: [:batch_create, :batch_update, :batch_destroy],
    batch_size: 200
  ```

  Each runs inside a single `repo.transaction` with individual try/rescue per item — invalid records are collected without aborting valid ones. Returns `%{succeeded: [...], failed: [...], total: N}`. Configurable `:batch_size` (default: `100`) enforced before any DB interaction. Full authorization, scope, and soft-delete support.

- **SSE and WebSocket transport support** — three transport options for MCP protocol serving (#120)

  | Transport | Status | Route |
  |---|---|---|
  | **Streamable HTTP** (MCP 2025-03-26) | **Default** | `forward "/", Ectomancer.Plug` |
  | **SSE** (MCP 2024-11-05) | Deprecated | `get "/sse"` + `post "/sse"` |
  | **WebSocket** | Available | `socket "/mcp/ws", Ectomancer.Plug.WebSocket` |

  Streamable HTTP uses a single endpoint with session header (`mcp-session-id`) and streaming responses. WebSocket supports actor extraction via query params or `x_headers`. Use `Ectomancer.child_spec/2` for multi-transport supervision.

- **Igniter installer** — `mix igniter.install ectomancer` for fully automated setup (#119)

  Automatically: adds dependency, discovers schemas with interactive selection, generates `lib/my_app/mcp.ex`, patches `config/config.exs`, injects `forward` route into the router, adds a supervisor to the supervision tree via AST patching, and prompts for transport selection. Idempotent — safe to re-run.

- **Per-action authorization for Oban bridge** — `expose_oban_jobs` now supports granular authorize rules per action (#121)

  ```elixir
  expose_oban_jobs authorize: [
    all: fn actor, _action -> actor.role == :admin end,
    list_queues: :public,
    cancel_job: fn actor, _action -> actor.role == :admin end
  ]
  ```

  Supports function, module, `:none`/`:public`, or keyword lists with `:all` fallback. Unlisted actions fall through to the global authorization from `use Ectomancer`.

- **Custom MCP Resources** — `resource/2` macro for defining custom resources alongside auto-generated schema resources (v1.4.0 — listed here for discoverability)
- **Rate limiting** — configurable token bucket per tool or globally (v1.4.0)

### Changed
- Internal codebase refactored into focused submodules with reduced duplication (#118) — no user-facing API changes

### No breaking changes

## [1.5.0] - 2026-07-17

### Added
- Global authorization policy support (#113)

## [1.4.0] - 2026-07-12

### Added
- change: Add :telemetry events for tools, repo, auth, and rate limiter (#110)

### Fixed
- Silence installation/teardown logs during test runs (#111)

## [1.3.1] - 2026-06-24

### Added
- Support for Elixir 1.20.0 and OTP 29

### Changed
- Updated dependencies to latest compatible versions

### Fixed
- Elixir 1.20 compatibility:
  - Removed unreachable `parse_auth_handler(nil)` clause in `Ectomancer.Expose`
  - Merged `do_execute/5` clauses into single function with runtime arity check in `Ectomancer.Tool`
  - Eliminated type warnings by conditionally generating authorization and execute code in `Ectomancer.Tool` and `Ectomancer.Resource`
  - Fixed `Authorization.check/3` spec to include `{:ok, :scoped, fun()}` return type
  - Updated `test/support` loading to use `elixirc_paths` instead of `Code.require_file`
  - Fixed oban bridge test to avoid always-false type assertion

### Testing
- Increased test coverage to 80%+

## [1.3.0] - 2026-05-19

### Added
- `resource/2` macro for defining custom MCP resources, parallel to the existing `tool/2` macro
  - Static resources (`uri "scheme://path"`) and templated resources (`uri "scheme://{var}"`)
  - Optional `authorize` block for access control (inline function, policy module, or `:none`)
  - Configurable `mime_type` (defaults to `"text/plain"`)
  - Read handler `fn params, actor -> {:ok, content} | {:error, reason} end`
- Per-schema metadata resources now auto-generated from `expose` alongside existing tools
- `:resource` option in `expose/2` accepts `false` to opt out of per-schema resource generation
- 19 new tests for custom resource DSL

### Changed
- `use Ectomancer` now imports `resource: 2` macro
- Capabilities updated to include `[:tools, :resources]`

## [1.2.1] - 2026-05-13

### Fixed
- **Hex publish compatibility** — Replaced `inflex` (GitHub dep, blocked hex.publish) with
  `plurality` (Hex dep) for route name singularization. Plurality is a modern, zero-regex
  inflection library with verified accuracy across 80k+ noun pairs.

### Changed
- `mix.exs` dependency: `inflex` → `plurality ~> 0.2`
- `RouteIntrospection.singularize/1` now calls `Plurality.singularize/1` directly

## [1.2.0] - 2026-05-13

### Added
- **MCP Resources for schema discovery** — Each `expose`d schema now automatically registers an MCP resource at `ectomancer://schemas/{name}` returning full schema metadata (fields, types, associations, primary key, available actions). A top-level `ectomancer://schemas` resource lists all registered schemas. Opt-out per schema with `resource: false`. (Closes #56)
- **Dynamic association preloading** — New `preloadable` option for `expose` allows LLMs to dynamically request associated records via an `include` parameter on `list` and `get` tools. Supports `preloadable: true` (all associations) or `preloadable: [:posts, :comments]` (specific). Requested includes are validated against allowed associations. (Closes #57)
- **Rate limiting** — Token bucket algorithm with ETS storage. Configurable per-tool and global limits. Opt-in via `config :ectomancer, :rate_limits`.
- **Multi-repo support** — expose schemas from different repos with `expose User, repo: MyApp.ReplicaRepo`. Falls back to global repo config.
- **Browser MCP client** — Zero-dependency HTML browser client at `priv/ectomancer.html`. Browse tools, call them, see results. No build step required.
- **Auto-deployed ExDoc to GitHub Pages** — New CI workflow builds docs on push to main and deploys via `actions/deploy-pages`.
- **CI, Hex, and Docs badges** to README header.

### Fixed
- `singularize` helper now handles edge cases (`status`, `address`, `series`) correctly.
- Error handling now returns structured `{:error, %{code:, message:, details:}}` tuples consistently.

### Testing
- **426 tests** (up from 260), all passing
- 28 new tests: 19 for MCP Resources, 9 for dynamic preloading
- 9 new rate limiter tests
- Validated multi-repo integration with secondary Phoenix app (SQLite)

## [1.1.0] - 2026-04-23

### Added
- Interactive setup tool (`mix ectomancer.setup`) for automatic project configuration
  - Auto-discovers Ecto schemas via module introspection and file scanning
  - Prompts for schema selection, Oban bridge, and tool namespace
  - Generates MCP module with proper `expose` declarations
  - Updates mix.exs, config.exs, and router files automatically
  - Derives module name from app name (e.g., `TestEctoApp.MCP`)
- Schema discovery module (`Ectomancer.Installer.SchemaDiscovery`) with dual discovery strategy
- Config updater (`Ectomancer.Installer.ConfigUpdater`) for idempotent file patching
- Dependency checker (`Ectomancer.Installer.DependencyChecker`) for required/optional dep validation
- Template renderer (`Ectomancer.Installer.TemplateRenderer`) for MCP module generation
- Igniter installer stub (`Ectomancer.Igniter`)

### Testing
- **260 tests** (up from 223), all passing
- Full integration tests for the setup tool workflow

## [1.0.0] - 2026-03-29

### 🎉 Official v1.0.0 Release - Production Ready!

Ectomancer is now officially stable and ready for production use! Three phases of development complete.

### Added

#### Optional Oban Bridge (Issue #15) - Phase 3 Final Feature!
- New `expose_oban_jobs/0` and `expose_oban_jobs/1` macros for Oban integration
- Automatically generates 5 MCP tools for job queue management:
  - `list_oban_queues` - List all queues with job statistics (total, executing, available, retryable, discarded)
  - `get_queue_depth` - Get detailed counts for a specific queue
  - `list_stuck_jobs` - Find executing jobs with optional filters (queue, worker, min_age, limit)
  - `retry_job` - Retry failed or discarded jobs by ID
  - `cancel_job` - Cancel or delete jobs by ID
- Only activates when Oban is in dependencies (optional dependency support)
- Supports `:namespace` option for tool naming (e.g., `background_list_oban_queues`)
- Comprehensive test coverage (13 tests)

```elixir
# Expose all Oban job management tools
expose_oban_jobs

# With namespace prefix
expose_oban_jobs(namespace: :background)
# Generates: background_list_oban_queues, background_get_queue_depth, etc.
```

#### Phoenix Route Introspection (Issue #14) - Phase 3 Complete!
- New `expose_routes/1` macro to auto-generate MCP tools from Phoenix router
- Support for all HTTP methods: GET, POST, PUT, PATCH, DELETE
- Smart tool naming with automatic singularization:
  - `/users` → `get_users`, `post_users`
  - `/users/:id` → `get_user`, `put_user`, `delete_user`
- Route filtering options:
  - `:only` - Include only specific paths
  - `:except` - Exclude specific paths  
  - `:methods` - Filter by HTTP methods
  - `:namespace` - Prefix tool names (e.g., `api_get_users`)
- Automatic path parameter mapping to tool parameters
- Direct controller action execution via `Plug.Test.conn`
- Proper handling of `Plug.Conn.AlreadySentError`

```elixir
# Expose all routes
expose_routes MyAppWeb.Router

# With filtering
expose_routes MyAppWeb.Router,
  only: ["/api/users"],
  namespace: :api,
  methods: ["GET", "POST"]
```

### Testing
- **223 tests** (up from 193)
- **30 new tests**: 13 for Oban bridge, 17 for route introspection
- Full integration tested with sweetcorn Phoenix app including:
  - Oban job insertion, retry, and cancellation via MCP tools
  - Route tool execution through Phoenix controllers
  - All authorization strategies working with new features

### Issues Closed
- [#15](https://github.com/GustavoZiaugra/ectomancer/issues/15) - Create optional Oban bridge for job queue management
- [#14](https://github.com/GustavoZiaugra/ectomancer/issues/14) - Implement Phoenix route introspection for MCP tools

## [0.1.0-rc.3] - 2026-03-18

### Added

#### Read-Only Mode (Issue #12)
- New `:readonly` option for `expose/2` macro
- When `readonly: true`, only generates `:list` and `:get` tools
- Prevents create, update, destroy operations
- Perfect for public read-only access to data

```elixir
expose MyApp.Blog.Post, readonly: true
# Generates only: list_posts, get_post
```

#### Changeset Error Mapping (Issue #13)
- Enhanced error messages from Ecto changeset validations
- Automatic categorization of validation errors:
  - **presence**: Missing required fields
  - **format**: Invalid format (email regex, etc.)
  - **inclusion**: Value not in allowed set
  - **confirmation**: Confirmation doesn't match
  - **length**: String length issues
  - **comparison**: Numeric comparison failures

- Improved database error detection:
  - **unique_violation**: "Duplicate value: Record with this value already exists"
  - **foreign_key_violation**: "Invalid reference: Related record does not exist"
  - **not_null_violation**: "Missing required parameter: Field Name"

- Schema changeset integration
  - Uses schema's `changeset/2` function when available
  - Ensures unique_constraint validations work properly
  - Returns structured error responses instead of binary strings

### Changed
- Updated README.md with read-only mode and error handling documentation
- Enhanced error categorization in `format_error/1`

### Fixed
- Fixed unique constraint violations to return proper error responses
- Fixed foreign key violations to show descriptive messages
- Fixed changeset validation errors to show field names and messages

### Testing
- **193 tests** (up from 172)
- **21 new tests**: 16 for read-only mode, 6 for error mapping
- Full integration tested with sweetcorn Phoenix app
- All authorization strategies still working

### Issues Closed
- [#12](https://github.com/GustavoZiaugra/ectomancer/issues/12) - Implement read-only mode for expose macro
- [#13](https://github.com/GustavoZiaugra/ectomancer/issues/13) - Map Ecto changeset errors to MCP error responses

## [0.1.0-rc.2] - 2026-03-17

### Added

#### Authorization System (Phase 2)
- **Inline function authorization** - Simple auth checks with inline functions
  ```elixir
  authorize fn actor, action -> actor.role == :admin end
  ```
- **Policy module authorization** - Reusable authorization logic via behavior
  ```elixir
  authorize with: MyApp.Policies.UserPolicy
  ```
- **Public access** - `:none` authorization for public endpoints
  ```elixir
  authorize :none
  ```
- **Per-schema authorization** - Global auth rules for all actions on a schema
- **Per-action authorization** - Fine-grained control with action-specific rules
- **Authorization cascade** - Multiple auth levels work together

#### Binary ID / UUID Support
- Full support for `binary_id` primary keys
- Automatic UUID string casting
- Works with all CRUD operations

#### Enhanced Error Messages
- Descriptive error messages (e.g., "Missing required parameter: User id")
- Proper MCP error codes (-32602 for validation, -32603 for internal)
- Field identification in error responses

### Changed
- Updated README.md with comprehensive authorization documentation
- Improved error handling with better error categorization

### Fixed
- Fixed binary_id primary key handling in get/update/destroy operations
- Fixed Peri validation compatibility with JSON Schema format
- Fixed tool parameter generation for nested blocks
- Fixed atom vs string key handling in normalize_params

### Security
- SQL injection prevention via parameterized queries
- Row limits to prevent memory exhaustion (100 records default)
- Authorization checks before tool execution
- Proper error messages without exposing internal details

### Testing
- **172 tests** (up from 128)
- **35 authorization-specific tests**
- All authorization strategies tested
- Full integration tested with sweetcorn Phoenix app

### Issues Closed
- [#10](https://github.com/GustavoZiaugra/ectomancer/issues/10) - Design and implement authorization hook system
- [#11](https://github.com/GustavoZiaugra/ectomancer/issues/11) - Add per-schema and per-action authorization granularity
- [#35](https://github.com/GustavoZiaugra/ectomancer/issues/35) - Fix critical bugs in binary ID handling and tool parameter schemas

## [0.1.0-rc.1] - 2026-03-16

### Added
- First release candidate with fully functional CRUD operations
- Core MCP server implementation via `Ectomancer` module
- `expose/2` macro for auto-generating CRUD tools from Ecto schemas (list, get, create, update, destroy)
- `tool/2` macro for custom tool definitions with param validation
- `Ectomancer.Plug` for seamless Phoenix router integration
- `Ectomancer.Repo` abstraction supporting all major CRUD operations
- Automatic actor extraction and threading through `conn.assigns`
- Field filtering support via `:only` and `:except` options
- Namespace support to prevent tool naming collisions
- Comprehensive test suite (128 tests, all passing)
- Full Credo and Dialyzer compliance
- Support for Phoenix 1.7 and 1.8
- MIT License

### Fixed
- Fixed Peri schema validation crashes by disabling params in exposed tools
- Fixed GenServer crashes during CRUD operations with proper error handling
- Fixed tool execution to return proper Anubis Response format
- Fixed repo error handling with comprehensive try/rescue blocks

### Security
- SQL injection prevention via parameterized queries in Repo operations
- Row limits to prevent memory exhaustion (100 records default)
- Proper error messages without exposing internal details

[Unreleased]: https://github.com/GustavoZiaugra/ectomancer/compare/v3.0.5...HEAD
[3.0.5]: https://github.com/GustavoZiaugra/ectomancer/compare/v3.0.4...v3.0.5
[3.0.4]: https://github.com/GustavoZiaugra/ectomancer/compare/v3.0.3...v3.0.4
[3.0.3]: https://github.com/GustavoZiaugra/ectomancer/compare/v3.0.2...v3.0.3
[3.0.2]: https://github.com/GustavoZiaugra/ectomancer/compare/v3.0.1...v3.0.2
[3.0.1]: https://github.com/GustavoZiaugra/ectomancer/compare/v3.0.0...v3.0.1
[3.0.0]: https://github.com/GustavoZiaugra/ectomancer/compare/v2.0.1...v3.0.0
[2.0.1]: https://github.com/GustavoZiaugra/ectomancer/compare/v2.0.0...v2.0.1
[2.0.0]: https://github.com/GustavoZiaugra/ectomancer/compare/v1.7.1...v2.0.0
[1.7.1]: https://github.com/GustavoZiaugra/ectomancer/compare/v1.7.0...v1.7.1
[1.7.0]: https://github.com/GustavoZiaugra/ectomancer/compare/v1.6.0...v1.7.0
[1.6.0]: https://github.com/GustavoZiaugra/ectomancer/compare/v1.5.0...v1.6.0
[1.5.0]: https://github.com/GustavoZiaugra/ectomancer/compare/v1.4.0...v1.5.0
[1.4.0]: https://github.com/GustavoZiaugra/ectomancer/compare/v1.3.1...v1.4.0
[1.3.1]: https://github.com/GustavoZiaugra/ectomancer/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/GustavoZiaugra/ectomancer/compare/v1.2.1...v1.3.0
[1.2.1]: https://github.com/GustavoZiaugra/ectomancer/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/GustavoZiaugra/ectomancer/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/GustavoZiaugra/ectomancer/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/GustavoZiaugra/ectomancer/releases/tag/v1.0.0
[0.1.0-rc.4]: https://github.com/GustavoZiaugra/ectomancer/releases/tag/v0.1.0-rc.4
[0.1.0-rc.3]: https://github.com/GustavoZiaugra/ectomancer/releases/tag/v0.1.0-rc.3
[0.1.0-rc.2]: https://github.com/GustavoZiaugra/ectomancer/releases/tag/v0.1.0-rc.2
[0.1.0-rc.1]: https://github.com/GustavoZiaugra/ectomancer/releases/tag/v0.1.0-rc.1
