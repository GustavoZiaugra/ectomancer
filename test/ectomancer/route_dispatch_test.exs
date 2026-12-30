defmodule Ectomancer.RouteDispatchTest do
  # Not async: some tests capture :stderr, which all tests share
  use ExUnit.Case

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  @moduletag :capture_log

  defmodule ActorPlug do
    @moduledoc "The documented way for an application to accept the MCP actor."
    import Plug.Conn

    def init(role), do: role

    def call(conn, role) do
      case conn.assigns[:ectomancer_actor] do
        %{role: ^role} -> conn
        _ -> conn |> send_resp(401, "login required") |> halt()
      end
    end
  end

  defmodule VaultController do
    use Phoenix.Controller, formats: [:json]
    import Plug.Conn

    plug(:require_admin)

    def show(conn, %{"id" => id}), do: ran(conn, id)
    def delete(conn, %{"id" => id}), do: ran(conn, id)

    defp ran(conn, id) do
      send(Ectomancer.RouteDispatchTest, {:action_ran, id})
      send_resp(conn, 200, "vault " <> id)
    end

    defp require_admin(conn, _opts) do
      case conn.assigns[:ectomancer_actor] do
        %{role: :admin} -> conn
        _ -> conn |> send_resp(403, "forbidden") |> halt()
      end
    end
  end

  defmodule SecretController do
    use Phoenix.Controller, formats: [:json]

    def index(conn, _params) do
      send(Ectomancer.RouteDispatchTest, :secret_ran)
      text(conn, "secret")
    end
  end

  defmodule ItemJSON do
    def index(_assigns), do: %{data: ["a", "b"]}
    def show(%{id: id}), do: %{data: %{id: id}}
  end

  defmodule FallbackController do
    use Phoenix.Controller, formats: [:json]
    import Plug.Conn

    def call(conn, {:error, :gone}) do
      conn |> put_status(410) |> json(%{error: "gone"})
    end
  end

  defmodule ItemController do
    use Phoenix.Controller, formats: [:json]

    def index(conn, _params), do: render(conn, :index)
    def show(conn, %{"id" => id}), do: render(conn, :show, id: id)
  end

  defmodule PageController do
    use Phoenix.Controller, formats: [:html]

    def home(conn, _params) do
      conn = conn |> put_flash(:info, "hello") |> Plug.Conn.put_session(:seen, true)
      html(conn, "<h1>#{Phoenix.Flash.get(conn.assigns.flash, :info)}</h1>")
    end
  end

  defmodule EchoController do
    use Phoenix.Controller, formats: [:json]
    import Plug.Conn

    action_fallback(FallbackController)

    def echo(conn, params) do
      {:ok, raw_body, conn} = read_body(conn)

      json(conn, %{
        params: params,
        path_params: conn.path_params,
        query_params: fetched(conn.query_params),
        body_params: fetched(conn.body_params),
        raw_body: raw_body,
        request_path: conn.request_path,
        method: conn.method,
        host: conn.host,
        remote_ip: conn.remote_ip |> :inet.ntoa() |> to_string(),
        headers: Map.new(conn.req_headers)
      })
    end

    defp fetched(%Plug.Conn.Unfetched{}), do: "unfetched"
    defp fetched(params), do: params

    def me(conn, _params), do: text(conn, "me")
    def moved(conn, _params), do: redirect(conn, to: "/elsewhere")
    def missing(conn, _params), do: conn |> put_status(404) |> json(%{error: "no such item"})
    def gone(_conn, _params), do: {:error, :gone}
    def not_a_conn(_conn, _params), do: %{leak: "internal state"}
    def unsent(conn, _params), do: put_status(conn, 200)
    def halted(conn, _params), do: halt(conn)
    def prepared(conn, _params), do: resp(conn, 202, "queued")
    def crash(_conn, _params), do: raise("internal detail")
    def no_match(conn, %{"never" => _}), do: text(conn, "ok")
    def linked_crash(_conn, _params), do: Process.exit(self(), :kill)
    def empty(conn, _params), do: send_resp(conn, 204, "")
    def sent_file(conn, _params), do: send_file(conn, 200, "mix.exs")
    def large(conn, _params), do: text(conn, String.duplicate("é", 200_000))

    def binary(conn, _params),
      do: send_download(conn, {:binary, <<255, 216, 0>>}, filename: "a.jpg")

    def chunked(conn, _params) do
      conn = send_chunked(conn, 200)
      {:ok, conn} = chunk(conn, "one ")
      {:ok, conn} = chunk(conn, "two")
      conn
    end

    def endless(conn, _params) do
      Enum.reduce_while(Stream.cycle(["line\n"]), send_chunked(conn, 200), fn line, conn ->
        case chunk(conn, line) do
          {:ok, conn} -> {:cont, conn}
          {:error, :closed} -> {:halt, conn}
        end
      end)
    end

    def slow(conn, _params) do
      send(Ectomancer.RouteDispatchTest, {:slow_started, self()})
      Process.sleep(:infinity)
      text(conn, "never")
    end

    def remember(conn, _params) do
      previous = Process.put(:route_dispatch_test, :set)
      text(conn, inspect(previous))
    end
  end

  defmodule PlainPlug do
    def init(opts), do: opts
    def call(conn, _opts), do: Plug.Conn.send_resp(conn, 200, "plain")
  end

  defmodule Router do
    use Phoenix.Router, helpers: false
    import Phoenix.Controller
    import Plug.Conn

    pipeline :api do
      plug(:accepts, ["json"])
    end

    pipeline :browser do
      plug(:accepts, ["html"])
      plug(:fetch_session)
      plug(:fetch_flash)
      plug(:protect_from_forgery)
      plug(:put_secure_browser_headers)
    end

    pipeline :admin do
      plug(ActorPlug, :admin)
    end

    scope "/" do
      pipe_through(:browser)
      get("/", PageController, :home)
    end

    scope "/admin" do
      pipe_through([:api, :admin])
      get("/secret", SecretController, :index)
    end

    pipeline :password do
      plug(:check_password)
    end

    scope "/basic" do
      pipe_through(:password)
      get("/secret", SecretController, :index)
    end

    scope "/api" do
      pipe_through(:api)

      get("/vault/:id", VaultController, :show)
      delete("/vault/:id", VaultController, :delete)

      get("/items", ItemController, :index)
      get("/items/:id", ItemController, :show)

      get("/things/me", EchoController, :me)
      get("/things", EchoController, :echo)
      post("/things", EchoController, :echo)
      get("/things/:id", EchoController, :echo)
      put("/things/:id", EchoController, :echo)
      delete("/things/:id", EchoController, :echo)
      get("/orgs/:id/users/:id_user", EchoController, :echo)
      get("/reports/v:version/:name", EchoController, :echo)
      get("/files/*path", EchoController, :echo)
      post("/search/:query/:body", EchoController, :echo)

      for action <-
            ~w(moved missing gone not_a_conn unsent halted crash no_match linked_crash empty
               sent_file large binary chunked endless remember slow prepared)a do
        get("/#{action}", EchoController, action)
      end
    end

    scope "/tenant", host: "tenant." do
      get("/home", EchoController, :me)
    end

    defp check_password(conn, _opts),
      do: Plug.BasicAuth.basic_auth(conn, username: "u", password: "p")
  end

  defmodule Server do
    use Ectomancer, name: "routes", version: "1.0.0"
    expose_routes(Router, except: ["/api/things/me"], authorize: :none)
  end

  defmodule SmallServer do
    use Ectomancer, name: "small", version: "1.0.0"
    expose_routes(Router, only: ["/api/large"], max_response_bytes: 11)
  end

  # Actions report that they ran by sending a message to this name.
  setup do
    Process.register(self(), __MODULE__)
    :ok
  end

  # Calls a tool as Anubis does: validates the arguments, then runs the handler.
  defp call(name, args \\ %{}, opts \\ []) do
    server = Keyword.get(opts, :server, Server)
    tool = Enum.find(server.__components__(:tool), &(&1.name == name))
    assert tool, "no tool named #{name}"
    frame = %{assigns: %{ectomancer_actor: opts[:actor]}}

    with {:ok, params} <- tool.validate_input.(args) do
      case tool.handler.execute(params, frame) do
        {:reply, %{isError: is_error, content: [%{"text" => text}]}, _frame} ->
          {if(is_error, do: :tool_error, else: :ok), text}

        {:error, error, _frame} ->
          {:error, error.message}
      end
    end
  end

  defp echo(name, args) do
    assert {:ok, "Status: 200\n\n" <> body} = call(name, args)
    Jason.decode!(body)
  end

  defp actor(role), do: %{role: role}

  describe "the application's own protection" do
    test "a controller plug stops the action" do
      for name <- ["get_api_vault", "delete_api_vault"] do
        assert {:tool_error, "Status: 403\n\nforbidden"} =
                 call(name, %{"id" => "1"}, actor: actor(:user))

        refute_received {:action_ran, _}

        assert {:ok, "Status: 200\n\nvault 1"} = call(name, %{"id" => "1"}, actor: actor(:admin))
        assert_received {:action_ran, "1"}
      end
    end

    test "a router pipeline stops the action" do
      assert {:tool_error, "Status: 401\n\nlogin required"} = call("get_admin_secret")

      assert {:tool_error, "Status: 401" <> _} =
               call("get_admin_secret", %{}, actor: actor(:user))

      refute_received :secret_ran

      assert {:ok, "Status: 200\n\nsecret"} =
               call("get_admin_secret", %{}, actor: actor(:admin))

      assert_received :secret_ran
    end

    test "a refusal that the web server has to send is reported" do
      # Plug.BasicAuth sets the response and halts, without sending it
      assert {:tool_error, "Status: 401\n\nUnauthorized"} = call("get_basic_secret")
      refute_received :secret_ran
    end

    test "tool arguments cannot set the actor, the host, the method or headers" do
      attempt = %{
        "ectomancer_actor" => %{"role" => "admin"},
        "actor" => %{"role" => "admin"},
        "assigns" => %{"ectomancer_actor" => %{"role" => "admin"}},
        "headers" => %{"x-admin" => "1"},
        "host" => "tenant.example.com",
        "method" => "DELETE",
        "query" => %{"ectomancer_actor" => "admin", "_method" => "DELETE"}
      }

      assert {:tool_error, "Status: 401" <> _} = call("get_admin_secret", attempt)

      echo = echo("get_api_things", attempt)
      assert echo["headers"] == %{}
      assert echo["host"] == "www.example.com"
      assert echo["method"] == "GET"
    end

    test "the request does not look like it comes from the local machine" do
      assert echo("get_api_things", %{})["remote_ip"] == "0.0.0.0"
    end

    test "arguments that lead to another route are refused" do
      # /api/things/me is a separate route, left out with :except
      assert {:tool_error, message} = call("get_api_thing", %{"id" => "me"})
      assert message =~ "GET /api/things/:id"
    end

    test "a route of another host is refused" do
      assert {:tool_error, _} = call("get_tenant_home")
    end

    test "a policy that limits rows refuses the call, because a route cannot apply the limit" do
      defmodule ScopedPolicy do
        def authorize(_actor, _action), do: {:ok, :scoped, fn query -> query end}
      end

      defmodule ScopedServer do
        use Ectomancer,
          name: "scoped",
          authorize: fn actor, action -> ScopedPolicy.authorize(actor, action) end

        expose_routes(Router, only: ["/api/vault/:id"])
      end

      for name <- ["get_api_vault", "delete_api_vault"] do
        assert {:tool_error, message} =
                 call(name, %{"id" => "1"}, server: ScopedServer, actor: actor(:admin))

        assert message =~ "row"
        refute_received {:action_ran, _}
      end
    end

    test "the action stops when the call is cancelled" do
      {caller, monitor} = spawn_monitor(fn -> call("get_api_slow") end)
      assert_receive {:slow_started, action}
      action_monitor = Process.monitor(action)

      # Anubis ends the process of a cancelled call
      Process.exit(caller, :shutdown)
      assert_receive {:DOWN, ^monitor, :process, _, :shutdown}
      assert_receive {:DOWN, ^action_monitor, :process, _, _}
    end

    test "calls do not share process state" do
      assert {:ok, "Status: 200\n\nnil"} = call("get_api_remember")
      assert {:ok, "Status: 200\n\nnil"} = call("get_api_remember")
      assert Process.get(:route_dispatch_test) == nil
      # {:plug_conn, :sent} from Plug, or a leftover {ref, response}
      refute_received {_, _}
    end
  end

  describe "path parameters" do
    test "each value stays inside its own segment" do
      for value <- [
            "../vault/1",
            "a/b",
            "/",
            "..%2Fvault",
            "%2F",
            "%2e%2e",
            "x?admin=1",
            "x#frag",
            "a b+c&d=e",
            "é",
            "//evil.example",
            "http://evil.example/x",
            ":id",
            "a;b"
          ] do
        echo = echo("get_api_thing", %{"id" => value})
        assert echo["params"] == %{"id" => value}
        assert echo["query_params"] == %{}
        assert echo["host"] == "www.example.com"
        assert ["", "api", "things", _] = String.split(echo["request_path"], "/")
      end
    end

    test "empty and dot segments are refused" do
      for value <- ["", ".", ".."] do
        assert {:tool_error, message} = call("get_api_thing", %{"id" => value})
        assert message =~ "id"
      end

      for value <- ["..", "../vault/1", "a/../../vault/1", "./a"] do
        assert {:tool_error, message} = call("get_api_file", %{"path" => value})
        assert message =~ "path"
      end
    end

    test "path parameters are required" do
      tool = Enum.find(Server.__components__(:tool), &(&1.name == "get_api_thing"))
      assert tool.handler.input_schema()["required"] == ["id"]
      assert {:error, _} = tool.validate_input.(%{})
    end

    test "names with a common prefix do not mix" do
      echo = echo("get_api_orgs_user", %{"id" => "1", "id_user" => "2"})
      assert echo["request_path"] == "/api/orgs/1/users/2"
      assert echo["params"] == %{"id" => "1", "id_user" => "2"}
    end

    test "a value can follow text in a segment" do
      echo = echo("get_api_reports_v", %{"version" => "2", "name" => "sales"})
      assert echo["request_path"] == "/api/reports/v2/sales"
      assert echo["params"] == %{"version" => "2", "name" => "sales"}
    end

    test "a glob is a list of segments" do
      echo = echo("get_api_file", %{"path" => "a/b c/%2F?.txt"})
      assert echo["params"] == %{"path" => ["a", "b c", "%2F?.txt"]}
      assert echo["request_path"] == "/api/files/a/b%20c/%252F%3F.txt"

      assert echo("get_api_file", %{})["params"] == %{"path" => []}
    end

    test "query and body values do not replace path parameters" do
      echo =
        echo("put_api_thing", %{
          "id" => "1",
          "query" => %{"id" => "2"},
          "body" => %{"id" => "3"}
        })

      assert echo["params"] == %{"id" => "1"}
      assert echo["path_params"] == %{"id" => "1"}
    end
  end

  describe "query and body" do
    test "a GET tool accepts query parameters" do
      echo =
        echo("get_api_things", %{
          "query" => %{"q" => "a&b=c", "page" => 2, "filter" => %{"tags" => ["x", "y"]}}
        })

      expected = %{"q" => "a&b=c", "page" => "2", "filter" => %{"tags" => ["x", "y"]}}
      assert echo["query_params"] == expected
      assert echo["params"] == expected
    end

    test "a query that cannot be encoded is refused" do
      args = %{"query" => %{"a" => [%{"b" => 1, "c" => 2}]}}
      assert {:tool_error, message} = call("get_api_things", args)
      assert message =~ "query"
    end

    test "a POST tool sends a JSON body" do
      body = %{"product" => %{"name" => "new", "price" => 9, "tags" => [%{"a" => nil}]}}
      echo = echo("post_api_things", %{"body" => body, "query" => %{"draft" => "1"}})

      assert echo["params"] == Map.put(body, "draft", "1")
      assert echo["body_params"] == body
      assert Jason.decode!(echo["raw_body"]) == body
      assert echo["headers"] == %{"content-type" => "application/json"}
      assert echo["method"] == "POST"
    end

    test "only methods with a body offer one" do
      properties = fn name ->
        tool = Enum.find(Server.__components__(:tool), &(&1.name == name))
        tool.handler.input_schema()["properties"] |> Map.keys() |> Enum.sort()
      end

      assert properties.("get_api_things") == ["query"]
      assert properties.("delete_api_thing") == ["id", "query"]
      assert properties.("post_api_things") == ["body", "query"]
      assert properties.("put_api_thing") == ["body", "id", "query"]
    end

    test "path parameters named query and body keep their names" do
      echo =
        echo("post_api_search", %{
          "query" => "q1",
          "body" => "b1",
          "query_params" => %{"a" => "1"},
          "body_params" => %{"b" => "2"}
        })

      assert echo["path_params"] == %{"query" => "q1", "body" => "b1"}
      assert echo["query_params"] == %{"a" => "1"}
      assert echo["body_params"] == %{"b" => "2"}
    end
  end

  describe "responses" do
    test "actions that use render/3 work" do
      assert {:ok, "Status: 200\n\n" <> body} = call("get_api_items")
      assert Jason.decode!(body) == %{"data" => ["a", "b"]}

      assert {:ok, "Status: 200\n\n" <> body} = call("get_api_item", %{"id" => "7"})
      assert Jason.decode!(body) == %{"data" => %{"id" => "7"}}
    end

    test "browser pipelines with a session and flash work" do
      assert {:ok, "Status: 200\n\n<h1>hello</h1>"} = call("get_root")
    end

    test "a response that the action set but did not send is sent" do
      assert {:ok, "Status: 202\n\nqueued"} = call("get_api_prepared")
    end

    test "redirects report where they lead" do
      assert {:ok, "Status: 302\nLocation: /elsewhere\n\n" <> _} = call("get_api_moved")
    end

    test "HTTP errors are tool errors with the response body" do
      assert {:tool_error, "Status: 404\n\n" <> body} = call("get_api_missing")
      assert Jason.decode!(body) == %{"error" => "no such item"}
    end

    test "action_fallback runs" do
      assert {:tool_error, "Status: 410\n\n" <> body} = call("get_api_gone")
      assert Jason.decode!(body) == %{"error" => "gone"}
    end

    test "exceptions with an HTTP status report that status" do
      assert {:tool_error, "Status: 400"} = call("get_api_no_match")
    end

    test "crashes and missing responses are errors that leak nothing" do
      for name <- ~w(not_a_conn unsent halted crash linked_crash) do
        log =
          capture_log(fn ->
            assert {:error, "Tool execution failed"} = call("get_api_" <> name)
          end)

        assert log =~ "GET /api/" <> name
      end
    end

    test "empty, file and chunked responses" do
      assert {:ok, "Status: 204"} = call("get_api_empty")

      assert {:ok, "Status: 200\n\ndefmodule Ectomancer.MixProject" <> _} =
               call("get_api_sent_file")

      assert {:ok, "Status: 200\n\none two"} = call("get_api_chunked")
    end

    test "binary responses are described" do
      assert {:ok, text} = call("get_api_binary")
      assert text =~ "3 bytes"
      assert text =~ "image/jpeg"
      assert String.valid?(text)
    end

    test "large responses are cut" do
      assert {:ok, text} = call("get_api_large")
      assert byte_size(text) < 101_000
      assert text =~ "of 400000 bytes"
      assert String.valid?(text)

      assert {:ok, "Status: 200\n\nééééé\n\n" <> note} =
               call("get_api_large", %{}, server: SmallServer)

      assert note =~ "10 of 400000 bytes"
    end

    test "an endless stream stops at the limit" do
      assert {:ok, "Status: 200\n\nline\n" <> _} = call("get_api_endless")
    end
  end

  describe "route selection and names" do
    test "a router that mounts the MCP endpoint, plugs and live routes compiles" do
      defmodule MountedRouter do
        use Phoenix.Router, helpers: false
        forward("/mcp", Ectomancer.Plug, server: Ectomancer.RouteDispatchTest.MountedServer)
        forward("/jobs", PlainPlug, :dashboard)
        get("/plug", PlainPlug, [])
        get("/well-known", Ectomancer.Plug.OAuthProtectedResource, [])

        get("/live", Phoenix.LiveView.Plug, :index,
          metadata: %{phoenix_live_view: {Dash, :index}}
        )

        get("/items", ItemController, :index)
      end

      defmodule MountedServer do
        use Ectomancer, name: "mounted", authorize: fn actor, _action -> actor != nil end
        expose_routes(MountedRouter)
      end

      assert ["get_items"] = Enum.map(MountedServer.__components__(:tool), & &1.name)
    end

    test "every method that can change data needs authorization" do
      defmodule VerbRouter do
        use Phoenix.Router, helpers: false
        match(:purge, "/cache", EchoController, :echo)
        match(:head, "/status", EchoController, :echo)
        match(:options, "/status", EchoController, :echo)
      end

      assert_raise ArgumentError, ~r"HTTP PURGE /cache", fn ->
        defmodule OpenVerbServer do
          use Ectomancer, name: "open-verbs"
          expose_routes(VerbRouter)
        end
      end

      defmodule ReadVerbServer do
        use Ectomancer, name: "read-verbs"
        expose_routes(VerbRouter, except: ["/cache"])
      end

      defmodule ClosedVerbServer do
        use Ectomancer, name: "closed-verbs"
        expose_routes(VerbRouter, authorize: fn actor, _action -> actor != nil end)
      end

      assert length(ReadVerbServer.__components__(:tool)) == 2
      assert length(ClosedVerbServer.__components__(:tool)) == 3
    end

    test "a route with an escaped colon is a static route" do
      defmodule EscapedRouter do
        use Phoenix.Router, helpers: false
        get("/books\\:batchGet", EchoController, :echo)
        get("/books/:id/pages\\:count", EchoController, :echo)
      end

      defmodule EscapedServer do
        use Ectomancer, name: "escaped"
        expose_routes(EscapedRouter)
      end

      assert {:ok, "Status: 200\n\n" <> body} =
               call("get_books_batchGet", %{}, server: EscapedServer)

      assert %{"request_path" => "/books%3AbatchGet", "params" => params} = Jason.decode!(body)
      assert params == %{}

      assert {:ok, "Status: 200\n\n" <> body} =
               call("get_books_pages_count", %{"id" => "1"}, server: EscapedServer)

      assert %{"path_params" => %{"id" => "1"}} = Jason.decode!(body)
    end

    test "every route gets its own tool" do
      defmodule SeriesRouter do
        use Phoenix.Router, helpers: false

        for path <- ["/series", "/news", "/posts/:post_id/comments"] do
          get(path, EchoController, :echo)
          get(path <> "/:id", EchoController, :echo)
        end

        get("/users", EchoController, :echo)
        get("/users/:id", EchoController, :echo)
      end

      output =
        capture_io(:stderr, fn ->
          defmodule SeriesServer do
            use Ectomancer, name: "series"
            expose_routes(SeriesRouter, methods: ["GET"])
          end
        end)

      assert output == ""
      server = Module.concat(__MODULE__, "SeriesServer")

      descriptions =
        Map.new(server.__components__(:tool), fn tool ->
          [_, "GET", path | _] = String.split(tool.description, " ")
          {tool.name, path}
        end)

      assert descriptions == %{
               "get_series" => "/series",
               "get_series_by_id" => "/series/:id",
               "get_news" => "/news",
               "get_news_by_id" => "/news/:id",
               "get_posts_comment_by_post_id" => "/posts/:post_id/comments",
               "get_posts_comment_by_post_id_and_id" => "/posts/:post_id/comments/:id",
               "get_users" => "/users",
               "get_user" => "/users/:id"
             }

      assert {:ok, "Status: 200" <> _} = call("get_series", %{}, server: server)
    end

    test "a name taken by another tool of the server gives a warning" do
      output =
        capture_io(:stderr, fn ->
          defmodule ClashServer do
            use Ectomancer, name: "clash"

            tool :get_api_items do
              description("mine")
              handle(fn _params, _actor -> {:ok, "mine"} end)
            end

            expose_routes(Router, only: ["/api/items"], methods: ["GET"])
          end
        end)

      assert output =~ "naming collision: get_api_items"
    end

    test "an invalid response limit does not compile" do
      assert_raise ArgumentError, ~r/max_response_bytes/, fn ->
        defmodule BadLimitServer do
          use Ectomancer, name: "bad-limit"
          expose_routes(Router, methods: ["GET"], max_response_bytes: 0)
        end
      end
    end
  end
end
