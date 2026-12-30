if Code.ensure_loaded?(Ecto) do
  defmodule Ectomancer.Repo.Filtering do
    @moduledoc false

    import Ecto.Query

    alias Ectomancer.FieldAccess
    alias Ectomancer.SchemaIntrospection

    @default_limit 100

    @meta_keys ~w(order_by order_dir limit offset include_deleted)

    # Suffix -> operator. Ordered longest-first so compound suffixes match
    # before their prefixes would be misread (e.g. `_gte` before `_gt`).
    @filter_ops [
      {"_gte", :gte},
      {"_lte", :lte},
      {"_contains", :contains},
      {"_icontains", :icontains},
      {"_gt", :gt},
      {"_lt", :lt},
      {"_in", :in},
      {"_not", :not}
    ]

    @doc false
    def extract_meta_params(params) do
      {meta, filters} =
        Enum.split_with(params, fn {key, _} -> to_string(key) in @meta_keys end)

      {Map.new(meta, fn {k, v} -> {to_string(k), v} end), Map.new(filters)}
    end

    # A filter that cannot be applied is an error: ignoring it would return rows
    # that the caller asked to leave out.
    @doc false
    def build_filter_query(schema_module, params, access) do
      Enum.reduce_while(params, {:ok, from(r in schema_module)}, fn {key, value}, {:ok, query} ->
        with {:ok, field, operator} <- resolve_filter(to_string(key), access),
             :ok <- validate_embed_filter(schema_module, field, value),
             :ok <- validate_filter_value(operator, value) do
          {:cont, {:ok, apply_filter(query, field, operator, value)}}
        else
          {:error, reason} -> {:halt, {:error, reason}}
          :error -> {:halt, {:error, {:invalid_filter, to_string(key)}}}
        end
      end)
    end

    # A field can have a name that ends like an operator, such as `logged_in`, so
    # exact names go first.
    defp resolve_filter(key, access) do
      {field, operator} =
        case find_field(access.exposed, key) do
          nil ->
            {name, operator} = parse_filter_key(key)
            {operator != :eq && find_field(access.filterable, name), operator}

          field ->
            {field, :eq}
        end

      cond do
        !field -> :error
        FieldAccess.allowed?(access, field) -> {:ok, field, operator}
        true -> {:error, {:field_not_allowed, field}}
      end
    end

    # Ecto cannot compare an embed with a value
    defp validate_embed_filter(_schema_module, _field, nil), do: :ok

    defp validate_embed_filter(schema_module, field, _value) do
      if field in schema_module.__schema__(:embeds), do: :error, else: :ok
    end

    defp validate_filter_value(operator, _value) when operator in [:eq, :not], do: :ok
    defp validate_filter_value(:in, value) when is_list(value), do: :ok

    defp validate_filter_value(operator, value) when operator in [:contains, :icontains] do
      if is_binary(value) or is_number(value), do: :ok, else: :error
    end

    defp validate_filter_value(operator, value)
         when operator in [:gt, :gte, :lt, :lte] and not is_nil(value),
         do: :ok

    defp validate_filter_value(_operator, _value), do: :error

    @doc false
    def parse_filter_key(key) do
      case Enum.find(@filter_ops, fn {suffix, _op} -> String.ends_with?(key, suffix) end) do
        nil -> {key, :eq}
        {suffix, op} -> {String.replace_suffix(key, suffix, ""), op}
      end
    end

    # Resolves a caller-supplied field name against the schema's fields without
    # minting new atoms (see #142 — remote atom-table exhaustion).
    defp find_field(fields, name) do
      Enum.find(fields, &(Atom.to_string(&1) == name))
    end

    defp apply_filter(query, field, :eq, nil) do
      where(query, [r], is_nil(field(r, ^field)))
    end

    defp apply_filter(query, field, :eq, value) do
      where(query, [r], field(r, ^field) == ^value)
    end

    defp apply_filter(query, field, :gt, value) do
      where(query, [r], field(r, ^field) > ^value)
    end

    defp apply_filter(query, field, :gte, value) do
      where(query, [r], field(r, ^field) >= ^value)
    end

    defp apply_filter(query, field, :lt, value) do
      where(query, [r], field(r, ^field) < ^value)
    end

    defp apply_filter(query, field, :lte, value) do
      where(query, [r], field(r, ^field) <= ^value)
    end

    defp apply_filter(query, field, :not, nil) do
      where(query, [r], not is_nil(field(r, ^field)))
    end

    defp apply_filter(query, field, :not, value) do
      where(query, [r], field(r, ^field) != ^value)
    end

    defp apply_filter(query, field, :contains, value) do
      pattern = "%#{sanitize_like(value)}%"
      where(query, [r], fragment("? LIKE ? ESCAPE '!'", field(r, ^field), ^pattern))
    end

    # Some databases only change the case of ASCII letters, so the pattern is
    # compared both as they lowercase it and as Elixir does.
    defp apply_filter(query, field, :icontains, value) do
      pattern = "%#{sanitize_like(value)}%"
      lowercase = String.downcase(pattern)

      where(
        query,
        [r],
        fragment("LOWER(?) LIKE LOWER(?) ESCAPE '!'", field(r, ^field), ^pattern) or
          fragment("LOWER(?) LIKE ? ESCAPE '!'", field(r, ^field), ^lowercase)
      )
    end

    defp apply_filter(query, field, :in, value) do
      where(query, [r], field(r, ^field) in ^value)
    end

    # The queries name the escape character, because SQLite has no default. It is not
    # a backslash, which MySQL also treats as special in the string after `ESCAPE`.
    @doc false
    def sanitize_like(value) do
      value |> to_string() |> String.replace(["!", "%", "_"], &("!" <> &1))
    end

    @doc false
    def apply_ordering(query, meta, fields) do
      case meta do
        %{"order_by" => order_field} ->
          case find_field(fields, to_string(order_field)) do
            nil ->
              query

            field ->
              dir = parse_order_dir(Map.get(meta, "order_dir", "asc"))
              order_by(query, [r], [{^dir, field(r, ^field)}])
          end

        _ ->
          query
      end
    end

    @doc false
    def parse_order_dir(dir) when is_binary(dir) do
      case String.downcase(dir) do
        "desc" -> :desc
        _ -> :asc
      end
    end

    @doc false
    def parse_order_dir(_), do: :asc

    @doc false
    def apply_pagination(query, {limit, offset}) do
      query
      |> limit(^limit)
      |> offset(^offset)
    end

    @doc false
    def pagination(meta, opts) do
      limit = parse_int(Map.get(meta, "limit")) || Keyword.get(opts, :limit)
      offset = parse_int(Map.get(meta, "offset")) || Keyword.get(opts, :offset)

      {clamp_limit(limit), if(is_integer(offset), do: max(offset, 0), else: 0)}
    end

    # A negative limit means "no limit" to SQLite.
    @doc false
    def clamp_limit(limit) when is_integer(limit), do: limit |> max(0) |> min(max_limit())
    def clamp_limit(_limit), do: min(@default_limit, max_limit())

    @doc false
    def max_limit do
      valid_limit(Application.get_env(:ectomancer, :max_limit))
    end

    # `nil` and atoms like `:infinity` are greater than any number, so comparing with
    # them would not limit anything.
    @doc false
    def valid_limit(limit) when is_integer(limit) and limit >= 0, do: limit
    def valid_limit(_limit), do: @default_limit

    @doc false
    def parse_int(nil), do: nil
    @doc false
    def parse_int(val) when is_integer(val), do: val
    @doc false
    def parse_int(val) when is_binary(val) do
      case Integer.parse(val) do
        {int, ""} -> int
        _ -> nil
      end
    end

    @doc false
    def parse_int(_), do: nil

    @doc false
    def apply_soft_delete_filter(query, schema_module, meta_params) do
      sd_field = SchemaIntrospection.soft_delete_field(schema_module)

      if sd_field && !Map.get(meta_params, "include_deleted", false) do
        where(query, [r], is_nil(field(r, ^sd_field)))
      else
        query
      end
    end

    @doc false
    def apply_scope(query, nil), do: query
    def apply_scope(query, scope_fn) when is_function(scope_fn, 1), do: scope_fn.(query)
  end
else
  defmodule Ectomancer.Repo.Filtering do
    @moduledoc false
  end
end
