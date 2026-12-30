defmodule Ectomancer.Installer.Patches do
  @moduledoc false

  # Changes to the source of a project, as text in and text out. `mix ectomancer.setup`,
  # the Igniter installer and `mix ectomancer.teardown` share them.
  #
  # Every function returns `:error` for code it does not understand, so that the caller
  # can ask the user to make the change. It never returns text that does not parse.

  alias Ectomancer.Installer.Source

  @type result :: {:ok, String.t()} | :not_modified | :error

  @config_comment "# Ectomancer MCP Server Configuration"
  @route_comment "# Ectomancer MCP"

  # What comes before the routes in the body of a router
  @not_routes [:use, :import, :alias, :require, :@, :pipeline, :plug, :def, :defp] ++
                [:defmacro, :defmacrop, :defguard, :defguardp, :defmodule, :defdelegate]

  # -- Code for the user to add when a file could not be changed

  @spec requirement() :: String.t()
  def requirement do
    case Application.spec(:ectomancer, :vsn) do
      nil -> "~> 3.0"
      version -> version |> to_string() |> String.split(".") |> requirement()
    end
  end

  defp requirement([major, minor | _]), do: "~> #{major}.#{minor}"

  @spec dependency_code() :: String.t()
  def dependency_code, do: ~s({:ectomancer, "#{requirement()}"})

  @spec config_code(String.t()) :: String.t()
  def config_code(repo), do: "config :ectomancer,\n  repo: #{repo}"

  @spec route_code(String.t()) :: String.t()
  def route_code(server), do: ~s(forward "/mcp", Ectomancer.Plug, server: #{server})

  @spec child_code(String.t()) :: String.t()
  def child_code(server), do: "{#{server}, transport: {:streamable_http, start: true}}"

  # -- mix.exs

  @spec add_dependency(String.t()) :: result()
  def add_dependency(content) do
    with {:ok, ast} <- Source.parse(content),
         [] <- Source.find_all(ast, &dependency?/1),
         {meta, elements} <- deps_list(ast) do
      insert_first(content, meta, elements, dependency_code()) |> checked()
    else
      [_ | _] -> :not_modified
      _ -> :error
    end
  end

  defp dependency?(node) do
    match?([{:__block__, _, [:ectomancer]}, _ | _], Source.tuple_elements(node))
  end

  # The list that `deps/0` returns, or the one written directly in `project/0`
  defp deps_list(ast) do
    function =
      Source.find_all(ast, &match?({def, _, [{:deps, _, _} | _]} when def in [:def, :defp], &1))

    inline =
      Source.find_all(ast, &match?({{:__block__, _, [:deps]}, {:__block__, _, [[_ | _]]}}, &1))

    case {function, inline} do
      {[function | _], _} ->
        function |> Source.do_block() |> List.wrap() |> List.last() |> first_list()

      {[], [{_deps, list} | _]} ->
        first_list(list)

      _ ->
        nil
    end
  end

  defp first_list({:__block__, meta, [elements]}) when is_list(elements), do: {meta, elements}
  defp first_list({:++, _, [left, _right]}), do: first_list(left)
  defp first_list(_other), do: nil

  # -- config.exs

  @spec add_config(String.t(), String.t()) :: result()
  def add_config(content, repo) do
    with {:ok, ast} <- Source.parse(content),
         [] <- ast |> config_calls() |> Enum.flat_map(&configured_repo/1) do
      lines = [@config_comment | String.split(config_code(repo), "\n")]

      case last_import(ast) do
        nil -> append(content, lines)
        {_, meta, _} -> Source.insert_lines(content, meta[:line], lines ++ [""])
      end
      |> checked()
    else
      # Older installers wrote this name into every project
      ["MyApp.Repo"] when repo != "MyApp.Repo" -> :error
      [_ | _] -> :not_modified
      :error -> :error
    end
  end

  # Phoenix keeps the import of dev.exs and the like at the end, to override what is above
  defp last_import(ast) do
    ast
    |> Source.expressions()
    |> Enum.filter(&match?({:import_config, _, [_ | _]}, &1))
    |> List.last()
  end

  defp append(content, lines) do
    String.trim_trailing(content) <> "\n\n" <> Enum.join(lines, "\n") <> "\n"
  end

  defp config_calls(ast) do
    Source.find_all(ast, &match?({:config, _, [{:__block__, _, [:ectomancer]}, _ | _]}, &1))
  end

  defp configured_repo({:config, _, [_app, {:__block__, _, [:repo]}, repo]}),
    do: [Source.alias_name(repo)]

  defp configured_repo({:config, _, [_app, options]}) do
    for {{:__block__, _, [:repo]}, repo} <- keyword(options), do: Source.alias_name(repo)
  end

  defp configured_repo(_call), do: []

  defp keyword({:__block__, _, [options]}) when is_list(options), do: options
  defp keyword(options) when is_list(options), do: options
  defp keyword(_other), do: []

  @spec remove_config(String.t()) :: result()
  def remove_config(content), do: remove_all(content, &config_calls/1, @config_comment)

  # -- router.ex

  @spec add_route(String.t(), String.t()) :: result()
  def add_route(content, server) do
    with {:ok, ast} <- Source.parse(content),
         [] <- routes(ast),
         [] <- Source.find_all(ast, &match?({:__block__, _, ["/mcp"]}, &1)),
         {_, meta, _} = router <- router_module(ast) do
      lines = [@route_comment, route_code(server)]

      case router |> Source.do_block() |> Enum.find(&route?/1) do
        nil ->
          indent = String.duplicate(" ", meta[:column] + 1)
          Source.insert_lines(content, meta[:end][:line], ["" | indent(lines, indent)])

        route ->
          {line, column} = Source.start_position(route)
          indent = String.duplicate(" ", column - 1)
          Source.insert_lines(content, line, indent(lines, indent) ++ [""])
      end
      |> checked()
    else
      [{:forward, _, _} | _] = routes ->
        if Enum.all?(routes, &server?/1), do: :not_modified, else: :error

      _ ->
        :error
    end
  end

  defp routes(ast), do: Source.find_all(ast, &forward?/1)

  defp forward?({:forward, _, [_path, plug | _]}),
    do: Source.alias_name(plug) == "Ectomancer.Plug"

  defp forward?(_node), do: false

  # `Ectomancer.Plug` raises on every request without the option
  defp server?({:forward, _, [_path, _plug, options | _]}) do
    options |> keyword() |> Enum.any?(&match?({{:__block__, _, [:server]}, _}, &1))
  end

  defp server?(_forward), do: false

  defp router_module(ast) do
    modules =
      Source.find_all(ast, &(match?({:defmodule, _, _}, &1) and Source.do_block(&1) != nil))

    Enum.find(modules, &uses_router?/1) || List.first(modules)
  end

  defp uses_router?(module) do
    Enum.any?(Source.do_block(module), fn
      {:use, _, [_web, {:__block__, _, [:router]}]} -> true
      {:use, _, [used | _]} -> Source.alias_name(used) == "Phoenix.Router"
      _ -> false
    end)
  end

  # Before any other route, because the first one that matches wins
  defp route?({name, _, args}) when is_atom(name) and is_list(args), do: name not in @not_routes
  defp route?(_expression), do: false

  defp indent(lines, indent), do: Enum.map(lines, &(indent <> &1))

  @spec remove_route(String.t()) :: result()
  def remove_route(content) do
    remove_all(content, &(route_scopes(&1) ++ routes(&1)), @route_comment)
  end

  # A scope that would be left without routes
  defp route_scopes(ast) do
    Source.find_all(ast, fn
      {:scope, _, [_ | _]} = scope -> only_ectomancer?(Source.do_block(scope) || [])
      _ -> false
    end)
  end

  defp only_ectomancer?(expressions) do
    Enum.any?(expressions, &forward?/1) and
      Enum.all?(expressions, &(forward?(&1) or match?({:pipe_through, _, _}, &1)))
  end

  # -- application.ex

  @spec add_child(String.t(), String.t()) :: result()
  def add_child(content, server) do
    with {:ok, ast} <- Source.parse(content),
         [] <- children(ast, server),
         {meta, elements} <- children_list(ast) do
      case Enum.find(elements, &endpoint?/1) do
        nil -> insert_last(content, meta, elements, child_code(server))
        endpoint -> insert_before(content, endpoint, child_code(server))
      end
      |> checked()
    else
      [_ | _] -> :not_modified
      _ -> :error
    end
  end

  defp children_list(ast) do
    case Source.find_all(ast, &match?({:=, _, [{:children, _, _}, _]}, &1)) do
      [{:=, _, [_children, value]} | _] -> first_list(value)
      [] -> nil
    end
  end

  # Requests must not arrive before the server is up
  defp endpoint?(child) do
    name =
      Source.alias_name(child) ||
        Source.alias_name(List.first(Source.tuple_elements(child) || []))

    is_binary(name) and String.ends_with?(name, "Endpoint")
  end

  defp children(ast, server) do
    for {_meta, elements} <- Source.lists(ast),
        {element, index} <- Enum.with_index(elements),
        child_of?(element, server),
        do: {elements, index}
  end

  defp child_of?({{:., _, [module, :child_spec]}, _, [child | _]}, server),
    do: Source.alias_name(module) == "Ectomancer" and Source.alias_name(child) == server

  defp child_of?(element, server) do
    case Source.tuple_elements(element) do
      [module, options] ->
        Source.alias_name(module) == server or
          (Source.alias_name(module) == "Anubis.Server.Supervisor" and child_of?(options, server))

      _ ->
        Source.alias_name(element) == server
    end
  end

  @spec remove_child(String.t(), String.t()) :: result()
  def remove_child(content, server), do: remove_elements(content, &children(&1, server))

  @spec remove_dependency(String.t()) :: result()
  def remove_dependency(content) do
    remove_elements(content, fn ast ->
      for {_meta, elements} <- Source.lists(ast),
          {element, index} <- Enum.with_index(elements),
          dependency?(element),
          do: {elements, index}
    end)
  end

  # -- What still uses Ectomancer after a teardown

  @doc """
  The lines of `content` that mention `Ectomancer`, or the module `server`.
  """
  @spec references(String.t(), String.t()) :: [pos_integer()]
  def references(content, server) do
    case Source.parse(content) do
      {:ok, ast} ->
        ast
        |> Source.find_all(&reference?(&1, server))
        |> Enum.map(fn node -> node |> Source.start_position() |> elem(0) end)
        |> Enum.uniq()

      :error ->
        if String.contains?(content, ["Ectomancer", server]), do: [1], else: []
    end
  end

  defp reference?({{:., _, [base, :{}]}, _, children}, server) do
    base = Source.alias_name(base)
    Enum.any?(children, &used?("#{base}.#{Source.alias_name(&1)}", server))
  end

  defp reference?(node, server) do
    name = Source.alias_name(node)
    is_binary(name) and used?(name, server)
  end

  defp used?(name, server) do
    Enum.any?(["Ectomancer", server], &(name == &1 or String.starts_with?(name, &1 <> ".")))
  end

  # -- Helpers

  defp insert_first(content, meta, elements, code) do
    case List.first(elements) do
      nil ->
        Source.insert_at(content, after_bracket(meta), code)

      first ->
        {line, column} = Source.start_position(first)

        if line > meta[:line] do
          Source.insert_lines(content, meta[:line] + 1, [
            String.duplicate(" ", column - 1) <> code <> ","
          ])
        else
          Source.insert_at(content, after_bracket(meta), code <> ", ")
        end
    end
  end

  defp after_bracket(meta), do: {meta[:line], meta[:column] + 1}

  defp insert_last(content, meta, elements, code) do
    last = List.last(elements)
    position = last && Source.end_position(last)

    if position do
      {line, column} = Source.start_position(last)

      separator =
        if line > meta[:line], do: ",\n" <> String.duplicate(" ", column - 1), else: ", "

      Source.insert_at(content, position, separator <> code)
    else
      insert_first(content, meta, elements, code)
    end
  end

  defp insert_before(content, element, code) do
    {line, column} = position = Source.start_position(element)
    before = content |> String.split("\n") |> Enum.at(line - 1) |> String.slice(0, column - 1)

    if String.trim(before) == "",
      do: Source.insert_lines(content, line, [before <> code <> ","]),
      else: Source.insert_at(content, position, code <> ", ")
  end

  defp remove_all(content, find, comment) do
    remove_each(content, find, fn content, [node | _] ->
      Source.remove_lines(content, node, comment)
    end)
  end

  defp remove_elements(content, find) do
    remove_each(content, find, fn content, [{elements, index} | _] ->
      Source.remove_element(content, elements, index)
    end)
  end

  # Positions change with each removal, so parse again after every one
  defp remove_each(content, find, remove, removed? \\ false) do
    with {:ok, ast} <- Source.parse(content),
         [_ | _] = found <- find.(ast),
         {:ok, updated} <- remove.(content, found) do
      remove_each(updated, find, remove, true)
    else
      [] when removed? -> {:ok, content}
      [] -> :not_modified
      :error -> :error
    end
  end

  defp checked(content) do
    case Source.parse(content) do
      {:ok, _ast} -> {:ok, content}
      :error -> :error
    end
  end
end
