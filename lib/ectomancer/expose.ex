if Code.ensure_loaded?(Ecto) do
  defmodule Ectomancer.Expose do
    @moduledoc """
    Macro for auto-generating CRUD tools from Ecto schemas.

    This module provides the `expose/2` macro that automatically generates
    MCP tools for Ecto schema CRUD operations.

    ## Example

        defmodule MyApp.MCP do
          use Ectomancer

          expose MyApp.Accounts.User,
            actions: [:list, :get, :create, :update],
            only: [:id, :email, :name, :role],
            authorize: fn actor, _action -> actor.role == :admin end

          expose MyApp.Blog.Post,
            actions: [:list, :get],
            except: [:internal_notes]
        end

    ## Options

      * `:actions` - List of actions to expose: `:list`, `:get`, `:create`, `:update`, `:destroy`, `:batch_create`, `:batch_update`, `:batch_destroy`
      * `:only` - Whitelist of fields to include
      * `:except` - Blacklist of fields to exclude
      * `:filterable` - Fields that allow advanced filter operators (defaults to all exposed fields)
      * `:namespace` - Prefix tools with namespace (e.g., `:accounts` → `accounts_list_users`)
      * `:as` - Alternative name for the resource (e.g., `:admin_users` → `list_admin_users`)
      * `:readonly` - Enable read-only mode (disables `:create`, `:update`, `:destroy`)
      * `:authorize` - Authorization configuration (function, policy module, or
        action-specific rules). Options that cannot be understood raise at compile time
      * `:preload` - Ecto associations to eager-load on `:list` and `:get` results
      * `:scope` - Function `fn query, actor -> query end` applied to every generated
        CRUD query for row-level scoping (e.g. multi-tenant isolation). The actor is
        the authenticated caller from `actor_from`. Applies to reads and writes:
        create/upsert/batch_create rows are re-selected through the scope after
        insert and rolled back when not visible, and update/batch_update rows are
        re-checked after the write. Nested creation with `:associations` is verified
        after the children are inserted (parent and children roll back together),
        and scoped writes on schemas without a primary key are rejected because the
        row cannot be re-selected for verification.
      * `:associations` - Enable nested creation of associated records on `:create`.
        `true` for all associations, or a list of specific association atoms.
        Example: `associations: true` or `associations: [:comments]`. When `:scope`
        is configured, the parent row is verified against the scope after its
        children are inserted; a violation rolls back the whole transaction.

    ## Generated Tools

    For a schema `MyApp.Accounts.User` with actions `[:list, :get, :create]`:

      * `list_users` - List all users with optional filters
      * `get_user` - Get a user by ID
      * `create_user` - Create a new user

    With batch actions `[:batch_create, :batch_update, :batch_destroy]`:

      * `batch_create_users` - Batch create users (array of records)
      * `batch_update_users` - Batch update users (array of records with IDs)
      * `batch_destroy_users` - Batch delete users (array of IDs)

    ## Field Filtering

    Fields can be filtered using `:only` or `:except`:

        # Only expose specific fields
        expose User, only: [:email, :name]

        # Exclude sensitive fields
        expose User, except: [:password_hash, :secret_token]

    Hidden fields are left out of the parameters and results of every tool,
    including the echoed input and the errors of batch tools. They cannot be
    written, filtered on, or used for ordering. `:only`, `:except` and
    `:field_authorize` can be combined, and a field is shown only when all of them
    allow it.

    Associations from `:preload`, `:preloadable` and `:associations` are shown when
    they are loaded, unless `:except` names them. Inside other records:

      * a name in `:except` is hidden in embeds and associated records too
      * with `:only`, an associated record shows just the fields whose names are in
        the list, so add the ones you need: `only: [:id, :name, :title], preload: [:posts]`
      * an embed is part of its row, so with `:only` it is shown whole when it is in
        the list

    ## Advanced Filtering Control

    By default, all exposed fields get advanced filter operators (`_gt`, `_contains`, etc.).
    Use `:filterable` to restrict which fields support these operators while still
    exposing all fields for reading:

        # Only allow advanced filtering on specific fields
        expose User,
          only: [:id, :email, :name, :role, :age],
          filterable: [:email, :age]
        # Email supports _contains, _icontains, etc.
        # Age supports _gt, _gte, _lt, _lte, etc.
        # Name and role only support exact-match filtering

    ## Handling Naming Collisions

    When exposing multiple schemas that might have naming conflicts:

        # Use namespace to prefix all tools
        expose MyApp.Accounts.User, namespace: :accounts
        # Generates: accounts_list_users, accounts_get_user, etc.

        # Use 'as' to rename the resource entirely
        expose MyApp.Accounts.User, as: :admin_users
        # Generates: list_admin_users, get_admin_users, etc.

    ## Action Details

      * `:list` - Returns paginated list with pagination metadata (total, has_more), supports filtering
      * `:get` - Returns single record by primary key
      * `:create` - Creates new record with provided attributes
      * `:update` - Updates existing record by primary key
      * `:destroy` - Deletes record by primary key
      * `:batch_create` - Batch create records in a transaction, returns partial failures
      * `:batch_update` - Batch update records by primary key in a transaction
      * `:batch_destroy` - Batch delete records by primary key in a transaction

    ## Authorization

    Mutating actions (`:create`, `:update`, `:destroy`, `:restore`, `:upsert`, and the
    batch variants) require effective authorization. At compile time `expose/2` raises
    if a mutating action is requested without an `:authorize` option (function, policy
    module, or per-action rules) and without an explicit `authorize: :none` opt-in.
    The default `:actions` are read-only (`[:list, :get]`).

    > **Read actions are public by default.** A bare `expose SomeSchema` generates
    > `list_*`/`get_*` tools with no authorization and no scope, so unauthenticated
    > callers can read every row (across tenants, if any). For internal tools this
    > may be acceptable; for multi-tenant data, always add `authorize:` and/or
    > `scope:` to every `expose`. Consider installing with `mix igniter.install
    > ectomancer`, which scaffolds this guidance into the generated module.

    You can add authorization to exposed schemas using the `:authorize` option:

        # Global authorization for all actions
        expose MyApp.Accounts.User,
          authorize: fn actor, action -> actor.role == :admin end

        # Policy module
        expose MyApp.Accounts.User,
          authorize: MyApp.Policies.UserPolicy

        # Action-specific authorization
        expose MyApp.Accounts.User,
          actions: [:list, :get, :create],
          authorize: [
            list: :public,
            get: :public,
            create: fn actor, _action -> actor.role == :admin end
          ]

    In a list of rules, `all:` sets the rule for the actions that have none. Without
    it, `:list` and `:get` are public unless they have a rule or the server has a policy.

    ### `scope:` and `authorize:` functions are copied into generated modules

    Functions passed to `scope:` and `authorize:` are spliced as AST into each
    generated tool module. They cannot call local (private or public) helpers of
    the host module — the generated module has no such function. Write host
    helpers as fully qualified remote calls instead:

        # Wrong — undefined function tenant_ids/1 at compile time
        expose User, scope: fn query, actor ->
          from(u in query, where: u.tenant_id in ^tenant_ids(actor))
        end

        # Right — remote call into the host module
        expose User, scope: fn query, actor ->
          from(u in query, where: u.tenant_id in ^MyApp.MCP.tenant_ids(actor))
        end

    ## Repo Configuration

    The CRUD operations require an Ecto Repo. Configure it in your config:

        config :ectomancer, :repo, MyApp.Repo
    """

    alias Ectomancer.Authorization
    alias Ectomancer.Expose.Handlers
    alias Ectomancer.Expose.Params
    alias Ectomancer.FieldAccess
    alias Ectomancer.SchemaIntrospection

    @action_configs %{
      list: %{prefix: "list", description_template: "List all %{resource}s"},
      get: %{prefix: "get", description_template: "Get a %{resource} by ID"},
      create: %{prefix: "create", description_template: "Create a new %{resource}"},
      update: %{prefix: "update", description_template: "Update an existing %{resource}"},
      destroy: %{prefix: "destroy", description_template: "Delete a %{resource}"},
      restore: %{prefix: "restore", description_template: "Restore a soft-deleted %{resource}"},
      batch_create: %{prefix: "batch_create", description_template: "Batch create %{resource}s"},
      batch_update: %{prefix: "batch_update", description_template: "Batch update %{resource}s"},
      batch_destroy: %{prefix: "batch_destroy", description_template: "Batch delete %{resource}s"},
      upsert: %{prefix: "upsert", description_template: "Create or update a %{resource} (upsert)"}
    }

    @doc false
    def actions, do: Map.keys(@action_configs)

    @doc """
    Exposes an Ecto schema as MCP tools.

    ## Parameters

      * `schema_module` - The Ecto schema module to expose
      * `opts` - Options for tool generation
        * `:actions` - List of actions (default: `[:list, :get]`. Mutating actions
          require an explicit `:authorize` option — see "Authorization")
        * `:only` - Whitelist fields
        * `:except` - Blacklist fields
        * `:filterable` - Fields that allow advanced filter operators (default: all exposed fields)
        * `:readonly` - Disable mutation operations (`:create`, `:update`, `:destroy`,
          `:restore`, and the batch variants)
        * `:namespace` - Prefix tools with namespace
        * `:as` - Alternative resource name
        * `:soft_delete` - Enable soft-delete awareness. The schema needs a datetime field
          named `:deleted_at` or `:archived_at`; compilation fails without one, because
          `:destroy` would delete rows for good
        * `:field_authorize` - Dynamic field-level authorization callback `fn actor, field -> boolean :: boolean()`.
          Denied fields are stripped from results, cannot be written or filtered on, and
          are ignored in `order_by`. See `Ectomancer.FieldAuth`
        * `:associations` - Enable nested creation of associated records on `:create`.
          `true` for all `has_many` and `has_one` associations, or a list of some of them,
          such as `[:comments]`. The field rules (`:only`, `:except`, `:field_authorize`)
          also apply inside the nested records

     ## Examples

         expose MyApp.Accounts.User
         # Generates: list_users, get_user (default actions are read-only)

         expose MyApp.Accounts.User, actions: [:list, :get]
         # Generates: list_users, get_user

         expose MyApp.Accounts.User, readonly: true
         # Generates: list_users, get_user (mutation operations disabled)

         expose MyApp.Accounts.User, only: [:email, :name]
         # All tools only expose email and name fields

         expose MyApp.Accounts.User, namespace: :accounts
         # Generates: accounts_list_users, accounts_get_user, etc.

         expose MyApp.Accounts.User, as: :admin_users
         # Generates: list_admin_users, get_admin_users, etc.

         expose MyApp.Accounts.User, filterable: [:email, :age]
         # Email and age support advanced filter operators;
         # all other exposed fields only support exact-match filtering.
    """
    defmacro expose(schema_module, opts \\ []) do
      schema = Macro.expand(schema_module, __CALLER__)
      validate_schema_compiled!(schema)
      opts = Authorization.expand_option(opts, __CALLER__)

      config = build_expose_config(schema, opts, Ectomancer.fetch_global_auth(__CALLER__.module))

      tool_definitions =
        Enum.map(config.actions, fn action ->
          tool_name = build_tool_name(action, config.resource_name, config.namespace)
          check_collision!(__CALLER__.module, tool_name)
          generate_tool(action, config, tool_name)
        end)

      resource_definitions =
        if config.resource do
          resource_prefix =
            if config.namespace,
              do: "#{config.namespace}_#{config.resource_name}",
              else: config.resource_name

          resource_module_name =
            Module.concat(__CALLER__.module, "Resource.#{Macro.camelize(resource_prefix)}")

          [generate_resource(config, resource_module_name, resource_prefix)]
        else
          []
        end

      quote do
        (unquote_splicing(tool_definitions ++ resource_definitions))
      end
    end

    defp build_expose_config(schema, opts, global_auth_raw) do
      Enum.each([:only, :except], &validate_field_list!(schema, &1, opts[&1]))
      validate_field_authorize!(schema, opts[:field_authorize])

      introspection = SchemaIntrospection.analyze(schema)

      auth_config =
        Authorization.parse_authorization_config(Keyword.get(opts, :authorize), actions())

      parent_authorization = Authorization.parse_server_config(global_auth_raw)
      readonly = Keyword.get(opts, :readonly, false)

      base_actions = Keyword.get(opts, :actions, [:list, :get])

      if :upsert in base_actions and not Keyword.has_key?(opts, :conflict_target) do
        raise ArgumentError,
              "`:conflict_target` is required when `:upsert` is in the actions list. " <>
                "Example: expose #{inspect(schema)}, actions: [:upsert], conflict_target: :email"
      end

      soft_delete = resolve_soft_delete(schema, opts)

      actions = if soft_delete, do: Enum.uniq(base_actions ++ [:restore]), else: base_actions

      # Readonly strips every mutating action — applied after restore auto-add
      # so that `readonly: true, soft_delete: true` never emits a restore tool.
      actions = filter_actions_for_readonly(actions, readonly)

      # Fail closed: mutating actions require effective authorization unless the
      # caller explicitly opts in to public access with `authorize: :none`.
      validate_mutating_actions_authorized!(
        schema,
        actions,
        auth_config,
        parent_authorization,
        Keyword.get(opts, :authorize),
        global_auth_raw
      )

      exposed_fields = filter_fields(introspection, opts)
      filterable_fields = filter_filterable_fields(exposed_fields, opts)
      writable_fields = filter_writable_fields(introspection, opts)
      insertable_fields = writable_fields ++ chosen_key_fields(schema, exposed_fields)
      associations = resolve_associations(schema, opts)

      %{
        schema: schema,
        actions: actions,
        exposed_fields: exposed_fields,
        filterable_fields: filterable_fields,
        writable_fields: writable_fields,
        insertable_fields: insertable_fields,
        field_access: %FieldAccess{
          schema: schema,
          fields: resolve_result_fields(introspection, opts),
          only: opts[:only],
          except: opts[:except] || [],
          associations: visible_associations(introspection, associations, opts),
          exposed: exposed_fields,
          filterable: filterable_fields,
          writable: writable_fields,
          creatable: insertable_fields ++ association_names(associations)
        },
        resource_name: determine_resource_name(schema, opts[:as]),
        namespace: opts[:namespace],
        introspection: introspection,
        authorization: auth_config,
        parent_authorization: parent_authorization,
        explicit_authorize: Keyword.get(opts, :authorize),
        readonly: readonly,
        preload: Keyword.get(opts, :preload, []),
        soft_delete: soft_delete,
        field_authorize: Keyword.get(opts, :field_authorize),
        scope: Keyword.get(opts, :scope),
        repo: Keyword.get(opts, :repo),
        resource: Keyword.get(opts, :resource, true),
        preloadable: resolve_preloadable(introspection, opts),
        batch_size: Keyword.get(opts, :batch_size, 100),
        conflict_target: opts[:conflict_target],
        on_conflict: Keyword.get(opts, :on_conflict, :replace_all),
        associations: associations
      }
    end

    defp resolve_preloadable(_introspection, opts) do
      case Keyword.get(opts, :preloadable) do
        nil -> false
        false -> false
        true -> :all
        assocs when is_list(assocs) -> assocs
      end
    end

    defp resolve_associations(schema, opts) do
      case Keyword.get(opts, :associations) do
        nil ->
          false

        false ->
          false

        [] ->
          false

        names when names == true or is_list(names) ->
          available = SchemaIntrospection.associations_for_create(schema)
          validate_associations!(schema, names, available)

          Enum.filter(available, fn %{field: field} ->
            (names == true or field in names) and field not in (opts[:except] || [])
          end)
      end
    end

    defp validate_associations!(_schema, true, _available), do: :ok

    defp validate_associations!(schema, names, available) do
      available = Enum.map(available, & &1.field)
      unknown = names -- available

      if unknown != [] do
        raise ArgumentError,
              "`associations:` for #{inspect(schema)} can only name its `has_many` and " <>
                "`has_one` associations (#{inspect(available)}), got: #{inspect(unknown)}"
      end
    end

    defp resolve_soft_delete(schema, opts) do
      detected = SchemaIntrospection.soft_delete_field(schema)

      case Keyword.get(opts, :soft_delete) do
        off when off in [nil, false] -> false
        on when on == true or on == detected -> detected || raise_no_soft_delete!(schema, true)
        other -> raise_no_soft_delete!(schema, other)
      end
    end

    # Rows are only kept when the schema has a field that `Ectomancer.Repo` detects.
    # With anything else, `destroy` would delete them for good.
    defp raise_no_soft_delete!(schema, value) do
      raise ArgumentError,
            "`soft_delete: #{inspect(value)}` cannot be used with #{inspect(schema)}: " <>
              "soft delete needs a datetime field named `:deleted_at` or `:archived_at` " <>
              "(`:deleted_at` is used when a schema has both)"
    end

    defp validate_field_list!(_schema, _option, nil), do: :ok

    defp validate_field_list!(schema, option, fields) do
      unless is_list(fields) and Enum.all?(fields, &is_atom/1) do
        raise ArgumentError,
              "`#{option}:` for #{inspect(schema)} must be a list of field names as atoms, " <>
                "got: #{Macro.to_string(fields)}"
      end
    end

    # The option is code that runs inside the generated tools. What can be checked
    # here is; the value of any other expression is checked on each call.
    defp validate_field_authorize!(schema, value) do
      unless field_authorize?(value) do
        raise ArgumentError,
              "`field_authorize:` for #{inspect(schema)} must be a function that takes an " <>
                "actor and a field, such as `fn actor, field -> ... end` or " <>
                "`&MyApp.Policy.show?/2`, got: #{Macro.to_string(value)}"
      end
    end

    defp field_authorize?(nil), do: true
    defp field_authorize?({:fn, _, clauses}), do: Enum.all?(clauses, &two_arguments?/1)
    defp field_authorize?({:&, _, [{:/, _, [_function, arity]}]}), do: arity == 2
    # A module, a literal tuple or map, and a module attribute, which generated tool
    # modules cannot read.
    defp field_authorize?({name, _, _}) when name in [:__aliases__, :@, :{}, :%{}, :%, :<<>>],
      do: false

    defp field_authorize?({_name, _meta, _arguments}), do: true
    defp field_authorize?(value), do: is_function(value, 2)

    defp two_arguments?({:->, _, [[{:when, _, arguments}], _body]}), do: length(arguments) == 3
    defp two_arguments?({:->, _, [arguments, _body]}), do: length(arguments) == 2

    defp filter_actions_for_readonly(actions, true) do
      Enum.filter(actions, fn action -> action in [:list, :get] end)
    end

    defp filter_actions_for_readonly(actions, _), do: actions

    # Mutating actions are derived from @action_configs so that adding a new
    # action to the data-driven table automatically gets fail-closed checks.
    @mutating_actions Map.keys(@action_configs) -- [:list, :get]

    # Raises at compile time when a mutating action is exposed without effective
    # authorization and without an explicit public opt-out (`authorize: :none`
    # or `authorize: :public`, at the server, schema, or per-action level).
    # Without this guard the default posture is anonymous full CRUD.
    defp validate_mutating_actions_authorized!(
           schema,
           actions,
           auth_config,
           parent_auth,
           raw_auth,
           global_auth_raw
         ) do
      unprotected_mutating =
        Enum.filter(actions, fn action ->
          action in @mutating_actions and
            is_nil(effective_authorization_handler(auth_config, parent_auth, action)) and
            not explicitly_public?(
              auth_config,
              parent_auth,
              raw_auth,
              global_auth_raw,
              action
            )
        end)

      if unprotected_mutating != [] do
        raise ArgumentError, """
        `expose #{inspect(schema)}` exposes mutating action(s) #{inspect(unprotected_mutating)} \
        without effective authorization. Unauthenticated callers could create, update, or delete data.

        To fix, either:
          * keep only read-only actions (the default is `actions: [:list, :get]`)
          * add real authorization, e.g. `authorize: fn actor, _action -> actor.role == :admin end`
          * explicitly opt in to public mutation with `authorize: :none`

        Example: expose #{inspect(schema)}, actions: #{inspect(actions)}, authorize: :none
        """
      end
    end

    defp explicitly_public?(auth_config, parent_auth, raw_auth, global_auth_raw, action) do
      public_opt?(raw_auth) or
        public_opt?(global_auth_raw) or
        per_action_public?(auth_config, action) or
        per_action_public?(parent_auth, action)
    end

    # An explicit public opt-out: `:none`/`:public` directly, or a keyword
    # list whose `:all`/`:global` key is `:none`/`:public` (e.g.
    # `authorize: [all: :none]`).
    defp public_opt?(value) when value in [:none, :public], do: true

    defp public_opt?(list) when is_list(list) do
      Keyword.get(list, :all) in [:none, :public] or
        Keyword.get(list, :global) in [:none, :public]
    end

    defp public_opt?(_), do: false

    defp per_action_public?(nil, _action), do: false

    defp per_action_public?(%{actions: actions}, action) do
      Map.get(actions, action) in [:none, :public]
    end

    defp effective_authorization_handler(auth_config, parent_auth, action) do
      case effective_handler(auth_config, action) do
        nil -> effective_handler(parent_auth, action)
        handler -> handler
      end
    end

    defp effective_handler(nil, _action), do: nil

    defp effective_handler(%{global: global, actions: actions}, action) do
      case Map.get(actions, action) do
        :none -> nil
        :public -> nil
        nil -> normalize_effective(global)
        handler -> handler
      end
    end

    defp normalize_effective(handler) when handler in [nil, :none, :public], do: nil
    defp normalize_effective(handler), do: handler

    @doc false
    def parse_auth_config(nil), do: nil
    def parse_auth_config(:none), do: nil
    def parse_auth_config(:public), do: nil
    def parse_auth_config(handler), do: Authorization.parse_handler_for_global(handler)

    defp filter_fields(introspection, opts) do
      fields = opts[:only] || introspection.fields -- [:inserted_at, :updated_at]

      Enum.filter(fields, fn f ->
        f in introspection.fields and f not in (opts[:except] || [])
      end)
    end

    defp filter_writable_fields(introspection, opts) do
      filter_fields(introspection, opts)
      |> Enum.reject(fn f -> f in introspection.primary_key end)
    end

    defp filter_filterable_fields(exposed_fields, opts) do
      case Keyword.get(opts, :filterable) do
        nil -> exposed_fields
        fields when is_list(fields) -> Enum.filter(fields, fn f -> f in exposed_fields end)
      end
    end

    # Fields kept in read results. Unlike `exposed_fields` (which drives params and
    # drops timestamps), this preserves timestamps unless explicitly excluded.
    defp resolve_result_fields(introspection, opts) do
      if opts[:only] || opts[:except] not in [nil, []] do
        fields = opts[:only] || introspection.fields

        Enum.filter(fields, fn f ->
          f in introspection.fields and f not in (opts[:except] || [])
        end)
      else
        :all
      end
    end

    # Associations that the options ask for. They are shown when they are loaded.
    defp visible_associations(introspection, created, opts) do
      preloadable =
        case resolve_preloadable(introspection, opts) do
          false -> []
          :all -> Enum.map(introspection.associations, & &1.field)
          names -> Enum.map(names, &(&1 |> to_string() |> String.to_atom()))
        end

      Enum.uniq(preload_names(opts[:preload]) ++ preloadable ++ association_names(created)) --
        (opts[:except] || [])
    end

    # `[:posts, comments: [:author]]`, as code: `posts`, `comments` and `author`.
    defp preload_names(preloads) when is_list(preloads),
      do: Enum.flat_map(preloads, &preload_names/1)

    defp preload_names({name, nested}) when is_atom(name), do: [name | preload_names(nested)]
    defp preload_names(name) when is_atom(name) and name not in [nil, true, false], do: [name]
    defp preload_names(_query), do: []

    # An insert may also set a primary key that nothing generates.
    defp chosen_key_fields(schema, exposed_fields) do
      schema
      |> SchemaIntrospection.chosen_primary_key()
      |> Enum.filter(&(&1 in exposed_fields))
    end

    defp association_names(false), do: []
    defp association_names(associations), do: Enum.map(associations, & &1.field)

    defp determine_resource_name(schema, as_name) do
      base_name =
        schema
        |> Module.split()
        |> List.last()
        |> Macro.underscore()

      case as_name do
        nil -> base_name
        name when is_atom(name) -> Atom.to_string(name)
        name when is_binary(name) -> name
      end
    end

    defp validate_schema_compiled!(schema) do
      case Code.ensure_compiled(schema) do
        {:module, _} ->
          :ok

        {:error, reason} ->
          raise ArgumentError,
                "Could not compile schema #{inspect(schema)}: #{reason}. " <>
                  "Make sure the schema module is defined before using expose."
      end
    end

    defp check_collision!(caller_module, tool_name) do
      tool_module = Module.concat(caller_module, "Tool.#{Macro.camelize(to_string(tool_name))}")

      if Code.ensure_loaded?(tool_module) do
        IO.warn("""
        Tool naming collision detected!

        The tool name `#{tool_name}` appears to be already defined.
        This can happen when:
        - Multiple schemas have the same base name
        - You're exposing the same schema twice

        To avoid collisions, use the :namespace or :as options:

            expose MyApp.Accounts.User, namespace: :accounts
            # or
            expose MyApp.Accounts.User, as: :admin_users

        Generated tool: #{inspect(tool_module)}
        """)
      end
    end

    defp generate_resource(config, module_name, uri_key) do
      resource_name = config.resource_name
      schema = config.schema
      introspection = config.introspection
      actions = config.actions

      fields_meta =
        Enum.map(config.exposed_fields, fn field ->
          ecto_type = Map.get(introspection.types, field)

          %{
            "name" => Atom.to_string(field),
            "type" => SchemaIntrospection.type_to_string(ecto_type),
            # The schema does not tell which of the other fields its changeset requires
            "required" => field in introspection.primary_key and field in config.insertable_fields
          }
        end)

      assocs_meta =
        introspection.associations
        |> Enum.filter(&show_association?(&1.field, config.field_access))
        |> Enum.map(fn assoc ->
          %{
            "name" => Atom.to_string(assoc.field),
            "type" => Atom.to_string(assoc.cardinality),
            "related" => inspect(assoc.related)
          }
        end)

      pk_meta = Enum.map(introspection.primary_key, &Atom.to_string/1)
      actions_meta = Enum.map(actions, &Atom.to_string/1)
      schema_module_str = inspect(schema)
      resource_uri = "ectomancer://schemas/#{uri_key}"

      resource_entry = %{
        "name" => resource_name,
        "uri" => resource_uri,
        "title" => "#{Macro.camelize(resource_name)} Schema"
      }

      access_module = Module.concat(module_name, Access)

      quote do
        # Outside of the resource module, whose functions and imports, such as `read/2`
        # and `field/2`, would clash with what the code of a policy can call. A tool has
        # none of them, and requires Logger.
        defmodule unquote(access_module) do
          @moduledoc false

          require Logger

          def allowed?(actor) do
            Ectomancer.Authorization.any_allowed?(
              actor,
              unquote(authorization_checks(config)),
              unquote(resource_uri)
            )
          end
        end

        defmodule unquote(module_name) do
          use Anubis.Server.Component,
            type: :resource,
            uri: unquote(resource_uri),
            name: unquote(resource_name),
            mime_type: "application/json"

          @moduledoc "Schema metadata for #{unquote(resource_name)}"

          def description, do: "Schema metadata for #{unquote(resource_name)}"

          def read(_params, frame) do
            actor = frame.assigns[:ectomancer_actor]

            if unquote(access_module).allowed?(actor) do
              metadata = %{
                "name" => unquote(resource_name),
                "module" => unquote(schema_module_str),
                "uri" => unquote(resource_uri),
                "fields" => unquote(Macro.escape(fields_meta)),
                "associations" => unquote(Macro.escape(assocs_meta)),
                "primary_key" => unquote(Macro.escape(pk_meta)),
                "available_actions" => unquote(Macro.escape(actions_meta))
              }

              {:reply,
               %Anubis.Server.Response{
                 type: :resource,
                 contents: %{"text" => Jason.encode!(metadata)}
               }, frame}
            else
              Ectomancer.Telemetry.auth_denied(actor, :read, __MODULE__)

              error = %Anubis.MCP.Error{
                code: -32_001,
                message: "Unauthorized: no access to the tools of this schema",
                data: %{}
              }

              {:error, error, frame}
            end
          end
        end

        require Anubis.Server
        Anubis.Server.component(unquote(module_name))

        Ectomancer.Expose.warn_about_duplicate_resource(
          @ectomancer_resources,
          unquote(access_module),
          unquote(resource_uri)
        )

        @ectomancer_resources {unquote(access_module), unquote(Macro.escape(resource_entry))}
      end
    end

    @doc false
    def warn_about_duplicate_resource(resources, access_module, uri) do
      if List.keymember?(resources, access_module, 0) do
        IO.warn("""
        The resource #{uri} is defined twice, and the last `expose` replaces the other one, \
        also for who can read it. Use `as:` or `namespace:` to give one of them another \
        name, or `resource: false` to leave it out.
        """)
      end
    end

    # What `Authorization.any_allowed?/3` needs to know about the tools of a schema.
    # Without tools, the default rules decide.
    defp authorization_checks(config) do
      actions = if config.actions == [], do: [:read], else: config.actions

      for {{handler, server_handler}, actions} <-
            Enum.group_by(actions, &effective_handlers(&1, config)) do
        quote do
          {unquote(actions),
           [handler: unquote(handler), parent_auth: [handler: unquote(server_handler)]]}
        end
      end
    end

    # The metadata does not name an association that `only:` or `except:` hides
    defp show_association?(name, access) do
      name not in access.except and
        (is_nil(access.only) or name in access.only or name in access.associations)
    end

    defp generate_tool(action, config, tool_name) do
      description = build_description(action, config.resource_name, config.namespace)
      params = Params.generate_params(action, config)
      auth_block = generate_authorization_block(action, config)

      handler =
        action |> Handlers.select(config) |> Handlers.wrap_with_field_access(action, config)

      quote do
        tool unquote(tool_name) do
          description(unquote(description))
          unquote(params)
          unquote(auth_block)
          __generated_tool__(unquote(action), scopes: true)
          handle(unquote(handler))
        end
      end
    end

    defp generate_authorization_block(action, config) do
      case effective_handlers(action, config) do
        {nil, nil} -> quote(do: authorize(:none))
        {nil, server_handler} -> generate_single_auth(server_handler)
        {handler, nil} -> generate_single_auth(handler)
        {handler, server_handler} -> generate_cascade_auth(handler, server_handler)
      end
    end

    # The handlers of the schema and of the server for an action. Both must pass.
    #
    # An explicit public opt-out at schema level (`authorize: :none/:public` or
    # `authorize: [all: :none]`) also skips the server's handler. Only the raw option
    # counts: an explicit `authorize: nil` must NOT opt out. Per-action `:none`/`:public`
    # does NOT skip the server's handler either: all levels must pass.
    defp effective_handlers(action, config) do
      handler = get_effective_handler(config.authorization, action)
      server_handler = get_effective_handler(config.parent_authorization, action)

      if is_nil(handler) and public_opt?(config.explicit_authorize),
        do: {nil, nil},
        else: {handler, server_handler}
    end

    defp get_effective_handler(nil, _action), do: nil

    defp get_effective_handler(%{global: global, actions: actions}, action)
         when map_size(actions) > 0 do
      case Map.get(actions, action) do
        :none -> nil
        :public -> nil
        nil -> global
        handler -> handler
      end
    end

    defp get_effective_handler(%{global: global}, _action), do: global

    defp generate_single_auth(:none), do: quote(do: authorize(:none))
    defp generate_single_auth(:public), do: quote(do: authorize(:none))

    defp generate_single_auth(handler) do
      handler_to_auth_ast(handler)
    end

    defp handler_to_auth_ast(module) when is_atom(module) do
      quote do
        authorize(with: unquote(module))
      end
    end

    defp handler_to_auth_ast(handler) when is_function(handler) do
      quote do
        authorize(unquote(handler))
      end
    end

    defp handler_to_auth_ast({:fn, _, _} = fn_ast) do
      quote do
        authorize(unquote(fn_ast))
      end
    end

    defp handler_to_auth_ast({:&, _, _} = capture_ast) do
      quote do
        authorize(unquote(capture_ast))
      end
    end

    defp handler_to_auth_ast(handler) do
      raise ArgumentError,
            "Invalid authorization handler: #{inspect(handler)}"
    end

    defp generate_cascade_auth(per_handler, global_handler) do
      per_ast = handler_to_raw_ast(per_handler)
      global_ast = handler_to_raw_ast(global_handler)

      quote do
        authorize(unquote(per_ast), parent_auth: unquote(global_ast))
      end
    end

    defp handler_to_raw_ast(module) when is_atom(module), do: {:with, [], [module]}
    defp handler_to_raw_ast({:fn, _, _} = fn_ast), do: fn_ast
    defp handler_to_raw_ast({:&, _, _} = capture_ast), do: capture_ast
    defp handler_to_raw_ast(handler) when is_function(handler), do: handler

    @doc false
    def get_ecto_type_for_param(:string), do: :string
    def get_ecto_type_for_param(:integer), do: :integer
    def get_ecto_type_for_param(:float), do: :float
    def get_ecto_type_for_param(:decimal), do: :decimal
    def get_ecto_type_for_param(:boolean), do: :boolean
    def get_ecto_type_for_param(:date), do: :string
    def get_ecto_type_for_param(:time), do: :string
    def get_ecto_type_for_param(:naive_datetime), do: :string
    def get_ecto_type_for_param(:utc_datetime), do: :string
    def get_ecto_type_for_param(:binary_id), do: :string
    def get_ecto_type_for_param(:id), do: :integer
    def get_ecto_type_for_param(Ecto.UUID), do: :string

    def get_ecto_type_for_param({:array, inner}) do
      case get_ecto_type_for_param(inner) do
        type when type in [:integer, :float, :boolean] -> {:array, {:or_string, type}}
        type -> {:array, type}
      end
    end

    def get_ecto_type_for_param(:map), do: :map
    def get_ecto_type_for_param({:map, _inner}), do: :map

    def get_ecto_type_for_param({:parameterized, {Ecto.Embedded, %{cardinality: cardinality}}}) do
      if cardinality == :many, do: {:array, :map}, else: :map
    end

    def get_ecto_type_for_param(_), do: :string

    defp build_tool_name(action, resource_name, namespace) do
      config = @action_configs[action]
      base = "#{config.prefix}_#{resource_base_for(action, resource_name)}"

      full_name = if namespace, do: "#{namespace}_#{base}", else: base
      String.to_atom(full_name)
    end

    # Plural actions (list/batch) use the proper plural form of the resource
    # name rather than appending a literal "s" (e.g. study -> studies).
    defp resource_base_for(action, resource_name)
         when action in [:list, :batch_create, :batch_update, :batch_destroy] do
      resource_name
      |> singularize_resource()
      |> Plurality.pluralize()
    end

    defp resource_base_for(_action, resource_name), do: singularize_resource(resource_name)

    defp build_description(action, resource_name, namespace) do
      config = @action_configs[action]
      description = String.replace(config.description_template, "%{resource}", resource_name)

      if namespace do
        "[#{namespace}] #{description}"
      else
        description
      end
    end

    defp singularize_resource(name) when is_binary(name) do
      if Plurality.singular?(name) do
        name
      else
        Plurality.singularize(name)
      end
    end
  end
else
  defmodule Ectomancer.Expose do
    @moduledoc false

    @doc false
    def actions do
      ~w(list get create update destroy restore upsert batch_create batch_update batch_destroy)a
    end

    defmacro expose(_schema_module, _opts \\ []) do
      quote do
      end
    end
  end
end
