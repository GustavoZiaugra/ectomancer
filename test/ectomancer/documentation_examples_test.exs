defmodule Ectomancer.DocumentationExamplesTest do
  @moduledoc """
  Runs the examples of the README and the module docs as they are written there, so
  that they keep working. `MyApp` is renamed, because other tests define it too.
  """
  use ExUnit.Case, async: false

  import Plug.Conn, only: [put_req_header: 3]
  import Plug.Test, only: [conn: 2]

  alias Ectomancer.HTTPClient
  alias Ectomancer.Plug.WebSocket

  @moduletag capture_log: true

  defmodule ReadmeApp.Accounts do
    def search_users(query, limit: limit), do: "#{limit} users like #{query}"
  end

  defmodule ReadmeApp.Accounts.User do
    use Ecto.Schema

    schema "readme_users" do
      field(:email, :string)
    end
  end

  defmodule ReadmeApp.Blog.Post do
    use Ecto.Schema

    schema "readme_posts" do
      field(:title, :string)
    end
  end

  defmodule ReadmeApp.Policies.GlobalPolicy do
    @behaviour Ectomancer.Authorization.Policy

    @impl true
    def authorize(actor, _action, _opts), do: if(actor, do: :ok, else: {:error, :unauthorized})
  end

  defmodule ReadmeApp.Auth do
    def verify_token("valid"), do: {:ok, %{id: 1, role: :admin}}
    def verify_token(token) when is_binary(token), do: {:error, :invalid}
  end

  defmodule ReadmeApp.System do
    def sensitive_metrics, do: %{users: 1}
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :ectomancer

    socket("/mcp/ws", Ectomancer.Plug.WebSocket,
      websocket: [connect_info: [:x_headers, :uri, :peer_data], check_origin: false]
    )
  end

  setup do
    keys = [:actor_from, :ws_server]
    previous = for key <- keys, do: {key, Application.fetch_env(:ectomancer, key)}

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:ectomancer, key, value)
        {key, :error} -> Application.delete_env(:ectomancer, key)
      end)
    end)
  end

  describe "README" do
    test "the server of the manual setup answers every kind of request" do
      server = "README.md" |> File.read!() |> example("tool :search_users") |> compile()

      auth = "README.md" |> File.read!() |> example("defmodule MyApp.MCPAuth") |> compile()
      Application.put_env(:ectomancer, :actor_from, &auth.actor/1)
      start_supervised!({server, transport: {:streamable_http, start: true}})
      client = HTTPClient.connect(server, [{"authorization", "Bearer valid"}])

      assert tool_text(client, "search_users", %{"query" => "ann"}) == "10 users like ann"

      assert tool_text(client, "search_users", %{"query" => "ann", "limit" => 3}) ==
               "3 users like ann"

      assert %{"status" => "healthy"} =
               client |> resource_text("metrics://status") |> Jason.decode!()

      assert prompt_text(client, "analyze_churn", %{"days" => "30"}) =~
               "over the last 30 days with threshold 0.05"
    end

    test "actor_from is a capture that a release can store" do
      readme = File.read!("README.md")
      refute readme =~ ~r/actor_from: fn/

      for config <- examples(readme, "actor_from:"), config =~ "config :ectomancer" do
        assert [ectomancer: config] =
                 Config.Reader.eval!("config.exs", "import Config\n" <> config)

        assert {:type, :external} = Function.info(config[:actor_from], :type)
      end
    end

    test "the authentication module works for HTTP and WebSocket" do
      auth = "README.md" |> File.read!() |> example("x-mcp-token") |> compile()
      assert_authenticates(auth)
    end
  end

  describe "browser playground" do
    test "the endpoint configuration of the README serves the page" do
      plug = "README.md" |> File.read!() |> example("/mcp-playground")
      Application.put_env(:my_app, :dev_routes, true)
      on_exit(fn -> Application.delete_env(:my_app, :dev_routes) end)

      static =
        compile("""
        defmodule MyApp.PlaygroundEndpoint do
          use Plug.Builder
          #{plug}
        end
        """)

      response = static.call(conn(:get, "/mcp-playground/ectomancer.html"), static.init([]))
      assert response.status == 200
      assert response.resp_body =~ "MCP Browser Client"
      assert ["text/html" <> _] = Plug.Conn.get_resp_header(response, "content-type")

      # Nothing else from priv
      assert static.call(conn(:get, "/mcp-playground/demo.cast"), static.init([])).state == :unset
    end

    test "the page uses the Streamable HTTP transport" do
      page = File.read!("priv/ectomancer.html")

      refute page =~ "EventSource"
      assert page =~ "'initialize'"
      assert page =~ "'notifications/initialized'"
      assert page =~ "headers['Mcp-Session-Id']"
      assert page =~ "headers['Authorization']"
    end

    test "the page never puts text from the server into HTML" do
      refute File.read!("priv/ectomancer.html") =~ ~r/innerHTML|insertAdjacentHTML|onclick=/
    end
  end

  describe "module docs" do
    test "the authentication module of Ectomancer.Plug.WebSocket works" do
      WebSocket |> moduledoc() |> example("x-mcp-token") |> compile() |> assert_authenticates()
    end

    test "the examples of Ectomancer.Prompt work" do
      server = Ectomancer.Prompt |> moduledoc() |> example("prompt :analyze_churn") |> compile()
      start_supervised!({server, transport: {:streamable_http, start: true}})
      client = HTTPClient.connect(server)

      assert prompt_text(client, "analyze_churn", %{"days" => "30", "threshold" => "0.1"}) =~
               "over the last 30 days with threshold 0.1"

      assert prompt_text(client, "summarize_reports", %{"report_type" => "sales"}) =~ "sales"
    end

    @tag :tmp_dir
    test "the examples of Ectomancer.Resource work", %{tmp_dir: tmp_dir} do
      File.mkdir_p!(Path.join(tmp_dir, "docs"))
      File.write!(Path.join(tmp_dir, "docs/guide.md"), "# Guide")
      File.write!(Path.join(tmp_dir, "secret.md"), "secret")

      server =
        Ectomancer.Resource
        |> moduledoc()
        |> example("resource :documentation")
        |> String.replace(~s(Path.join("docs",), ~s(Path.join("#{tmp_dir}/docs",))
        |> compile()

      start_supervised!({server, transport: {:streamable_http, start: true}})
      client = HTTPClient.connect(server)

      assert %{"status" => "healthy"} =
               client |> resource_text("metrics://status") |> Jason.decode!()

      assert resource_text(client, "docs://guide") == "# Guide"

      for missing <- ["docs://nope", "docs://../secret", "docs://..%2Fsecret"] do
        assert HTTPClient.read_resource(client, missing)["error"]["code"] == -32_002
      end

      assert HTTPClient.read_resource(client, "admin://metrics")["error"]["code"] == -32_001
    end
  end

  # The header and the parameter go through a real endpoint
  defp assert_authenticates(auth) do
    assert auth.actor(put_req_header(conn(:get, "/"), "authorization", "Bearer valid")).id == 1
    assert auth.actor(conn(:get, "/")) == {:error, :unauthorized}

    assert auth.actor(put_req_header(conn(:get, "/"), "authorization", "Bearer no")) |> elem(0) ==
             :error

    Application.put_env(:ectomancer, :actor_from, &auth.actor/1)
    Application.put_env(:ectomancer, :ws_server, __MODULE__)
    Application.put_env(:ectomancer, Endpoint, server: false)
    on_exit(fn -> Application.delete_env(:ectomancer, Endpoint) end)
    start_supervised!(Endpoint)

    assert upgrade("/mcp/ws/websocket", [{"x-mcp-token", "valid"}]).state == :upgraded
    assert upgrade("/mcp/ws/websocket?token=valid").state == :upgraded
    assert upgrade("/mcp/ws/websocket").status == 403
    assert upgrade("/mcp/ws/websocket", [{"x-mcp-token", "no"}]).status == 403
  end

  defp upgrade(path, headers \\ []) do
    headers =
      [
        {"host", "www.example.com"},
        {"connection", "upgrade"},
        {"upgrade", "websocket"},
        {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="},
        {"sec-websocket-version", "13"}
      ] ++ headers

    Endpoint.call(%{conn(:get, path) | req_headers: headers}, Endpoint.init([]))
  end

  defp example(document, text), do: document |> examples(text) |> List.first()

  # Fenced blocks in the README, indented ones in module docs
  defp examples(document, text) do
    fenced = ~r/^```elixir\n(.*?)^```/ms |> Regex.scan(document, capture: :all_but_first)
    indented = ~r/(?:^(?: {4}.*)?\n)+/m |> Regex.scan(document)

    Enum.filter(List.flatten(fenced ++ indented), &String.contains?(&1, text))
  end

  defp moduledoc(module) do
    {:docs_v1, _, _, _, %{"en" => doc}, _, _} = Code.fetch_docs(module)
    doc
  end

  defp compile(code) do
    # An indented block can hold the config after the module
    code = code |> String.split(~r/^\s*# config\/config.exs/m) |> hd()
    code = String.replace(code, "MyApp.", "#{inspect(__MODULE__)}.ReadmeApp.")

    modules = for {module, _bytecode} <- Code.compile_string(code), do: module

    on_exit(fn ->
      Enum.each(modules, fn module ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    # The example itself, not the modules that its macros define inside it
    Enum.min_by(modules, &(&1 |> Atom.to_string() |> byte_size()))
  end

  defp tool_text(client, name, arguments) do
    assert %{"result" => %{"content" => [%{"text" => text}]}} =
             HTTPClient.call_tool(client, name, arguments)

    text
  end

  defp resource_text(client, uri) do
    assert %{"result" => %{"contents" => [%{"text" => text}]}} =
             HTTPClient.read_resource(client, uri)

    text
  end

  defp prompt_text(client, name, arguments) do
    params = %{"name" => name, "arguments" => arguments}

    assert %{"result" => %{"messages" => messages}} =
             HTTPClient.request(client, "prompts/get", params)

    Enum.map_join(messages, "\n", & &1["content"]["text"])
  end
end
