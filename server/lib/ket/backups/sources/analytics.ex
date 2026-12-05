defmodule Ket.Backups.Sources.Analytics do
  @moduledoc """
  The analytics section of a backup (13 §3.2, §3.5, §4 step 3), read through the #200 reader
  (`Ket.Analytics.Migrate`) on the node's own pools.

    * **`logical`** (default): every base table as row batches in key order (ClickHouse `FINAL`, no tombstones),
      then every rollup as finalized values (one row per key, the 11 §10.4 reseed form), so a restore rebuilds
      or reseeds them on any backend. A scoped backup reads `env_id IN (envs of the scope)`; a table without
      `env_id` is left out of scoped backups.
    * **`native`** (instance scope, ClickHouse and Doris): the backend's own snapshot goes to the destination
      (`BACKUP DATABASE … TO S3(…)`, Doris `BACKUP SNAPSHOT` into a repository on it); the `.ketbak` file records
      where (`native_sql/4`). It needs an S3-compatible destination (#252).
    * **`skip`**: nothing.

  The run holds `analytics.freeze` (#200) while this section is read and lifts it right after; when the write-ahead
  log reaches 50 % of `KET_WAL_MAX_BYTES` first, it lifts the freeze early, keeps reading and marks the backup
  `consistency: "fuzzy"`. Every `ENTRY_END` carries the sampled checksum (`Ket.Backups.Sample`).
  """

  alias Ket.Analytics.{Migrate, Schema}
  alias Ket.Backups.Sample
  alias Ket.Ingest.WAL.Log

  @fuzzy_fill 0.5

  @doc """
  The entries of the section (lazy). `ctx`: `%{side, env_ids (:all | [raw id]), mode, state, release, wal_fill}`;
  `release.(reason | nil)` lifts the run's freeze (nil: the section ended), `state` is the run's `Ket.Backups.Run`
  agent.
  """
  @spec entries(map) :: Enumerable.t()
  def entries(%{mode: "logical"} = ctx) do
    env_ids = if ctx.env_ids == :all, do: nil, else: ctx.env_ids
    scoped? = env_ids != nil

    tables =
      for(t <- Migrate.base_tables(), not scoped? or env?(t), do: {:base, t}) ++
        for t <- Migrate.rollup_tables(), not scoped? or env?(t), do: {:finalized, t}

    Stream.concat(
      Stream.map(tables, &entry(ctx, &1, env_ids)),
      Stream.flat_map([:end], fn _ ->
        ctx.release.(nil)
        []
      end)
    )
  end

  def entries(_ctx), do: []

  defp env?(table), do: "env_id" in Schema.columns(table)

  defp entry(ctx, {form, table}, env_ids) do
    side = ctx.side
    path = "analytics/" <> table

    {columns, pages, n} =
      case form do
        :base ->
          cols = Enum.zip_with(Schema.columns(table), Schema.types(table), &%{name: &1, type: &2})
          {cols, Migrate.pages(side, table, env_ids: env_ids), Migrate.rows(side, table, env_ids)}

        :finalized ->
          cols = Enum.map(Migrate.final_columns(table), &%{name: &1})

          {cols, Migrate.final_pages(side, table, env_ids: env_ids),
           Migrate.final_rows(side, table, env_ids)}
      end

    %{
      begin: %{
        path: path,
        source: "analytics",
        table: table,
        form: to_string(form),
        backend: to_string(side.kind),
        columns: columns,
        schemaVersion: Ket.Analytics.schema_version(),
        codec: "etf"
      },
      data: pages |> Stream.each(fn _ -> check_wal(ctx) end) |> Sample.stream(n, path),
      end_meta: fn -> Sample.result(path) end
    }
  end

  # the WAL keeps accepting while frozen: past half its cap, ingest would start shedding first
  defp check_wal(ctx) do
    if ctx.wal_fill.() >= @fuzzy_fill,
      do:
        ctx.release.(
          "the write-ahead log reached 50 % of KET_WAL_MAX_BYTES during the analytics read"
        )
  end

  @doc "How full the ingest write-ahead log is, 0.0..1.0 (0.0 when it is not running on this node)."
  @spec wal_fill() :: float
  def wal_fill do
    max = Application.get_env(:ket, :boot, [])[:wal_max_bytes] || 20 * 1024 * 1024 * 1024

    case Log.oldest() do
      nil -> 0.0
      pos -> Log.bytes_between(pos) / max
    end
  rescue
    _ -> 0.0
  catch
    :exit, _ -> 0.0
  end

  # --- native snapshots ---------------------------------------------------------------------------------------------

  @doc """
  The statements of a `native` analytics snapshot of `db` into `target` (`%{url: "https://host/bucket/prefix",
  access_key_id, secret_access_key, region}`), for backup `id`. ClickHouse: one `BACKUP DATABASE`. Doris: a
  repository on the destination (created once, `ket_backups`), then `BACKUP SNAPSHOT`. The statements hold the
  credentials: never log them.
  """
  @spec native_sql(:clickhouse | :doris, String.t(), map, String.t()) :: [String.t()]
  def native_sql(:clickhouse, db, target, id) do
    url = String.trim_trailing(target.url, "/") <> "/#{id}.native/"

    [
      "BACKUP DATABASE `#{ident(db)}` TO S3(#{str(url)}, #{str(target.access_key_id)}, " <>
        "#{str(target.secret_access_key)})"
    ]
  end

  def native_sql(:doris, db, target, id) do
    %URI{host: host, path: path, scheme: scheme} = URI.parse(target.url)
    location = "s3://" <> (path |> to_string() |> String.trim("/"))

    props = [
      {"s3.endpoint", "#{scheme}://#{host}"},
      {"s3.region", target[:region] || "us-east-1"},
      {"s3.access_key", target.access_key_id},
      {"s3.secret_key", target.secret_access_key},
      {"use_path_style", "true"}
    ]

    [
      "CREATE REPOSITORY IF NOT EXISTS `ket_backups` WITH S3 ON LOCATION #{dq(location)} PROPERTIES (" <>
        Enum.map_join(props, ", ", fn {k, v} -> "#{dq(k)} = #{dq(v)}" end) <> ")",
      "BACKUP SNAPSHOT `#{ident(db)}`.`#{ident(id)}` TO `ket_backups`"
    ]
  end

  @doc """
  Runs a native snapshot on the side's backend (`exec` runs one statement; default the backend's write pool).
  Returns the manifest's `native` record: `%{backend, location, version}`.
  """
  @spec native(Migrate.side(), map, String.t(), (String.t() -> :ok | {:error, term}) | nil) ::
          {:ok, map} | {:error, Ket.Error.t()}
  def native(side, target, id, exec \\ nil) do
    db = side.backend.database(side.boot)

    exec =
      exec ||
        fn sql -> side.backend.query({sql, %{}}, conn: :write, raw: true, timeout: :infinity) end

    statements = native_sql(side.kind, db, target, id)

    if Enum.all?(statements, &(not match?({:error, _}, safe(exec, &1)))) do
      location =
        if side.kind == :clickhouse,
          do: String.trim_trailing(target.url, "/") <> "/#{id}.native/",
          else: "ket_backups:#{id}"

      {:ok,
       %{
         backend: to_string(side.kind),
         location: location,
         version: Ket.Analytics.schema_version()
       }}
    else
      # the error text may echo the statement (credentials): never pass it on
      {:error, Ket.Error.new(:unavailable, "the native #{side.kind} snapshot failed")}
    end
  end

  # a raise carries the statement (credentials) in its message: the same sanitised error as an `{:error, _}`
  defp safe(exec, sql) do
    exec.(sql)
  rescue
    _ -> {:error, :raised}
  catch
    :exit, _ -> {:error, :exit}
  end

  defp str(v), do: "'" <> String.replace(to_string(v), ["\\", "'"], &("\\" <> &1)) <> "'"
  defp dq(v), do: ~s(") <> String.replace(to_string(v), ["\\", ~s(")], &("\\" <> &1)) <> ~s(")
  defp ident(v), do: String.replace(to_string(v), "`", "")
end
