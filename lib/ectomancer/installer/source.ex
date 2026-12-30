defmodule Ectomancer.Installer.Source do
  @moduledoc false

  # Edits Elixir source text at positions taken from its AST. Comments and formatting
  # of everything else stay as they are, which printing an AST would not guarantee.

  @type position :: {line :: pos_integer(), column :: pos_integer()}

  @doc """
  Parses `content` with the positions of all tokens. Literals are wrapped in blocks.
  """
  @spec parse(String.t()) :: {:ok, Macro.t()} | :error
  def parse(content) do
    options = [
      columns: true,
      token_metadata: true,
      emit_warnings: false,
      literal_encoder: &{:ok, {:__block__, &2, [&1]}}
    ]

    case Code.string_to_quoted(content, options) do
      {:ok, ast} -> {:ok, ast}
      {:error, _reason} -> :error
    end
  end

  @doc """
  Whether both texts are the same code, apart from comments and formatting.
  """
  @spec same_code?(String.t(), String.t()) :: boolean()
  def same_code?(left, right) do
    with {:ok, left} <- Code.string_to_quoted(left, emit_warnings: false),
         {:ok, right} <- Code.string_to_quoted(right, emit_warnings: false) do
      without_metadata(left) == without_metadata(right)
    else
      _ -> false
    end
  end

  defp without_metadata(ast), do: Macro.prewalk(ast, &Macro.update_meta(&1, fn _ -> [] end))

  @doc "Returns all nodes for which `fun` is true, in the order of the source."
  @spec find_all(Macro.t(), (Macro.t() -> boolean())) :: [Macro.t()]
  def find_all(ast, fun) do
    {_ast, found} =
      Macro.prewalk(ast, [], fn node, acc ->
        {node, if(fun.(node), do: [node | acc], else: acc)}
      end)

    Enum.reverse(found)
  end

  @doc "The expressions in the `do` block of a call, or `nil` when it has none."
  @spec do_block(Macro.t()) :: [Macro.t()] | nil
  def do_block({_name, meta, args}) when is_list(args) do
    with true <- Keyword.has_key?(meta, :do),
         [_ | _] = blocks <- List.last(args),
         {_do, body} <- List.keyfind(blocks, :do, 0) || Enum.find(blocks, &do_key?/1) do
      expressions(body)
    else
      _ -> nil
    end
  end

  def do_block(_node), do: nil

  defp do_key?({{:__block__, _, [:do]}, _body}), do: true
  defp do_key?(_other), do: false

  @doc "The expressions of a block, or a list with the only one."
  @spec expressions(Macro.t()) :: [Macro.t()]
  def expressions({:__block__, _meta, expressions} = block) do
    if Enum.all?(expressions, &match?({_, _, _}, &1)), do: expressions, else: [block]
  end

  def expressions(expression), do: [expression]

  @doc "The name of an alias such as `MyApp.Repo`, as text."
  @spec alias_name(Macro.t()) :: String.t() | nil
  def alias_name({:__aliases__, _meta, parts}) do
    if Enum.all?(parts, &is_atom/1), do: Enum.map_join(parts, ".", &Atom.to_string/1)
  end

  def alias_name(_node), do: nil

  @doc "The elements of a literal tuple, or `nil`."
  @spec tuple_elements(Macro.t()) :: [Macro.t()] | nil
  def tuple_elements({:__block__, _meta, [{left, right}]}), do: [left, right]
  def tuple_elements({:{}, _meta, elements}), do: elements
  def tuple_elements(_node), do: nil

  @doc "The literal lists in `ast`, as `{metadata, elements}`."
  @spec lists(Macro.t()) :: [{keyword(), [Macro.t()]}]
  def lists(ast) do
    ast
    |> find_all(&match?({:__block__, _, [list]} when is_list(list), &1))
    |> Enum.map(fn {:__block__, meta, [elements]} -> {meta, elements} end)
  end

  @spec start_position(Macro.t()) :: position() | nil
  def start_position({{:., _, [left | _]}, _meta, _args}), do: start_position(left)

  def start_position({_name, meta, _args}) when is_list(meta) do
    if meta[:line] && meta[:column], do: {meta[:line], meta[:column]}
  end

  def start_position(_node), do: nil

  # The position after the last character, for nodes where the parser tells it
  @spec end_position(Macro.t()) :: position() | nil
  def end_position({:__aliases__, meta, parts}) do
    with [line: line, column: column] <- meta[:last],
         last when is_atom(last) <- List.last(parts) do
      {line, column + String.length(Atom.to_string(last))}
    else
      _ -> nil
    end
  end

  def end_position({_name, meta, _args}) when is_list(meta) do
    with nil <- meta[:end], [line: line, column: column] <- meta[:closing] do
      {line, column + 1}
    else
      _ -> nil
    end
  end

  def end_position(_node), do: nil

  @doc "The number of the last line with a token of `node`."
  @spec last_line(Macro.t()) :: pos_integer()
  def last_line(node) do
    {_node, last} =
      Macro.prewalk(node, 1, fn
        {_, meta, _} = node, last when is_list(meta) -> {node, max(last, last_line_of(meta))}
        node, last -> {node, last}
      end)

    last
  end

  defp last_line_of(meta) do
    for place <- [meta, meta[:closing], meta[:end]], is_list(place), reduce: 1 do
      last -> max(last, place[:line] || 1)
    end
  end

  @doc "Inserts `text` at `position`."
  @spec insert_at(String.t(), position(), String.t()) :: String.t()
  def insert_at(content, position, text) do
    {before, rest} = split_at(content, offset(content, position))
    before <> text <> rest
  end

  @doc """
  Inserts whole lines before `line`, or before the comments that belong to it.
  """
  @spec insert_lines(String.t(), pos_integer(), [String.t()]) :: String.t()
  def insert_lines(content, line, new_lines) do
    lines = String.split(content, "\n")
    index = line |> above_comments(lines) |> Kernel.-(1)
    ending = if String.contains?(content, "\r\n"), do: "\r", else: ""

    {above, below} = Enum.split(lines, index)
    Enum.join(above ++ Enum.map(new_lines, &(&1 <> ending)) ++ below, "\n")
  end

  defp above_comments(line, lines) when line > 1 do
    if lines |> Enum.at(line - 2) |> String.trim_leading() |> String.starts_with?("#"),
      do: above_comments(line - 1, lines),
      else: line
  end

  defp above_comments(line, _lines), do: line

  @doc """
  Removes the lines of `node`, and the line above it when it is the comment `comment`.

  Returns `:error` when other code precedes the node on its line.
  """
  @spec remove_lines(String.t(), Macro.t(), String.t()) :: {:ok, String.t()} | :error
  def remove_lines(content, node, comment) do
    {line, column} = start_position(node)
    lines = String.split(content, "\n")

    if lines |> Enum.at(line - 1) |> String.slice(0, column - 1) |> String.trim() == "" do
      first = if line > 1 and trimmed(lines, line - 1) == comment, do: line - 1, else: line
      above = Enum.take(lines, first - 1)
      below = Enum.drop(lines, last_line(node))
      {:ok, Enum.join(join_blank(above, below), "\n")}
    else
      :error
    end
  end

  defp trimmed(lines, line), do: lines |> Enum.at(line - 1) |> String.trim()

  # The gap that the removed lines leave
  defp join_blank(above, [_ | _] = below) do
    if blank?(List.last(above)) and (blank?(hd(below)) or String.trim(hd(below)) == "end"),
      do: Enum.drop(above, -1) ++ below,
      else: above ++ below
  end

  defp join_blank(above, below), do: above ++ below

  defp blank?(nil), do: false
  defp blank?(line), do: String.trim(line) == ""

  @doc """
  Removes the element at `index` of a literal list, with its comma.
  """
  @spec remove_element(String.t(), [Macro.t()], non_neg_integer()) :: {:ok, String.t()} | :error
  def remove_element(content, elements, index) do
    element = Enum.at(elements, index)

    with {_, _} = first <- start_position(element),
         {_, _} = last <- end_position(element) do
      {before, rest} = split_at(content, offset(content, first))
      {_element, rest} = split_at(rest, offset(content, last) - offset(content, first))

      case Regex.run(~r/\A\s*,/, rest) do
        [comma] -> {:ok, join_line(before, binary_part_from(rest, byte_size(comma)))}
        nil -> remove_last(content, elements, index, before, rest)
      end
    else
      _ -> :error
    end
  end

  # The last element has no comma after it, so the one before it has to go
  defp remove_last(_content, _elements, 0, before, rest), do: {:ok, join_line(before, rest)}

  defp remove_last(content, elements, index, before, rest) do
    case elements |> Enum.at(index - 1) |> end_position() do
      nil ->
        :error

      position ->
        {head, tail} = split_at(before, offset(content, position))
        {:ok, join_line(head <> String.replace(tail, ~r/\A\s*,([ \t]*\z)?/, ""), rest)}
    end
  end

  defp join_line(before, rest) do
    line_start = Regex.replace(~r/[ \t]*\z/, before, "")

    if (line_start == "" or String.ends_with?(line_start, "\n")) and rest =~ ~r/\A[ \t\r]*\n/ do
      line_start <> String.replace(rest, ~r/\A[ \t\r]*\n/, "")
    else
      before <>
        Regex.replace(~r/\A[ \t]+(?=\S)/, rest, if(before =~ ~r/[\s\[]\z/, do: "", else: " "))
    end
  end

  @doc "The byte offset of `position` in `content`."
  @spec offset(String.t(), position()) :: non_neg_integer()
  def offset(content, {line, column}) do
    {above, [current | _]} = content |> String.split("\n") |> Enum.split(line - 1)

    # The parser counts code points
    prefix = current |> String.codepoints() |> Enum.take(column - 1) |> IO.iodata_length()
    Enum.reduce(above, prefix, fn text, sum -> sum + byte_size(text) + 1 end)
  end

  defp split_at(content, bytes),
    do: {binary_part(content, 0, bytes), binary_part_from(content, bytes)}

  defp binary_part_from(content, bytes),
    do: binary_part(content, bytes, byte_size(content) - bytes)
end
