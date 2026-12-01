defmodule Ket.Migrate do
  @moduledoc """
  The `ket migrate` engine (11 §10), called by `Ket.CLI.Migrate` with the parsed plan
  `%{from:, to:, family: :app_db | :analytics, opts:}` and the CLI options; returns the exit code (0 ok, 1 failed,
  2 usage, 3 verify mismatch). Analytics kinds (`clickhouse | duckdb | doris`) run in `Ket.Migrate.Analytics`
  (#200); app DB kinds (`turso | sqlite | postgres`) in `Ket.Migrate.AppDB` (#201) when that module is in the build
  (`config :ket, :migrate_app_db` names another module in tests).
  """
  use Boundary, deps: [Ket.Analytics, Ket.CLI, Ket.Repo], exports: []

  alias Ket.CLI.Prompt

  @doc "Runs a parsed `ket migrate` plan; returns the exit code."
  @spec run(map, keyword) :: non_neg_integer
  def run(%{family: :analytics} = plan, opts), do: Ket.Migrate.Analytics.run(plan, opts)

  def run(%{family: :app_db} = plan, opts) do
    engine = Application.get_env(:ket, :migrate_app_db, Ket.Migrate.AppDB)

    if Code.ensure_loaded?(engine) and function_exported?(engine, :run, 2) do
      engine.run(plan, opts)
    else
      Prompt.status(:error, "ket migrate: app DB migrations are not in this build", opts)
      2
    end
  end
end
