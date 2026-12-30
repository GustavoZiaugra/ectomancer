#!/usr/bin/env bash
# Compiles Ectomancer in a new project that has only the given optional
# dependencies, then compiles and starts a server that uses it.
#
#   scripts/check_optional_deps.sh            # none of them
#   scripts/check_optional_deps.sh plug ecto
#
# The test suite cannot catch this, because it always has all of them.
# `mix compile --no-optional-deps` cannot either: Ecto stays available through Oban.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
app=$(mktemp -d)
trap 'rm -rf "$app"' EXIT

deps="{:ectomancer, path: \"$root\"}"
for dep in "$@"; do deps+=", {:$dep, \">= 0.0.0\"}"; done

mkdir "$app/lib"
cp "$root/mix.lock" "$app/"
cat > "$app/mix.exs" <<EXS
defmodule MinimalApp.MixProject do
  use Mix.Project

  def project, do: [app: :minimal_app, version: "0.1.0", deps: [$deps]]
  def application, do: [extra_applications: [:logger]]
end
EXS
cat > "$app/lib/mcp.ex" <<'EX'
defmodule MinimalApp.MCP do
  use Ectomancer, name: "minimal", version: "0.1.0"

  tool :hello do
    description("Say hello")
    authorize(:none)
    handle(fn _params, _actor -> {:ok, "hello"} end)
  end

  resource :status do
    description("Status")
    uri("minimal://status")
    mime_type("text/plain")
    read(fn _params, _actor -> {:ok, "ok"} end)
  end
end
EX

cd "$app"
export MIX_ENV=prod
mix deps.get
mix deps.compile --skip-local-deps
mix deps.compile ectomancer 2>&1 | tee ectomancer.log
if grep -q "warning:" ectomancer.log; then
  echo "Ectomancer compiles with warnings when only these are installed: ${*:-none}" >&2
  exit 1
fi
mix compile --warnings-as-errors
mix run -e '{:ok, _} = Application.ensure_all_started(:ectomancer)
"{\"a\":\"1.50\"}" = Ectomancer.Output.encode!(if Code.ensure_loaded?(Decimal), do: %{a: Decimal.new("1.50")}, else: %{a: "1.50"})'
echo "OK with only these optional dependencies: ${*:-none}"
