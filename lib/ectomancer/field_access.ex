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
  #   * embeds are part of the row: everything except the names in `except:`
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
      | succeeded: redact(access, succeeded),
        failed: Enum.map(failed, &redact_failure(access, &1))
    }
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

  defp redact_failure(access, failure) do
    failure
    |> Map.replace_lazy(:input, &redact_input(access, access.schema, &1, :association))
    |> Map.replace_lazy(:errors, &redact_errors(access, access.schema, &1, :association))
  end

  defp redact_record(access, module, record, kind) do
    for {field, value} <- Map.from_struct(record),
        field != :__meta__,
        shown?(access, module, field, value, kind),
        into: %{} do
      {field, redact_value(access, value, nested_kind(module, field, kind))}
    end
  end

  # `kind` tells whether a nested record is part of the row (`:embed`) or a row
  # of its own (`:association`).
  defp redact_value(access, %{__struct__: module} = value, kind) do
    if schema?(module), do: redact_record(access, module, value, kind), else: value
  end

  defp redact_value(access, value, kind) when is_list(value) do
    Enum.map(value, &redact_value(access, &1, kind))
  end

  defp redact_value(access, value, kind) when is_map(value) do
    Map.new(value, fn {key, nested} -> {key, redact_value(access, nested, kind)} end)
  end

  defp redact_value(_access, value, _kind), do: value

  # Everything inside an embed belongs to the row, except associations.
  defp nested_kind(module, field, :embed) do
    if field in module.__schema__(:associations), do: :association, else: :embed
  end

  defp nested_kind(module, field, :association) do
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
    field in access.fields or field in access.associations
  end

  defp named?(access, _module, field, kind) do
    field not in access.except and
      (is_nil(access.only) or kind == :embed or field in access.only or
         field in access.associations)
  end

  ## Errors and echoed input

  defp redact_errors(access, module, errors, kind) when is_map(errors) do
    {shown, hidden} =
      Enum.split_with(errors, fn {field, _} -> error_shown?(access, module, field, kind) end)

    shown =
      Map.new(shown, fn {field, messages} ->
        {field, redact_messages(access, module, field, messages, kind)}
      end)

    # The client still has to learn that the record was refused.
    if hidden == [],
      do: shown,
      else: Map.update(shown, :base, ["is invalid"], &(&1 ++ ["is invalid"]))
  end

  defp redact_errors(_access, _module, reason, _kind), do: reason

  # Errors can also have keys that are not fields, such as `:base`.
  defp error_shown?(access, module, field, kind) do
    if field?(module, field),
      do: named?(access, module, field, kind) and allowed?(access, field),
      else: field not in access.except
  end

  # Errors of nested changesets are maps, in a list for a "many" relation.
  defp redact_messages(access, module, field, messages, kind) do
    case related(module, field) do
      nil ->
        messages

      related ->
        kind = nested_kind(module, field, kind)

        map_nested(messages, &redact_errors(access, related, &1, kind))
    end
  end

  # The primary key stays, so that the client can tell which record failed.
  defp redact_input(access, module, input, kind) when is_map(input) and not is_struct(input) do
    for {key, value} <- input,
        field = find_field(module, key),
        field in module.__schema__(:primary_key) or
          (named?(access, module, field, kind) and allowed?(access, field)),
        into: %{} do
      {key, redact_nested_input(access, module, field, value, kind)}
    end
  end

  defp redact_input(_access, _module, input, _kind), do: input

  defp redact_nested_input(access, module, field, value, kind) do
    case related(module, field) do
      nil ->
        value

      related ->
        kind = nested_kind(module, field, kind)
        map_nested(value, &redact_input(access, related, &1, kind))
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
      {key, permit_nested!(access, module, field, value, kind)}
    end
  end

  defp permit_nested!(access, module, field, value, kind) do
    case related(module, field) do
      nil ->
        value

      related ->
        kind = nested_kind(module, field, kind)
        map_nested(value, &permit_fields!(access, related, &1, kind))
    end
  end

  ## Schemas

  defp map_nested(values, fun) when is_list(values), do: Enum.map(values, &map_nested(&1, fun))

  defp map_nested(value, fun) when is_map(value) and not is_struct(value) do
    if indexed?(value),
      do: Map.new(value, fn {index, nested} -> {index, map_nested(nested, fun)} end),
      else: fun.(value)
  end

  defp map_nested(value, _fun), do: value

  # Ecto also casts "many" relations from maps like `%{"0" => %{...}}`.
  defp indexed?(map) do
    map != %{} and Enum.all?(map, fn {key, value} -> index?(key) and is_map(value) end)
  end

  defp index?(key) when is_integer(key), do: true
  defp index?(key) when is_binary(key), do: match?({_, ""}, Integer.parse(key))
  defp index?(_key), do: false

  # Never creates atoms from client input.
  defp find_field(module, name) do
    name = to_string(name)
    module |> struct_fields() |> Enum.find(&(Atom.to_string(&1) == name))
  end

  defp field?(module, field), do: field in struct_fields(module)

  defp struct_fields(module) do
    module.__struct__() |> Map.from_struct() |> Map.keys() |> List.delete(:__meta__)
  end

  defp related(module, field) do
    cond do
      embed = module.__schema__(:embed, field) -> embed.related
      association = module.__schema__(:association, field) -> Map.get(association, :related)
      true -> nil
    end
  end

  defp schema?(module), do: function_exported?(module, :__schema__, 1)
end
