defmodule Ket.Migrate do
  @moduledoc """
  The `ket migrate` engine (11 §10), called by `Ket.CLI.Migrate` with the parsed plan
  `%{from:, to:, family: :app_db | :analytics, opts:}` and the CLI options; returns the exit code (0 ok, 1 failed,
  2 usage, 3 verify mismatch). Analytics kinds (`clickhouse | duckdb | doris`) run in `Ket.Migrate.Analytics`
  (#200); app DB kinds (`turso | sqlite | postgres`) in `Ket.Migrate.AppDB` (#201).
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Boot,
      Ket.CLI,
      Ket.Config,
      Ket.Repo,
      Ket.Migrate.AppDB.Conn,
      Ket.Migrate.AppDB.Copy,
      Ket.Migrate.AppDB.Values
    ],
    exports: []

  alias Ket.Migrate.{Analytics, AppDB}

  @doc "Runs a parsed `ket migrate` plan; returns the exit code."
  @spec run(map, keyword) :: non_neg_integer
  def run(%{family: :analytics} = plan, opts), do: Analytics.run(plan, opts)
  def run(%{family: :app_db} = plan, opts), do: AppDB.run(plan, opts)
end
