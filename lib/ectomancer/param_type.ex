defmodule Ectomancer.ParamType do
  @moduledoc false

  # Conversions for the declared types of tool parameters and prompt arguments.
  # `number/1` and `decimal/1` are Peri callbacks (`{:custom, {module, function}}`). They
  # return the value also when it does not change: Peri would drop it from a list.

  @max_float 1.797_693_134_862_315_7e308

  # An exponent of more digits would make Decimal build an enormous number
  @decimal ~r/\A[+-]?\d+(\.\d+)?([eE][+-]?\d{1,3})?\z/

  @doc """
  A `:float`. Whole numbers are valid too, because many JSON encoders send `1.0` as `1`.
  """
  def number(value) when is_float(value), do: {:ok, value}

  def number(value) when is_integer(value) and abs(value) <= @max_float,
    do: {:ok, value / 1}

  def number(value), do: number_error(value)

  @doc """
  A `:decimal`, as a string, so that no digits are lost.
  """
  def decimal(value) when is_number(value), do: {:ok, to_string(value)}

  def decimal(value) when is_binary(value) do
    if Regex.match?(@decimal, value), do: {:ok, value}, else: number_error(value)
  end

  def decimal(value), do: number_error(value)

  defp number_error(value) do
    {:error, "expected a number, received %{actual}", [actual: inspect(value)]}
  end

  @doc """
  Casts a prompt argument to its type. MCP clients send every prompt argument as a
  string. A value that cannot be cast is returned as it is, for the validation to refuse.
  """
  def cast({:array, type}, value) when is_list(value), do: Enum.map(value, &cast(type, &1))
  def cast(:float, value) when is_integer(value) and abs(value) <= @max_float, do: value / 1

  def cast({:array, _} = type, value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, list} when is_list(list) -> cast(type, list)
      _ -> value
    end
  end

  def cast(type, value) when type in [:list, :map] and is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_list(decoded) or is_map(decoded) -> decoded
      _ -> value
    end
  end

  def cast(:integer, value) when is_binary(value), do: value |> Integer.parse() |> parsed(value)
  def cast(:float, value) when is_binary(value), do: value |> Float.parse() |> parsed(value)
  def cast(:boolean, "true"), do: true
  def cast(:boolean, "false"), do: false
  def cast(_type, value), do: value

  defp parsed({number, ""}, _value), do: number
  defp parsed(_other, value), do: value
end
