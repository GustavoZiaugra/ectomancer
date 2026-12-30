defmodule Ectomancer.RouteIntrospection do
  @moduledoc """
  Turns the routes of a Phoenix router into MCP tools.

  Each tool sends an in-process request through the router, so the application's
  own protection applies: router pipelines, controller plugs and `action_fallback`
  run as they do for an HTTP request. If a plug halts the request, the tool returns
  that response and the action does not run.

  ## The actor

  The actor of the MCP request (see `Ectomancer.Plug`) is in
  `conn.assigns.ectomancer_actor` before the first plug runs. It is `nil` when there
  is no actor. The MCP client's own headers, cookies and session are not passed on,
  so a pipeline that identifies the user from those must also accept this assign:

      def fetch_current_user(conn, _opts) do
        case conn.assigns[:ectomancer_actor] do
          %MyApp.Accounts.User{} = user -> assign(conn, :current_user, user)
          _ -> fetch_current_user_from_session(conn)
        end
      end

  Only the server sets this assign. Tool arguments cannot change it.

  ## Arguments

    * Each path parameter is a required string. A glob (`*path`) is an optional
      string of segments separated by `/`. Values are percent-encoded, so they
      cannot change the rest of the path. Empty, `.` and `..` segments are refused,
      as are values that lead to another route of the router.
    * `query` is an object with the query parameters.
    * `body` is an object, sent as JSON. Only `POST`, `PUT` and `PATCH` tools
      have it.

  When a path parameter is itself named `query` or `body`, the object is named
  `query_params` or `body_params` instead.

  ## The request

  The session is empty and is not kept. Endpoint plugs do not run. The host is
  always `www.example.com`, so routes in a scope for another host are refused. The
  scheme is `http` and the remote address is `0.0.0.0`. CSRF protection is off,
  because no browser session is involved. The request ends when the MCP call is
  cancelled.

  Only the pipelines of the router given to `expose_routes/2` run. Routes behind a
  `forward` are not exposed. If you expose the router they are forwarded to directly,
  the pipelines around the `forward` do not run, so it must protect itself.

  ## The result

  The tool returns the status, the `location` header if there is one, and the body.
  Statuses from 400 are returned as tool errors. The body is cut at
  `:max_response_bytes` (100,000 by default), and binary bodies are described
  instead of returned.

  ## Tool names

  A tool is named after the method and path, such as `get_users` and `get_user` for
  `/users` and `/users/:id`. When routes would share a name, those with path
  parameters get them as a suffix: `get_series` and `get_series_by_id`.

  This module requires Plug to be available at runtime for route execution.
  """

  alias Ectomancer.RouteIntrospection.Dispatcher
  alias Plug.Conn.Query

  @http_method_prefixes %{
    "GET" => "get",
    "POST" => "post",
    "PUT" => "put",
    "PATCH" => "patch",
    "DELETE" => "delete",
    "*" => "call"
  }

  # All other methods, also custom ones, count as mutating
  @read_only_http_methods ["GET", "HEAD", "OPTIONS"]

  require Logger

  @body_http_methods ["POST", "PUT", "PATCH"]

  @default_max_response_bytes 100_000

  # Plug and Phoenix are optional; validate_router!/1 checks for them first.
  @compile {:no_warn_undefined,
            [
              Dispatcher,
              Phoenix.Router,
              Plug.Conn,
              Query,
              Plug.Exception
            ]}

  @doc """
  Parses a Phoenix route path and extracts parameters.
  """
  @spec parse_path_params(String.t()) :: {String.t(), [{atom(), :param | :glob}]}
  def parse_path_params(path) do
    segments = String.split(path, "/", trim: true)
    {static_parts, params} = parse_segments(segments)
    static_path = "/" <> Enum.join(static_parts, "/") <> "/"
    {static_path, params}
  end

  defp parse_segments(segments) do
    {static_parts, params} =
      Enum.reduce(segments, {[], []}, fn segment, {static, params} ->
        case split_segment(segment) do
          {:static, text} -> {[text | static], params}
          {type, "", name} -> {static, [{String.to_atom(name), type} | params]}
          {type, prefix, name} -> {[prefix | static], [{String.to_atom(name), type} | params]}
        end
      end)

    {Enum.reverse(static_parts), Enum.reverse(params)}
  end

  @doc """
  Builds a tool name from a route.
  """
  @spec build_tool_name({String.t(), String.t(), module(), atom()}) :: atom()
  def build_tool_name(route), do: build_tool_name(route, nil)

  @spec build_tool_name({String.t(), String.t(), module(), atom()}, atom() | nil) :: atom()
  def build_tool_name({method, path, _controller, _action}, namespace) do
    {has_params, path_segments} = extract_path_segments(path)

    method_prefix = Map.get(@http_method_prefixes, method)
    path_part = Enum.join(path_segments, "_")

    resource_name =
      if path_part != "" do
        if has_params do
          singularize(path_part)
        else
          path_part
        end
      else
        "root"
      end

    base_name = "#{method_prefix}_#{resource_name}"

    if namespace do
      String.to_atom("#{namespace}_#{base_name}")
    else
      String.to_atom(base_name)
    end
  end

  defp extract_path_segments(path) do
    segments = path |> String.split("/", trim: true) |> Enum.map(&split_segment/1)
    has_params = Enum.any?(segments, &(elem(&1, 0) != :static))

    clean_segments =
      Enum.flat_map(segments, fn
        # An escaped colon or asterisk cannot be part of a module name
        {:static, text} -> [String.replace(text, [":", "*"], "_")]
        {_type, "", _name} -> []
        {_type, prefix, _name} -> [prefix]
      end)

    {has_params, clean_segments}
  end

  defp singularize(name) do
    Plurality.singularize(name)
  end

  @doc """
  Extracts routes from a Phoenix router module.
  """
  @spec get_routes(module()) :: [{String.t(), String.t(), module(), atom()}]
  def get_routes(router_module) do
    if function_exported?(router_module, :__routes__, 0) do
      router_module.__routes__()
      |> extract_routes()
      |> Enum.reject(&forward?(router_module, &1))
    else
      []
    end
  end

  # Phoenix 1.7 marks forwards here, Phoenix 1.8 in the route's metadata.
  defp forward?(router_module, {method, _path, plug, _opts}) do
    method == "*" and function_exported?(router_module, :__forward__, 1) and
      router_module.__forward__(plug) != nil
  end

  defp extract_routes(routes) when is_list(routes) do
    routes
    |> Enum.flat_map(fn
      %{} = route ->
        extract_from_map_route(route)

      {path, spec} when is_tuple(spec) ->
        extract_from_spec(path, spec)

      {_path, nested_routes} when is_list(nested_routes) ->
        extract_routes(nested_routes)

      _ ->
        []
    end)
  end

  # Only controller actions become tools. Forwards (such as the MCP endpoint
  # itself), LiveViews and plugs with other options have no action to call.
  defp extract_from_map_route(%{metadata: %{forward: _}}), do: []
  defp extract_from_map_route(%{plug: Phoenix.LiveView.Plug}), do: []

  defp extract_from_map_route(%{
         path: path,
         plug: controller,
         plug_opts: action,
         verb: verb
       })
       when is_atom(action) and action != nil do
    method =
      case verb do
        :* -> "*"
        :get -> "GET"
        :post -> "POST"
        :put -> "PUT"
        :patch -> "PATCH"
        :delete -> "DELETE"
        other -> to_string(other) |> String.upcase()
      end

    [{method, path, controller, action}]
  end

  defp extract_from_map_route(_), do: []

  defp extract_from_spec(path, {method, controller, action, _opts}) do
    [{method, path, controller, action}]
  end

  defp extract_from_spec(_path, _spec) do
    []
  end

  @doc """
  Filters routes based on options.
  """
  @spec filter_routes([{String.t(), String.t(), module(), atom()}], keyword()) ::
          [{String.t(), String.t(), module(), atom()}]
  def filter_routes(routes, opts) do
    only = Keyword.get(opts, :only)
    except = Keyword.get(opts, :except)
    methods = Keyword.get(opts, :methods)

    routes
    |> filter_by_only(only)
    |> filter_by_except(except)
    |> filter_by_methods(methods)
  end

  defp filter_by_only(routes, nil), do: routes

  defp filter_by_only(routes, only) do
    Enum.filter(routes, fn {_method, path, _controller, _action} ->
      path in only
    end)
  end

  defp filter_by_except(routes, nil), do: routes

  defp filter_by_except(routes, except) do
    Enum.reject(routes, fn {_method, path, _controller, _action} ->
      path in except
    end)
  end

  defp filter_by_methods(routes, nil), do: routes

  defp filter_by_methods(routes, methods) do
    Enum.filter(routes, fn {method, _path, _controller, _action} ->
      method in methods
    end)
  end

  @doc """
  Exposes Phoenix routes as MCP tools.

  ## Authorization

  Mutating routes (`POST`, `PUT`, `PATCH`, `DELETE`, catch-all `*`, and custom
  methods) require effective authorization. At compile time `expose_routes/2` raises if a mutating
  route is exposed without an `:authorize` option and without an explicit public
  opt-out (`authorize: :none`/`:public`). Authorization inherited from
  `use Ectomancer, authorize: ...` satisfies the guard. Read-only (`GET`, `HEAD`,
  `OPTIONS`) routes are always allowed; restrict exposure to them with `methods: ["GET"]`. They are
  then protected only by the router's pipelines and the controller's plugs.

      expose_routes MyAppWeb.Router, authorize: fn actor, _action -> actor.role == :admin end

      expose_routes MyAppWeb.Router, authorize: MyApp.Policies.RoutePolicy

      # Explicit public opt-in (mutating routes allowed)
      expose_routes MyAppWeb.Router, authorize: :none

  Functions and policy modules receive `:get` for GET, `:create` for POST, `:update`
  for PUT and PATCH, `:destroy` for DELETE, and `:execute` for all other methods.

  A policy that returns `{:ok, :scoped, fun}` allows only some rows. A route cannot
  apply that limit, so the call is refused. Pass an `:authorize` option that returns
  `true` for routes whose controller limits the rows itself.

  ## Options

    * `:only` - Only expose matching paths
    * `:except` - Skip matching paths
    * `:methods` - Only expose matching HTTP methods
    * `:namespace` - Prefix tool names with a namespace
    * `:authorize` - Authorization handler (function, policy module, or `:none`/`:public`).
      It runs before the request; the application's own plugs run in any case.
    * `:max_response_bytes` - The most bytes of a response body that a tool returns
      (default: 100,000)
  """
  defmacro expose_routes(router_module, opts \\ []) do
    router = Macro.expand(router_module, __CALLER__)

    validate_router!(router)

    opts = Ectomancer.Authorization.expand_option(opts, __CALLER__)
    routes = get_routes(router)
    filtered_routes = filter_routes(routes, opts)

    namespace = Keyword.get(opts, :namespace)

    max_response_bytes =
      opts
      |> Keyword.get(:max_response_bytes, @default_max_response_bytes)
      |> validate_max_response_bytes!()

    global_auth_raw = Ectomancer.fetch_global_auth(__CALLER__.module)

    # The option replaces the server-level policy
    auth_config =
      if is_nil(opts[:authorize]),
        do: Ectomancer.Authorization.parse_server_config(global_auth_raw),
        else: Ectomancer.Authorization.parse_authorization_config(opts[:authorize], [])

    validate_mutating_authorized!(
      filtered_routes,
      opts[:authorize],
      global_auth_raw,
      auth_config
    )

    tool_definitions =
      filtered_routes
      |> assign_tool_names(namespace)
      |> Enum.map(fn {route, tool_name} ->
        auth_handler = Ectomancer.Authorization.handler_for(auth_config, route_action(route))

        generate_route_tool(
          router,
          route,
          tool_name,
          namespace,
          auth_handler,
          max_response_bytes
        )
      end)

    quote do
      (unquote_splicing(tool_definitions))
    end
  end

  # The action that authorization functions and policies receive
  defp route_action({method, _path, _controller, _action}) do
    case method do
      "GET" -> :get
      "POST" -> :create
      "PUT" -> :update
      "PATCH" -> :update
      "DELETE" -> :destroy
      _ -> :execute
    end
  end

  # Fail closed: routes that can mutate (everything but GET, HEAD and OPTIONS)
  # require effective authorization unless the caller explicitly opts in to
  # public access with `authorize: :none`/`:public`.
  defp validate_mutating_authorized!(routes, authorize_raw, global_auth_raw, auth_config) do
    unprotected =
      routes
      |> Enum.filter(fn {method, _path, _controller, _action} = route ->
        action = route_action(route)

        method not in @read_only_http_methods and
          is_nil(Ectomancer.Authorization.handler_for(auth_config, action)) and
          not Ectomancer.Authorization.explicitly_public_opt_out?(authorize_raw, action) and
          not Ectomancer.Authorization.explicitly_public_opt_out?(global_auth_raw, action)
      end)
      |> Enum.map(fn {method, path, _controller, _action} -> "HTTP #{method} #{path}" end)

    if unprotected != [] do
      raise ArgumentError, """
      `expose_routes` exposes mutating route(s) without effective authorization: \
      #{Enum.join(unprotected, ", ")}. Anonymous callers could invoke them and change data.

      To fix, either:
        * add real authorization, e.g. `expose_routes MyAppWeb.Router, authorize: fn actor, _action -> actor.role == :admin end`
        * restrict to read-only routes with `methods: ["GET"]`
        * explicitly opt in to public mutation with `expose_routes MyAppWeb.Router, authorize: :none`
      """
    end
  end

  @doc false
  def validate_router!(router) do
    unless Code.ensure_loaded?(Plug) do
      raise ArgumentError,
            "expose_routes requires Plug to be available. " <>
              "Add {:plug, \"~> 1.16\"} to your dependencies."
    end

    case Code.ensure_compiled(router) do
      {:module, _} ->
        :ok

      {:error, reason} ->
        raise ArgumentError,
              "Could not compile router #{inspect(router)}: #{reason}. "
    end

    unless function_exported?(router, :__routes__, 0) do
      raise ArgumentError,
            "Router #{inspect(router)} does not implement __routes__/0. "
    end
  end

  defp validate_max_response_bytes!(max) when is_integer(max) and max > 0, do: max

  defp validate_max_response_bytes!(other) do
    raise ArgumentError,
          "expose_routes expects :max_response_bytes to be a positive integer, " <>
            "got: #{Macro.to_string(other)}"
  end

  @doc false
  # Gives every route its own tool name. Names that only one route has never
  # change, because clients refer to them.
  def assign_tool_names(routes, namespace) do
    named = Enum.map(routes, &{&1, build_tool_name(&1, namespace)})
    counts = Enum.frequencies_by(named, fn {_route, name} -> name_key(name) end)

    taken =
      for {_route, name} <- named, counts[name_key(name)] == 1, into: MapSet.new() do
        name_key(name)
      end

    {named, _taken} =
      Enum.map_reduce(named, taken, fn {route, name}, taken ->
        if counts[name_key(name)] == 1 do
          {{route, name}, taken}
        else
          name = Enum.find(name_candidates(route, name), &(name_key(&1) not in taken))
          {{route, name}, MapSet.put(taken, name_key(name))}
        end
      end)

    named
  end

  # The tool module is named after the camelized tool name.
  defp name_key(name), do: name |> to_string() |> Macro.camelize()

  defp name_candidates({_method, path, _controller, action}, name) do
    {_static_path, params} = parse_path_params(path)

    specific =
      if params == [],
        do: to_string(name),
        else: "#{name}_by_#{Enum.map_join(params, "_and_", fn {param, _type} -> param end)}"

    [specific, "#{specific}_#{action}"]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{specific}_#{action}_#{&1}"))
    |> Stream.map(&String.to_atom/1)
  end

  @doc false
  # Runs in the body of the server module, after the tools defined above it.
  def warn_on_collision(components, tool_name) do
    if Enum.any?(components, fn {_module, opts} -> opts[:name] == tool_name end) do
      IO.warn(
        "Route tool naming collision: #{tool_name} is already defined in this server " <>
          "and will be replaced. Pass :namespace to expose_routes to rename the route tools."
      )
    end
  end

  defp generate_route_tool(router, route, tool_name, namespace, auth_handler, max_response_bytes) do
    {method, path, controller, action} = route

    {_path_template, route_params} = parse_path_params(path)

    description =
      build_route_description(method, path, controller, action, namespace) <>
        build_argument_description(method, path)

    handler =
      quote do
        fn
          params, actor, nil ->
            Ectomancer.RouteIntrospection.execute_route(
              unquote(router),
              unquote(route |> Tuple.to_list() |> then(&{:{}, [], &1})),
              params,
              actor,
              unquote(max_response_bytes)
            )

          _params, _actor, _scope ->
            Ectomancer.RouteIntrospection.refuse_scope()
        end
      end

    param_declarations =
      build_param_declarations(route_params ++ data_param_declarations(method, path))

    quote do
      Ectomancer.RouteIntrospection.warn_on_collision(
        Module.get_attribute(__MODULE__, :components) || [],
        unquote(to_string(tool_name))
      )

      tool unquote(tool_name) do
        description(unquote(description))
        unquote(param_declarations)
        unquote(generate_authorize_call(auth_handler))
        __generated_tool__(unquote(route_action(route)))
        handle(unquote(handler))
      end
    end
  end

  # The names of the arguments that hold the query and the body.
  defp data_params(method, path) do
    {_static_path, params} = parse_path_params(path)
    bodies = if method in @body_http_methods, do: [:body, :body_params], else: []

    pick = fn names -> Enum.find(names, &(not List.keymember?(params, &1, 0))) end
    %{query: pick.([:query, :query_params]), body: pick.(bodies)}
  end

  defp data_param_declarations(method, path) do
    for {_kind, name} <- data_params(method, path), name != nil, do: {name, :data}
  end

  defp build_argument_description(method, path) do
    %{query: query, body: body} = data_params(method, path)

    Enum.join([
      if(query, do: ". Query parameters go in `#{query}`", else: ""),
      if(body, do: ". The JSON request body goes in `#{body}`", else: "")
    ])
  end

  @doc false
  def generate_authorize_call(nil), do: Ectomancer.Authorization.authorize_to_ast(nil)

  def generate_authorize_call(handler) do
    Ectomancer.Authorization.authorize_to_ast(handler)
  end

  @doc false
  def build_param_declarations([]), do: quote(do: :ok)

  @doc false
  def build_param_declarations(route_params) do
    route_params
    |> Enum.map(fn
      {name, :param} -> quote(do: param(unquote(name), :string, required: true))
      {name, :glob} -> quote(do: param(unquote(name), :string))
      {name, :data} -> quote(do: param(unquote(name), :map))
    end)
    |> case do
      [] -> quote(do: :ok)
      [single] -> single
      multiple -> {:__block__, [], multiple}
    end
  end

  @doc false
  def build_route_description(method, path, controller, action, namespace) do
    base = "HTTP #{method} #{path} - #{Macro.underscore(controller)}##{action}"

    if namespace do
      "[#{namespace}] #{base}"
    else
      base
    end
  end

  @doc false
  # The policy allows some rows only, and the controller would not know about it.
  def refuse_scope do
    {:tool_error,
     "Unauthorized: the policy limits access to certain rows, which a route tool cannot apply"}
  end

  @doc false
  def execute_route(
        router,
        {method, path, _controller, action} = route,
        params,
        actor,
        max_response_bytes \\ @default_max_response_bytes
      ) do
    validate_plug_available!()

    params = normalize_params(params)
    names = data_params(method, path)

    with {:ok, request_path} <- build_request_path(path, params),
         {:ok, query} <- encode_query(params, names.query),
         {:ok, body} <- fetch_map(params, names.body) do
      conn =
        method
        |> normalize_http_method()
        |> Dispatcher.conn(request_path, query, body, max_response_bytes)
        |> Plug.Conn.assign(:ectomancer_actor, actor)
        |> Plug.Conn.put_private(:plug_skip_csrf_protection, true)
        |> put_empty_session()

      if reaches_route?(conn, router, route) do
        conn |> Dispatcher.dispatch(router) |> format_result("#{method} #{path} (#{action})")
      else
        {:tool_error, "These arguments do not lead to the route #{method} #{path}"}
      end
    end
  end

  defp validate_plug_available! do
    unless Code.ensure_loaded?(Plug) do
      raise ArgumentError,
            "expose_routes requires Plug to be available. Add {:plug, \"~> 1.16\"} to your dependencies."
    end
  end

  # The router could match another route than the exposed one, for example
  # "/users/me" for "/users/:id". That route may not be exposed, or may have
  # different authorization, so it must not run.
  defp reaches_route?(conn, router, {_method, path, controller, action}) do
    segments = Enum.map(conn.path_info, &URI.decode/1)

    match?(
      %{route: ^path, plug: ^controller, plug_opts: ^action},
      Phoenix.Router.route_info(router, conn.method, segments, conn.host)
    )
  end

  # Lets fetch_session/2 succeed without Plug.Session, which is an endpoint plug.
  defp put_empty_session(conn) do
    conn
    |> Plug.Conn.put_private(:plug_session, %{})
    |> Plug.Conn.put_private(:plug_session_fetch, :done)
  end

  defp encode_query(params, name) do
    case fetch_map(params, name) do
      {:ok, nil} -> {:ok, ""}
      {:ok, query} -> {:ok, Query.encode(query)}
      error -> error
    end
  rescue
    error in ArgumentError ->
      {:tool_error, "Invalid query: #{Exception.message(error)}"}
  end

  defp fetch_map(params, name) do
    case params[to_string(name)] do
      nil -> {:ok, nil}
      map when is_map(map) -> {:ok, map}
      _ -> {:tool_error, "Invalid #{name}: must be an object"}
    end
  end

  @doc false
  def normalize_http_method("*"), do: "GET"
  @doc false
  def normalize_http_method(method), do: method

  @doc false
  def normalize_params(params) do
    for {k, v} <- params, into: %{}, do: {to_string(k), v}
  end

  @doc false
  # Builds the request path one segment at a time. Values are encoded, so that
  # each one stays inside its own segment.
  def build_request_path(path_template, params) do
    path_template
    |> String.split("/", trim: true)
    |> Enum.reduce_while({:ok, []}, fn segment, {:ok, acc} ->
      case build_segment(split_segment(segment), params) do
        {:ok, segments} -> {:cont, {:ok, [acc | segments]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, []} -> {:ok, "/"}
      {:ok, segments} -> {:ok, IO.iodata_to_binary(segments)}
      error -> error
    end
  end

  defp build_segment({:static, segment}, _params), do: {:ok, ["/", encode_segment(segment)]}

  defp build_segment({:param, prefix, name}, params) do
    value = to_string(params[name])

    if value == "" or (prefix <> value) in [".", ".."] do
      invalid_path_param(name)
    else
      {:ok, ["/", encode_segment(prefix <> value)]}
    end
  end

  defp build_segment({:glob, prefix, name}, params) do
    segments = String.split(prefix <> to_string(params[name]), "/", trim: true)

    if Enum.any?(segments, &(&1 in [".", ".."])) do
      invalid_path_param(name)
    else
      {:ok, Enum.map(segments, &["/", encode_segment(&1)])}
    end
  end

  defp invalid_path_param(name) do
    {:tool_error, "Invalid #{name}: empty, \".\" and \"..\" path segments are not allowed"}
  end

  defp encode_segment(segment), do: URI.encode(segment, &URI.char_unreserved?/1)

  # Phoenix allows one parameter per segment, optionally after static text.
  defp split_segment(segment) do
    case Regex.run(~r/\A(.*?)(?<!\\)([:*])(\w+)\z/s, segment) do
      [_, prefix, ":", name] -> {:param, prefix, name}
      [_, prefix, "*", name] -> {:glob, prefix, name}
      nil -> {:static, String.replace(segment, ["\\:", "\\*"], &String.last/1)}
    end
  end

  defp format_result({:ok, %{status: status} = response}, _route) do
    kind = if status >= 400, do: :tool_error, else: :ok
    {kind, format_response(response)}
  end

  defp format_result(:not_sent, route) do
    Logger.error("Ectomancer route #{route} did not send a response")
    {:error, "Controller error"}
  end

  defp format_result({:crash, kind, reason, stack}, route) do
    # Phoenix turns some exceptions into responses, such as 404 for a missing record.
    status =
      if kind == :error,
        do: Plug.Exception.status(Exception.normalize(kind, reason, stack)),
        else: 500

    if status in 400..499 do
      {:tool_error, "Status: #{status}"}
    else
      Logger.error("Ectomancer route #{route} crashed: " <> Exception.format(kind, reason, stack))
      {:error, "Controller error"}
    end
  end

  defp format_response(%{status: status, headers: headers} = response) do
    location =
      case List.keyfind(headers, "location", 0) do
        {_, url} -> "\nLocation: #{url}"
        nil -> ""
      end

    Enum.join(["Status: #{status}#{location}" | format_body(response)], "\n\n")
  end

  defp format_body(%{size: 0}), do: []

  defp format_body(%{body: body, size: size, headers: headers}) do
    cut? = size > byte_size(body)

    case :unicode.characters_to_binary(body) do
      text when is_binary(text) and cut? -> [text, cut_note(text, size)]
      text when is_binary(text) -> [text]
      # The limit can fall inside a character
      {:incomplete, text, _rest} when cut? -> [text, cut_note(text, size)]
      _ -> ["[Binary response not shown: #{content_type(headers)}, #{size} bytes]"]
    end
  end

  defp cut_note(text, size) do
    "[Response cut: the first #{byte_size(text)} of #{size} bytes are shown]"
  end

  defp content_type(headers) do
    case List.keyfind(headers, "content-type", 0) do
      {_, type} -> type
      nil -> "unknown type"
    end
  end
end
