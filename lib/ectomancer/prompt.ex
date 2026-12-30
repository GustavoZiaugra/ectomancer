# credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
defmodule Ectomancer.Prompt do
  @moduledoc """
  Prompt DSL for defining MCP prompt templates.

  Prompts are reusable templates that generate messages based on provided
  arguments. They enable structured, parameterized interactions with LLM clients.

  ## Examples

      defmodule MyApp.MCP do
        use Ectomancer, name: "my-app", version: "1.0.0"

        prompt :analyze_churn do
          description "Analyze user churn over a time period"
          argument :days, :integer, required: true, description: "Days to look back"
          argument :threshold, :float, default: 0.05, description: "Churn threshold"

          messages fn args ->
            [
              %{
                role: "user",
                content: %{
                  type: "text",
                  text: "Using the list_users tool, analyze churn over the last \#{args["days"]} days with threshold \#{args["threshold"]}..."
                }
              }
            ]
          end
        end

        prompt :summarize_reports do
          description "Summarize recent reports"
          argument :report_type, :string, required: true,
                    description: "Type of report",
                    enum: ["sales", "inventory", "employee"]

          messages fn args ->
            report_type = Map.get(args, "report_type", "sales")

            [
              %{
                role: "system",
                content: %{
                  type: "text",
                  text: "You are a report analyst. Summarize the \#{report_type} reports."
                }
              },
              %{
                role: "user",
                content: %{
                  type: "text",
                  text: "Provide a concise summary of the latest \#{report_type} reports."
                }
              }
            ]
          end
        end
      end

  ## DSL Functions

  - `description/1` — Human-readable description of the prompt
  - `argument/3` — Define an argument with name, type, and options
    - `:required` — Whether the argument is required (default: `false`)
    - `:description` — Description of the argument
    - `:default` — Default value if not provided
    - `:enum` — List of allowed values. Any other value is refused. For lists and arrays,
      it applies to each element
  - `messages/1` — Callback `fn args -> [...] end` that returns a list of message maps
    Each message is `%{role: "user"|"assistant"|"system", content: %{type: "text", text: "..."}}`

  ## Arguments

  Arguments support the following types: `:string`, `:integer`, `:float`, `:boolean`,
  `:list`, `:map`, and arrays (`{:array, inner_type}`).

  Arguments are validated before the `messages` callback is called. A missing required
  argument or a value of the wrong type returns a protocol error.

  MCP clients send every prompt argument as a string, so strings are cast to the type of
  the argument: `"30"` for `:integer`, `"0.1"` for `:float`, `"true"` for `:boolean`, and
  JSON such as `"[1, 2]"` for lists, maps and arrays. The callback receives a map with
  string keys. Optional arguments without a default that the client did not send are not
  in the map.

  ## Response Format

  The `messages` callback should return a list of message maps. Each message must have:
  - `:role` — One of `"user"`, `"assistant"`, or `"system"`
  - `:content` — A map with `:type` (`"text"`) and `:text` (the message content)

  The generated module wraps these messages in an `Anubis.Server.Response` struct
  with `type: :prompt` for proper MCP protocol encoding.
  """

  alias Ectomancer.ParamType

  @doc """
  Defines a new prompt within an Ectomancer module.

  ## Example

      prompt :analyze_churn do
        description "Analyze user churn over a time period"
        argument :days, :integer, required: true, description: "Days to look back"

        messages fn args ->
          [
            %{
              role: "user",
              content: %{
                type: "text",
                text: "Analyze churn over the last \#{args["days"]} days"
              }
            }
          ]
        end
      end
  """
  defmacro prompt(name, do: block) do
    prompt_name_str = to_string(name)

    {description, arguments, messages_ast} = parse_prompt_block(block, __CALLER__)

    quote do
      prompt_module_name =
        Module.concat(__MODULE__, "Prompt.#{Macro.camelize(unquote(prompt_name_str))}")

      # Evaluated here, where the attributes of the server module are available
      prompt_arguments = unquote(arguments)

      Ectomancer.Prompt.define_prompt_module(
        prompt_module_name,
        unquote(prompt_name_str),
        unquote(Macro.escape(description)),
        prompt_arguments,
        unquote(messages_ast)
      )

      require Anubis.Server
      Anubis.Server.component(prompt_module_name, name: unquote(prompt_name_str))
    end
  end

  @doc false
  # credo:disable-for-next-line
  defmacro define_prompt_module(
             module_name,
             prompt_name,
             description,
             arguments,
             messages_ast
           ) do
    quote do
      defmodule unquote(module_name) do
        @moduledoc unquote(description)
        @prompt_name unquote(prompt_name)
        @argument_definitions unquote(arguments)
        @arguments Enum.map(@argument_definitions, &Map.delete(&1, "_type"))
        @raw_schema Ectomancer.Prompt.build_prompt_schema(@argument_definitions)
        @messages_fn unquote(messages_ast)

        require Logger

        def name, do: @prompt_name
        def description, do: @moduledoc
        def __mcp_component_type__, do: :prompt
        def __scopes__, do: []
        def __mcp_raw_schema__, do: @raw_schema

        # Anubis >= 2.1 builds the input validator from `mcp_schema/1` when
        # exported. Without it prompt arguments are dropped before the
        # messages callback runs.
        def mcp_schema(params) do
          params = Ectomancer.Prompt.cast_arguments(@argument_definitions, params)
          Peri.validate(__mcp_raw_schema__(), params)
        end

        def arguments do
          @arguments
        end

        def get_messages(args, frame) do
          validated_args = apply_defaults(@arguments, args || %{})

          try do
            messages = unquote(messages_ast).(validated_args)

            response =
              %Anubis.Server.Response{
                type: :prompt,
                messages: Enum.map(messages, &message_to_protocol/1)
              }

            {:reply, response, frame}
          rescue
            e ->
              Logger.error(
                "Ectomancer prompt #{@prompt_name} crashed: " <>
                  Exception.format(:error, e, __STACKTRACE__)
              )

              error = %Anubis.MCP.Error{
                code: -32_603,
                message: "Prompt execution failed",
                data: %{}
              }

              {:error, error, frame}
          end
        end

        defp message_to_protocol(%{role: role, content: %{type: type, text: text}})
             when role in ~w(user assistant system)a and type in ~w(text)a do
          %{"role" => to_string(role), "content" => %{"type" => to_string(type), "text" => text}}
        end

        defp message_to_protocol(msg) when is_map(msg) do
          msg
          |> Map.new(fn {k, v} -> {to_string(k), v} end)
          |> maybe_wraps_content()
        end

        defp maybe_wraps_content(%{"content" => %{"text" => _} = content} = msg) do
          msg
        end

        defp maybe_wraps_content(%{"content" => content} = msg) when is_binary(content) do
          Map.put(msg, "content", %{"type" => "text", "text" => content})
        end

        defp maybe_wraps_content(msg), do: msg

        defp apply_defaults(arguments, args) do
          Enum.reduce(arguments, args, fn arg, acc ->
            name = arg["name"]
            default = arg["default"]

            if is_nil(Map.get(acc, name)) and not is_nil(default) do
              Map.put(acc, name, default)
            else
              acc
            end
          end)
        end
      end
    end
  end

  defp parse_prompt_block(block, env) do
    items =
      Ectomancer.Authorization.block_items(block, [:description, :argument, :messages], env)

    Enum.reduce(
      items,
      {"", [], quote(do: fn _args -> [] end)},
      fn item, {desc, arguments, messages} ->
        case item do
          {:description, _, [text]} ->
            {text, arguments, messages}

          {:argument, _, [name, type | rest]} ->
            opts = extract_opts(rest)
            arg = build_argument_def(name, type, opts)
            {desc, [arg | arguments], messages}

          {:messages, _, [messages_block]} ->
            {desc, arguments, messages_block}

          other ->
            Ectomancer.Authorization.reject_authorize!(
              other,
              "Prompts do not support authorization: #{Macro.to_string(other)}. " <>
                "Every client that can connect can read them"
            )

            {desc, arguments, messages}
        end
      end
    )
  end

  # Returns code: options such as `enum: ~w(a b)` or `default: -1` are expressions
  defp build_argument_def(name, type, opts) do
    options =
      for key <- [:default, :enum], not is_nil(opts[key]), do: {to_string(key), opts[key]}

    definition = [
      {"name", to_string(name)},
      {"description", opts[:description] || ""},
      {"required", opts[:required] || false},
      {"_type", type}
    ]

    {:%{}, [], definition ++ options}
  end

  @doc false
  def build_prompt_schema(arguments) do
    Map.new(arguments, fn arg ->
      peri_type = prompt_type_to_peri(arg["_type"], arg["enum"])
      {arg["name"], if(arg["required"], do: {:required, peri_type}, else: peri_type)}
    end)
  end

  @doc false
  def cast_arguments(arguments, params) when is_map(params) do
    Enum.reduce(arguments, params, fn %{"name" => name, "_type" => type}, params ->
      case params do
        %{^name => value} -> %{params | name => ParamType.cast(type, value)}
        _ -> params
      end
    end)
  end

  def cast_arguments(_arguments, params), do: params

  defp prompt_type_to_peri(:list, enum), do: {:list, prompt_type_to_peri(:string, enum)}
  defp prompt_type_to_peri({:array, type}, enum), do: {:list, prompt_type_to_peri(type, enum)}

  defp prompt_type_to_peri(type, nil) when type in [:string, :integer, :boolean, :map], do: type
  defp prompt_type_to_peri(:float, nil), do: {:custom, {ParamType, :number}}
  defp prompt_type_to_peri(_type, nil), do: :string

  defp prompt_type_to_peri(:string, enum), do: {:enum, Enum.map(enum, &to_string/1)}
  defp prompt_type_to_peri(type, enum), do: {:enum, Enum.map(enum, &ParamType.cast(type, &1))}

  @doc false
  def flatten_block_items(items) do
    Enum.flat_map(items, fn
      {:__block__, _, inner} -> flatten_block_items(inner)
      other -> [other]
    end)
  end

  defp extract_opts([]), do: []
  defp extract_opts([opts | _]), do: opts
end
