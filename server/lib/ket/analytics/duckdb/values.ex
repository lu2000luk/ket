defmodule Ket.Analytics.DuckDB.Values do
  @moduledoc """
  Elixir values to and from DuckDB (11 §4.2, §4.4).

  Writes: `text/2` turns a value of a ClickHouse logical type (the types the writers pass, in the forms
  `Ch.RowBinary` accepts: 16-byte or text UUIDs, `DateTime`/`NaiveDateTime`, `Date`, enum names or values, IPv6
  tuples, maps and lists) into the text the appender puts in a `VARCHAR` staging column, cast to the stored type in
  SQL (`Ket.Analytics.DuckDB.Layout.cast/3`). A nil of a non-Nullable type is its zero value, as ClickHouse
  stores it; lists and maps are JSON, `FixedString` is hex.

  Reads: `decode/1` turns duckdbex results into the forms `Ch` returns where the value alone says the type
  (timestamps, dates, HUGEINT sums, maps). shortcut: UUID columns come back as text (duckdbex gives no column
  types); #194 types the insight results.
  """

  alias Ket.Analytics.DuckDB.Layout

  @zero_uuid "00000000-0000-0000-0000-000000000000"

  @doc "A converter per type: `fun(value) :: String.t() | nil` (memoized per type list)."
  @spec converters([String.t()]) :: [(term -> String.t() | nil)]
  def converters(types) do
    key = {__MODULE__, types}

    case :persistent_term.get(key, nil) do
      nil ->
        funs = Enum.map(types, &converter/1)
        :persistent_term.put(key, funs)
        funs

      funs ->
        funs
    end
  end

  @doc "The staging text of `rows` (value lists in `types` order)."
  @spec rows([list], [String.t()]) :: [[String.t() | nil]]
  def rows(rows, types) do
    funs = converters(types)
    for row <- rows, do: Enum.zip_with(funs, row, & &1.(&2))
  end

  @doc "One converter for a ClickHouse type."
  @spec converter(String.t()) :: (term -> String.t() | nil)
  def converter(type) do
    ast = ast(type)
    &text(ast, &1)
  end

  @doc false
  def ast(t) do
    case Regex.run(~r/\A(\w+)(?:\((.*)\))?\z/s, String.trim(t)) do
      [_, name, args] -> wrapped(name, args)
      [_, name] -> scalar(name)
      _ -> raise ArgumentError, "no DuckDB value for ClickHouse #{t}"
    end
  end

  defp wrapped("Nullable", inner), do: {:nullable, ast(inner)}
  defp wrapped("LowCardinality", inner), do: ast(inner)
  defp wrapped("SimpleAggregateFunction", args), do: args |> split() |> List.last() |> ast()
  defp wrapped("Array", inner), do: {:array, ast(inner)}

  defp wrapped("Map", args) do
    [k, v] = split(args)
    {:map, ast(k), ast(v)}
  end

  defp wrapped(e, args) when e in ["Enum8", "Enum16"], do: enum(args)
  defp wrapped("FixedString", n), do: {:fixed, String.to_integer(String.trim(n))}
  defp wrapped("Decimal", _), do: :float
  defp wrapped("DateTime", _tz), do: {:datetime, 0}

  defp wrapped("DateTime64", args),
    do: {:datetime, args |> split() |> hd() |> String.trim() |> String.to_integer()}

  defp wrapped(name, _), do: scalar(name)

  @scalars %{
    "UUID" => :uuid,
    "String" => :string,
    "IPv6" => :ip,
    "IPv4" => :ip,
    "Bool" => :bool,
    "Date" => :date,
    "Date32" => :date,
    "DateTime" => {:datetime, 0},
    "JSON" => :json
  }

  defp scalar("Float" <> _), do: :float
  defp scalar("Int" <> _), do: :int
  defp scalar("UInt" <> _), do: :int

  defp scalar(name),
    do: Map.get(@scalars, name) || raise(ArgumentError, "no DuckDB value for ClickHouse #{name}")

  defp enum(args) do
    map = Layout.enum_map(args)
    {:enum, map, map |> Enum.min_by(&elem(&1, 0)) |> elem(1)}
  end

  defp split(args), do: Layout.split_top(args)

  @doc false
  def text({:nullable, _}, nil), do: nil
  def text({:nullable, t}, v), do: text(t, v)

  def text(:uuid, nil), do: @zero_uuid
  def text(:uuid, <<_::128>> = b), do: uuid(b)
  def text(:uuid, s) when is_binary(s), do: s

  def text(:string, nil), do: ""
  def text(:string, s) when is_binary(s), do: s
  def text(:string, s) when is_list(s), do: IO.iodata_to_binary(s)
  def text(:string, a) when is_atom(a), do: Atom.to_string(a)

  def text({:fixed, n}, nil), do: String.duplicate("00", n)
  def text({:fixed, n}, b) when is_binary(b), do: b |> pad(n) |> Base.encode16()

  def text(:json, nil), do: "{}"
  def text(:json, s) when is_binary(s), do: s
  def text(:json, s) when is_list(s), do: IO.iodata_to_binary(s)
  def text(:json, v), do: Jason.encode!(v)

  # `{:datetime, p}`: truncated to the column's precision p, as ClickHouse stores it
  def text({:datetime, _}, nil), do: "1970-01-01 00:00:00"

  def text({:datetime, p}, %DateTime{} = d),
    do: text({:datetime, p}, d |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_naive())

  def text({:datetime, p}, %NaiveDateTime{microsecond: {us, _}} = d) do
    unit = Integer.pow(10, 6 - min(p, 6))
    NaiveDateTime.to_iso8601(%{d | microsecond: {div(us, unit) * unit, min(p, 6)}})
  end

  def text({:datetime, p}, s) when is_integer(s),
    do: s |> DateTime.from_unix!() |> then(&text({:datetime, p}, &1))

  def text({:datetime, _}, s) when is_binary(s), do: s

  def text(:date, nil), do: "1970-01-01"
  def text(:date, %Date{} = d), do: Date.to_iso8601(d)
  def text(:date, %DateTime{} = d), do: d |> DateTime.to_date() |> Date.to_iso8601()
  def text(:date, s) when is_binary(s), do: s

  def text(:ip, nil), do: "::"
  def text(:ip, t) when is_tuple(t), do: t |> :inet.ntoa() |> to_string()

  def text(:ip, <<a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>>),
    do: text(:ip, {a, b, c, d, e, f, g, h})

  def text(:ip, s) when is_binary(s), do: s

  def text(:bool, v), do: if(v in [true, 1], do: "true", else: "false")

  def text(:int, nil), do: "0"
  def text(:int, true), do: "1"
  def text(:int, false), do: "0"
  def text(:int, i) when is_integer(i), do: Integer.to_string(i)
  def text(:int, f) when is_float(f), do: f |> trunc() |> Integer.to_string()

  def text(:float, nil), do: "0"
  def text(:float, i) when is_integer(i), do: Integer.to_string(i)
  def text(:float, f) when is_float(f), do: Float.to_string(f)
  def text(:float, %Decimal{} = d), do: Decimal.to_string(d)

  def text({:enum, _m, first}, nil), do: first
  def text({:enum, m, _}, i) when is_integer(i), do: Map.fetch!(m, i)
  def text({:enum, _m, _}, s) when is_binary(s), do: s

  def text({:array, _}, nil), do: "[]"

  def text({:array, t}, list) when is_list(list),
    do: list |> Enum.map(&json(t, &1)) |> Jason.encode!()

  def text({:map, _, _}, nil), do: "{}"

  def text({:map, k, v}, m) when is_map(m) or is_list(m),
    do: m |> Map.new(fn {a, b} -> {text(k, a), json(v, b)} end) |> Jason.encode!()

  # a JSON value of an array element or map value
  defp json({:nullable, _}, nil), do: nil
  defp json({:nullable, t}, v), do: json(t, v)
  defp json(t, v) when t in [:int, :float], do: v |> then(&text(t, &1)) |> number()
  defp json(:bool, v), do: v in [true, 1]
  # nested containers stay JSON values, not JSON strings inside the JSON
  defp json({:array, _}, nil), do: []
  defp json({:array, t}, list) when is_list(list), do: Enum.map(list, &json(t, &1))
  defp json({:map, _, _}, nil), do: %{}
  defp json({:map, k, v}, m), do: Map.new(m, fn {a, b} -> {text(k, a), json(v, b)} end)
  defp json(:json, nil), do: %{}
  defp json(:json, s) when is_binary(s), do: Jason.decode!(s)
  defp json(:json, v), do: v
  defp json(t, v), do: text(t, v)

  defp number(s) do
    case Integer.parse(s) do
      {i, ""} -> i
      _ -> String.to_float(s)
    end
  end

  defp pad(b, n) when byte_size(b) >= n, do: binary_part(b, 0, n)
  defp pad(b, n), do: b <> :binary.copy(<<0>>, n - byte_size(b))

  @doc "The canonical text of a 16-byte UUID."
  @spec uuid(<<_::128>>) :: String.t()
  def uuid(<<a::binary-4, b::binary-2, c::binary-2, d::binary-2, e::binary-6>>),
    do: Enum.map_join([a, b, c, d, e], "-", &Base.encode16(&1, case: :lower))

  @doc "The 16 bytes of a UUID text."
  @spec uuid_bin(String.t()) :: <<_::128>>
  def uuid_bin(s), do: s |> String.replace("-", "") |> Base.decode16!(case: :mixed)

  @doc "A duckdbex result value in the form `Ch` returns (see the moduledoc)."
  @spec decode(term) :: term
  def decode({{y, m, d}, {h, mi, s, us}}) when is_integer(y) and is_integer(us) do
    precision = if rem(us, 1000) == 0, do: 3, else: 6
    {:ok, naive} = NaiveDateTime.new(y, m, d, h, mi, s, {us, precision})
    DateTime.from_naive!(naive, "Etc/UTC")
  end

  def decode({y, m, d} = t) when is_integer(y) and is_integer(m) and is_integer(d) do
    case Date.new(y, m, d) do
      {:ok, date} -> date
      _ -> t
    end
  end

  # a DECIMAL wider than 18 digits: duckdbex gives `{{lower, upper}, width, scale}` (its INT128 form); a float, as
  # ClickHouse's JSON gives a Decimal (`length(x) * 0.5` is DECIMAL(21,1))
  def decode({{lower, upper}, width, scale})
      when is_integer(lower) and is_integer(upper) and is_integer(width) and is_integer(scale),
      do: (upper * 18_446_744_073_709_551_616 + lower) / Integer.pow(10, scale)

  def decode({upper, lower}) when is_integer(upper) and is_integer(lower),
    do: Duckdbex.hugeint_to_integer({upper, lower})

  def decode([{k, _} | _] = pairs) when is_binary(k),
    do: Map.new(pairs, fn {a, b} -> {a, decode(b)} end)

  def decode(list) when is_list(list), do: Enum.map(list, &decode/1)
  def decode(%{} = m) when not is_struct(m), do: Map.new(m, fn {k, v} -> {k, decode(v)} end)
  def decode(v), do: v
end
