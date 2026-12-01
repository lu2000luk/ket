defmodule Ket.Repo.Page do
  @moduledoc """
  Cursor pagination for list Ops (01 §9.4): input `limit` (1..200) and `after` (the `next` of the previous page),
  output `next`: an opaque cursor of the page's last row, `nil` when no row follows.

  The cursor is base64url JSON of the last row's sort values, so a page is a keyset seek: rows inserted or
  deleted meanwhile neither repeat nor shift the following pages. `query/4` seeks in the app DB, `list/4` in a
  bounded list already in memory (flags, User Store entries).
  """
  import Ecto.Query, only: [from: 2, dynamic: 2, where: 2]

  alias Ket.Error

  @max 200
  @default 50

  @type page :: {[term()], String.t() | nil}

  @doc """
  The page of `queryable` (no `order_by` of its own) in `order` (Ecto keyword order on its schema's fields, ending
  with a unique one, e.g. `[asc: :inserted_at, asc: :id]`).
  """
  @spec query(Ecto.Queryable.t(), keyword(atom()), pos_integer() | nil, String.t() | nil) ::
          {:ok, page()} | {:error, Error.t()}
  def query(queryable, order, limit, cursor) do
    q = Ecto.Queryable.to_query(queryable)
    {_, schema} = q.from.source
    limit = limit(limit)

    with {:ok, values} <- decode(cursor, Enum.map(order, &schema.__schema__(:type, elem(&1, 1)))) do
      q = from(r in q, order_by: ^order, limit: ^(limit + 1))
      q = if values, do: where(q, ^seek(Enum.zip(order, values))), else: q

      {:ok,
       split(Ket.Repo.all(q), limit, fn r -> Enum.map(order, &Map.fetch!(r, elem(&1, 1))) end)}
    end
  end

  @doc "The page of `rows` sorted by `key` (a unique, JSON-encodable sort key)."
  @spec list([term()], (term() -> term()), pos_integer() | nil, String.t() | nil) ::
          {:ok, page()} | {:error, Error.t()}
  def list(rows, key, limit, cursor) do
    limit = limit(limit)

    with {:ok, after_key} <- decode(cursor, [:any]) do
      rows = Enum.sort_by(rows, key)
      rows = if after_key, do: Enum.drop_while(rows, &(key.(&1) <= hd(after_key))), else: rows
      {:ok, split(Enum.take(rows, limit + 1), limit, &[key.(&1)])}
    end
  end

  @doc "`query/4` plus the number of rows of `queryable` over all pages: `{:ok, {rows, next, total}}`."
  @spec counted(Ecto.Queryable.t(), keyword(atom()), pos_integer() | nil, String.t() | nil) ::
          {:ok, {[term()], String.t() | nil, non_neg_integer()}} | {:error, Error.t()}
  def counted(queryable, order, limit, cursor) do
    with {:ok, {rows, next}} <- query(queryable, order, limit, cursor),
         do: {:ok, {rows, next, Ket.Repo.aggregate(queryable, :count)}}
  end

  @doc """
  `queryable` narrowed to the rows where one of the text `fields` (of the first binding) contains `q`, ignoring
  ASCII case; a nil or blank `q` keeps every row. `%`, `_` and backslashes in `q` match themselves.
  """
  @spec search(Ecto.Queryable.t(), [atom()], String.t() | nil) :: Ecto.Query.t()
  def search(queryable, fields, q) do
    case needle(q) do
      nil ->
        Ecto.Queryable.to_query(queryable)

      n ->
        pattern = "%" <> String.replace(n, ~r/[\\%_]/, "\\\\\\0") <> "%"

        any =
          Enum.reduce(fields, dynamic([_r], false), fn f, acc ->
            dynamic(
              [r],
              ^acc or
                fragment("lower(coalesce(?, '')) LIKE ? ESCAPE '\\'", field(r, ^f), ^pattern)
            )
          end)

        where(queryable, ^any)
    end
  end

  @doc "Whether one of `texts` (nils skipped) contains `q`, ignoring case; a nil or blank `q` matches everything."
  @spec matches?(String.t() | nil, [String.t() | nil]) :: boolean()
  def matches?(q, texts) do
    case needle(q) do
      nil -> true
      n -> Enum.any?(texts, &(is_binary(&1) and String.contains?(String.downcase(&1), n)))
    end
  end

  defp needle(q) when is_binary(q) do
    case String.trim(q) do
      "" -> nil
      t -> String.downcase(t)
    end
  end

  defp needle(_), do: nil

  defp limit(nil), do: @default
  defp limit(n), do: n |> min(@max) |> max(1)

  defp split(rows, limit, values) do
    if length(rows) > limit do
      page = Enum.take(rows, limit)
      {page, encode(values.(List.last(page)))}
    else
      {rows, nil}
    end
  end

  defp encode(values), do: values |> Jason.encode!() |> Base.url_encode64(padding: false)

  defp decode(nil, _types), do: {:ok, nil}

  defp decode(cursor, types) when is_binary(cursor) do
    with {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, values} when is_list(values) and length(values) == length(types) <-
           Jason.decode(json),
         {:ok, cast} <- cast(Enum.zip(types, values)) do
      {:ok, cast}
    else
      _ -> {:error, Error.new(:invalid_input, "after is not a cursor from this list")}
    end
  end

  defp cast(pairs) do
    Enum.reduce_while(Enum.reverse(pairs), {:ok, []}, fn
      {:any, v}, {:ok, acc} ->
        {:cont, {:ok, [v | acc]}}

      {type, v}, {:ok, acc} ->
        case Ecto.Type.cast(type, v) do
          {:ok, c} when not is_nil(c) -> {:cont, {:ok, [c | acc]}}
          _ -> {:halt, :error}
        end
    end)
  end

  # (a, b, c) after (x, y, z) in mixed directions: a > x or (a = x and (b > y or (b = y and c > z)))
  defp seek(pairs) do
    pairs
    |> Enum.reverse()
    |> Enum.reduce(nil, fn {{dir, f}, v}, acc ->
      past =
        if dir in [:desc, :desc_nulls_last, :desc_nulls_first],
          do: dynamic([r], field(r, ^f) < ^v),
          else: dynamic([r], field(r, ^f) > ^v)

      if acc, do: dynamic([r], ^past or (field(r, ^f) == ^v and ^acc)), else: past
    end)
  end
end
