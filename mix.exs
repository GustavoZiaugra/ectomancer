defmodule Ectomancer.MixProject do
  use Mix.Project

  @source_url "https://github.com/GustavoZiaugra/ectomancer"
  @version "3.0.5"

  def project do
    [
      app: :ectomancer,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      name: "Ectomancer",
      description: "Turn Ecto schemas into a safe MCP server for Claude",
      package: package(),
      docs: docs(),
      source_url: @source_url,
      homepage_url: @source_url,
      dialyzer: [plt_add_apps: [:mix, :ex_unit]],
      test_coverage: [summary: [threshold: 80]]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger],
      mod: {Ectomancer.Application, []}
    ]
  end

  defp package do
    [
      name: :ectomancer,
      files: ["lib", "priv", "mix.exs", "README.md", "LICENSE", "CHANGELOG.md"],
      maintainers: ["Gustavo Ziaugra"],
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      }
    ]
  end

  defp docs do
    [
      main: "Ectomancer",
      extras: ["README.md", "CHANGELOG.md", "LICENSE"],
      source_url: @source_url,
      source_ref: "v#{@version}",
      skip_code_autolink_to: ["Ectomancer.Plug.init/1"],
      groups_for_modules: [
        Core: [Ectomancer, Ectomancer.Tool, Ectomancer.Expose],
        Integration: [
          Ectomancer.Plug,
          Ectomancer.Repo,
          Ectomancer.RouteIntrospection,
          Ectomancer.ObanBridge
        ],
        Utilities: [Ectomancer.SchemaBuilder, Ectomancer.SchemaIntrospection],
        Installer: [
          Ectomancer.Installer.ConfigUpdater,
          Ectomancer.Installer.DependencyChecker,
          Ectomancer.Installer.SchemaDiscovery,
          Ectomancer.Installer.TemplateRenderer,
          Ectomancer.Igniter
        ]
      ]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      # MCP Server Implementation (fork of Hermes, more actively maintained)
      # 2.0 removed the deprecated HTTP+SSE transport (MCP 2024-11-05); Ectomancer
      # dropped its :sse transport accordingly
      {:anubis_mcp, "~> 2.0"},

      # JSON handling
      {:jason, "~> 1.4"},

      # Transitive via anubis_mcp -> finch. Floor >= 1.12.2 fixes
      # CVE-2026-144982 (hostname check bypass), CVE-2026-140329 and
      # CVE-2026-155482, plus the earlier HTTP/1 and HTTP/2 DoS advisories
      {:mint, ">= 1.12.2 and < 2.0.0", optional: true},

      # Noun inflection (pluralize/singularize) for tool name generation
      {:plurality, "~> 0.3"},

      # Optional dependencies (only loaded if parent app uses them)
      # Floors 1.7.26 / 1.8.18 fix CVE-2026-121807 (excessive memory use when
      # decoding socket messages) and the earlier long-poll and channel DoS advisories
      {:phoenix, "~> 1.7.26 or >= 1.8.18", optional: true},
      {:ecto, "~> 3.12", optional: true},
      # Floor >= 1.20.5 fixes CVE-2026-130409 and CVE-2026-135639 (parameter and
      # multipart header memory exhaustion DoS)
      {:plug, ">= 1.20.5 and < 2.0.0", optional: true},
      # Floor >= 2.2.1 fixes CVE-2026-105963 (secret key base exposure in
      # stack trace arguments on wrong-typed Plug.Crypto arguments)
      {:plug_crypto, ">= 2.2.1 and < 3.0.0", optional: true},
      {:oban, "~> 2.18", optional: true},
      # Floor >= 0.8.4 fixes GHSA-cj7w-j579-gc42 (terminal escape sequence injection)
      {:igniter, "~> 0.8.4 or ~> 0.9.0", optional: true},

      # Development and testing
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},

      # Database testing
      {:ecto_sqlite3, "~> 0.22", only: :test},
      # Postgres-only integration tests (test/ectomancer/postgres_scope_test.exs);
      # run them locally with ECTOMANCER_PG_URL=postgres://... mix test --only postgres
      {:postgrex, "~> 0.22", only: :test}
    ]
  end
end
