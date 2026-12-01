defmodule Ket.DuckDBFixture do
  @moduledoc false
  use Boundary, check: [in: false, out: false]

  # A DuckDB owner on a fresh temp file, migrated with the real migrations (11 §8: "a temp file per test").
  alias Ket.Analytics.DuckDB
  alias Ket.Analytics.DuckDB.{Migrator, Owner}

  def start(opts \\ []) do
    id = Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    dir = Path.join(System.tmp_dir!(), "ket_duck_#{id}")
    path = Path.join(dir, "analytics.duckdb")
    name = Keyword.get(opts, :name, :"ket_duck_#{id}")

    ExUnit.Callbacks.start_supervised!(
      {Owner, name: name, path: path, threads: 2, memory_limit: "1GB", single_node_check: false}
    )

    applied = Owner.write(name, &Migrator.run(&1, database: "ket"))

    if not is_list(applied) or applied == [],
      do: raise("DuckDB migrations failed: #{inspect(applied)}")

    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(dir) end)
    %{duck: name, duck_path: path, duck_dir: dir}
  end

  @doc "The rows of a statement on the owner (raises on error); a fixture write goes through the owner's writer."
  def q(owner, sql, params \\ %{}) do
    write = Regex.match?(~r/\A\s*(INSERT|UPDATE|DELETE)\b/i, sql)
    {:ok, r} = DuckDB.query({sql, params}, conn: owner, write: write)
    r.rows
  end

  @doc "Points `Ket.Analytics` at DuckDB for the rest of the test (restored on exit)."
  def use_duckdb do
    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :analytics_db, :duckdb))
    ExUnit.Callbacks.on_exit(fn -> Application.put_env(:ket, :boot, boot) end)
  end
end
