defmodule Ectomancer.Installer.DependencyChecker do
  @moduledoc """
  Checks for required and optional dependencies in the project.
  """

  @required_deps [:ecto, :plug]
  @optional_deps [:phoenix, :oban]

  @doc """
  Check if all required dependencies are available to the project.

  Dependencies of dependencies count: a Phoenix project gets Ecto from `ecto_sql` and
  Plug from `phoenix`. Returns :ok if all required deps are found, or {:error, [missing_deps]} if any are missing.
  """
  @spec check_required() :: :ok | {:error, [atom()]}
  def check_required do
    missing = @required_deps |> Enum.reject(&dep_exists?/1)
    if missing == [], do: :ok, else: {:error, missing}
  end

  @doc """
  Check which optional dependencies are available to the project.

  Returns a list of found optional dependencies.
  """
  @spec check_optional() :: [atom()]
  def check_optional do
    @optional_deps |> Enum.filter(&dep_exists?/1)
  end

  @doc """
  Generate a friendly error message for missing dependencies.

  Returns a formatted string listing the missing dependencies and how to add them.
  """
  @spec missing_deps_message([atom()]) :: String.t()
  def missing_deps_message(missing_deps) do
    """
    Missing required dependencies:
    #{Enum.map_join(missing_deps, "\n", &"  - #{&1}")}

    Add these to your mix.exs deps function, then run `mix deps.get` and try again.
    Example:
    #{Enum.map_join(missing_deps, ",\n", &"    {#{inspect(&1)}, #{inspect(requirement(&1))}}")}
    """
  end

  defp requirement(:ecto), do: "~> 3.12"
  defp requirement(:plug), do: "~> 1.20"
  defp requirement(_dep), do: ">= 0.0.0"

  @doc """
  Check if a specific dependency is available to the project, directly or through
  another dependency.

  Returns true if the dependency is found, false otherwise.
  """
  @spec dep_exists?(atom()) :: boolean
  def dep_exists?(dep), do: dep in Mix.Project.deps_apps()
end
