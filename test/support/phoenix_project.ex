defmodule Ectomancer.PhoenixProject do
  @moduledoc """
  A small Phoenix project on disk, to run the installers in.

  Uses the dependencies that are compiled for the tests. It has its own application and
  module names, because the compiled modules stay in the VM.
  """

  alias ExUnit.CaptureIO

  defstruct [:app, :module, :dir]

  @doc """
  Creates the project. Files in `files` replace the default ones, or remove them with `nil`.
  `APP` and `MODULE` in paths and contents become the names of the project.

  With `umbrella: true` the project is an application of an umbrella, and the paths of
  the umbrella start with `../..`.
  """
  def create!(files \\ %{}, opts \\ []) do
    id = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "ectomancer_phoenix_#{id}")
    dir = if opts[:umbrella], do: Path.join(root, "apps/shop#{id}"), else: root
    project = %__MODULE__{app: :"shop#{id}", module: "Shop#{id}", dir: dir}

    for {path, content} <- Map.merge(files(), files), content != nil do
      path = path(project, path)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, fill(content, project))
    end

    link_dependencies!(dir)

    ExUnit.Callbacks.on_exit(fn ->
      Code.delete_path(Path.join(dir, "_build/test/lib/#{project.app}/ebin"))
      Application.unload(project.app)
      Application.delete_env(project.app, :ecto_repos)
      File.rm_rf!(root)
    end)

    Application.put_env(project.app, :ecto_repos, [module(project, "Repo")])
    project
  end

  @doc "Runs `fun` in the project, with `input` for its prompts. Returns `{result, output}`."
  def run(project, input, fun) do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.IO)

    # Mix looks for the dependencies of a nested project in the outer one
    %{name: outer, file: file} = Mix.Project.pop()
    code_path = :code.get_path()

    try do
      in_project = fn -> Mix.Project.in_project(project.app, project.dir, fn _ -> fun.() end) end

      {{result, output}, errors} =
        CaptureIO.with_io(:stderr, fn -> CaptureIO.with_io(input, in_project) end)

      {result, output <> errors}
    after
      Mix.Project.push(outer, file)
      # Mix loads the dependencies from the build path of the nested project
      true = :code.set_path(code_path)
      Mix.shell(shell)
    end
  end

  @doc "The contents of a file before `create!/2` fills in the names."
  def default(path), do: Map.fetch!(files(), path)

  def module(project, name), do: Module.concat(project.module, name)

  def path(project, path), do: project.dir |> Path.join(fill(path, project)) |> Path.expand()

  def read!(project, path), do: project |> path(path) |> File.read!()

  @doc "The contents of all files, to see whether something changed."
  def snapshot(project) do
    for pattern <- ["mix.exs", "config/**", "lib/**"],
        path <- Path.wildcard(Path.join(project.dir, pattern)),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, project.dir), File.read!(path)}
  end

  def fill(text, project) do
    text
    |> String.replace("APP", Atom.to_string(project.app))
    |> String.replace("MODULE", project.module)
  end

  defp link_dependencies!(dir) do
    libraries = Path.join(dir, "_build/test/lib")
    File.mkdir_p!(libraries)

    for library <- File.ls!(Path.expand("_build/test/lib")), library != "ectomancer" do
      File.ln_s!(Path.expand("_build/test/lib/#{library}"), Path.join(libraries, library))
    end
  end

  defp files do
    %{
      "mix.exs" => """
      defmodule MODULE.MixProject do
        use Mix.Project

        def project do
          [
            app: :APP,
            version: "0.1.0",
            # Both would change the VM that runs the tests
            consolidate_protocols: false,
            prune_code_paths: false,
            deps_path: #{inspect(Path.expand("deps"))},
            lockfile: #{inspect(Path.expand("mix.lock"))},
            deps: deps()
          ]
        end

        def application, do: [mod: {MODULE.Application, []}]

        defp deps do
          [
            {:phoenix, ">= 0.0.0"},
            {:ecto_sqlite3, ">= 0.0.0"}
          ]
        end
      end
      """,
      "config/config.exs" => """
      import Config

      config :APP, ecto_repos: [MODULE.Repo]
      """,
      "lib/APP/repo.ex" => """
      defmodule MODULE.Repo do
        use Ecto.Repo, otp_app: :APP, adapter: Ecto.Adapters.SQLite3
      end
      """,
      "lib/APP/accounts/user.ex" => """
      defmodule MODULE.Accounts.User do
        use Ecto.Schema

        schema "users" do
          field :email, :string
        end
      end
      """,
      "lib/APP/application.ex" => """
      defmodule MODULE.Application do
        use Application

        def start(_type, _args) do
          children = [
            {MODULE.Repo, database: ":memory:", pool_size: 1, log: false},
            MODULEWeb.Endpoint
          ]

          Supervisor.start_link(children, strategy: :one_for_one, name: MODULE.Supervisor)
        end
      end
      """,
      "lib/APP_web/endpoint.ex" => """
      defmodule MODULEWeb.Endpoint do
        use Phoenix.Endpoint, otp_app: :APP

        plug Plug.Parsers, parsers: [:json], json_decoder: Jason
        plug MODULEWeb.Router
      end
      """,
      "lib/APP_web/router.ex" => """
      defmodule MODULEWeb.Router do
        use Phoenix.Router

        pipeline :api do
          plug :accepts, ["json"]
        end

        if Application.compile_env(:APP, :dev_routes) do
          scope "/dev" do
            forward "/mailbox", Plug.Swoosh.MailboxPreview
          end
        end
      end
      """
    }
  end
end
