defmodule Ket.Repo.Dialect do
  @moduledoc "Query macros whose SQL works on both dialect families (01 §5.3)."

  @doc """
  Top-level JSON field `key` of `field` as text; `key` must be a literal `[A-Za-z0-9_]+`.
  Not for hot paths. Only string values compare the same on both dialects (SQLite returns numbers as numbers).

      import Ket.Repo.Dialect
      from t in T, where: json_get(t.settings, "plan") == "pro"
  """
  defmacro json_get(field, key) when is_binary(key) do
    unless key =~ ~r/\A[A-Za-z0-9_]+\z/, do: raise(ArgumentError, "bad JSON key #{inspect(key)}")
    # `->>` with a plain label is jsonb on Postgres and JSON1 (SQLite >= 3.38) on libSQL
    sql = "(? ->> '#{key}')"
    quote do: fragment(unquote(sql), unquote(field))
  end
end
