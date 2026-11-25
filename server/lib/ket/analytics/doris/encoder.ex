defmodule Ket.Analytics.Doris.Encoder do
  @moduledoc """
  Rows to Stream Load JSON lines (11 §4.4): one object per row, `{"c0": …, "c1": …}\\n`, keys by column position
  (the load maps them to column names with `jsonpaths` and `columns`), values in the Doris form of the logical
  (ClickHouse-named) type: UUIDs as lowercase canonical text, `FixedString` as lowercase hex, enums as their names,
  `DateTime64` with milliseconds, `IPv6` as text, maps and arrays as JSON. A value that cannot be written raises
  `ArgumentError` (the batcher counts the row as `encode_failed`).
  """
  alias Ket.Analytics.Dialect.Doris, as: Dialect

  @doc "One JSON line per row (iodata), values encoded by `types` (one logical type per column)."
  @spec encode([list], [String.t()]) :: iodata
  def encode(rows, types) do
    keys = types |> Enum.with_index() |> Enum.map(fn {t, i} -> {~s("c#{i}":), parse(t)} end)
    Enum.map(rows, &line(&1, keys))
  end

  defp line(row, keys) do
    # a short row would load NULLs into its missing trailing columns; fail like RowBinary does
    if length(row) != length(keys),
      do: raise(ArgumentError, "row has #{length(row)} values for #{length(keys)} columns")

    fields =
      row
      |> Enum.zip(keys)
      |> Enum.map(fn {v, {key, type}} -> [key | json(v, type)] end)
      |> Enum.intersperse(",")

    IO.iodata_to_binary(["{", fields, "}\n"])
  end

  @doc "The 16-byte `env_id` (always the first column, `c0`) of one encoded row."
  @spec row_env(binary) :: binary
  def row_env(<<"{\"c0\":\"", uuid::binary-36, _::binary>>) do
    {:ok, bin} = Ecto.UUID.dump(uuid)
    bin
  end

  def row_env(_), do: <<0::128>>

  @doc "The JSON paths of `n` encoded columns, for the Stream Load `jsonpaths` header."
  @spec jsonpaths(non_neg_integer) :: String.t()
  def jsonpaths(n), do: Jason.encode!(for(i <- 0..(n - 1)//1, do: "$.c#{i}"))

  # -- types: parsed once per call

  defp parse("Nullable(" <> rest), do: {:nullable, parse(unwrap(rest))}
  defp parse("LowCardinality(" <> rest), do: parse(unwrap(rest))
  defp parse("Array(" <> rest), do: {:array, parse(unwrap(rest))}
  defp parse("Map(" <> rest), do: {:map, rest |> unwrap() |> map_value() |> parse()}
  defp parse("UUID"), do: :uuid
  defp parse("FixedString" <> _), do: :hex
  defp parse("Enum8(" <> rest), do: {:enum, enum_names(unwrap(rest))}
  defp parse("DateTime64" <> _), do: :datetime_ms
  defp parse("DateTime" <> _), do: :datetime
  defp parse("Date" <> _), do: :date
  defp parse("IPv6"), do: :ipv6
  defp parse("Bool"), do: :bool
  defp parse("JSON" <> _), do: :json
  defp parse(_), do: :plain

  defp unwrap(rest), do: binary_part(rest, 0, byte_size(rest) - 1)

  # "LowCardinality(String), UInt16" -> "UInt16"
  defp map_value(args), do: args |> split_top() |> List.last()

  defp split_top(s) do
    {parts, cur, _} =
      for <<c <- s>>, reduce: {[], "", 0} do
        {ps, cur, 0} when c == ?, -> {[String.trim(cur) | ps], "", 0}
        {ps, cur, d} when c == ?( -> {ps, cur <> "(", d + 1}
        {ps, cur, d} when c == ?) -> {ps, cur <> ")", d - 1}
        {ps, cur, d} -> {ps, cur <> <<c>>, d}
      end

    Enum.reverse([String.trim(cur) | parts])
  end

  defp enum_names(defs) do
    for part <- split_top(defs), into: %{} do
      [name, n] = String.split(part, "=", parts: 2)
      {n |> String.trim() |> String.to_integer(), name |> String.trim() |> String.trim("'")}
    end
  end

  # -- values

  defp json(nil, _), do: "null"
  defp json(v, {:nullable, t}), do: json(v, t)

  defp json(list, {:array, t}) when is_list(list),
    do: ["[", list |> Enum.map(&json(&1, t)) |> Enum.intersperse(","), "]"]

  defp json(%{} = map, {:map, t}) when not is_struct(map) do
    pairs =
      for {k, v} <- Enum.sort(map), do: [Jason.encode_to_iodata!(to_string(k)), ":" | json(v, t)]

    ["{", Enum.intersperse(pairs, ","), "}"]
  end

  defp json(list, {:map, t}) when is_list(list), do: json(Map.new(list), {:map, t})
  defp json(<<_::128>> = bin, :uuid), do: [?", Dialect.uuid(bin), ?"]
  defp json(<<_::binary-36>> = s, :uuid), do: Jason.encode_to_iodata!(String.downcase(s))
  defp json(bin, :hex) when is_binary(bin), do: [?", Base.encode16(bin, case: :lower), ?"]

  defp json(n, {:enum, names}) when is_integer(n),
    do: Jason.encode_to_iodata!(Map.fetch!(names, n))

  defp json(name, {:enum, _}) when is_binary(name), do: Jason.encode_to_iodata!(name)
  defp json(v, :datetime_ms), do: [?", datetime(v, 3), ?"]
  defp json(v, :datetime), do: [?", datetime(v, 0), ?"]
  defp json(%Date{} = d, :date), do: [?", Date.to_iso8601(d), ?"]
  defp json(%DateTime{} = t, :date), do: json(DateTime.to_date(t), :date)
  defp json(%NaiveDateTime{} = t, :date), do: json(NaiveDateTime.to_date(t), :date)

  defp json(n, :date) when is_integer(n),
    do: [?", Date.to_iso8601(Date.add(~D[1970-01-01], n)), ?"]

  defp json(ip, :ipv6) when is_tuple(ip), do: [?", ip |> :inet.ntoa() |> to_string(), ?"]
  defp json(<<_::128>> = bin, :ipv6), do: json(List.to_tuple(for(<<w::16 <- bin>>, do: w)), :ipv6)
  defp json(s, :ipv6) when is_binary(s), do: Jason.encode_to_iodata!(s)
  defp json(b, :bool) when is_boolean(b), do: to_string(b)
  defp json(n, :bool) when n in [0, 1], do: to_string(n == 1)
  # the writers pass JSON text; Doris parses a JSON string into a VARIANT column
  defp json(v, :json) when is_binary(v), do: Jason.encode_to_iodata!(v)
  defp json(%{} = v, :json), do: Jason.encode_to_iodata!(Jason.encode!(v))
  defp json(true, :plain), do: "1"
  defp json(false, :plain), do: "0"
  defp json(n, _) when is_integer(n), do: Integer.to_string(n)
  defp json(f, _) when is_float(f), do: Jason.encode_to_iodata!(f)
  defp json(%Decimal{} = d, _), do: [?", Decimal.to_string(d, :normal), ?"]
  defp json(s, _) when is_binary(s), do: Jason.encode_to_iodata!(s)
  defp json(a, _) when is_atom(a), do: Jason.encode_to_iodata!(Atom.to_string(a))
  defp json(v, type), do: raise(ArgumentError, "cannot write #{inspect(v)} as #{inspect(type)}")

  defp datetime(%DateTime{} = t, p),
    do: t |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_naive() |> datetime(p)

  defp datetime(%NaiveDateTime{} = t, 0), do: Calendar.strftime(t, "%Y-%m-%d %H:%M:%S")

  defp datetime(%NaiveDateTime{microsecond: {us, _}} = t, 3) do
    ms = us |> div(1000) |> Integer.to_string() |> String.pad_leading(3, "0")
    Calendar.strftime(t, "%Y-%m-%d %H:%M:%S") <> "." <> ms
  end

  defp datetime(ms, p) when is_integer(ms),
    do: ms |> DateTime.from_unix!(:millisecond) |> datetime(p)
end
