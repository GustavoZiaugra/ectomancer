if Code.ensure_loaded?(Ecto) do
  defmodule Ectomancer.Repo do
    @moduledoc """
    CRUD operations for Ecto schemas exposed via Ectomancer.

    This module provides the actual database operations for the auto-generated
    CRUD tools. It handles:

    - Listing records with filters and pagination
    - Getting single records by primary key
    - Creating records via Ecto changesets
    - Updating records via Ecto changesets
    - Deleting records

    ## Configuration

    The Repo module is automatically detected from your application config:

        config :ectomancer, :repo, MyApp.Repo

    If not configured, it defaults to trying `MyApp.Repo` based on your app's
    module namespace.

    ## Scope enforcement on writes

    When a `:scope` function is supplied (via `opts` or the `scope:` option on
    `expose`), writes are verified against it inside the same transaction:
    inserted rows are re-selected through the scope, updated rows are re-checked
    after the write, and out-of-scope results are rolled back. Nested `create`
    with `:associations` is verified after the children are inserted; a violation
    rolls back the parent and children together. Batch operations
    undo/restore per-record and keep the rest of the batch, but if the
    verification or the compensating write itself fails, the whole batch is
    rolled back (fail-closed). Scoped writes on schemas without a primary key
    cannot be re-selected for verification and are rejected.

    Calling a scoped write from inside a caller-managed transaction follows
    Ecto/DBConnection nesting semantics: a scope violation marks the outer
    transaction as aborted, so `Repo.transaction/1` returns `{:error, :rollback}`
    and all of the caller's writes are rolled back.
    """

    alias Ectomancer.FieldAccess
    alias Ectomancer.Repo.Filtering
    alias Ectomancer.SchemaIntrospection

    require Logger

    @doc """
    Gets the configured Repo module.

    Returns the repo from config or attempts to detect it from the application name.
    """
    @spec repo() :: module() | nil
    def repo do
      case Application.get_env(:ectomancer, :repo) do
        nil -> detect_repo()
        repo_module -> validate_repo(repo_module)
      end
    end

    @doc """
    Detects the Repo module based on the application name.
    """
    @spec detect_repo() :: module() | nil
    def detect_repo do
      Application.started_applications()
      |> Enum.reject(fn {app_name, _, _} -> app_name == :ectomancer end)
      |> Enum.find_value(&find_repo_in_app/1)
    end

    @doc """
    Lists records with optional filters.

    ## Parameters

      * `schema_module` - The Ecto schema module
      * `params` - Map of filter parameters (optional)
      * `opts` - Options including pagination

    Returns `{:error, {:invalid_filter, name}}` when a filter names an unknown field
    or has a value that its operator does not support, such as a string for `_in`.

    ## Examples

        list(MyApp.Accounts.User, %{"email" => "test@example.com"}, limit: 10)
    """
    @spec list(module(), map(), keyword()) :: {:ok, [struct()] | map()} | {:error, any()}
    def list(schema_module, params \\ %{}, opts \\ []) do
      Ectomancer.Telemetry.repo_span(:list, schema_module, fn ->
        try do
          with_repo(opts, fn repo ->
            introspection = SchemaIntrospection.analyze(schema_module)
            {meta_params, filter_params} = Filtering.extract_meta_params(params)

            access =
              Keyword.get(opts, :access) ||
                %FieldAccess{exposed: introspection.fields, filterable: introspection.fields}

            with {:ok, query} <-
                   Filtering.build_filter_query(schema_module, filter_params, access) do
              query
              |> Filtering.apply_scope(Keyword.get(opts, :scope))
              |> Filtering.apply_soft_delete_filter(schema_module, meta_params)
              |> Filtering.apply_ordering(
                meta_params,
                Keyword.get(opts, :orderable, introspection.fields)
              )
              |> list_page(repo, meta_params, opts)
            end
          end)
        rescue
          e ->
            handle_repo_rescue(:list, e, __STACKTRACE__)
        end
      end)
    end

    defp list_page(base_query, repo, meta_params, opts) do
      {limit, offset} = page = Filtering.pagination(meta_params, opts)
      results = base_query |> Filtering.apply_pagination(page) |> repo.all()
      results = maybe_preload(repo, results, opts)

      if Map.has_key?(meta_params, "limit") or Keyword.has_key?(opts, :limit) do
        total = repo.aggregate(base_query, :count)

        {:ok,
         %{
           data: results,
           pagination: %{
             total: total,
             limit: limit,
             offset: offset,
             has_more: offset + limit < total
           }
         }}
      else
        {:ok, results}
      end
    end

    @doc """
    Gets a single record by primary key.

    ## Parameters

      * `schema_module` - The Ecto schema module
      * `params` - Map containing the primary key value
      * `opts` - Options including `:preload` for eager-loading associations

    ## Examples

        get(MyApp.Accounts.User, %{"id" => 123})
        get(MyApp.Accounts.User, %{"id" => 123}, preload: [:posts, :comments])
    """
    @spec get(module(), map(), keyword()) :: {:ok, struct() | nil} | {:error, any()}
    def get(schema_module, params, opts \\ []) do
      Ectomancer.Telemetry.repo_span(:get, schema_module, fn ->
        try do
          with {:ok, repo} <- get_repo(opts),
               {:ok, pk_values} <- extract_pk_for_get(schema_module, params) do
            result = fetch_single_record(repo, schema_module, pk_values, opts)
            handle_get_result(repo, schema_module, params, result, opts)
          end
        rescue
          e ->
            handle_repo_rescue(:get, e, __STACKTRACE__)
        end
      end)
    end

    defp handle_get_result(repo, schema_module, params, result, opts) do
      case result do
        {:ok, record} ->
          sd_field = SchemaIntrospection.soft_delete_field(schema_module)

          if sd_field && Map.get(record, sd_field) && !Map.get(params, "include_deleted", false) do
            {:error, :not_found}
          else
            {:ok, maybe_preload(repo, record, opts)}
          end

        error ->
          error
      end
    end

    @doc """
    Creates a new record.

    ## Parameters

      * `schema_module` - The Ecto schema module
      * `params` - Map of attributes

    ## Examples

        create(MyApp.Accounts.User, %{"email" => "test@example.com", "name" => "Test"})
    """
    @spec create(module(), map()) :: {:ok, struct()} | {:error, Ecto.Changeset.t()}
    def create(schema_module, params, opts \\ []) do
      Ectomancer.Telemetry.repo_span(:create, schema_module, fn ->
        try do
          with_repo(opts, fn repo ->
            associations = Keyword.get(opts, :associations, false)
            struct = struct(schema_module)
            scope = Keyword.get(opts, :scope)

            with {:ok, attrs} <- permitted_attrs(params, schema_module, opts, :creatable) do
              if associations do
                create_with_associations(repo, schema_module, struct, attrs, associations, scope)
              else
                changeset = build_create_changeset(schema_module, struct, attrs)
                insert_and_verify_scope(repo, changeset, schema_module, scope)
              end
            end
          end)
        rescue
          e ->
            handle_repo_rescue(:create, e, __STACKTRACE__)
        end
      end)
    end

    @doc """
    Updates an existing record.

    ## Parameters

      * `schema_module` - The Ecto schema module
      * `params` - Map containing primary key and updated attributes

    ## Examples

        update(MyApp.Accounts.User, %{"id" => 123, "name" => "New Name"})
    """
    @spec update(module(), map()) :: {:ok, struct()} | {:error, Ecto.Changeset.t() | :not_found}
    def update(schema_module, params, opts \\ []) do
      Ectomancer.Telemetry.repo_span(:update, schema_module, fn ->
        try do
          with {:ok, repo} <- get_repo(opts),
               {:ok, pk_fields, pk_values} <-
                 extract_pk_for_mutation(schema_module, params || %{}),
               {:ok, attrs} <- permitted_attrs(params, schema_module, opts, :writable),
               {:ok, record} <- fetch_single_record(repo, schema_module, pk_values, opts) do
            perform_update(
              repo,
              schema_module,
              record,
              attrs,
              pk_fields,
              Keyword.get(opts, :scope)
            )
          end
        rescue
          e ->
            handle_repo_rescue(:update, e, __STACKTRACE__)
        end
      end)
    end

    @doc """
    Deletes a record.

    ## Parameters

      * `schema_module` - The Ecto schema module
      * `params` - Map containing the primary key value

    ## Examples

        destroy(MyApp.Accounts.User, %{"id" => 123})
    """
    @spec destroy(module(), map()) :: {:ok, struct()} | {:error, :not_found | any()}
    def destroy(schema_module, params, opts \\ []) do
      Ectomancer.Telemetry.repo_span(:destroy, schema_module, fn ->
        try do
          with {:ok, repo} <- get_repo(opts),
               {:ok, _pk_fields, pk_values} <- extract_pk_for_mutation(schema_module, params),
               {:ok, record} <- fetch_single_record(repo, schema_module, pk_values, opts) do
            perform_destroy(repo, schema_module, record)
          end
        rescue
          e ->
            handle_repo_rescue(:destroy, e, __STACKTRACE__)
        end
      end)
    end

    @doc """
    Upserts a record - inserts a new record or updates an existing one based on conflict target.

    ## Parameters

      * `schema_module` - The Ecto schema module
      * `params` - Map of attributes
      * `opts` - Options including `:conflict_target` and `:on_conflict`

    ## Options

      * `:conflict_target` - Field(s) to check for conflicts. Single atom or list of atoms.
      * `:on_conflict` - What to do on conflict. `:replace_all` (default) or `[set: [...]]`

    ## Examples

        upsert(MyApp.Accounts.User, %{"email" => "test@example.com", "name" => "Test"},
          conflict_target: :email,
          on_conflict: :replace_all
        )

    Returns `{:ok, {record, :inserted}}` or `{:ok, {record, :updated}}`.
    """
    @spec upsert(module(), map(), keyword()) ::
            {:ok, {struct(), atom()}} | {:error, Ecto.Changeset.t()}
    def upsert(schema_module, params, opts \\ []) do
      Ectomancer.Telemetry.repo_span(:upsert, schema_module, fn ->
        try do
          with {:ok, repo} <- get_repo(opts),
               {:ok, attrs} <- permitted_attrs(params, schema_module, opts, :creatable) do
            do_upsert(repo, schema_module, attrs, opts)
          end
        rescue
          e ->
            handle_repo_rescue(:upsert, e, __STACKTRACE__)
        end
      end)
    end

    defp do_upsert(repo, schema_module, attrs, opts) do
      conflict_target = Keyword.get(opts, :conflict_target)
      scope = Keyword.get(opts, :scope)

      if conflict_target do
        upsert_with_conflict(repo, schema_module, attrs, conflict_target, opts)
      else
        insert_for_upsert(repo, schema_module, attrs, :inserted, scope)
      end
    end

    defp upsert_with_conflict(repo, schema_module, attrs, conflict_target, opts) do
      conflict_fields = List.wrap(conflict_target)
      conflict_values = Map.take(attrs, conflict_fields)
      scope = Keyword.get(opts, :scope)

      if has_all_conflict_values?(conflict_values, conflict_fields) do
        query = build_upsert_find_query(schema_module, conflict_values)

        query =
          query
          |> Filtering.apply_scope(scope)

        case repo.one(query) do
          nil -> insert_for_upsert(repo, schema_module, attrs, :inserted, scope)
          existing -> upsert_update_existing(repo, schema_module, existing, attrs, opts)
        end
      else
        insert_for_upsert(repo, schema_module, attrs, :inserted, scope)
      end
    end

    defp has_all_conflict_values?(conflict_values, conflict_fields) do
      map_size(conflict_values) == length(conflict_fields) and conflict_values != %{}
    end

    defp insert_for_upsert(repo, schema_module, attrs, action, scope) do
      struct = struct(schema_module)

      changeset = build_create_changeset(schema_module, struct, attrs)

      case insert_and_verify_scope(repo, changeset, schema_module, scope) do
        {:ok, record} -> {:ok, {record, action}}
        {:error, reason} -> {:error, reason}
      end
    end

    defp upsert_update_existing(repo, schema_module, existing, attrs, opts) do
      on_conflict = Keyword.get(opts, :on_conflict, :replace_all)
      conflict_target = Keyword.get(opts, :conflict_target)
      conflict_fields = List.wrap(conflict_target)
      pk_fields = SchemaIntrospection.analyze(schema_module).primary_key

      update_attrs =
        attrs
        |> resolve_upsert_update_attrs(on_conflict, conflict_fields)
        |> Map.drop(pk_fields)

      sd_field = SchemaIntrospection.soft_delete_field(schema_module)

      update_attrs =
        if is_nil(sd_field), do: update_attrs, else: Map.put(update_attrs, sd_field, nil)

      writable =
        schema_module
        |> writable_fields()
        |> Enum.reject(fn f -> f in pk_fields end)

      writable =
        if not is_nil(sd_field) and sd_field not in writable do
          [sd_field | writable]
        else
          writable
        end

      changeset = changeset_for(schema_module, existing, update_attrs, writable)

      case update_and_verify_scope(repo, changeset, schema_module, Keyword.get(opts, :scope)) do
        {:ok, record} -> {:ok, {record, :updated}}
        {:error, reason} -> {:error, reason}
      end
    end

    defp resolve_upsert_update_attrs(attrs, :replace_all, _conflict_fields) do
      attrs
    end

    defp resolve_upsert_update_attrs(attrs, [set: fields], _conflict_fields)
         when is_list(fields) do
      Map.take(attrs, fields)
    end

    defp resolve_upsert_update_attrs(_attrs, _on_conflict, _conflict_fields) do
      %{}
    end

    defp build_upsert_find_query(schema_module, conflict_values) do
      import Ecto.Query

      Enum.reduce(conflict_values, from(r in schema_module), fn {field, value}, query ->
        where(query, [r], field(r, ^field) == ^value)
      end)
    end

    @doc """
    Restores a soft-deleted record by setting its soft-delete field to `nil`.

    ## Parameters

      * `schema_module` - The Ecto schema module
      * `params` - Map containing the primary key value

    ## Examples

        restore(MyApp.Accounts.User, %{\"id\" => 123})
    """
    @spec restore(module(), map()) ::
            {:ok, struct()} | {:error, :not_found | :not_soft_deletable | any()}
    def restore(schema_module, params, opts \\ []) do
      Ectomancer.Telemetry.repo_span(:restore, schema_module, fn ->
        try do
          with {:ok, repo} <- get_repo(opts),
               {:ok, _pk_fields, pk_values} <- extract_pk_for_mutation(schema_module, params),
               {:ok, record} <- fetch_single_record(repo, schema_module, pk_values, opts) do
            sd_field = SchemaIntrospection.soft_delete_field(schema_module)

            if sd_field do
              perform_restore(repo, record, sd_field)
            else
              {:error, :not_soft_deletable}
            end
          end
        rescue
          e ->
            handle_repo_rescue(:restore, e, __STACKTRACE__)
        end
      end)
    end

    @doc """
    Batch creates multiple records in a single transaction.

    ## Parameters

      * `schema_module` - The Ecto schema module
      * `params` - Map containing `"records"` key with a list of attribute maps
      * `opts` - Options including `:scope`, `:repo`, `:batch_size`

    ## Examples

        batch_create(MyApp.Accounts.User, %{
          "records" => [
            %{"email" => "a@b.com", "name" => "Alice"},
            %{"email" => "b@c.com", "name" => "Bob"}
          ]
        })
    """
    @spec batch_create(module(), map(), keyword()) ::
            {:ok, %{succeeded: list(), failed: list(), total: non_neg_integer()}}
            | {:error, any()}
    def batch_create(schema_module, params, opts \\ []) do
      Ectomancer.Telemetry.repo_span(:batch_create, schema_module, fn ->
        try do
          records = batch_entries(params, :records)
          batch_size = Filtering.valid_limit(Keyword.get(opts, :batch_size))

          if length(records) > batch_size do
            {:error, {:batch_size_exceeded, batch_size}}
          else
            with_repo(opts, fn repo ->
              run_batch(repo, schema_module, records, opts, fn attrs ->
                perform_batch_create(repo, schema_module, attrs, opts)
              end)
            end)
          end
        rescue
          e ->
            handle_repo_rescue(:batch_create, e, __STACKTRACE__)
        end
      end)
    end

    @doc """
    Batch updates multiple records in a single transaction.

    ## Parameters

      * `schema_module` - The Ecto schema module
      * `params` - Map containing `"records"` key with a list of maps (each must include the primary key)
      * `opts` - Options including `:scope`, `:repo`, `:batch_size`

    ## Examples

        batch_update(MyApp.Accounts.User, %{
          "records" => [
            %{"id" => 1, "name" => "Alice Updated"},
            %{"id" => 2, "email" => "b@new.com"}
          ]
        })
    """
    @spec batch_update(module(), map(), keyword()) ::
            {:ok, %{succeeded: list(), failed: list(), total: non_neg_integer()}}
            | {:error, any()}
    def batch_update(schema_module, params, opts \\ []) do
      Ectomancer.Telemetry.repo_span(:batch_update, schema_module, fn ->
        try do
          records = batch_entries(params, :records)
          batch_size = Filtering.valid_limit(Keyword.get(opts, :batch_size))

          if length(records) > batch_size do
            {:error, {:batch_size_exceeded, batch_size}}
          else
            with_repo(opts, fn repo ->
              run_batch(repo, schema_module, records, opts, fn record_attrs ->
                perform_batch_update(repo, schema_module, record_attrs, opts)
              end)
            end)
          end
        rescue
          e ->
            handle_repo_rescue(:batch_update, e, __STACKTRACE__)
        end
      end)
    end

    @doc """
    Batch destroys multiple records in a single transaction.

    ## Parameters

      * `schema_module` - The Ecto schema module
      * `params` - Map containing `"ids"` key with a list of primary key values
      * `opts` - Options including `:scope`, `:repo`, `:batch_size`

    ## Examples

        batch_destroy(MyApp.Accounts.User, %{
          "ids" => [1, 2, 3]
        })
    """
    @spec batch_destroy(module(), map(), keyword()) ::
            {:ok, %{succeeded: list(), failed: list(), total: non_neg_integer()}}
            | {:error, any()}
    def batch_destroy(schema_module, params, opts \\ []) do
      Ectomancer.Telemetry.repo_span(:batch_destroy, schema_module, fn ->
        try do
          ids = batch_entries(params, :ids)
          records = batch_entries(params, :records)
          items = if records != [], do: records, else: ids
          batch_size = Filtering.valid_limit(Keyword.get(opts, :batch_size))

          if length(items) > batch_size do
            {:error, {:batch_size_exceeded, batch_size}}
          else
            with_repo(opts, fn repo ->
              run_batch(repo, schema_module, items, opts, fn raw_item ->
                perform_batch_destroy(repo, schema_module, raw_item, opts)
              end)
            end)
          end
        rescue
          e ->
            handle_repo_rescue(:batch_destroy, e, __STACKTRACE__)
        end
      end)
    end

    defp batch_entries(nil, _key), do: []

    defp batch_entries(params, key) when is_map(params) do
      Map.get(params, to_string(key), Map.get(params, key, []))
    end

    defp perform_batch_create(repo, schema_module, attrs, opts) do
      case permitted_attrs(attrs, schema_module, opts, :creatable) do
        {:ok, attrs} -> insert_batch_record(repo, schema_module, attrs, opts)
        {:error, reason} -> {:error, attrs, reason}
      end
    end

    defp insert_batch_record(repo, schema_module, attrs, opts) do
      changeset = build_create_changeset(schema_module, struct(schema_module), attrs)

      case repo.insert(changeset, mode: :savepoint) do
        {:ok, record} -> verify_batch_create(repo, schema_module, record, attrs, opts)
        {:error, changeset} -> {:error, attrs, changeset}
      end
    end

    defp verify_batch_create(repo, schema_module, record, attrs, opts) do
      if visible_under_scope?(repo, schema_module, record, Keyword.get(opts, :scope)) do
        {:ok, record}
      else
        undo_out_of_scope_insert(repo, record, attrs)
      end
    rescue
      e -> abort_batch_on_failed_safety_net(repo, e, __STACKTRACE__)
    end

    # The inserted row is not visible under the actor's scope: undo it so the
    # rest of the batch can still commit, and report the row as failed. Hard
    # delete is safe here — the row was created in this same transaction.
    defp undo_out_of_scope_insert(repo, record, attrs) do
      case repo.delete(record, mode: :savepoint) do
        {:ok, _record} -> {:error, attrs, :scope_violation}
        {:error, reason} -> repo.rollback(reason)
      end
    end

    # If the scope safety net itself fails — the verification re-select or the
    # undo write raised (DB trigger, constraint, connection loss) — abort the
    # whole batch. Swallowing the error would let `run_batch/5` report the row
    # as failed while it stays committed outside the actor's scope.
    defp abort_batch_on_failed_safety_net(repo, error, stacktrace) do
      log_internal_error(:scope_write_verification, error, stacktrace)
      repo.rollback(:scope_verification_failed)
    end

    defp build_create_changeset(schema_module, struct, attrs) do
      changeset_for(schema_module, struct, attrs, insertable_fields(schema_module))
    end

    defp perform_batch_destroy(repo, schema_module, raw_item, opts) do
      introspection = SchemaIntrospection.analyze(schema_module)
      pk_fields = introspection.primary_key

      pk_values =
        if is_map(raw_item) do
          attrs = normalize_params(raw_item, schema_module)
          Enum.map(pk_fields, fn f -> {f, Map.get(attrs, f)} end)
        else
          pk_field = hd(pk_fields)
          field_type = Map.get(introspection.types, pk_field)
          cast_id = cast_primary_key_value(raw_item, field_type)
          [{pk_field, cast_id}]
        end

      scope = Keyword.get(opts, :scope)

      query =
        schema_module
        |> build_pk_query(pk_values)
        |> Filtering.apply_scope(scope)

      case repo.one(query) do
        nil ->
          {:error, raw_item, :not_found}

        record ->
          sd_field = SchemaIntrospection.soft_delete_field(schema_module)

          result =
            if sd_field do
              schema_module
              |> soft_delete_changeset(record, sd_field)
              |> repo.update(mode: :savepoint)
            else
              repo.delete(record, mode: :savepoint)
            end

          case result do
            {:ok, record} -> {:ok, record}
            {:error, changeset} -> {:error, raw_item, changeset}
          end
      end
    end

    defp perform_batch_update(repo, schema_module, record_attrs, opts) do
      pk_fields = SchemaIntrospection.analyze(schema_module).primary_key
      pk_values = extract_pk_values(record_attrs, pk_fields, schema_module)

      with {:ok, pk_values} <- pk_values,
           {:ok, attrs} <- permitted_attrs(record_attrs, schema_module, opts, :writable) do
        attrs = Map.drop(attrs, pk_fields)
        update_record_by_pk(repo, schema_module, pk_values, record_attrs, attrs, opts)
      else
        {:error, reason} -> {:error, record_attrs, reason}
      end
    end

    defp update_record_by_pk(repo, schema_module, pk_values, record_attrs, update_attrs, opts) do
      scope = Keyword.get(opts, :scope)

      query =
        schema_module
        |> build_pk_query(pk_values)
        |> Filtering.apply_scope(scope)

      case repo.one(query) do
        nil ->
          {:error, record_attrs, :not_found}

        record ->
          apply_batch_update(repo, schema_module, record, record_attrs, update_attrs, scope)
      end
    end

    defp apply_batch_update(repo, schema_module, record, record_attrs, update_attrs, scope) do
      pk_fields = SchemaIntrospection.analyze(schema_module).primary_key
      changeset = build_changeset(schema_module, record, update_attrs, pk_fields)

      # Snapshot every field the changeset actually changes, not just the
      # caller's attrs: a custom `changeset/2` can modify fields that are
      # absent from the request (e.g. re-derive `tenant_id`), and the scope
      # restore below must undo all of them or the row can stay outside the
      # actor's scope while the batch commits and reports it as failed.
      original = Map.take(record, changed_fields(schema_module, changeset))

      case repo.update(changeset, mode: :savepoint) do
        {:ok, updated} ->
          verify_batch_update(repo, schema_module, updated, original, record_attrs, scope)

        {:error, changeset} ->
          {:error, record_attrs, changeset}
      end
    end

    # Schema fields the built changeset will write. Association keys are
    # filtered out — they cannot be restored with `Ecto.Changeset.change/2`.
    defp changed_fields(schema_module, changeset) do
      fields = schema_module.__schema__(:fields)

      changeset.changes
      |> Map.keys()
      |> Enum.filter(&(&1 in fields))
    end

    defp verify_batch_update(repo, schema_module, updated, original, record_attrs, scope) do
      if visible_under_scope?(repo, schema_module, updated, scope) do
        {:ok, updated}
      else
        restore_batch_update(repo, updated, original, record_attrs)
      end
    rescue
      e -> abort_batch_on_failed_safety_net(repo, e, __STACKTRACE__)
    end

    # The update moved the row out of the actor's scope: restore the original
    # values so the batch transaction can still commit, and report the row as
    # failed. Base the restore on `updated` — `change/2` drops no-op changes,
    # so building it from the pre-update struct would emit no UPDATE at all.
    defp restore_batch_update(repo, updated, original, record_attrs) do
      case repo.update(Ecto.Changeset.change(updated, original), mode: :savepoint) do
        {:ok, _record} -> {:error, record_attrs, :scope_violation}
        {:error, reason} -> repo.rollback(reason)
      end
    end

    defp build_changeset(schema_module, record, update_attrs, pk_fields) do
      writable =
        schema_module
        |> writable_fields()
        |> Enum.reject(fn f -> f in pk_fields end)

      changeset_for(schema_module, record, update_attrs, writable)
    end

    defp run_batch(repo, _schema_module, items, _opts, operation) do
      results =
        repo.transaction(fn ->
          Enum.map(items, fn item ->
            try do
              case operation.(item) do
                {:ok, record} ->
                  %{status: :ok, record: record}

                {:error, input, errors} ->
                  %{status: :error, input: input, errors: format_batch_errors(errors)}
              end
            rescue
              e ->
                log_internal_error(:batch, e, __STACKTRACE__)
                %{status: :error, input: item, errors: :internal_error}
            end
          end)
        end)

      case results do
        {:ok, results} ->
          succeeded = Enum.filter(results, &(&1.status == :ok))
          failed = Enum.filter(results, &(&1.status != :ok))
          {:ok, %{succeeded: succeeded, failed: failed, total: length(results)}}

        {:error, reason} ->
          {:error, reason}
      end
    end

    # Changesets are not JSON-encodable; convert per-record validation errors
    # to a plain map so batch results can be returned to the client.
    defp format_batch_errors(%Ecto.Changeset{} = changeset) do
      Ectomancer.Tool.map_changeset_errors(changeset)
    end

    defp format_batch_errors({:field_not_allowed, field}) do
      %{base: ["#{field} is not available"]}
    end

    defp format_batch_errors(reason), do: reason

    defp extract_pk_values(params, pk_fields, schema_module) when is_list(pk_fields) do
      field_types = SchemaIntrospection.analyze(schema_module).types

      values =
        Enum.map(pk_fields, fn pk_field ->
          value =
            case Map.get(params, Atom.to_string(pk_field)) do
              nil -> Map.get(params, pk_field)
              v -> v
            end

          case value do
            nil ->
              {:error, {:missing_primary_key, pk_field}}

            raw_value ->
              field_type = Map.get(field_types, pk_field)
              cast_value = cast_primary_key_value(raw_value, field_type)
              {:ok, {pk_field, cast_value}}
          end
        end)

      case Enum.filter(values, fn {status, _} -> status == :error end) do
        [] ->
          pk_values = Enum.map(values, fn {:ok, {field, value}} -> {field, value} end)
          {:ok, pk_values}

        _errors ->
          {:error, :missing_primary_key}
      end
    end

    @doc false
    def validate_repo(repo_module) when repo_module == __MODULE__, do: nil
    @doc false
    def validate_repo(repo_module), do: repo_module

    defp find_repo_in_app({app_name, _, _}) do
      app_module =
        app_name
        |> Atom.to_string()
        |> Macro.camelize()
        |> String.to_atom()

      repo_module = Module.concat(app_module, Repo)

      if Code.ensure_loaded?(repo_module) and function_exported?(repo_module, :all, 1) do
        repo_module
      end
    end

    defp with_repo(opts, fun) do
      configured = repo_for_opts(opts)
      if configured, do: fun.(configured), else: {:error, :repo_not_configured}
    end

    defp get_repo(opts) do
      configured = repo_for_opts(opts)
      if configured, do: {:ok, configured}, else: {:error, :repo_not_configured}
    end

    defp log_internal_error(operation, exception, stacktrace) do
      Logger.error(
        "Ectomancer.Repo #{operation} failed: " <>
          Exception.format(:error, exception, stacktrace)
      )
    end

    # Classifies rescued exceptions without struct patterns: the Repo
    # module is also compiled by apps that depend on Ecto but not on
    # db_connection, where %DBConnection.ConnectionError{} would not
    # resolve and would emit a compile warning.
    defp handle_repo_rescue(_operation, %{__struct__: DBConnection.ConnectionError}, _stacktrace) do
      {:error, {:db, "connection_lost"}}
    end

    defp handle_repo_rescue(_operation, %{__struct__: Ecto.NoResultsError}, _stacktrace) do
      {:error, :not_found}
    end

    defp handle_repo_rescue(_operation, %{__struct__: Ecto.StaleEntryError}, _stacktrace) do
      {:error, :stale_entry}
    end

    defp handle_repo_rescue(operation, exception, stacktrace) do
      log_internal_error(operation, exception, stacktrace)
      {:error, :internal_error}
    end

    defp repo_for_opts(opts) do
      case opts[:repo] do
        nil -> repo()
        mod -> validate_repo(mod)
      end
    end

    # Extract primary key values for get operation (returns just values)
    defp extract_pk_for_get(schema_module, params) do
      introspection = SchemaIntrospection.analyze(schema_module)
      pk_fields = introspection.primary_key
      field_types = introspection.types

      case extract_primary_key(params, pk_fields, field_types) do
        {:ok, pk_values} -> {:ok, pk_values}
        {:error, reason} -> {:error, reason}
      end
    end

    # Extract primary key for update/destroy operations (returns fields and values)
    defp extract_pk_for_mutation(schema_module, params) do
      introspection = SchemaIntrospection.analyze(schema_module)
      pk_fields = introspection.primary_key
      field_types = introspection.types

      case extract_primary_key(params, pk_fields, field_types) do
        {:ok, pk_values} -> {:ok, pk_fields, pk_values}
        {:error, reason} -> {:error, reason}
      end
    end

    defp fetch_single_record(repo, schema_module, pk_values, opts) do
      query =
        schema_module
        |> build_pk_query(pk_values)
        |> Filtering.apply_scope(Keyword.get(opts, :scope))

      case repo.one(query) do
        nil -> {:error, :not_found}
        record -> {:ok, record}
      end
    end

    defp perform_update(repo, schema_module, record, attrs, pk_fields, scope) do
      changeset =
        build_changeset(schema_module, record, Map.drop(attrs, pk_fields), pk_fields)

      update_and_verify_scope(repo, changeset, schema_module, scope)
    end

    defp perform_destroy(repo, schema_module, record) do
      sd_field = SchemaIntrospection.soft_delete_field(schema_module)

      if sd_field do
        schema_module |> soft_delete_changeset(record, sd_field) |> repo.update()
      else
        repo.delete(record)
      end
    end

    # Ecto refuses a value whose struct or precision does not match the field.
    defp soft_delete_changeset(schema_module, record, sd_field) do
      now =
        case schema_module.__schema__(:type, sd_field) do
          :utc_datetime -> DateTime.utc_now(:second)
          :utc_datetime_usec -> DateTime.utc_now()
          :naive_datetime -> NaiveDateTime.utc_now(:second)
          :naive_datetime_usec -> NaiveDateTime.utc_now()
        end

      Ecto.Changeset.change(record, %{sd_field => now})
    end

    defp perform_restore(repo, record, sd_field) do
      changeset = Ecto.Changeset.change(record, %{sd_field => nil})
      repo.update(changeset)
    end

    @doc false
    defdelegate extract_meta_params(params), to: Filtering
    @doc false
    defdelegate parse_filter_key(key), to: Filtering
    @doc false
    defdelegate sanitize_like(value), to: Filtering
    @doc false
    defdelegate parse_order_dir(dir), to: Filtering
    @doc false
    defdelegate parse_int(val), to: Filtering

    defp normalize_params(params, schema_module) do
      types = SchemaIntrospection.analyze(schema_module).types

      params
      |> Enum.map(fn
        {k, v} when is_atom(k) ->
          {k, cast_param_value(v, Map.get(types, k))}

        {k, v} when is_binary(k) ->
          case Enum.find(Map.keys(types), &(Atom.to_string(&1) == k)) do
            # Unknown string keys are dropped — never atomized from caller input
            # (see #142) and rejected by changeset casting anyway.
            nil -> nil
            field -> {field, cast_param_value(v, Map.get(types, field))}
          end
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.into(%{})
    end

    # Attributes that the tool may write. Direct callers of this module do not pass
    # `:access`, so every field of the schema is available to them.
    defp permitted_attrs(params, schema_module, opts, permitted) do
      attrs = normalize_params(params || %{}, schema_module)

      case Keyword.get(opts, :access) do
        nil -> {:ok, attrs}
        access -> FieldAccess.permit(access, attrs, Map.fetch!(access, permitted))
      end
    end

    @doc false
    def cast_param_value(value, :binary_id) when is_binary(value) do
      case Ecto.UUID.cast(value) do
        {:ok, uuid} -> uuid
        :error -> value
      end
    end

    @doc false
    def cast_param_value(value, Ecto.UUID) when is_binary(value) do
      case Ecto.UUID.cast(value) do
        {:ok, uuid} -> uuid
        :error -> value
      end
    end

    @doc false
    def cast_param_value(value, _), do: value

    defp writable_fields(schema_module) do
      introspection = SchemaIntrospection.analyze(schema_module)

      introspection.fields
      |> Enum.reject(fn field ->
        field in introspection.primary_key or field in [:inserted_at, :updated_at]
      end)
    end

    defp insertable_fields(schema_module) do
      writable_fields(schema_module) ++ SchemaIntrospection.chosen_primary_key(schema_module)
    end

    defp changeset_for(schema_module, struct, attrs, writable_fields) do
      if function_exported?(schema_module, :changeset, 2) do
        schema_module.changeset(struct, attrs)
      else
        {embeds, fields} =
          Enum.split_with(writable_fields, &(&1 in schema_module.__schema__(:embeds)))

        struct
        |> Ecto.Changeset.cast(attrs, fields)
        |> cast_embeds(embeds)
      end
    end

    # `Ectomancer.FieldAccess.permit/3` has removed the hidden fields inside them.
    defp cast_embeds(changeset, embeds) do
      Enum.reduce(embeds, changeset, fn embed, changeset ->
        changeset
        |> refuse_replacement(embed)
        |> Ecto.Changeset.cast_embed(embed,
          with: fn %{__struct__: module} = struct, attrs ->
            changeset_for(module, struct, attrs, insertable_fields(module))
          end
        )
      end)
    end

    # With `on_replace: :raise`, the default, replacing an embed is a mistake in the
    # application. Here it is the client who asks for it, so it gets an error to read.
    defp refuse_replacement(changeset, embed) do
      case changeset.types do
        %{^embed => {:embed, %{on_replace: :raise} = relation}} = types ->
          types = %{types | embed => {:embed, %{relation | on_replace: :mark_as_invalid}}}
          %{changeset | types: types}

        _types ->
          changeset
      end
    end

    # Inserts a record, then re-selects it through the actor's scope and rolls
    # the transaction back if it is no longer visible. Without this, a scoped
    # actor can write rows under another tenant by supplying a foreign tenant
    # key on create/upsert (see #174).
    defp insert_and_verify_scope(repo, changeset, _schema_module, nil) do
      repo.insert(changeset)
    end

    defp insert_and_verify_scope(repo, changeset, schema_module, scope) do
      repo.transaction(fn ->
        case repo.insert(changeset) do
          {:ok, record} -> verify_written_row(repo, schema_module, record, scope)
          {:error, changeset} -> {:error, changeset}
        end
      end)
      |> unwrap_transaction_result()
    end

    # Updates a record, then re-selects it through the actor's scope and rolls
    # the transaction back if the update moved it out of scope (e.g. a scoped
    # actor re-assigning the row's tenant key — see #174).
    defp update_and_verify_scope(repo, changeset, _schema_module, nil) do
      repo.update(changeset)
    end

    defp update_and_verify_scope(repo, changeset, schema_module, scope) do
      repo.transaction(fn ->
        case repo.update(changeset) do
          {:ok, record} -> verify_written_row(repo, schema_module, record, scope)
          {:error, changeset} -> {:error, changeset}
        end
      end)
      |> unwrap_transaction_result()
    end

    defp verify_written_row(repo, schema_module, record, scope) do
      if visible_under_scope?(repo, schema_module, record, scope) do
        {:ok, record}
      else
        repo.rollback(:scope_violation)
      end
    end

    defp unwrap_transaction_result({:ok, result}), do: result
    defp unwrap_transaction_result({:error, reason}), do: {:error, reason}

    # Re-selects a written record by primary key through the scope. Returns
    # true when the row is still visible to the scoped actor.
    defp visible_under_scope?(_repo, _schema_module, _record, nil), do: true

    defp visible_under_scope?(repo, schema_module, record, scope) do
      pk_fields = SchemaIntrospection.analyze(schema_module).primary_key

      if pk_fields == [] do
        # No primary key: the written row cannot be re-selected, so the write
        # cannot be verified against the scope. Fail closed instead of letting
        # an unverifiable scoped write through.
        Logger.warning(
          "Ectomancer.Repo: scoped write on pk-less schema #{inspect(schema_module)} " <>
            "cannot be verified against the scope; rejecting it (fail-closed)"
        )

        false
      else
        recheck_written_row(repo, schema_module, record, scope, pk_fields)
      end
    end

    defp recheck_written_row(repo, schema_module, record, scope, pk_fields) do
      pk_values = Map.take(record, pk_fields)

      if Enum.all?(pk_fields, &Map.has_key?(pk_values, &1)) do
        query =
          schema_module
          |> build_pk_query(pk_values)
          |> Filtering.apply_scope(scope)

        not is_nil(repo.one(query))
      else
        true
      end
    end

    defp create_with_associations(repo, schema_module, struct, attrs, associations, scope) do
      assoc_config_fields = Enum.map(associations, & &1.field)
      {assoc_attrs, record_attrs} = Map.split(attrs, assoc_config_fields)
      writable = insertable_fields(schema_module)

      repo.transaction(fn ->
        run_create_with_associations(
          repo,
          schema_module,
          struct,
          record_attrs,
          writable,
          assoc_attrs,
          associations,
          scope
        )
      end)
      |> normalize_transaction_result()
    end

    defp run_create_with_associations(
           repo,
           schema_module,
           struct,
           record_attrs,
           writable,
           assoc_attrs,
           associations,
           scope
         ) do
      changeset = changeset_for(schema_module, struct, record_attrs, writable)

      case repo.insert(changeset) do
        {:ok, record} ->
          insert_assocs_and_verify(repo, schema_module, record, assoc_attrs, associations, scope)

        {:error, changeset} ->
          repo.rollback(changeset)
      end
    end

    defp insert_assocs_and_verify(repo, schema_module, record, assoc_attrs, associations, scope) do
      record = insert_associations(repo, record, assoc_attrs, associations)

      if visible_under_scope?(repo, schema_module, record, scope) do
        record
      else
        repo.rollback(:scope_violation)
      end
    end

    defp insert_associations(repo, record, assoc_attrs, associations) do
      with {:ok, _} <- create_nested_assocs(repo, record, assoc_attrs, associations) do
        record
      end
    end

    defp normalize_transaction_result({:ok, record}), do: {:ok, record}
    defp normalize_transaction_result({:error, changeset}), do: {:error, changeset}

    defp create_nested_assocs(_repo, record, _assoc_attrs, []), do: {:ok, record}

    defp create_nested_assocs(repo, record, assoc_attrs, [assoc | rest]) do
      field = assoc.field
      schema_module = assoc.related

      case Map.get(assoc_attrs, field) do
        nil ->
          create_nested_assocs(repo, record, assoc_attrs, rest)

        items when is_list(items) and assoc.cardinality == :many ->
          insert_many_children(repo, schema_module, record, items, assoc)
          create_nested_assocs(repo, record, assoc_attrs, rest)

        single when assoc.cardinality == :one ->
          insert_one_child(repo, schema_module, record, single, assoc)
          create_nested_assocs(repo, record, assoc_attrs, rest)
      end
    end

    defp insert_many_children(repo, schema_module, record, items, assoc) do
      child_fk = child_fk(schema_module, record, assoc)
      fk_field = if child_fk, do: elem(child_fk, 0)
      writable = child_writable_fields(schema_module, fk_field)

      Enum.each(items, fn child_attrs ->
        cast_child = normalize_params(child_attrs, schema_module)
        cast_child = link_child(cast_child, record, child_fk)
        child = struct(schema_module, cast_child)
        child_changeset = changeset_for(schema_module, child, cast_child, writable)

        case repo.insert(child_changeset) do
          {:ok, _child} -> :ok
          {:error, child_cs} -> repo.rollback(child_cs)
        end
      end)
    end

    defp insert_one_child(repo, schema_module, record, single, assoc) do
      child_fk = child_fk(schema_module, record, assoc)
      fk_field = if child_fk, do: elem(child_fk, 0)
      writable = child_writable_fields(schema_module, fk_field)
      cast_child = normalize_params(single, schema_module)
      cast_child = link_child(cast_child, record, child_fk)
      child = struct(schema_module, cast_child)
      child_changeset = changeset_for(schema_module, child, cast_child, writable)

      case repo.insert(child_changeset) do
        {:ok, _child} -> :ok
        {:error, child_cs} -> repo.rollback(child_cs)
      end
    end

    defp child_fk(schema_module, record, _assoc) do
      schema_module.__schema__(:associations)
      |> Enum.find_value(fn name ->
        a = schema_module.__schema__(:association, name)
        if a.related == record.__struct__, do: a
      end)
      |> case do
        nil -> nil
        # {child FK field, parent referenced PK field}
        child_assoc -> {child_assoc.owner_key, child_assoc.related_key}
      end
    end

    defp child_writable_fields(schema_module, fk) do
      (writable_fields(schema_module) ++ [fk])
      |> Enum.uniq()
      |> Enum.reject(&is_nil/1)
    end

    defp link_child(attrs, record, {fk, pk}) do
      if value = Map.get(record, pk) do
        Map.put(attrs, fk, value)
      else
        attrs
      end
    end

    defp link_child(attrs, _record, nil), do: attrs

    @doc """
    Validates dynamic include requests against allowed preloadable associations.

    Returns the opts keyword list with merged preloads. `allowed` may be a list
    of association atoms or strings; `include` entries not in the allowlist are
    dropped.
    """
    @spec validate_includes(list() | nil, list(atom() | String.t()), keyword()) :: keyword()
    def validate_includes(nil, _allowed, opts), do: opts
    def validate_includes([], _allowed, opts), do: opts

    def validate_includes(include, allowed, opts) when is_list(include) and is_list(allowed) do
      allowed_strs = Enum.map(allowed, &to_string/1)

      validated =
        include
        |> Enum.map(&to_string/1)
        |> Enum.filter(&(&1 in allowed_strs))
        |> Enum.map(&String.to_atom/1)

      existing = Keyword.get(opts, :preload, [])
      Keyword.put(opts, :preload, existing ++ validated)
    end

    defp maybe_preload(_repo, record, _opts) when is_nil(record), do: nil

    defp maybe_preload(repo, record, opts) when not is_list(record) do
      case Keyword.get(opts, :preload) do
        nil -> record
        preloads -> repo.preload(record, preloads)
      end
    end

    defp maybe_preload(repo, records, opts) when is_list(records) do
      case Keyword.get(opts, :preload) do
        nil -> records
        preloads -> repo.preload(records, preloads)
      end
    end

    defp extract_primary_key(_params, [], _field_types), do: {:error, :no_primary_key}

    defp extract_primary_key(params, pk_fields, field_types) when is_list(pk_fields) do
      values =
        Enum.map(pk_fields, fn pk_field ->
          # Try both string and atom keys
          value =
            case Map.get(params, Atom.to_string(pk_field)) do
              nil -> Map.get(params, pk_field)
              v -> v
            end

          case value do
            nil ->
              {:error, {:missing_primary_key, pk_field}}

            raw_value ->
              field_type = Map.get(field_types, pk_field)
              cast_value = cast_primary_key_value(raw_value, field_type)
              {:ok, {pk_field, cast_value}}
          end
        end)

      case Enum.filter(values, fn {status, _} -> status == :error end) do
        [] ->
          pk_values = Enum.map(values, fn {:ok, {field, value}} -> {field, value} end)
          {:ok, pk_values}

        _errors ->
          {:error, :missing_primary_key}
      end
    end

    @doc false
    def cast_primary_key_value(value, :binary_id) when is_binary(value) do
      case Ecto.UUID.cast(value) do
        {:ok, casted} -> casted
        :error -> value
      end
    end

    @doc false
    def cast_primary_key_value(value, :id) when is_binary(value) do
      # Integer ID passed as string (from JSON)
      case Integer.parse(value) do
        {int, ""} -> int
        _ -> value
      end
    end

    @doc false
    def cast_primary_key_value(value, Ecto.UUID) when is_binary(value) do
      case Ecto.UUID.cast(value) do
        {:ok, casted} -> casted
        :error -> value
      end
    end

    @doc false
    def cast_primary_key_value(value, _type), do: value

    defp build_pk_query(schema_module, pk_values) do
      import Ecto.Query

      base_query = from(r in schema_module)

      Enum.reduce(pk_values, base_query, fn {field, value}, query ->
        where(query, [r], field(r, ^field) == ^value)
      end)
    end
  end
else
  defmodule Ectomancer.Repo do
    @moduledoc false
  end
end
