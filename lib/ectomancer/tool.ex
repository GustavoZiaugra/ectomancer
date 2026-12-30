if Code.ensure_loaded?(Ecto) do
  defmodule Ectomancer.Tool do
    @moduledoc """
    Custom tool DSL for defining MCP tools.

    Tools are defined with:
    - description: What the tool does
    - params: Input parameters (with types and requirements)
    - handle: The function that executes the tool logic

    The DSL generates a tool module that integrates with Anubis MCP.
    Validation is handled internally rather than by Anubis's Peri validator
    to avoid JSON encoding issues with Peri's tuple-based schema format.

    ## Parameter types

    `:string`, `:integer`, `:float`, `:decimal`, `:boolean`, `:map`, `:list` (a list of
    strings) and `{:array, inner_type}`.

    `:float` and `:decimal` accept whole numbers. The handler gets a float for `:float`
    and a string for `:decimal`, such as `"10.50"`, which `Decimal.new/1` accepts.
    Clients can send a `:decimal` as a string too, so that no digits are lost.

    The handler gets a map with string keys. An optional parameter that the client did
    not send is not in the map, so read it with `params["limit"]` instead of matching on
    it in the function head.
    """

    alias Ectomancer.Authorization

    @doc """
    Defines a new tool within an Ectomancer module.

    ## Example

        tool :greet do
          description("Greet someone by name")
          param(:name, :string, required: true)

          handle(fn params, _actor ->
            name = params["name"]
            {:ok, "Hello, \#{name}!"}
          end)
        end

    ## Authorization

    Tools can have authorization to control access:

        # Inline function
        tool :admin_only do
          description("Admin only action")
          authorize(fn actor, _action -> actor.role == :admin end)

          handle(fn _params, _actor ->
            {:ok, "Secret data"}
          end)
        end

        # Policy module
        tool :with_policy do
          description("Uses policy module")
          authorize(with: MyApp.Policies.MyPolicy)

          handle(fn _params, _actor ->
            {:ok, "Protected data"}
          end)
        end

        # No authorization (public)
        tool :public do
          description("Public endpoint")
          authorize(:none)

          handle(fn _params, _actor ->
            {:ok, "Public data"}
          end)
        end

    A policy for the whole server (`use Ectomancer, authorize: ...`) also applies to
    custom tools. A tool with its own `authorize` must pass both, and a tool with
    `authorize(:none)` is public.

    The `action` comes from the first word of the tool name, see
    `Ectomancer.Authorization`. When a policy returns a scope, a handler with three
    arguments (`fn params, actor, scope -> ... end`) receives it. Ectomancer cannot
    apply it for you, because it does not know which queries a custom tool runs.
    """
    defmacro tool(name, do: block) do
      tool_name_str = to_string(name)
      tool = parse_tool_block(block, __CALLER__)
      action = tool.generated_action || tool_action_from_name(tool_name_str)

      {auth_handler, parent_auth_handler} =
        tool_authorization(tool, action, __CALLER__.module)

      description = tool.description
      handler_ast = tool.handler
      peri_schema = build_peri_schema(tool.params)
      json_schema = build_json_schema(tool.params, tool.reject_unknown_params)

      quote do
        tool_module_name =
          Module.concat(__MODULE__, "Tool.#{Macro.camelize(unquote(tool_name_str))}")

        Ectomancer.Tool.define_tool_module(
          tool_module_name,
          unquote(tool_name_str),
          unquote(action),
          unquote(description),
          unquote(Macro.escape(peri_schema)),
          unquote(Macro.escape(json_schema)),
          unquote(auth_handler),
          unquote(handler_ast),
          unquote(parent_auth_handler),
          unquote(tool.scopes)
        )

        require Anubis.Server
        Anubis.Server.component(tool_module_name, name: unquote(tool_name_str))
      end
    end

    @doc false
    # credo:disable-for-next-line
    defmacro define_tool_module(
               module_name,
               tool_name,
               action,
               description,
               peri_schema,
               json_schema_for_clients,
               auth_handler,
               handler_ast,
               parent_auth_handler \\ nil,
               scopes \\ true
             ) do
      has_auth = not is_nil(auth_handler) or not is_nil(parent_auth_handler)
      execute_clause = build_execute_clause(has_auth, handler_ast)

      auth_clause =
        build_check_authorization_clause(has_auth, auth_handler, parent_auth_handler, scopes)

      quote do
        defmodule unquote(module_name) do
          @moduledoc unquote(description)
          @tool_name unquote(tool_name)
          @action unquote(action)
          @server unquote(__CALLER__.module)

          # Suppress compiler warnings about dead code when handler only returns {:ok, ...}
          @compile {:no_warn_unused, execute: 2}

          require Logger

          def name, do: @tool_name
          def description, do: @moduledoc
          def __mcp_component_type__, do: :tool
          def __description__, do: @moduledoc

          # Peri schema for Anubis validation (atom keys)
          def __mcp_raw_schema__, do: unquote(peri_schema)
          # Anubis >= 2.1 builds the input validator from `mcp_schema/1` when
          # exported. Without it the tool's validate_input is nil and every
          # `tools/call` argument is dropped before the handler runs.
          def mcp_schema(params) do
            Ectomancer.Tool.validate_params(__mcp_raw_schema__(), input_schema(), params)
          end

          # JSON Schema for external clients (string keys, JSON encodable)
          def input_schema, do: unquote(json_schema_for_clients)

          unquote(execute_clause)
          unquote(auth_clause)

          defp check_rate_limit(actor, frame) do
            case Ectomancer.RateLimiter.check_tool_call(@server, @tool_name, actor) do
              :ok ->
                :ok

              {:error, :rate_limited, retry_after} ->
                error = %Anubis.MCP.Error{
                  code: -32_029,
                  message: "Rate limited. Try again in #{retry_after}ms",
                  data: %{retry_after_ms: retry_after}
                }

                {:error, error, frame}
            end
          end

          # Helper function to hide handler return type from compiler analysis
          # This prevents "clause will never match" warnings when test handlers
          # only return {:ok, _} - the compiler can't track types through this function
          @dialyzer {:nowarn_function, do_execute: 5}
          defp do_execute(handler, params, scope, actor, frame) do
            params = Ectomancer.Tool.normalize_param_keys(params)

            Ectomancer.Telemetry.tool_span(@tool_name, fn ->
              result =
                cond do
                  is_function(handler, 3) ->
                    handler.(params, actor, scope)

                  is_function(handler, 2) ->
                    handler.(params, actor)

                  true ->
                    raise ArgumentError,
                          "Handler must be a function of arity 2 or 3, got: #{inspect(handler)}"
                end

              case result do
                {:ok, data} ->
                  response = %Anubis.Server.Response{
                    type: :tool,
                    content: [%{"type" => "text", "text" => Ectomancer.Output.encode!(data)}]
                  }

                  {:reply, response, frame}

                # An error the client can act on, such as an HTTP error status
                {:tool_error, text} ->
                  response = %Anubis.Server.Response{
                    type: :tool,
                    isError: true,
                    content: [%{"type" => "text", "text" => text}]
                  }

                  {:reply, response, frame}

                {:error, reason} ->
                  {code, message, data} = Ectomancer.Tool.format_error(reason)
                  error = %Anubis.MCP.Error{code: code, message: message, data: data}
                  {:error, error, frame}
              end
            end)
          rescue
            e ->
              Logger.error(
                "Ectomancer tool #{@tool_name} crashed: " <>
                  Exception.format(:error, e, __STACKTRACE__)
              )

              error = %Anubis.MCP.Error{
                code: -32_603,
                message: "Tool execution failed",
                data: %{}
              }

              {:error, error, frame}
          end
        end
      end
    end

    defp build_execute_clause(true, handler_ast) do
      quote do
        def execute(params, frame) do
          actor = frame.assigns[:ectomancer_actor]

          case check_authorization(actor, @action) do
            {:ok, :scoped, scope_fn} ->
              with :ok <- check_rate_limit(actor, frame) do
                handler = unquote(handler_ast)
                do_execute(handler, params, scope_fn, actor, frame)
              end

            :ok ->
              with :ok <- check_rate_limit(actor, frame) do
                handler = unquote(handler_ast)
                do_execute(handler, params, nil, actor, frame)
              end

            {:error, reason} ->
              error = %Anubis.MCP.Error{
                code: -32_001,
                message: "Unauthorized: #{reason}",
                data: %{}
              }

              {:error, error, frame}
          end
        end
      end
    end

    defp build_execute_clause(false, handler_ast) do
      quote do
        def execute(params, frame) do
          actor = frame.assigns[:ectomancer_actor]

          with :ok <- check_rate_limit(actor, frame) do
            handler = unquote(handler_ast)
            do_execute(handler, params, nil, actor, frame)
          end
        end
      end
    end

    defp build_check_authorization_clause(true, auth_handler, parent_auth_handler, scopes) do
      quote do
        defp check_authorization(actor, action) do
          Ectomancer.Authorization.check(
            actor,
            action,
            handler: unquote(auth_handler),
            parent_auth: unquote(parent_auth_options(parent_auth_handler)),
            scopes: unquote(scopes)
          )
        end
      end
    end

    defp build_check_authorization_clause(false, _auth_handler, _parent_auth_handler, _scopes) do
      quote do
        defp check_authorization(_actor, _action), do: :ok
      end
    end

    # One or more handlers, from the broadest level to the most specific one
    defp parent_auth_options(handlers) do
      handlers
      |> List.wrap()
      |> Enum.reduce([], fn handler, parent -> [handler: handler, parent_auth: parent] end)
    end

    # Tools from expose, expose_routes and expose_oban_jobs already include the
    # server-level policy, or left it out on purpose.
    defp tool_authorization(%{generated_action: action} = tool, _action, _module)
         when not is_nil(action),
         do: {tool.auth, tool.parent_auth}

    defp tool_authorization(%{public: true}, _action, _module), do: {nil, nil}

    defp tool_authorization(tool, action, module) do
      server_handler =
        module
        |> Ectomancer.fetch_global_auth()
        |> Authorization.parse_server_config()
        |> Authorization.handler_for(action)

      # From the broadest level to the most specific one
      case Enum.reject([server_handler, tool.parent_auth, tool.auth], &is_nil/1) do
        [] -> {nil, nil}
        [handler] -> {handler, nil}
        [parent, handler] -> {handler, parent}
        [_, _, handler] -> {handler, [server_handler, tool.parent_auth]}
      end
    end

    @block_items [:description, :param, :handle, :reject_unknown_params, :__generated_tool__]

    defp parse_tool_block(block, env) do
      items = Authorization.block_items(block, @block_items, env)

      tool = %{
        description: "",
        params: [],
        auth: nil,
        parent_auth: nil,
        public: false,
        generated_action: nil,
        scopes: true,
        reject_unknown_params: false,
        handler: quote(do: fn _, _ -> {:ok, nil} end)
      }

      Enum.reduce(items, tool, &parse_tool_item(&1, &2, env))
    end

    defp parse_tool_item(item, tool, env) do
      case item do
        {:description, _, [text]} ->
          %{tool | description: text}

        {:param, _, [name, type | rest]} ->
          %{tool | params: [{name, type, extract_opts(rest)} | tool.params]}

        {:authorize, _, [handler, [parent_auth: parent]]} ->
          %{tool | auth: parse_auth(handler, env), parent_auth: parse_auth(parent, env)}

        {:authorize, _, [handler]} ->
          public = Authorization.explicitly_public_opt_out?(handler, nil)
          %{tool | auth: parse_auth(handler, env), public: public}

        {:handle, _, [handler]} ->
          %{tool | handler: handler}

        # With `scopes: false`, the tool cannot apply a row scope and refuses the call
        # when a policy returns one
        {:__generated_tool__, _, [action, [scopes: scopes]]} ->
          %{tool | generated_action: action, scopes: scopes}

        # Set by `Ectomancer.Expose.Params` for tools where dropping an unknown
        # argument would change what the call means.
        {:reject_unknown_params, _, _} ->
          %{tool | reject_unknown_params: true}

        other ->
          Authorization.reject_authorize!(
            other,
            "Invalid authorization in a tool: #{Macro.to_string(other)}. " <>
              "Write `authorize` with one argument, directly inside the tool block"
          )

          tool
      end
    end

    defp parse_auth(handler, env) do
      handler |> Authorization.expand_aliases(env) |> Authorization.parse_handler()
    end

    defp build_peri_schema(params) do
      Enum.map(params, fn {name, type, opts} ->
        full_type =
          if opts[:required], do: {:required, type_to_peri(type)}, else: type_to_peri(type)

        {name, full_type}
      end)
      |> Enum.into(%{})
    end

    @doc false
    def validate_params(peri_schema, %{"additionalProperties" => false} = json_schema, params)
        when is_map(params) do
      unknown = Enum.reject(Map.keys(params), &(to_string(&1) in known_params(json_schema)))

      if unknown == [] do
        Peri.validate(peri_schema, params)
      else
        {:error, Enum.map(unknown, &unknown_param_error/1)}
      end
    end

    def validate_params(peri_schema, _json_schema, params), do: Peri.validate(peri_schema, params)

    defp known_params(json_schema), do: Map.keys(json_schema["properties"])

    defp unknown_param_error(name) do
      %Peri.Error{path: [name], key: name, message: "is not an argument of this tool"}
    end

    defp build_json_schema(params, reject_unknown?) do
      properties =
        Enum.map(params, fn {name, type, _} ->
          {to_string(name), json_property_for_type(type)}
        end)
        |> Enum.into(%{})

      required =
        Enum.filter(params, fn {_, _, opts} -> opts[:required] end)
        |> Enum.map(fn {name, _, _} -> to_string(name) end)

      schema = %{"type" => "object", "properties" => properties}
      schema = if required != [], do: Map.put(schema, "required", required), else: schema
      if reject_unknown?, do: Map.put(schema, "additionalProperties", false), else: schema
    end

    defp json_property_for_type(:list), do: json_property_for_type({:array, :string})
    defp json_property_for_type(type) when is_atom(type), do: %{"type" => type_to_json(type)}

    defp json_property_for_type({:array, inner}) do
      %{"type" => "array", "items" => json_property_for_type(inner)}
    end

    # Published as the type, but strings are accepted too: list items had to be
    # strings before, whatever the type of the field was. Ecto casts them.
    defp json_property_for_type({:or_string, type}), do: json_property_for_type(type)

    defp type_to_peri(:string), do: :string
    defp type_to_peri(:integer), do: :integer
    defp type_to_peri(:float), do: {:custom, {Ectomancer.ParamType, :number}}
    defp type_to_peri(:decimal), do: {:custom, {Ectomancer.ParamType, :decimal}}
    defp type_to_peri(:boolean), do: :boolean
    defp type_to_peri(:list), do: {:list, :string}
    defp type_to_peri(:map), do: :map
    defp type_to_peri({:array, inner}), do: {:list, type_to_peri(inner)}
    defp type_to_peri({:or_string, type}), do: {:either, {type_to_peri(type), :string}}
    defp type_to_peri(_), do: :string

    defp type_to_json(:string), do: "string"
    defp type_to_json(:integer), do: "integer"
    defp type_to_json(:float), do: "number"
    defp type_to_json(:decimal), do: "number"
    defp type_to_json(:boolean), do: "boolean"
    defp type_to_json(:map), do: "object"
    defp type_to_json(_), do: "string"

    defp extract_opts([]), do: []
    defp extract_opts([opts | _]), do: opts

    @doc """
    Defines authorization for a tool. Only valid directly inside a `tool/2` or
    `resource/2` block, once.

    ## Examples

        # Inline function
        authorize fn actor, action ->
          actor.role == :admin or action in [:list, :get]
        end

        # Policy module
        authorize with: MyApp.Policies.UserPolicy

        # No authorization (public)
        authorize :none
    """
    defmacro authorize(handler) do
      # tool/2 and resource/2 read the rules in their block without expanding them
      raise ArgumentError,
            "Invalid authorization: `authorize #{Macro.to_string(handler)}` is not directly " <>
              "inside a tool or resource block. For a rule for the whole server, write " <>
              "`use Ectomancer, authorize: ...`"
    end

    @action_words %{
      "batch_create" => :batch_create,
      "batch_update" => :batch_update,
      "batch_destroy" => :batch_destroy,
      "list" => :list,
      "index" => :list,
      "all" => :list,
      "get" => :get,
      "find" => :get,
      "show" => :get,
      "create" => :create,
      "new" => :create,
      "add" => :create,
      "update" => :update,
      "edit" => :update,
      "modify" => :update,
      "destroy" => :destroy,
      "delete" => :destroy,
      "remove" => :destroy
    }

    # `delete_user` is :destroy, but `getaway` is not :get
    defp tool_action_from_name(tool_name) do
      # `delete-user` and `deleteUser` start with the same word as `delete_user`
      name = tool_name |> Macro.underscore() |> String.replace(~r/[^a-z0-9]+/, "_")

      Enum.find_value(@action_words, :execute, fn {word, action} ->
        if name == word or String.starts_with?(name, word <> "_"), do: action
      end)
    end

    @doc """
    Normalizes tool-call parameter keys to strings.

    Anubis validates against its Peri schema and delivers params with atom keys,
    but handlers (batch `records`/`ids`, dynamic `include`) read string keys.
    Normalizing once at the execution funnel makes every generated tool behave
    identically regardless of whether the client sent atom or string keys.
    """
    @spec normalize_param_keys(map() | nil) :: map()
    def normalize_param_keys(params) when is_map(params) do
      Map.new(params, fn
        {key, value} when is_atom(key) -> {Atom.to_string(key), value}
        {key, value} -> {key, value}
      end)
    end

    def normalize_param_keys(params), do: params

    @doc """
    Formats error reasons into proper MCP error format with descriptive messages.
    This function is called from generated tool modules.
    """
    @spec format_error(any()) :: {integer(), String.t(), map()}
    def format_error(:missing_primary_key) do
      {-32_602, "Invalid params: Missing one or more required primary key fields", %{}}
    end

    def format_error(:no_primary_key) do
      {-32_602, "Invalid params: Schema has no primary key defined", %{}}
    end

    def format_error(:repo_not_configured) do
      {-32_603, "Internal error: Repository not configured",
       %{
         help: "Configure :ectomancer, :repo in your config files"
       }}
    end

    def format_error(:not_found) do
      {-32_002, "Resource not found", %{}}
    end

    def format_error(:scope_violation) do
      # The write was rolled back because the resulting row is not visible
      # under the actor's scope. Non-leaky: same as not_found.
      {-32_002, "Resource not found", %{}}
    end

    def format_error(:internal_error) do
      {-32_603, "Tool execution failed", %{}}
    end

    def format_error({:invalid_filter, filter}) do
      {-32_602, "Invalid params: Unknown or unsupported filter: #{filter}", %{filter: filter}}
    end

    def format_error({:field_not_allowed, field}) do
      {-32_602, "Invalid params: Field is not available: #{field}", %{field: field}}
    end

    def format_error(:not_soft_deletable) do
      {-32_602, "Invalid params: Schema does not support soft-delete", %{}}
    end

    def format_error({:batch_size_exceeded, limit}) do
      {-32_602, "Batch size exceeds maximum of #{limit}", %{max_batch_size: limit}}
    end

    def format_error(%Ecto.Changeset{} = changeset) do
      format_error({:validation_errors, map_changeset_errors(changeset)})
    end

    def format_error({:validation_errors, errors}) do
      errors = errors |> nested_errors() |> Map.new()
      validation_type = infer_validation_type(errors)

      field_errors =
        errors
        |> Enum.map(fn {field, messages} ->
          %{
            field: format_field_name(field),
            message: Enum.join(messages, ", ")
          }
        end)

      data = %{errors: field_errors, count: length(field_errors)}

      message =
        case validation_type do
          :presence -> "Missing required field(s)"
          :format -> "Invalid format for field(s)"
          :inclusion -> "Invalid value for field(s)"
          :confirmation -> "Confirmation does not match"
          :length -> "Invalid length for field(s)"
          :comparison -> "Invalid value for field(s)"
          _ -> "Validation failed"
        end

      {-32_602, message, data}
    end

    def format_error(reason) when is_binary(reason) do
      cond do
        field_match = extract_null_violation_field(reason) ->
          format_null_violation_error(field_match, reason)

        not_found_error?(reason) ->
          {-32_002, "Resource not found", %{}}

        foreign_key_error?(reason) ->
          {-32_602, "Invalid reference: Related record does not exist", %{}}

        unique_constraint_error?(reason) ->
          {-32_602, "Duplicate value: Record with this value already exists", %{}}

        not_null_error?(reason) ->
          {-32_602, "Missing required value", %{}}

        true ->
          {-32_603, "Tool execution failed", %{}}
      end
    end

    def format_error(_reason) do
      {-32_603, "Tool execution failed", %{}}
    end

    # Errors of embeds are maps, in a list for `embeds_many`. Their fields are reported
    # as `address.street` and `addresses.0.street`.
    defp nested_errors(errors) when is_map(errors) do
      Enum.flat_map(errors, fn
        {field, nested} when is_map(nested) ->
          for {name, messages} <- nested_errors(nested), do: {"#{field}.#{name}", messages}

        {field, [first | _] = list} when is_map(first) ->
          nested_errors(%{field => list |> Enum.with_index(&{&2, &1}) |> Map.new()})

        {field, messages} ->
          [{field, messages}]
      end)
    end

    defp extract_null_violation_field(reason) when is_binary(reason) do
      ~r/null value in column "([^"]+)"/i
      |> Regex.run(reason)
    end

    defp format_null_violation_error(field_match, _reason) when is_list(field_match) do
      field_name = Enum.at(field_match, 1)
      formatted_field = format_field_name(field_name)

      {-32_602, "Missing required parameter: #{formatted_field}", %{field: field_name}}
    end

    defp not_found_error?(reason) when is_binary(reason) do
      String.contains?(reason, "not found")
    end

    defp foreign_key_error?(reason) when is_binary(reason) do
      String.contains?(reason, "violates foreign key") ||
        String.contains?(reason, "foreign_key_violation")
    end

    defp unique_constraint_error?(reason) when is_binary(reason) do
      String.contains?(reason, "duplicate key") ||
        String.contains?(reason, "unique_violation") ||
        String.contains?(reason, "23505")
    end

    defp not_null_error?(reason) when is_binary(reason) do
      String.contains?(reason, "not_null_violation") ||
        String.contains?(reason, "23502")
    end

    @doc """
    Maps Ecto changeset errors to a structured format suitable for MCP responses.

    Returns a map where keys are field names (atoms) and values are lists of error strings.

    ## Examples

        changeset = %Ecto.Changeset{
          errors: [email: {"can't be blank", []}],
          ...
        }

        Ectomancer.Tool.map_changeset_errors(changeset)
        # %{email: ["can't be blank"]}
    """
    @spec map_changeset_errors(Ecto.Changeset.t()) :: %{atom() => [String.t()]}
    def map_changeset_errors(%Ecto.Changeset{} = changeset) do
      Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
        Regex.replace(~r/%{(\w+)}/, msg, fn placeholder, name ->
          case Enum.find(opts, fn {key, _value} -> to_string(key) == name end) do
            {_key, value} -> error_value(value)
            nil -> placeholder
          end
        end)
      end)
    end

    # Options can be any term, such as the type of an `Ecto.Enum`.
    defp error_value(value) do
      if is_list(value) or is_nil(String.Chars.impl_for(value)),
        do: inspect(value),
        else: to_string(value)
    end

    @doc """
    Flattens mapped changeset errors into a single map with concatenated messages.

    ## Examples

        errors = %{email: ["can't be blank"], name: ["is invalid"]}
        Ectomancer.Tool.flatten_errors(errors)
        # %{email: "can't be blank", name: "is invalid"}
    """
    @spec flatten_errors(%{atom() => [String.t()]}) :: %{atom() => String.t()}
    def flatten_errors(errors) when is_map(errors) do
      errors
      |> Enum.map(fn {field, messages} ->
        {field, Enum.join(messages, ", ")}
      end)
      |> Enum.into(%{})
    end

    @doc """
    Formats a field name for display in error messages.
    Converts snake_case to Title Case.
    """
    @spec format_field_name(atom() | String.t()) :: String.t()
    def format_field_name(field) do
      field
      |> to_string()
      |> String.replace("_", " ")
      |> String.capitalize()
    end

    @doc """
    Infers the validation type from changeset errors.

    Accepts either a map with list values (from traverse_errors) or a map with string values.
    """
    @spec infer_validation_type(%{atom() => String.t()} | %{atom() => [String.t()]}) :: atom()
    def infer_validation_type(errors) when is_map(errors) do
      error_messages =
        errors
        |> Map.values()
        |> List.flatten()
        |> Enum.join(" ")

      cond do
        String.contains?(error_messages, "can't be blank") -> :presence
        String.contains?(error_messages, "has invalid format") -> :format
        String.contains?(error_messages, "is invalid") -> :inclusion
        String.contains?(error_messages, "doesn't match confirmation") -> :confirmation
        String.contains?(error_messages, "string too") -> :length
        String.contains?(error_messages, "must be") -> :comparison
        true -> :other
      end
    end
  end
else
  defmodule Ectomancer.Tool do
    @moduledoc false

    defmacro tool(_name, do: _block) do
      quote do
      end
    end

    # credo:disable-for-next-line
    defmacro define_tool_module(
               _module_name,
               _tool_name,
               _action,
               _description,
               _peri_schema,
               _json_schema,
               _auth_handler,
               _handler_ast,
               _parent_auth_handler \\ nil,
               _scopes \\ true
             ) do
      quote do
      end
    end

    defmacro authorize(_handler) do
      quote do
      end
    end

    def format_error(:missing_primary_key) do
      {-32_602, "Invalid params: Missing one or more required primary key fields", %{}}
    end

    def format_error(:no_primary_key) do
      {-32_602, "Invalid params: Schema has no primary key defined", %{}}
    end

    def format_error(:repo_not_configured) do
      {-32_603, "Internal error: Repository not configured",
       %{
         help: "Configure :ectomancer, :repo in your config files"
       }}
    end

    def format_error(:not_found) do
      {-32_002, "Resource not found", %{}}
    end

    def format_error(:scope_violation) do
      {-32_002, "Resource not found", %{}}
    end

    def format_error(:internal_error) do
      {-32_603, "Tool execution failed", %{}}
    end

    def format_error({:batch_size_exceeded, limit}) do
      {-32_602, "Batch size exceeds maximum of #{limit}", %{max_batch_size: limit}}
    end

    def format_error(_reason) do
      {-32_603, "Tool execution failed", %{}}
    end

    def map_changeset_errors(_changeset), do: %{}
    def flatten_errors(errors) when is_map(errors), do: errors
    def format_field_name(field), do: to_string(field)
    def infer_validation_type(_errors), do: :other
  end
end
