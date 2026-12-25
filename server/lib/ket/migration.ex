defmodule Ket.Migration do
  @moduledoc """
  Helpers for adapter-neutral app DB migrations (01 §5.3). One migration set runs on both dialects.

  Repo config already makes the defaults neutral: `create table(...)` gets an `id` primary key and
  `references/2` a foreign key of the ID type (`uuid` / 16-byte `BLOB`), and `timestamps()` is
  `:utc_datetime_usec` (`timestamp(6)` / ISO-8601 `TEXT`).

  Rules for the rest:

    * JSON: `add :settings, :map` (`jsonb` / `TEXT`), schema field `Ket.Types.JSON`; no array columns.
    * Enums: `enum/3` (`text` + `CHECK`), schema field `Ecto.Enum`.
    * Booleans `:boolean`; money as `:bigint` micro-units.
    * Dialect-specific SQL branches on `Ket.Repo.dialect(repo())` and both branches are tested.
  """
  use Boundary, deps: [Ket.Repo], exports: []

  import Ecto.Migration, only: [add: 3, fragment: 1, repo: 0]

  @doc "Adds an ID column that is not the primary key or a foreign key."
  def id(name, opts \\ []) do
    add(name, if(postgres?(), do: :uuid, else: :binary), opts)
  end

  @doc "Adds a `text` column restricted to `values` by an inline `CHECK` (SQLite cannot add one later)."
  def enum(name, values, opts \\ []) do
    check = "#{name} IN (#{Enum.map_join(values, ", ", &"'#{&1}'")})"

    # ecto_libsql takes a column :check option. Postgres ignores it, so there the CHECK follows the default (a type
    # atom would end at 255 characters, which a long list of values passes).
    if postgres?() do
      default = if d = opts[:default], do: "'#{d}'", else: "NULL"
      add(name, :text, Keyword.put(opts, :default, fragment("#{default} CHECK (#{check})")))
    else
      add(name, :text, [check: check] ++ opts)
    end
  end

  defp postgres?, do: Ket.Repo.dialect(repo()) == :postgres
end
