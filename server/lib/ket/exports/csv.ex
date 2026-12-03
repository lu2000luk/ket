defmodule Ket.Exports.Csv do
  @moduledoc """
  CSV of a shaped table (15 §6.1): RFC 4180, UTF-8, a header row, CRLF line ends. Times (`type: "time"`, epoch
  seconds) are ISO 8601 in the export zone, numbers unformatted, text cells starting with `= + - @`, tab or CR
  defused with a leading `'` (OWASP CSV injection; numbers stay as they are). `Ket.Insights.SQL.download/3` writes
  its CSV here too.
  """

  @typedoc "A column name, or a shaped column (`name`, `type`) from the render worker's table."
  @type column :: String.t() | %{required(String.t()) => term()}

  @doc "The CSV text of `columns` and `rows`; `zone` (default UTC) names the zone of time columns."
  @spec encode([column()], [list()], String.t()) :: binary()
  def encode(columns, rows, zone \\ "UTC") do
    types = Enum.map(columns, &type/1)
    head = line(Enum.map(columns, &cell({name(&1), nil}, zone)))

    body =
      Enum.map(rows, fn row -> row |> Enum.zip(types) |> Enum.map(&cell(&1, zone)) |> line() end)

    IO.iodata_to_binary([head | body])
  end

  @doc "`v` with a leading `'` when a spreadsheet would run it as a formula; numeric text stays as it is."
  @spec defuse(String.t()) :: String.t()
  def defuse(v) do
    if v =~ ~r/\A[=+\-@\t\r]/ and not (v =~ ~r/\A[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?\z/),
      do: "'" <> v,
      else: v
  end

  @doc "An ISO 8601 time of epoch seconds `ts` in `zone` (UTC when the zone is unknown)."
  @spec iso(number(), String.t()) :: String.t()
  def iso(ts, zone) do
    dt =
      if is_integer(ts),
        do: DateTime.from_unix!(ts),
        else: DateTime.from_unix!(round(ts * 1000), :millisecond)

    case DateTime.shift_zone(dt, zone) do
      {:ok, z} -> DateTime.to_iso8601(z)
      _ -> DateTime.to_iso8601(dt)
    end
  end

  defp name(%{"name" => n}), do: to_string(n)
  defp name(n), do: to_string(n)

  defp type(%{"type" => t}), do: t
  defp type(_), do: nil

  defp cell({nil, _}, _zone), do: ""
  defp cell({v, "time"}, zone) when is_number(v), do: iso(v, zone)
  defp cell({v, _}, _zone) when is_binary(v), do: esc(defuse(v))
  defp cell({v, _}, _zone) when is_float(v), do: :erlang.float_to_binary(v, [:short])
  defp cell({v, _}, _zone) when is_number(v) or is_boolean(v), do: to_string(v)
  defp cell({v, _}, _zone), do: esc(Jason.encode!(v))

  defp line(cells), do: [Enum.intersperse(cells, ","), "\r\n"]

  defp esc(v) do
    if String.contains?(v, [",", "\"", "\n", "\r"]),
      do: "\"" <> String.replace(v, "\"", "\"\"") <> "\"",
      else: v
  end
end
