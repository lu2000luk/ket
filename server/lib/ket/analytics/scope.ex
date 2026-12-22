defmodule Ket.Analytics.Scope do
  @moduledoc """
  A per-share view of one environment (21 §9.1): which tables of it may be read and, per table, a row filter the
  backend itself applies. ClickHouse and Doris hold it as database users with row policies, DuckDB as schemas of
  filtered views (`Ket.Analytics.scope_ensure/2`).

  `%{key, env_id, tables}`: `key` is 16 hex digits naming the owner (one per share and environment), `env_id` the
  environment UUID, `tables` the readable tables, each with `nil` or a boolean SQL expression over its columns.

  Every object name ends in `hex/2`: the key, then a hash of the content, so another filter or template is another
  set of objects and a query already running keeps the old one. `Ket.Analytics.scope_sweep/2` drops those that no
  share uses any more.

    * `ket_shr_<hex>`: the SQL editor's views (`priv/<backend>/sql_views/env.sql`), only the ones whose tables are
      readable, and the login user that may read them;
    * `ket_shri_<hex>`: the login user (DuckDB: the schema) for SQL that Ket compiles over the base tables
      (insights, telemetry reads, exports).
  """

  @type t :: %{
          key: String.t(),
          env_id: String.t(),
          tables: %{String.t() => String.t() | nil}
        }

  @type creds :: %{sql: keyword, query: keyword, database: String.t()}

  # merged ids: every view that names a user joins one of them (the env's own rows only)
  @overrides ~w(user_id_overrides user_overrides_map)
  @name ~r/\Aket_shri?_([0-9a-f]{32})\z/

  @doc "The 32 hex digits of the scope's object names. `version`: the backend's template."
  @spec hex(t, String.t()) :: String.t()
  def hex(%{key: key} = scope, version) do
    true = key =~ ~r/\A[0-9a-f]{16}\z/
    key <> hash({scope.env_id, Enum.sort(scope.tables), version})
  end

  @doc "16 hex digits of a term."
  @spec hash(term) :: String.t()
  def hash(term) do
    :crypto.hash(:sha256, :erlang.term_to_binary(term, minor_version: 2))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end

  @doc "The hex of an object name of a scope, or nil."
  @spec parse(String.t()) :: String.t() | nil
  def parse(name) do
    case Regex.run(@name, name) do
      [_, hex] -> hex
      nil -> nil
    end
  end

  @doc "The merged-id table of the backend's views."
  def overrides, do: @overrides

  @doc """
  The `CREATE VIEW` statements of an editor template that read only `tables`, as `{view, statement}` in order; the
  template's names are the environment editor's, `rename/2` makes them the scope's.
  """
  @spec views([String.t()], [String.t()]) :: [{String.t(), String.t()}]
  def views(statements, tables) do
    allowed = tables ++ @overrides

    statements
    |> Enum.reduce([], fn sql, kept ->
      with [_, name, body] <-
             Regex.run(~r/CREATE (?:OR REPLACE )?VIEW .*?ket_sql_\{env_hex\}\.(\w+)(.*)\z/s, sql),
           true <- Enum.all?(tables_of(body), &(&1 in allowed)),
           true <-
             Enum.all?(refs(body, ~r/ket_sql_\{env_hex\}\.(\w+)/), &List.keymember?(kept, &1, 0)) do
        [{name, sql} | kept]
      else
        _ -> kept
      end
    end)
    |> Enum.reverse()
  end

  # `{events}` is `events` or, in cluster mode, the distributed table over it
  defp tables_of(body),
    do: body |> String.replace("{events}", "events") |> refs(~r/\{database\}\.(\w+)/)

  defp refs(body, names),
    do: names |> Regex.scan(body, capture: :all_but_first) |> Enum.concat()

  @doc "An editor template statement with the scope's object names."
  @spec rename(String.t(), String.t()) :: String.t()
  def rename(sql, hex),
    do:
      sql
      |> String.replace("ket_sql_{env_hex}", "ket_shr_" <> hex)
      |> String.replace("ket_sqld_{env_hex}", "ket_shrd_" <> hex)

  @doc "The views a user of the scope may name: the merged ids are only for the other views."
  @spec readable([{String.t(), String.t()}]) :: [String.t()]
  def readable(views), do: for({name, _} <- views, name not in @overrides, do: name)

  @doc "Splits a template into statements, comments only dropped."
  @spec statements(String.t()) :: [String.t()]
  def statements(template) do
    template
    |> String.split(~r/;[ \t]*(?:\r?\n|$)/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 |> String.replace(~r/--.*$/m, "") |> String.trim() == ""))
  end
end
