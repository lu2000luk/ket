defmodule Ket.Migrate do
  @moduledoc """
  The `ket migrate` engine (11 §10), called by `Ket.CLI.Migrate` with the parsed plan
  `%{from:, to:, family: :app_db | :analytics, opts:}` and the CLI options; returns the exit code (0 ok, 1 failed,
  2 usage, 3 verify mismatch). App DB kinds (`turso | sqlite | postgres`) run in `Ket.Migrate.AppDB` (#201);
  analytics kinds in `Ket.Migrate.Analytics` (#200) when that module is in the build.
  """
  use Boundary, deps: [Ket.Boot, Ket.CLI, Ket.Config, Ket.Repo], exports: []

  alias Ket.CLI.Prompt
  alias Ket.Migrate.AppDB

  @doc "Runs a parsed `ket migrate` plan; returns the exit code."
  @spec run(map, keyword) :: non_neg_integer
  def run(%{family: :app_db} = plan, opts), do: AppDB.run(plan, opts)

  def run(%{family: :analytics} = plan, opts) do
    engine = Application.get_env(:ket, :migrate_analytics, Ket.Migrate.Analytics)

    if Code.ensure_loaded?(engine) and function_exported?(engine, :run, 2) do
      engine.run(plan, opts)
    else
      Prompt.status(:error, "ket migrate: analytics migrations are not in this build", opts)
      2
    end
  end
end
