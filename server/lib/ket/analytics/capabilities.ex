defmodule Ket.Analytics.Capabilities do
  @moduledoc """
  What an analytics backend can do (11 §3.3). Code branches on these flags, never on the backend name.

  Added (track I, #194): `body_input` - a statement can read rows sent in the request body (ClickHouse
  `input()`, so a long id list never goes into a URL); without it such lists are an array parameter.
  """
  defstruct [
    :name,
    cluster: false,
    native_ttl: true,
    insert_dedup: :token,
    rollups: :mv,
    uniq_state: :sketch,
    delete_predicate: :any,
    update: :mutation,
    physical_purge: :mask,
    fold: :native,
    canon: :udf,
    editor_isolation: :db_users,
    server_export: [],
    sample: :sample_clause,
    async_query: true,
    body_input: false
  ]

  @type t :: %__MODULE__{
          name: :clickhouse | :duckdb | :doris,
          cluster: boolean,
          native_ttl: boolean | :partial,
          insert_dedup: :token | :token_table | :label,
          rollups: :mv | :writer,
          uniq_state: :sketch | :exploded | :hll,
          delete_predicate: :any | :key_only,
          update: :mutation | :sync,
          physical_purge: :mask | :rewrite | :compaction,
          fold: :native | :udaf,
          canon: :udf | :macro | :join,
          editor_isolation: :db_users | :parse_tree,
          server_export: [:s3 | :azure | :url | :file],
          sample: :sample_clause | :hash_predicate,
          async_query: boolean,
          body_input: boolean
        }

  @doc "The capabilities as a JSON-friendly map (health, instance settings)."
  @spec to_map(t) :: map
  def to_map(%__MODULE__{} = c), do: Map.from_struct(c)
end
