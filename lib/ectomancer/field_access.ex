defmodule Ectomancer.FieldAccess do
  @moduledoc false

  # The field rules of one `expose`, for one actor: what results and errors may
  # show, what may be written, and what may be filtered on. `Ectomancer.Expose`
  # builds the static part at compile time, and `for_actor/3` adds the
  # `field_authorize:` callback at call time.
  #
  # Rows of the exposed schema show `fields` and the loaded `associations`.
  # `only:` and `except:` name fields of that schema, so other records need rules
  # of their own:
  #
  #   * embeds are part of the row: everything except the names in `except:`. That
  #     includes embedded schemas that a custom type loads
  #   * associated records with `except:`: everything except those names
  #   * associated records with `only:`: just the names in `only:`
  #
  # `field_authorize:` is asked about every field of every record.
  #
  # Ecto is optional, so its structs are matched by name.

  defstruct schema: nil,
            fields: :all,
            only: nil,
            except: [],
            associations: [],
            exposed: [],
            filterable: [],
            writable: [],
            creatable: [],
            authorize: nil

  @type t :: %__MODULE__{
          schema: module() | nil,
          fields: :all | [atom()],
          only: nil | [atom()],
          except: [atom()],
          associations: [atom()],
          exposed: [atom()],
          filterable: [atom()],
          writable: [atom()],
          creatable: [atom()],
          authorize: nil | (atom() -> as_boolean(term()))
        }

  @doc """
  Adds the `field_authorize:` callback for an actor.

  Anything but a two-argument function raises, because the rule it was meant to
  express is unknown.
  """
  @spec for_actor(t(), any(), any()) :: t()
  def for_actor(%__MODULE__{} = access, actor, auth_fn) when is_function(auth_fn, 2) do
    %{access | authorize: fn field -> auth_fn.(actor, field) end}
  end

  def for_actor(%__MODULE__{}, _actor, auth_fn) do
    raise ArgumentError,
          "field authorization must be a function that takes an actor and a field, " <>
            "got: #{inspect(auth_fn)}"
  end

  @doc "Whether the actor may see and use a field that is exposed."
  @spec allowed?(t(), atom()) :: boolean()
  def allowed?(%__MODULE__{authorize: nil}, _field), do: true
  def allowed?(%__MODULE__{authorize: authorize}, field), do: !!authorize.(field)

  ## Results

  @doc """
  Removes hidden fields from the data a tool returns: a record, a list, a
  paginated list, an upsert's `{record, action}`, or a batch result with its
  echoed input and errors.
  """
  @spec redact(t(), any()) :: any()
  def redact(%__MODULE__{only: nil, except: [], authorize: nil}, data), do: data
  def redact(access, data) when is_list(data), do: Enum.map(data, &redact(access, &1))

  def redact(access, {record, action}) when is_atom(action), do: {redact(access, record), action}

  def redact(access, %{__struct__: module} = record) do
    redact_record(access, module, record, :association)
  end

  def redact(access, %{data: data, pagination: _} = page) do
    %{page | data: redact(access, data)}
  end

  def redact(access, %{succeeded: succeeded, failed: failed} = batch) do
    %{
      batch
      | succeeded: Enum.map(succeeded, &redact_success(access, &1)),
        failed: Enum.map(failed, &redact_failure(access, &1))
    }
  end

  # A `scope:` with its own `select` can return rows as plain maps.
  def redact(%{schema: schema} = access, row) when is_map(row) and not is_nil(schema) do
    for {key, value} <- row, row_key_shown?(access, key), into: %{} do
      {key, redact_value(access, value, :association)}
    end
  end

  def redact(access, data), do: redact_value(access, data, :association)

  @doc "Removes hidden fields from the error a tool returns."
  @spec redact_error(t(), any()) :: any()
  def redact_error(%__MODULE__{only: nil, except: [], authorize: nil}, reason), do: reason

  def redact_error(access, %{__struct__: Ecto.Changeset, data: %{__struct__: module}} = changeset) do
    errors = Ectomancer.Tool.map_changeset_errors(changeset)
    {:validation_errors, redact_errors(access, module, errors, :association)}
  end

  def redact_error(_access, reason), do: reason

  defp redact_success(access, success) do
    Map.replace_lazy(success, :record, &redact(access, &1))
  end

  defp redact_failure(access, failure) do
    failure
    |> Map.replace_lazy(:input, &redact_input(access, access.schema, &1, :association))
    |> Map.replace_lazy(:errors, &redact_errors(access, access.schema, &1, :association))
  end

  # Keys that are not fields are names that the `select` chose.
  defp row_key_shown?(access, key) do
    case find_field(access.schema, key) do
      nil -> true
      field -> named?(access, access.schema, field, :association) and allowed?(access, field)
    end
  end

  defp redact_record(access, module, record, kind) do
    for {field, value} <- Map.from_struct(record),
        field != :__meta__,
        shown?(access, module, field, value, kind),
        into: %{} do
      {field, redact_value(access, value, value_kind(module, field))}
    end
  end

  # `kind` tells whether a nested record is part of the row (`:embed`) or a row
  # of its own (`:association`).
  defp redact_value(access, %{__struct__: module} = value, kind) do
    cond do
      not schema?(module) -> value
      embedded?(module) -> redact_record(access, module, value, :embed)
      true -> redact_record(access, module, value, kind)
    end
  end

  defp redact_value(access, value, kind) when is_list(value) do
    Enum.map(value, &redact_value(access, &1, kind))
  end

  defp redact_value(access, value, kind) when is_map(value) do
    Map.new(value, fn {key, nested} -> {key, redact_value(access, nested, kind)} end)
  end

  defp redact_value(_access, value, _kind), do: value

  # A table schema can be used as an embed too.
  defp value_kind(module, field) do
    if schema?(module) and field in module.__schema__(:embeds), do: :embed, else: :association
  end

  defp shown?(access, module, field, value, kind) do
    named?(access, module, field, kind) and
      (loaded?(value) or shows_unloaded?(access, module)) and
      allowed?(access, field)
  end

  # Without `only:`/`except:`, an association that is not loaded is shown as null.
  defp shows_unloaded?(access, module), do: access.fields == :all or module != access.schema

  defp loaded?(%{__struct__: Ecto.Association.NotLoaded}), do: false
  defp loaded?(_value), do: true

  # The static rules: `only:` and `except:`.
  defp named?(%{schema: schema, fields: :all}, schema, _field, _kind), do: true

  defp named?(%{schema: schema} = access, schema, field, _kind) do
    field in access.fields or asked_for?(access, schema, field)
  end

  defp named?(access, module, field, kind) do
    field not in access.except and
      (is_nil(access.only) or kind == :embed or field in access.only or
         asked_for?(access, module, field))
  end

  # `associations` also has the names of nested preloads, and another schema can have
  # an ordinary field with such a name.
  defp asked_for?(access, module, field) do
    field in access.associations and association?(module, field)
  end

  ## Errors and echoed input

  defp redact_errors(access, module, errors, kind) when is_map(errors) do
    {shown, hidden} =
      Enum.split_with(errors, fn {field, _} -> error_shown?(access, module, field, kind) end)

    shown =
      Map.new(shown, fn {field, messages} ->
        {field, redact_messages(access, module, field, messages)}
      end)

    # The client still has to learn that the record was refused.
    if hidden == [],
      do: shown,
      else: Map.update(shown, :base, ["is invalid"], &(&1 ++ ["is invalid"]))
  end

  defp redact_errors(_access, _module, reason, _kind), do: reason

  # Errors can also have keys that are not fields, such as `:base`. Without `only:`,
  # just the names in `except:` are hidden: virtual fields and associations are not
  # part of the result, but "org does not exist" is useful to the client.
  defp error_shown?(access, module, field, kind) do
    cond do
      field in access.except -> false
      not field?(module, field) -> true
      is_nil(access.only) -> allowed?(access, field)
      true -> named?(access, module, field, kind) and allowed?(access, field)
    end
  end

  # Errors of nested changesets are maps, in a list for a "many" relation.
  defp redact_messages(access, module, field, messages) do
    case relation(module, field) do
      nil -> messages
      {related, _, kind} -> map_records(messages, &redact_errors(access, related, &1, kind))
    end
  end

  # The primary key stays, so that the client can tell which record failed.
  defp redact_input(access, module, input, kind) when is_map(input) and not is_struct(input) do
    for {key, value} <- input,
        field = find_field(module, key),
        primary_key?(module, field) or
          (named?(access, module, field, kind) and allowed?(access, field)),
        into: %{} do
      {key, redact_nested_input(access, module, field, value)}
    end
  end

  defp redact_input(_access, _module, input, _kind), do: input

  defp redact_nested_input(access, module, field, value) do
    case relation(module, field) do
      nil ->
        value

      {related, :many, kind} when is_map(value) ->
        for {index, nested} <- value, is_map(nested), into: %{} do
          {index, redact_input(access, related, nested, kind)}
        end

      {related, _, kind} ->
        map_records(value, &redact_input(access, related, &1, kind))
    end
  end

  ## Writes

  @doc """
  Keeps the attributes that may be written, of `permitted` fields.

  Fields hidden with `only:`/`except:` and unknown fields are dropped, also inside
  embeds and nested associations. They are not part of the tool, so the actor is
  not told about them. A field that `field_authorize:` denies is an error.
  """
  @spec permit(t(), map(), [atom()]) :: {:ok, map()} | {:error, {:field_not_allowed, atom()}}
  def permit(access, attrs, permitted) do
    {:ok, permit_fields!(access, access.schema, Map.take(attrs, permitted), :association)}
  catch
    {:field_not_allowed, _field} = reason -> {:error, reason}
  end

  defp permit_fields!(access, module, attrs, kind) do
    for {key, value} <- attrs,
        field = find_field(module, key),
        named?(access, module, field, kind),
        into: %{} do
      unless allowed?(access, field), do: throw({:field_not_allowed, field})
      {key, permit_nested!(access, module, field, value)}
    end
  end

  defp permit_nested!(access, module, field, value) do
    case relation(module, field) do
      nil ->
        value

      # Ecto takes the values of a map as the records, whatever its keys are.
      {related, :many, kind} when is_map(value) ->
        Map.new(value, fn {index, nested} ->
          {index, map_records(nested, &permit_fields!(access, related, &1, kind))}
        end)

      {related, _, kind} ->
        map_records(value, &permit_fields!(access, related, &1, kind))
    end
  end

  ## Schemas

  defp map_records(values, fun) when is_list(values), do: Enum.map(values, &map_records(&1, fun))
  defp map_records(value, fun) when is_map(value) and not is_struct(value), do: fun.(value)
  defp map_records(value, _fun), do: value

  # `FieldAuth.filter_fields/3` does not know the schema of a batch. Then every name
  # that exists as an atom counts as a field, and every map as a nested record.
  #
  # Never creates atoms from client input.
  defp find_field(nil, name) when is_atom(name), do: name

  defp find_field(nil, name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  defp find_field(module, name) do
    name = to_string(name)
    module |> struct_fields() |> Enum.find(&(Atom.to_string(&1) == name))
  end

  defp field?(nil, field), do: field != :base
  defp field?(module, field), do: field in struct_fields(module)

  defp primary_key?(nil, _field), do: false
  defp primary_key?(module, field), do: field in module.__schema__(:primary_key)

  defp struct_fields(module) do
    module.__struct__() |> Map.from_struct() |> Map.keys() |> List.delete(:__meta__)
  end

  # The schema, cardinality and kind of the records in a field.
  defp relation(nil, _field), do: {nil, :one, :association}

  defp relation(module, field) do
    cond do
      embed = module.__schema__(:embed, field) ->
        {embed.related, embed.cardinality, :embed}

      association = module.__schema__(:association, field) ->
        related = Map.get(association, :related)
        related && {related, association.cardinality, :association}

      true ->
        nil
    end
  end

  defp association?(module, field) do
    schema?(module) and field in module.__schema__(:associations)
  end

  defp embedded?(module), do: is_nil(module.__schema__(:source))

  defp schema?(module), do: function_exported?(module, :__schema__, 1)
end
