defmodule Ectomancer.Authorization do
  @moduledoc """
  Authorization system for Ectomancer tools.

  Supports three authorization strategies:

  1. **Inline function** - Simple authorization with a function
     ```elixir
     authorize fn actor, action ->
       actor.role == :admin or action in [:list, :get]
     end
     ```

  2. **Policy module** - Complex authorization with a policy module
     ```elixir
     authorize with: MyApp.Policies.UserPolicy
     ```

  3. **No authorization** - Public access
     ```elixir
     authorize :none
     ```

  ## Cascade Authorization

  Authorization can be defined at three levels (from broadest to specific):

  1. **Global** (in `use Ectomancer`)
  2. **Schema** (in `expose/2`)
  3. **Action** (in `expose/2` with action-specific rules)

  When multiple levels are defined, they cascade:
  - All levels must pass for authorization to succeed
  - If any level fails, the tool returns an unauthorized error
  - When several levels return a scope, all scopes are applied

  Custom tools have two levels: the global one and their own `authorize`.
  `authorize: :none` on a schema and `authorize :none` in a custom tool opt out of
  the global level. Custom resources and prompts do not inherit the global level.

  The generated resources that describe the exposed schemas follow the rules of their
  tools: an actor can read the metadata of a schema when it may use at least one of its
  tools. A scope does not matter there, because metadata has no rows.

  ## Actions

  Authorization functions and policy modules receive the action as an atom:

  | Defined with | Action |
  |--------------|--------|
  | `expose/2` | The exposed action: `:list`, `:get`, `:create`, `:update`, `:destroy`, `:restore`, `:upsert`, `:batch_create`, `:batch_update` or `:batch_destroy` |
  | `expose_routes/2` | By HTTP method: `:get` for GET and HEAD, `:create` for POST, `:update` for PUT and PATCH, `:destroy` for DELETE, and `:execute` for other methods and routes that match any method |
  | `expose_oban_jobs/1` | `:list_queues`, `:get_queue_depth`, `:list_stuck_jobs`, `:retry_job` or `:cancel_job` |
  | `tool/2` | By the first word of the name, with words separated as in `delete_user`, `delete-user` or `deleteUser`: `:list` (`list`, `index`, `all`), `:get` (`get`, `find`, `show`), `:create` (`create`, `new`, `add`), `:update` (`update`, `edit`, `modify`), `:destroy` (`destroy`, `delete`, `remove`), or `:batch_create`, `:batch_update`, `:batch_destroy`. Otherwise `:execute` |
  | `resource/2` | `:read` |

  ## Invalid options

  An authorization option that Ectomancer does not understand, such as a misspelled
  key, raises `ArgumentError` at compile time. So do two rules for the same thing, such
  as two `authorize` in one tool.
  """

  require Logger

  # Keys of a rule list that apply to every action
  @default_keys [:all, :global, :with]

  @doc """
  Checks authorization for a tool execution.

  ## Parameters

    * `actor` - The current actor (from frame.assigns[:ectomancer_actor])
    * `action` - The action being performed (e.g., :list, :get, :create)
    * `opts` - Authorization options
      * `:handler` - The authorization handler (function, module, or :none)
      * `:schema` - The schema module (for context)
      * `:parent_auth` - Parent authorization config for cascading, with the same
        options. Both must pass, and when both return a scope, both are applied
      * `:scopes` - Set to `false` when the caller cannot apply a scope. Then a policy
        that returns one refuses the call (default: `true`)

  ## Returns

    * `:ok` - Authorization passed
    * `{:ok, :scoped, scope_fn}` - Authorization passed with row-level scope
    * `{:error, reason}` - Authorization failed with reason

  The `scope_fn` is a function that takes an Ecto query and returns a scoped query:

      fn query ->
        from(u in query, where: u.org_id == ^actor.org_id)
      end

  When a scope is returned, it is automatically applied to all CRUD queries
  (`list`, `get`, `update`, `destroy`) for that tool call. Custom tools have to apply
  it themselves. Route tools, Oban tools and resources cannot apply it, so they refuse
  the call.
  """
  @spec check(any(), atom(), keyword()) ::
          :ok | {:error, String.t()} | {:ok, :scoped, (term() -> term())}
  def check(actor, action, opts) do
    case evaluate(actor, action, opts) do
      {:denied, handler, reason} ->
        Ectomancer.Telemetry.auth_denied(actor, action, handler)
        {:error, reason}

      allowed ->
        allowed
    end
  end

  @doc false
  # Whether an actor passes at least one of the checks, given as `{actions, opts}` with
  # the options of `check/3`. This only looks, so it reports no denials. A policy that
  # raises, as many do without an actor, does not allow the action.
  def any_allowed?(actor, checks, subject) do
    checks = for {actions, opts} <- checks, action <- actions, do: {action, opts}

    result =
      Enum.reduce_while(checks, :denied, fn {action, opts}, result ->
        case try_evaluate(actor, action, opts) do
          {:denied, _handler, _reason} -> {:cont, result}
          {:raised, message} -> {:cont, {:raised, action, message}}
          _allowed -> {:halt, :allowed}
        end
      end)

    with {:raised, action, message} <- result do
      Logger.warning(
        "The authorization of #{inspect(action)} raised, so #{subject} was refused: #{message}"
      )
    end

    result == :allowed
  end

  defp try_evaluate(actor, action, opts) do
    evaluate(actor, action, opts)
  catch
    kind, reason -> {:raised, Exception.format_banner(kind, reason, __STACKTRACE__)}
  end

  defp evaluate(actor, action, opts) do
    case check_parent(Keyword.get(opts, :parent_auth), actor, action) do
      {:denied, _handler, _reason} = denied ->
        denied

      parent ->
        opts
        |> Keyword.get(:handler)
        |> do_check(actor, action)
        |> combine(parent)
        |> refuse_scope(opts)
    end
  end

  defp refuse_scope({:ok, :scoped, _scope} = result, opts) do
    if Keyword.get(opts, :scopes, true) do
      result
    else
      reason = "the policy limits access to certain rows, which cannot be applied here"
      {:denied, opts[:handler] || opts[:parent_auth], reason}
    end
  end

  defp refuse_scope(result, _opts), do: result

  @doc """
  Checks if authorization is configured.
  """
  @spec enabled?(keyword()) :: boolean()
  def enabled?(opts) do
    handler = Keyword.get(opts, :handler)
    parent_auth = Keyword.get(opts, :parent_auth)

    handler not in [nil, :none] or
      (is_list(parent_auth) and enabled?(parent_auth))
  end

  defp check_parent(nil, _actor, _action), do: :ok
  defp check_parent([], _actor, _action), do: :ok

  defp check_parent(parent_auth, actor, action) when is_list(parent_auth) do
    evaluate(actor, action, parent_auth)
  end

  # Both levels passed, or the child failed
  defp combine({:denied, _handler, _reason} = denied, _parent), do: denied
  defp combine(:ok, parent), do: parent
  defp combine(child, :ok), do: child

  defp combine({:ok, :scoped, child}, {:ok, :scoped, parent}) do
    {:ok, :scoped, fn query -> query |> parent.() |> child.() end}
  end

  defp do_check(nil, _actor, _action), do: :ok
  defp do_check(:none, _actor, _action), do: :ok

  defp do_check(handler, actor, action) when is_function(handler, 2) do
    case handler.(actor, action) do
      true -> :ok
      {:ok, true} -> :ok
      # Only policy modules allow with :ok, which many calls return by accident
      :ok -> {:denied, handler, "Authorization check failed"}
      result -> to_result(result, handler, action)
    end
  end

  defp do_check(module, actor, action) when is_atom(module) do
    if Code.ensure_loaded?(module) do
      module |> call_policy_module(actor, action) |> to_result(module, action)
    else
      {:denied, module, "Policy module #{inspect(module)} not found"}
    end
  end

  defp do_check({module, opts}, actor, action) when is_atom(module) do
    if Code.ensure_loaded?(module) do
      module |> call_policy_module(actor, action, opts) |> to_result(module, action)
    else
      {:denied, module, "Policy module #{inspect(module)} not found"}
    end
  end

  defp do_check(handler, _actor, action) do
    {:denied, handler, "Invalid authorization handler for #{action}: #{inspect(handler)}"}
  end

  # Anything but an explicit success is a denial
  defp to_result(result, handler, action) do
    case result do
      :ok -> :ok
      {:ok, :scoped, scope} when is_function(scope, 1) -> {:ok, :scoped, scope}
      # Callers put the reason in a message
      {:error, reason} when is_binary(reason) -> {:denied, handler, reason}
      {:error, reason} when is_atom(reason) -> {:denied, handler, reason}
      {:error, _} -> {:denied, handler, "Unauthorized access to #{action}"}
      false -> {:denied, handler, "Unauthorized access to #{action}"}
      {:ok, false} -> {:denied, handler, "Unauthorized access to #{action}"}
      _ -> {:denied, handler, "Authorization check failed"}
    end
  end

  defp call_policy_module(module, actor, action, opts \\ []) do
    cond do
      function_exported?(module, :authorize, 3) ->
        module.authorize(actor, action, opts)

      function_exported?(module, :authorize, 2) ->
        module.authorize(actor, action)

      true ->
        {:error, "Policy module #{inspect(module)} does not implement authorize/2 or authorize/3"}
    end
  end

  @doc false
  # Macros receive module names as aliases. This resolves them, everywhere an
  # authorization option can contain one, so that the option can be parsed.
  def expand_aliases(option, env) do
    # Policies are only called at runtime: without `function`, every server
    # would be recompiled when a policy changes
    do_expand_aliases(option, %{env | function: {:execute, 2}})
  end

  defp do_expand_aliases(option, env) do
    case option do
      {:__aliases__, _, _} -> Macro.expand(option, env)
      {:__MODULE__, _, context} when is_atom(context) -> env.module
      {:with, meta, [policy]} -> {:with, meta, [do_expand_aliases(policy, env)]}
      {key, value} when is_atom(key) -> {key, do_expand_aliases(value, env)}
      options when is_list(options) -> Enum.map(options, &do_expand_aliases(&1, env))
      other -> other
    end
  end

  @doc false
  # Same, for the :authorize option of a macro
  def expand_option(opts, env) do
    case opts |> Keyword.keys() |> Enum.filter(&like_authorize?/1) do
      [] -> opts
      [:authorize] -> Keyword.update!(opts, :authorize, &expand_aliases(&1, env))
      keys -> raise ArgumentError, "Expected one :authorize option, got: #{inspect(keys)}"
    end
  end

  # `authorize`, or most likely meant to be: `authorise`, `authorized`, ...
  defp like_authorize?(name), do: match?("authori" <> _, Atom.to_string(name))

  @doc """
  Parses an authorization handler into a canonical form.

  Returns the handler value (function, module atom, or AST tuple), or `nil` for no auth.
  Raises `ArgumentError` for anything it does not understand, including lists
  without a `:with`, `:all` or `:global` rule.
  """
  @spec parse_handler(any()) :: term() | nil
  def parse_handler(nil), do: nil
  def parse_handler(:none), do: nil
  def parse_handler(:public), do: nil

  def parse_handler(handler) when is_function(handler, 2), do: handler

  def parse_handler({:with, _, [module]}), do: policy_module!(module)

  def parse_handler({:fn, _, _} = fn_ast), do: fn_ast
  def parse_handler({:&, _, _} = capture_ast), do: capture_ast

  def parse_handler(rules) when is_list(rules) do
    case split_rules!(rules) do
      {default, []} -> default
      {_default, _actions} -> invalid_handler!(rules)
    end
  end

  def parse_handler(invalid), do: invalid_handler!(invalid)

  @doc """
  Like `parse_handler/1` but also accepts bare atoms as policy module names.
  Used for global authorization configs where `MyPolicyModule` is a valid form.
  """
  def parse_handler_for_global(module)
      when is_atom(module) and module not in [nil, :none, :public],
      do: policy_module!(module)

  def parse_handler_for_global(handler), do: parse_handler(handler)

  # Splits a list of rules into the handler for every action and the rest
  defp split_rules!(rules) do
    if rules == [] or not Keyword.keyword?(rules), do: invalid_handler!(rules)

    keys = Keyword.keys(rules)
    if keys != Enum.uniq(keys), do: invalid_handler!(rules)

    case Keyword.split(rules, @default_keys) do
      {[], actions} -> {nil, actions}
      {[with: module], actions} -> {policy_module!(module), actions}
      {[{_all_or_global, handler}], actions} -> {parse_handler_for_global(handler), actions}
      {_several, _actions} -> invalid_handler!(rules)
    end
  end

  # Atoms that are not module names, such as `:admin_only`, are most likely a
  # mistake. As a policy they would refuse everyone.
  defp policy_module!(module) when is_atom(module) do
    if match?("Elixir." <> _, Atom.to_string(module)) or policy_loaded?(module),
      do: module,
      else: invalid_handler!(module)
  end

  defp policy_module!(invalid), do: invalid_handler!(invalid)

  defp policy_loaded?(module) do
    Code.ensure_loaded?(module) and
      (function_exported?(module, :authorize, 2) or function_exported?(module, :authorize, 3))
  end

  @spec invalid_handler!(term()) :: no_return()
  defp invalid_handler!(invalid) do
    raise ArgumentError,
          "Invalid authorization handler: #{Macro.to_string(invalid)}. Use: " <>
            "authorize(fn actor, action -> ...), authorize(with: Module), or authorize(:none)"
  end

  @doc false
  # The items of a tool, resource or prompt block. Macros of the app are expanded,
  # because an authorization rule can come from one of them. `known` are the names
  # that the block itself defines.
  def block_items(block, known, env) do
    items = expand_items(block, known, env)

    case Enum.filter(items, &match?({:authorize, _, [_ | _]}, &1)) do
      [_, _ | _] = rules ->
        raise ArgumentError,
              "Several authorization rules in one block: " <>
                Enum.map_join(rules, ", ", &Macro.to_string/1)

      _none_or_one ->
        items
    end
  end

  defp expand_items({:__block__, _, items}, known, env),
    do: Enum.flat_map(items, &expand_items(&1, known, env))

  defp expand_items({name, _, args} = item, known, env) when is_list(args) do
    if name in [:authorize | known] or kernel_macro?(name, args, env) do
      [item]
    else
      case Macro.expand_once(item, env) do
        ^item -> [item]
        expanded -> expand_items(expanded, known, env)
      end
    end
  end

  defp expand_items(item, _known, _env), do: [item]

  defp kernel_macro?(name, args, env) do
    is_atom(name) and {:macro, Kernel} in Macro.Env.lookup_import(env, {name, length(args)})
  end

  @doc false
  # The DSL macros ignore what they do not know. That must not happen to an
  # authorization rule, wherever it is written in the block.
  def reject_authorize!(ast, message) do
    Macro.prewalk(ast, fn
      {name, _, args} = call when is_atom(name) and is_list(args) ->
        if like_authorize?(name), do: raise(ArgumentError, message), else: call

      {{:., _, [_, :authorize]}, _, _} ->
        raise ArgumentError, message

      other ->
        other
    end)

    :ok
  end

  @doc """
  Generates an AST quote for the `authorize` macro call.
  """
  def authorize_to_ast(nil), do: quote(do: authorize(:none))
  def authorize_to_ast(:none), do: quote(do: authorize(:none))
  def authorize_to_ast(:public), do: quote(do: authorize(:none))

  def authorize_to_ast(module) when is_atom(module) do
    quote do
      authorize(with: unquote(module))
    end
  end

  def authorize_to_ast(handler) when is_function(handler) do
    quote do
      authorize(unquote(handler))
    end
  end

  def authorize_to_ast({:fn, _, _} = fn_ast) do
    quote do
      authorize(unquote(fn_ast))
    end
  end

  def authorize_to_ast({:&, _, _} = capture_ast) do
    quote do
      authorize(unquote(capture_ast))
    end
  end

  def authorize_to_ast(invalid) do
    raise ArgumentError,
          "Invalid authorization handler AST: #{inspect(invalid)}"
  end

  @doc """
  Parses authorization configuration into a standard format.

  Returns `nil` for no authorization, or a map with `:global` handler
  and `:actions` for per-action handlers.

  ## Forms
    * `nil`, `:none`, `:public` → `nil`
    * function or module → `%{global: handler, actions: %{}}`
    * keyword list with per-action rules → `%{global: handler, actions: %{action: handler}}`.
      `:all`, `:global` or `:with` (a policy module) sets the handler for the other actions

  Raises `ArgumentError` for anything else. Pass the names of the valid actions as
  the second argument to also raise for rules that would never apply.

  ## Example

      # Global admin-only auth, but list_queues is public:
      expose_oban_jobs authorize: [
        all: fn actor, _ -> actor.role == :admin end,
        list_queues: :public
      ]
  """
  @spec parse_authorization_config(
          nil | :none | :public | module() | function() | Macro.t() | keyword(),
          [atom()] | :any
        ) :: nil | %{global: term(), actions: map()}
  def parse_authorization_config(option, valid_actions \\ :any)
  def parse_authorization_config(nil, _valid_actions), do: nil
  def parse_authorization_config(:none, _valid_actions), do: nil
  def parse_authorization_config(:public, _valid_actions), do: nil

  def parse_authorization_config(rules, valid_actions) when is_list(rules) do
    {default, action_rules} = split_rules!(rules)
    validate_actions!(Keyword.keys(action_rules), valid_actions)
    %{global: default, actions: Map.new(action_rules, &parse_action_rule/1)}
  end

  def parse_authorization_config(handler, _valid_actions) do
    %{global: parse_handler_for_global(handler), actions: %{}}
  end

  # `:none` and `:public` stay visible: they are an explicit opt-out
  defp parse_action_rule({action, rule}) when rule in [:none, :public], do: {action, rule}
  defp parse_action_rule({action, rule}), do: {action, parse_handler_for_global(rule)}

  defp validate_actions!(_actions, :any), do: :ok

  defp validate_actions!(actions, valid_actions) do
    case Enum.uniq(actions) -- valid_actions do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "Unknown key(s) in authorization rules: #{inspect(unknown)}. " <>
                "Use :all for every action, or: #{inspect(valid_actions)}"
    end
  end

  @doc false
  # The handler that a parsed configuration has for an action, or nil for none
  def handler_for(nil, _action), do: nil

  def handler_for(%{global: global, actions: actions}, action) do
    case Map.get(actions, action) do
      public when public in [:none, :public] -> nil
      nil -> global
      handler -> handler
    end
  end

  @doc false
  # Parses the option of `use Ectomancer`, which applies to every kind of tool
  def parse_server_config(option) do
    parse_authorization_config(
      option,
      [:execute | Ectomancer.Expose.actions() ++ Ectomancer.ObanBridge.actions()]
    )
  end

  @doc false
  def explicitly_public_opt_out?(value, _action) when value in [:none, :public], do: true

  def explicitly_public_opt_out?(rules, action)
      when is_list(rules) and is_atom(action) do
    Keyword.get(rules, :all) in [:none, :public] or
      Keyword.get(rules, :global) in [:none, :public] or
      Keyword.get(rules, action) in [:none, :public]
  end

  def explicitly_public_opt_out?(rules, _action) when is_list(rules) do
    Keyword.get(rules, :all) in [:none, :public] or
      Keyword.get(rules, :global) in [:none, :public]
  end

  def explicitly_public_opt_out?(_value, _action), do: false
end
