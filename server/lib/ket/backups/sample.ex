defmodule Ket.Backups.Sample do
  @moduledoc """
  The sampled checksum of a backup entry (13 §5.4 `ENTRY_END.sample`): of a table's `n` rows in key order, the rows
  at the fixed quantiles `div(i * n, m)` for `i < m`, `m = min(n, 1000)` (the positions of the #200/#201 verify
  step), hashed as SHA-256 over each row's External Term Format in that order. A restore reads the target in the
  same key order and compares, without reading every row twice. `total` keeps the `n` the positions came from: in a
  fuzzy run rows can land between the count and the read, so the entry's `rows` may differ from it.
  """

  @samples 1_000

  @type t :: %{
          n: non_neg_integer,
          total: non_neg_integer,
          positions: MapSet.t(),
          seen: non_neg_integer,
          hash: term
        }

  @doc "A sampler for a table of `n` rows."
  @spec new(non_neg_integer) :: t
  def new(n) do
    m = min(n, @samples)
    positions = if m == 0, do: MapSet.new(), else: MapSet.new(0..(m - 1), &div(&1 * n, m))
    %{n: m, total: n, positions: positions, seen: 0, hash: :crypto.hash_init(:sha256)}
  end

  @doc "Feeds the next rows (in key order)."
  @spec feed(t, [list]) :: t
  def feed(s, rows) do
    {hash, seen} =
      Enum.reduce(rows, {s.hash, s.seen}, fn row, {h, i} ->
        h =
          if MapSet.member?(s.positions, i),
            do: :crypto.hash_update(h, :erlang.term_to_binary(row)),
            else: h

        {h, i + 1}
      end)

    %{s | hash: hash, seen: seen}
  end

  @doc ~s(The `sample` map of `ENTRY_END`: `%{"n" => rows sampled, "total" => rows the positions came from, "sha256" => "sha256:<hex>"}`.)
  @spec finish(t) :: map
  def finish(s),
    do: %{
      "n" => s.n,
      "total" => s.total,
      "sha256" => "sha256:" <> Base.encode16(:crypto.hash_final(s.hash), case: :lower)
    }

  @doc """
  A lazy stream of `{:rows, rows}` items over `pages` (an enumerable of row lists) that feeds a sampler of `n` rows
  and stores its result under `key` in the calling process when the stream ends; `result/1` reads it (the entry's
  `end_meta` function runs in the same process right after the data).
  """
  @spec stream(Enumerable.t(), non_neg_integer, term) :: Enumerable.t()
  def stream(pages, n, key) do
    Stream.transform(
      pages,
      fn -> new(n) end,
      fn rows, s -> {[{:rows, rows}], feed(s, rows)} end,
      fn s -> Process.put({__MODULE__, key}, %{rows: s.seen, sample: finish(s)}) end
    )
  end

  @doc "What `stream/3` stored for `key`: `%{rows, sample}` (rows 0 and an empty sample when it never ran)."
  @spec result(term) :: map
  def result(key), do: Process.delete({__MODULE__, key}) || %{rows: 0, sample: finish(new(0))}
end
