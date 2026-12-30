if Code.ensure_loaded?(Ecto) do
  defmodule Ectomancer.Expose.Handlers do
    @moduledoc false

    @doc false
    def select(action, config) do
      repo_module = config.repo
      preload = config.preload

      cond do
        action == :upsert ->
          generate_upsert_handler(repo_module, config)

        action in [:batch_create, :batch_update, :batch_destroy] ->
          generate_batch_handler(repo_module, config, action)

        list_action?(action) ->
          select_preload_handler(repo_module, preload, config, action)

        true ->
          extra = if config.associations, do: [associations: config.associations], else: []
          generate_simple_handler(repo_module, preload, false, config, action, extra)
      end
    end

    defp list_action?(action), do: action in [:list, :get]

    defp select_preload_handler(repo_module, preload, config, action) do
      has_preload = preload != []
      has_preloadable = config.preloadable != false

      cond do
        has_preloadable and config.preloadable == :all ->
          generate_handler_with_all_preloadable(repo_module, preload, has_preload, config, action)

        has_preloadable and is_list(config.preloadable) ->
          generate_handler_with_specific_preloadable(
            repo_module,
            preload,
            has_preload,
            config,
            action
          )

        true ->
          generate_simple_handler(repo_module, preload, has_preload, config, action)
      end
    end

    defp generate_simple_handler(
           repo_module,
           preload,
           has_preload,
           config,
           action,
           extra_opts \\ []
         ) do
      preload_expr =
        if has_preload do
          quote do: opts = Keyword.put(opts, :preload, unquote(preload))
        else
          quote do: :ok
        end

      repo_expr =
        if repo_module do
          quote do: opts = Keyword.put(opts, :repo, unquote(repo_module))
        else
          quote do: :ok
        end

      extra_expr =
        if extra_opts != [] do
          Enum.map(extra_opts, fn {key, value} ->
            quote do
              opts = Keyword.put(opts, unquote(key), unquote(Macro.escape(value)))
            end
          end)
          |> case do
            [] -> quote(do: :ok)
            [single] -> single
            multiple -> {:__block__, [], multiple}
          end
        else
          quote do: :ok
        end

      quote do
        fn params, actor, scope ->
          opts = [access: access] ++ unquote(scope_expr(config.scope))
          unquote(orderable_expr(action, config))
          unquote(preload_expr)
          unquote(extra_expr)
          unquote(repo_expr)
          apply(Ectomancer.Repo, unquote(action), [unquote(config.schema), params, opts])
        end
      end
    end

    defp generate_upsert_handler(repo_module, config) do
      conflict_target = config.conflict_target
      on_conflict = config.on_conflict

      repo_expr =
        if repo_module do
          quote do: opts = Keyword.put(opts, :repo, unquote(repo_module))
        else
          quote do: :ok
        end

      quote do
        fn params, actor, scope ->
          opts = [access: access] ++ unquote(scope_expr(config.scope))

          opts =
            opts ++
              [
                conflict_target: unquote(conflict_target),
                on_conflict: unquote(on_conflict)
              ]

          unquote(repo_expr)
          Ectomancer.Repo.upsert(unquote(config.schema), params, opts)
        end
      end
    end

    defp generate_batch_handler(repo_module, config, action) do
      repo_expr =
        if repo_module do
          quote do: opts = Keyword.put(opts, :repo, unquote(repo_module))
        else
          quote do: :ok
        end

      quote do
        fn params, actor, scope ->
          opts = [access: access] ++ unquote(scope_expr(config.scope))
          opts = Keyword.put(opts, :batch_size, unquote(config.batch_size))
          unquote(repo_expr)
          apply(Ectomancer.Repo, unquote(action), [unquote(config.schema), params, opts])
        end
      end
    end

    defp generate_handler_with_all_preloadable(
           repo_module,
           preload,
           has_preload,
           config,
           action
         ) do
      assoc_names = Enum.map(config.introspection.associations, &Atom.to_string(&1.field))

      preload_expr =
        if has_preload do
          quote do: opts = Keyword.put(opts, :preload, unquote(preload))
        else
          quote do: :ok
        end

      repo_expr =
        if repo_module do
          quote do: opts = Keyword.put(opts, :repo, unquote(repo_module))
        else
          quote do: :ok
        end

      quote do
        fn params, actor, scope ->
          opts = [access: access] ++ unquote(scope_expr(config.scope))
          unquote(orderable_expr(action, config))
          unquote(preload_expr)
          {include, clean_params} = Map.pop(params, "include", nil)
          opts = Ectomancer.Repo.validate_includes(include, unquote(assoc_names), opts)
          unquote(repo_expr)
          apply(Ectomancer.Repo, unquote(action), [unquote(config.schema), clean_params, opts])
        end
      end
    end

    defp generate_handler_with_specific_preloadable(
           repo_module,
           preload,
           has_preload,
           config,
           action
         ) do
      allowed = Enum.map(config.preloadable, &to_string/1)

      preload_expr =
        if has_preload do
          quote do: opts = Keyword.put(opts, :preload, unquote(preload))
        else
          quote do: :ok
        end

      repo_expr =
        if repo_module do
          quote do: opts = Keyword.put(opts, :repo, unquote(repo_module))
        else
          quote do: :ok
        end

      quote do
        fn params, actor, scope ->
          opts = [access: access] ++ unquote(scope_expr(config.scope))
          unquote(orderable_expr(action, config))
          unquote(preload_expr)
          {include, clean_params} = Map.pop(params, "include", nil)
          opts = Ectomancer.Repo.validate_includes(include, unquote(allowed), opts)
          unquote(repo_expr)
          apply(Ectomancer.Repo, unquote(action), [unquote(config.schema), clean_params, opts])
        end
      end
    end

    defp scope_expr(nil) do
      quote(do: [scope: scope])
    end

    defp scope_expr(config_scope) do
      quote(do: [scope: Ectomancer.Scope.compose(scope, actor, unquote(config_scope))])
    end

    # `order_by` must be resolved against the fields visible in results — not
    # every schema field (a caller could order by, and bisect, a field hidden
    # with `except:`), and not the narrower filterable allowlist (ordering by
    # `inserted_at` is a common request on a bare expose — see #174). A field that
    # `field_authorize` denies to the actor cannot control row ordering either.
    defp orderable_expr(:list, config) do
      fields =
        case config.field_access.fields do
          :all -> config.introspection.fields
          fields -> fields
        end

      quote do
        opts =
          Keyword.put(
            opts,
            :orderable,
            Enum.filter(unquote(fields), &Ectomancer.FieldAccess.allowed?(access, &1))
          )
      end
    end

    defp orderable_expr(_action, _config) do
      quote(do: :ok)
    end

    # The tuple from `Ectomancer.Repo.upsert/3` has no JSON form. The field rules apply
    # to the record in it, so they come first: the schema can have a field that is
    # called `record` or `status` too.
    defp result_expr(:upsert) do
      quote do
        {record, status} = data
        %{record: record, status: status}
      end
    end

    defp result_expr(_action), do: quote(do: data)

    # Binds `access`, which the handlers above pass to the repo, and applies the same
    # rules to the result and to errors. Every generated tool goes through here.
    @doc false
    def wrap_with_field_access(base_handler, action, config) do
      quote do
        fn params, actor, scope ->
          access = unquote(access_expr(config))

          case unquote(base_handler).(params, actor, scope) do
            {:ok, data} ->
              data = Ectomancer.FieldAccess.redact(access, data)
              {:ok, unquote(result_expr(action))}

            {:error, reason} ->
              {:error, Ectomancer.FieldAccess.redact_error(access, reason)}
          end
        end
      end
    end

    defp access_expr(%{field_authorize: nil} = config), do: Macro.escape(config.field_access)

    defp access_expr(config) do
      quote do
        Ectomancer.FieldAccess.for_actor(
          unquote(Macro.escape(config.field_access)),
          actor,
          unquote(config.field_authorize)
        )
      end
    end
  end
else
  defmodule Ectomancer.Expose.Handlers do
    @moduledoc false
  end
end
