defmodule Ket.AdSpend.Files do
  @moduledoc """
  Spend files (22 §9.3, §9.6): CSV (RFC 4180, quoted fields with newlines, `,` `;` or tab detected from the header
  line unless the map sets `delimiter`) and XLSX (the first worksheet, shared and inline strings, numbers; date
  cells as Excel serials), read into string-keyed rows for `Ket.AdSpend.Rows` through a column map.

  A column map is `%{"preset" => name, "fields" => %{field => %{"column" => header} | %{"const" => value}},
  "decimal" => "." | ",", "date_format" => fmt}`: `fields` override the preset's. Headers match case-insensitively;
  a header ending in `*` matches by prefix (Meta's `Amount spent (EUR)`). The header row is the first of the first
  20 rows holding the date column (platform exports put a title and a date range above it); rows whose date cell
  is empty or `Total…` are skipped. Date formats: `YYYY-MM-DD` (default), `MM/DD/YYYY`, `DD/MM/YYYY`,
  `DD.MM.YYYY`, `YYYY/MM/DD`, `YYYYMMDD`. Numbers drop the other separator, spaces, currency signs and `%`; `--`
  and empty read as 0.

  Presets for the platforms' own exports (column names as of 2026-12, **[verify]** against fresh exports):
  `google_ads`, `meta_ads`, `linkedin_ads`, `tiktok_ads`, `microsoft_ads`, `reddit_ads`.
  """

  @fields ~w(date spend currency platform account_id campaign_id campaign_name ad_group_id ad_group_name ad_id
    impressions clicks platform_conversions platform_conversion_value utm_source utm_medium utm_campaign
    utm_content utm_term)
  @numeric ~w(spend impressions clicks platform_conversions platform_conversion_value)
  @formats ~w(YYYY-MM-DD MM/DD/YYYY DD/MM/YYYY DD.MM.YYYY YYYY/MM/DD YYYYMMDD)
  @max_rows 1_000_000

  @presets %{
    "google_ads" => %{
      "fields" => %{
        "date" => %{"column" => "Day"},
        "campaign_name" => %{"column" => "Campaign"},
        "campaign_id" => %{"column" => "Campaign ID"},
        "ad_group_name" => %{"column" => "Ad group"},
        "ad_group_id" => %{"column" => "Ad group ID"},
        "currency" => %{"column" => "Currency code"},
        "spend" => %{"column" => "Cost"},
        "impressions" => %{"column" => "Impr."},
        "clicks" => %{"column" => "Clicks"},
        "platform_conversions" => %{"column" => "Conversions"},
        "platform_conversion_value" => %{"column" => "Conv. value"},
        "platform" => %{"const" => "google_ads"}
      }
    },
    "meta_ads" => %{
      "fields" => %{
        "date" => %{"column" => "Reporting starts"},
        "campaign_name" => %{"column" => "Campaign name"},
        "campaign_id" => %{"column" => "Campaign ID"},
        "ad_group_name" => %{"column" => "Ad set name"},
        "ad_group_id" => %{"column" => "Ad set ID"},
        "ad_id" => %{"column" => "Ad ID"},
        "currency" => %{"column" => "Currency"},
        "spend" => %{"column" => "Amount spent*"},
        "impressions" => %{"column" => "Impressions"},
        "clicks" => %{"column" => "Link clicks"},
        "platform_conversions" => %{"column" => "Purchases"},
        "platform_conversion_value" => %{"column" => "Purchases conversion value"},
        "platform" => %{"const" => "meta_ads"}
      }
    },
    "linkedin_ads" => %{
      "date_format" => "MM/DD/YYYY",
      "fields" => %{
        "date" => %{"column" => "Start Date (in UTC)"},
        "campaign_name" => %{"column" => "Campaign Group Name"},
        "campaign_id" => %{"column" => "Campaign Group ID"},
        "ad_group_name" => %{"column" => "Campaign Name"},
        "ad_group_id" => %{"column" => "Campaign ID"},
        "currency" => %{"column" => "Currency"},
        "spend" => %{"column" => "Total Spent"},
        "impressions" => %{"column" => "Impressions"},
        "clicks" => %{"column" => "Clicks"},
        "platform_conversions" => %{"column" => "Conversions"},
        "platform_conversion_value" => %{"column" => "Total Conversion Value"},
        "platform" => %{"const" => "linkedin_ads"}
      }
    },
    "tiktok_ads" => %{
      "fields" => %{
        "date" => %{"column" => "By Day"},
        "campaign_name" => %{"column" => "Campaign name"},
        "campaign_id" => %{"column" => "Campaign ID"},
        "ad_group_name" => %{"column" => "Ad group name"},
        "ad_group_id" => %{"column" => "Ad group ID"},
        "currency" => %{"column" => "Currency"},
        "spend" => %{"column" => "Cost"},
        "impressions" => %{"column" => "Impressions"},
        "clicks" => %{"column" => "Clicks (destination)"},
        "platform_conversions" => %{"column" => "Conversions"},
        "platform_conversion_value" => %{"column" => "Total complete payment value"},
        "platform" => %{"const" => "tiktok_ads"}
      }
    },
    "microsoft_ads" => %{
      "fields" => %{
        "date" => %{"column" => "Gregorian date"},
        "campaign_name" => %{"column" => "Campaign name"},
        "campaign_id" => %{"column" => "Campaign ID"},
        "ad_group_name" => %{"column" => "Ad group"},
        "ad_group_id" => %{"column" => "Ad group ID"},
        "currency" => %{"column" => "Currency code"},
        "spend" => %{"column" => "Spend"},
        "impressions" => %{"column" => "Impressions"},
        "clicks" => %{"column" => "Clicks"},
        "platform_conversions" => %{"column" => "Conversions"},
        "platform_conversion_value" => %{"column" => "Revenue"},
        "platform" => %{"const" => "microsoft_ads"}
      }
    },
    "reddit_ads" => %{
      "fields" => %{
        "date" => %{"column" => "Date"},
        "campaign_name" => %{"column" => "Campaign Name"},
        "campaign_id" => %{"column" => "Campaign ID"},
        "ad_group_name" => %{"column" => "Ad Group Name"},
        "ad_group_id" => %{"column" => "Ad Group ID"},
        "currency" => %{"column" => "Currency"},
        "spend" => %{"column" => "Amount Spent*"},
        "impressions" => %{"column" => "Impressions"},
        "clicks" => %{"column" => "Clicks"},
        "platform_conversions" => %{"column" => "Purchase Views*"},
        "platform" => %{"const" => "reddit_ads"}
      }
    }
  }

  @doc "The column-map fields."
  def fields, do: @fields

  @doc "The date formats."
  def date_formats, do: @formats

  @doc "The upload presets (platform export column maps)."
  @spec presets() :: %{String.t() => map()}
  def presets, do: @presets

  @doc "Validates a column map: `:ok` or `{:error, message}`."
  @spec validate_map(term()) :: :ok | {:error, String.t()}
  def validate_map(m) when m == %{}, do: :ok

  def validate_map(%{} = m) do
    cond do
      Map.keys(m) -- ~w(preset fields decimal date_format delimiter) != [] ->
        {:error, "column_map takes preset, fields, decimal, date_format and delimiter"}

      m["preset"] != nil and not Map.has_key?(@presets, m["preset"]) ->
        {:error, "unknown preset #{inspect(m["preset"])}"}

      m["decimal"] not in [nil, ".", ","] ->
        {:error, "decimal must be . or ,"}

      m["date_format"] not in [nil | @formats] ->
        {:error, "date_format must be one of #{Enum.join(@formats, ", ")}"}

      m["delimiter"] not in [nil, ",", ";", "\t", "|"] ->
        {:error, "delimiter must be , ; tab or |"}

      true ->
        validate_fields(m["fields"] || %{})
    end
  end

  def validate_map(_), do: {:error, "column_map must be an object"}

  defp validate_fields(%{} = f) do
    bad =
      Enum.find(f, fn {k, v} ->
        k not in @fields or
          (not match?(%{"column" => c} when is_binary(c), v) and
             not match?(%{"const" => c} when is_binary(c) or is_number(c), v))
      end)

    case bad do
      nil -> :ok
      {k, _} -> {:error, "column_map field #{k}: an unknown field or not {column} / {const}"}
    end
  end

  defp validate_fields(_), do: {:error, "column_map fields must be an object"}

  @doc "The effective map: the preset's fields and options under the map's own."
  @spec effective(map()) :: map()
  def effective(m) do
    base = @presets[m["preset"]] || %{}

    base
    |> Map.merge(Map.take(m, ~w(decimal date_format delimiter)))
    |> Map.put("fields", Map.merge(base["fields"] || %{}, m["fields"] || %{}))
  end

  @doc "`:csv` or `:xlsx` from the bytes (a ZIP header is XLSX)."
  @spec format(binary()) :: :csv | :xlsx
  def format(<<"PK", 3, 4, _::binary>>), do: :xlsx
  def format(_), do: :csv

  @doc """
  Reads `content` (CSV or XLSX) with column map `map` into `{:ok, rows, errors}`: rows are string-keyed maps for
  `Ket.AdSpend.Rows.normalize/3` (with `"_line"`, the file row), errors `%{line, reason}` of cells that do not
  parse. `{:error, message}` when the file or the map's required columns are unusable.
  """
  @spec read(binary(), map()) :: {:ok, [map()], [map()]} | {:error, String.t()}
  def read(content, map) do
    map = effective(map)

    with {:ok, table} <- table(content, map),
         {:ok, header_at, header} <- header(table, map),
         {:ok, cols} <- columns(header, map) do
      {rows, errors} =
        table
        |> Enum.drop(header_at + 1)
        |> Enum.with_index(header_at + 2)
        |> Enum.reduce({[], []}, fn {cells, line}, acc -> line(cells, line, cols, map, acc) end)

      {:ok, Enum.reverse(rows), Enum.reverse(errors)}
    end
  end

  defp table(content, map) do
    case format(content) do
      :xlsx -> xlsx(content)
      :csv -> csv(content, map["delimiter"])
    end
  end

  # --- columns ------------------------------------------------------------------------------------------------------

  defp header(table, map) do
    date_col = get_in(map, ["fields", "date", "column"])

    found =
      table
      |> Enum.take(20)
      |> Enum.with_index()
      |> Enum.find(fn {cells, _} ->
        cells != [] and (date_col == nil or Enum.any?(cells, &matches?(&1, date_col)))
      end)

    case found do
      {cells, i} ->
        {:ok, i, cells}

      nil ->
        {:error, "no header row with the date column #{inspect(date_col)} in the first 20 rows"}
    end
  end

  defp columns(header, map) do
    fields = map["fields"]
    missing = for f <- ~w(date spend), not Map.has_key?(fields, f), do: f

    cond do
      missing != [] ->
        {:error, "the column map needs #{Enum.join(missing, " and ")}"}

      not Map.has_key?(fields, "campaign_id") and not Map.has_key?(fields, "campaign_name") ->
        {:error, "the column map needs campaign_id or campaign_name"}

      true ->
        resolve(fields, header)
    end
  end

  defp resolve(fields, header) do
    Enum.reduce_while(fields, {:ok, %{}}, fn
      {f, %{"const" => c}}, {:ok, acc} ->
        {:cont, {:ok, Map.put(acc, f, {:const, to_string(c)})}}

      {f, %{"column" => c}}, {:ok, acc} ->
        case Enum.find_index(header, &matches?(&1, c)) do
          nil when f in ~w(date spend) ->
            {:halt, {:error, "column #{inspect(c)} (#{f}) is not in the file"}}

          nil ->
            {:cont, {:ok, acc}}

          i ->
            {:cont, {:ok, Map.put(acc, f, {:col, i})}}
        end
    end)
  end

  defp matches?(cell, col) when is_binary(cell) do
    cell = cell |> String.trim() |> String.downcase()
    col = String.downcase(col)

    if String.ends_with?(col, "*"),
      do: String.starts_with?(cell, String.trim_trailing(col, "*")),
      else: cell == col
  end

  defp matches?(_cell, _col), do: false

  # --- rows ---------------------------------------------------------------------------------------------------------

  defp line([], _line, _cols, _map, acc), do: acc

  defp line(cells, line, cols, map, {rows, errors}) do
    get = fn f ->
      case cols[f] do
        {:const, v} -> v
        {:col, i} -> Enum.at(cells, i)
        nil -> nil
      end
    end

    raw_date = get.("date")

    if skip?(raw_date) do
      {rows, errors}
    else
      case date(raw_date, map["date_format"]) do
        {:ok, d} ->
          {[row(d, line, get, map["decimal"]) | rows], errors}

        {:error, why} ->
          {rows, [%{line: line, reason: why} | errors]}
      end
    end
  end

  defp row(date, line, get, decimal) do
    (@fields -- ["date"])
    |> Enum.map(&{&1, get.(&1)})
    |> Enum.reject(&(elem(&1, 1) == nil))
    |> Map.new(fn {f, v} -> {f, cell(f, v, decimal)} end)
    |> Map.merge(%{"date" => date, "_line" => line})
  end

  defp skip?(nil), do: true
  defp skip?(v) when is_number(v), do: false

  defp skip?(v),
    do:
      v
      |> String.trim()
      |> String.downcase()
      |> then(&(&1 == "" or String.starts_with?(&1, "total")))

  defp cell(f, v, decimal) when f in @numeric, do: number(v, decimal)

  defp cell(_f, v, _decimal) when is_float(v),
    do: if(v == trunc(v), do: Integer.to_string(trunc(v)), else: Float.to_string(v))

  defp cell(_f, v, _decimal), do: to_string(v)

  @doc "A number cell as a decimal string (`1.234,56` with decimal `,` is `1234.56`); `--` and blanks are `0`."
  @spec number(term(), String.t() | nil) :: String.t()
  def number(v, _decimal) when is_integer(v), do: Integer.to_string(v)
  def number(v, _decimal) when is_float(v), do: Float.to_string(v)

  def number(v, decimal) when is_binary(v) do
    s = String.replace(v, ~r/[\s\x{00A0}$€£¥%]|[A-Z]{3}/u, "")

    s =
      if decimal == ",",
        do: s |> String.replace(".", "") |> String.replace(",", "."),
        else: String.replace(s, ",", "")

    cond do
      s in ["", "-", "--"] ->
        "0"

      String.starts_with?(s, "(") and String.ends_with?(s, ")") ->
        "-" <> String.slice(s, 1..-2//1)

      true ->
        s
    end
  end

  def number(_v, _decimal), do: "0"

  @doc "A date cell in `format` (default ISO); XLSX serial numbers are days since 1899-12-30."
  @spec date(term(), String.t() | nil) :: {:ok, Date.t()} | {:error, String.t()}
  def date(v, _format) when is_number(v), do: {:ok, Date.add(~D[1899-12-30], trunc(v))}

  def date(v, format) when is_binary(v) do
    s = v |> String.trim() |> String.slice(0, 10)

    parts =
      case format || "YYYY-MM-DD" do
        "YYYY-MM-DD" ->
          Regex.run(~r/\A(\d{4})-(\d{1,2})-(\d{1,2})/, s, capture: :all_but_first)

        "YYYY/MM/DD" ->
          Regex.run(~r/\A(\d{4})\/(\d{1,2})\/(\d{1,2})/, s, capture: :all_but_first)

        "YYYYMMDD" ->
          Regex.run(~r/\A(\d{4})(\d{2})(\d{2})/, s, capture: :all_but_first)

        "MM/DD/YYYY" ->
          dmy(Regex.run(~r/\A(\d{1,2})\/(\d{1,2})\/(\d{4})/, s, capture: :all_but_first), :mdy)

        "DD/MM/YYYY" ->
          dmy(Regex.run(~r/\A(\d{1,2})\/(\d{1,2})\/(\d{4})/, s, capture: :all_but_first), :dmy)

        "DD.MM.YYYY" ->
          dmy(Regex.run(~r/\A(\d{1,2})\.(\d{1,2})\.(\d{4})/, s, capture: :all_but_first), :dmy)
      end

    with [y, m, d] <- parts,
         {:ok, date} <- Date.new(String.to_integer(y), String.to_integer(m), String.to_integer(d)) do
      {:ok, date}
    else
      _ -> {:error, "date #{inspect(String.slice(v, 0, 40))} is not #{format || "YYYY-MM-DD"}"}
    end
  end

  def date(_v, _format), do: {:error, "date is empty"}

  defp dmy([m, d, y], :mdy), do: [y, m, d]
  defp dmy([d, m, y], :dmy), do: [y, m, d]
  defp dmy(_, _), do: nil

  # --- CSV ----------------------------------------------------------------------------------------------------------

  @doc "Parses CSV into rows of cells (RFC 4180; a UTF-8 BOM is dropped; the delimiter is detected when nil)."
  @spec csv(binary(), String.t() | nil) :: {:ok, [[String.t()]]} | {:error, String.t()}
  def csv(content, delimiter \\ nil) do
    content = String.replace_prefix(content, "﻿", "")

    if String.valid?(content) do
      d = delimiter || detect(content)
      {:ok, content |> parse_csv(d, [], [], "", false) |> Enum.take(@max_rows)}
    else
      {:error, "the file is not UTF-8 text (CSV) or an XLSX workbook"}
    end
  end

  defp detect(content) do
    first = content |> String.split("\n", parts: 2) |> hd()
    Enum.max_by([",", ";", "\t"], &length(String.split(first, &1)))
  end

  # state: rows (reversed), the current row's cells (reversed), the current cell, inside quotes
  defp parse_csv(<<>>, _d, rows, cells, cell, _q), do: finish(rows, cells, cell)

  defp parse_csv(<<?", ?", rest::binary>>, d, rows, cells, cell, true),
    do: parse_csv(rest, d, rows, cells, cell <> "\"", true)

  defp parse_csv(<<?", rest::binary>>, d, rows, cells, cell, true),
    do: parse_csv(rest, d, rows, cells, cell, false)

  defp parse_csv(<<?", rest::binary>>, d, rows, cells, "", false),
    do: parse_csv(rest, d, rows, cells, "", true)

  defp parse_csv(<<c::utf8, rest::binary>>, d, rows, cells, cell, true),
    do: parse_csv(rest, d, rows, cells, cell <> <<c::utf8>>, true)

  defp parse_csv(<<?\r, ?\n, rest::binary>>, d, rows, cells, cell, false),
    do: parse_csv(rest, d, row(rows, cells, cell), [], "", false)

  defp parse_csv(<<?\n, rest::binary>>, d, rows, cells, cell, false),
    do: parse_csv(rest, d, row(rows, cells, cell), [], "", false)

  defp parse_csv(<<c::utf8, rest::binary>> = bin, d, rows, cells, cell, false) do
    if String.starts_with?(bin, d),
      do:
        parse_csv(
          binary_part(bin, byte_size(d), byte_size(bin) - byte_size(d)),
          d,
          rows,
          [cell | cells],
          "",
          false
        ),
      else: parse_csv(rest, d, rows, cells, cell <> <<c::utf8>>, false)
  end

  # a blank line stays as an empty row so error lines match the file's own line numbers
  defp row(rows, [], ""), do: [[] | rows]
  defp row(rows, cells, cell), do: [Enum.reverse([cell | cells]) | rows]

  defp finish(rows, [], ""), do: Enum.reverse(rows)
  defp finish(rows, cells, cell), do: Enum.reverse(row(rows, cells, cell))

  # --- XLSX ---------------------------------------------------------------------------------------------------------

  @doc "Reads the first worksheet of an XLSX workbook into rows of cells (strings and numbers)."
  @spec xlsx(binary()) :: {:ok, [[term()]]} | {:error, String.t()}
  def xlsx(content) do
    with {:ok, files} <- unzip(content),
         sheet when is_binary(sheet) <- first_sheet(files) do
      strings = shared(files[~c"xl/sharedStrings.xml"] || "")
      {:ok, sheet |> sheet_rows(strings) |> Enum.take(@max_rows)}
    else
      _ -> {:error, "the XLSX workbook has no readable worksheet"}
    end
  end

  # only the parts an XLSX read needs, together at most 200 MiB unpacked as the directory declares them (a zip bomb
  # stops there; uploads come from the install's trusted admins, 22 §9.3)
  # sobelow_skip ["DOS.Zip"]
  defp unzip(content) do
    wanted = fn name ->
      name == ~c"xl/sharedStrings.xml" or List.starts_with?(name, ~c"xl/worksheets/sheet")
    end

    with {:ok, list} <- :zip.list_dir(content),
         true <- unpacked(list, wanted) <= 200 * 1_048_576,
         {:ok, files} <-
           :zip.unzip(content, [
             :memory,
             file_filter: fn {:zip_file, n, _, _, _, _} -> wanted.(n) end
           ]) do
      {:ok, Map.new(files)}
    else
      _ -> {:error, :bad_zip}
    end
  end

  defp unpacked(list, wanted) do
    for {:zip_file, name, info, _, _, _} <- list, wanted.(name), reduce: 0 do
      acc -> acc + elem(info, 1)
    end
  end

  defp first_sheet(files) do
    files
    |> Enum.filter(fn {n, _} -> List.starts_with?(n, ~c"xl/worksheets/sheet") end)
    |> Enum.sort_by(fn {n, _} -> n |> to_string() |> sheet_no() end)
    |> case do
      [{_, xml} | _] -> xml
      [] -> nil
    end
  end

  defp sheet_no(name) do
    case Regex.run(~r/sheet(\d+)\.xml/, name) do
      [_, n] -> String.to_integer(n)
      _ -> 0
    end
  end

  defp shared(xml) do
    for [si] <- Regex.scan(~r/<si>(.*?)<\/si>/s, xml, capture: :all_but_first),
        do:
          ~r/<t[^>]*>(.*?)<\/t>/s
          |> Regex.scan(si, capture: :all_but_first)
          |> Enum.map_join(&unescape(hd(&1)))
  end

  defp sheet_rows(xml, strings) do
    strings = List.to_tuple(strings)

    for m <- Regex.scan(~r/<row\b[^>]*?(?:\/>|>(.*?)<\/row>)/s, xml, capture: :all_but_first) do
      row = List.first(m) || ""

      ~r/<c\b([^>]*?)(?:\/>|>(.*?)<\/c>)/s
      |> Regex.scan(row, capture: :all_but_first)
      |> Enum.map(fn [attrs | body] -> {col(attrs), value(attrs, List.first(body), strings)} end)
      |> fill()
    end
  end

  defp col(attrs) do
    case Regex.run(~r/r="([A-Z]+)\d+"/, attrs) do
      [_, letters] ->
        letters |> String.to_charlist() |> Enum.reduce(0, &(&2 * 26 + &1 - ?A + 1)) |> Kernel.-(1)

      _ ->
        nil
    end
  end

  defp value(attrs, body, strings) do
    v =
      case Regex.run(~r/<v>(.*?)<\/v>/s, body || "") do
        [_, v] -> unescape(v)
        _ -> nil
      end

    case Regex.run(~r/t="(\w+)"/, attrs, capture: :all_but_first) do
      ["s"] -> shared_string(strings, v)
      ["inlineStr"] -> inline(body)
      [t] when t in ~w(str e b) -> v
      _ -> v && to_num(v)
    end
  end

  defp shared_string(strings, v) do
    case v && Integer.parse(v) do
      {i, ""} when i >= 0 and i < tuple_size(strings) -> elem(strings, i)
      _ -> nil
    end
  end

  defp inline(body) do
    ~r/<t[^>]*>(.*?)<\/t>/s
    |> Regex.scan(body || "", capture: :all_but_first)
    |> Enum.map_join(&unescape(hd(&1)))
  end

  defp to_num(v) do
    case Integer.parse(v) do
      {n, ""} ->
        n

      _ ->
        case Float.parse(v) do
          {f, ""} -> f
          _ -> v
        end
    end
  end

  # cells by column index (missing ones nil), in order
  defp fill(cells) do
    {list, _} =
      Enum.reduce(cells, {[], 0}, fn {c, v}, {acc, next} ->
        c = c || next
        {[v | List.duplicate(nil, max(c - next, 0))] ++ acc, c + 1}
      end)

    Enum.reverse(list)
  end

  defp unescape(s) do
    s
    |> String.replace(~r/&#(\d+);/, fn m ->
      <<String.to_integer(String.slice(m, 2..-2//1))::utf8>>
    end)
    |> String.replace(~r/&#x([0-9a-fA-F]+);/, fn m ->
      <<String.to_integer(String.slice(m, 3..-2//1), 16)::utf8>>
    end)
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&apos;", "'")
    |> String.replace("&amp;", "&")
  end
end
