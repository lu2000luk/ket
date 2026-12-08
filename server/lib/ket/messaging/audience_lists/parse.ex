defmodule Ket.Messaging.AudienceLists.Parse do
  @moduledoc """
  Reading an audience list file (22 §4.2): CSV or XLSX bytes to rows of text cells, and the identifier
  normalization matching uses.

    * Format: XLSX when the bytes are a zip (`PK\\x03\\x04`, `Ket.Messaging.AudienceLists.Xlsx`), else CSV.
    * Encoding (CSV): a UTF-8 BOM is dropped; a UTF-16 LE/BE BOM, or `encoding: "utf-16le" | "utf-16be"`, decodes
      UTF-16; valid UTF-8 stays; anything else is read as Latin-1 (Windows "ANSI" exports). `encoding: "latin-1"`
      forces it.
    * Delimiter (CSV): `,` `;` tab or `|`, the one seen most often in the first line outside quotes (default `,`).
      RFC 4180 quotes (`""` inside, line breaks inside quotes allowed); a quote that never closes ends the file as
      one invalid row.
    * Header: `header: true | false`, or detected: the first row is a header when one of its cells names the id
      column, or when no cell of it is a valid identifier of the list's kind.
    * Rows are a lazy stream of `{line, [cells]}` (1-based line of the row's start; XLSX: the row number), so a
      200 MiB file is never split into one big list. Blank rows are skipped.

  Normalization (`normalize/3`): emails trimmed and lowercased (`local@domain.tld`); phones to E.164 (`+` and 8..15
  digits; `00` is `+`; a national number takes the default region's calling code and loses its trunk `0`);
  `app_user_id` / `anonymous_id` trimmed, 1..200 bytes; `user_id` a `usr_` id. The id hash is the lowercase hex
  sha256 of the normalized value.
  """
  alias Ket.Messaging.AudienceLists.Xlsx

  @delims [",", ";", "\t", "|"]
  @max_cell 4_096
  # shortcut: the common calling codes only (≈ 110 regions); a national number of another region is invalid unless
  # written with + or 00. Add rows (or a libphonenumber port) when owners report misses.
  @calling ~w(US1 CA1 PR1 DO1 JM1 TT1 BS1 BB1 GB44 IE353 DE49 AT43 CH41 LI423 FR33 MC377 BE32 NL31 LU352 IT39 SM378
    VA39 ES34 AD376 PT351 GR30 CY357 MT356 DK45 SE46 NO47 FI358 IS354 EE372 LV371 LT370 PL48 CZ420 SK421 HU36 SI386
    HR385 BA387 RS381 ME382 MK389 AL355 XK383 BG359 RO40 MD373 UA380 BY375 RU7 KZ7 GE995 AM374 AZ994 TR90 IL972
    PS970 LB961 JO962 SY963 IQ964 IR98 SA966 AE971 QA974 KW965 BH973 OM968 YE967 EG20 MA212 DZ213 TN216 LY218 NG234
    GH233 KE254 TZ255 UG256 RW250 ET251 ZA27 ZW263 ZM260 AO244 SN221 CI225 CM237 MX52 GT502 SV503 HN504 NI505 CR506
    PA507 CU53 CO57 VE58 EC593 PE51 BO591 PY595 UY598 AR54 CL56 BR55 IN91 PK92 BD880 LK94 NP977 CN86 HK852 MO853
    TW886 JP81 KR82 MN976 VN84 TH66 MY60 SG65 ID62 PH63 KH855 MM95 AU61 NZ64 FJ679)
           |> Map.new(fn s -> String.split_at(s, 2) end)

  @doc "The regions with a known calling code."
  def regions, do: Map.keys(@calling)

  @doc """
  Parses `bytes`. `opts`: `delimiter`, `encoding`, `sheet` (XLSX, 1-based, default 1), `header` (true/false/nil),
  `id_column`, `id_kind`, `default_region`. `{:ok, %{format, encoding, delimiter, header, columns, rows}}` with
  `columns` the header cells (or `column_1..n` without a header) and `rows` the stream after the header.
  """
  @spec read(binary(), map()) :: {:ok, map()} | {:error, String.t()}
  def read(bytes, opts \\ %{}) when is_binary(bytes) do
    if xlsx?(bytes), do: read_xlsx(bytes, opts), else: read_csv(bytes, opts)
  end

  @doc "True for zip bytes (an XLSX workbook)."
  def xlsx?(<<"PK", 3, 4, _::binary>>), do: true
  def xlsx?(_), do: false

  defp read_xlsx(bytes, opts) do
    with {:ok, rows} <- Xlsx.rows(bytes, opts[:sheet] || 1),
         do: finish(rows, %{format: "xlsx", encoding: nil, delimiter: nil}, opts)
  end

  defp read_csv(bytes, opts) do
    with {:ok, text, enc} <- decode(bytes, opts[:encoding]),
         {:ok, delim} <- delimiter(text, opts[:delimiter]) do
      finish(csv(text, delim), %{format: "csv", encoding: enc, delimiter: delim}, opts)
    end
  end

  defp finish(stream, meta, opts) do
    rows =
      Stream.reject(stream, fn {_, cells} -> Enum.all?(cells, &(String.trim(text(&1)) == "")) end)

    case Enum.take(rows, 1) do
      [] ->
        {:ok, Map.merge(meta, %{header: false, columns: [], rows: []})}

      [{_, first}] ->
        header? = header?(first, opts)

        cols =
          if header?, do: Enum.map(first, &String.trim(text(&1))), else: numbered(length(first))

        body = if header?, do: Stream.drop(rows, 1), else: rows
        {:ok, Map.merge(meta, %{header: header?, columns: cols, rows: body})}
    end
  end

  defp text({:unclosed, s}), do: s
  defp text(s), do: s

  defp numbered(n), do: for(i <- 1..max(n, 1)//1, do: "column_#{i}")

  defp header?(_first, %{header: h}) when is_boolean(h), do: h

  defp header?(first, opts) do
    col = opts[:id_column]
    kind = opts[:id_kind] || "email"
    cells = Enum.map(first, &String.trim(text(&1)))

    (is_binary(col) and Enum.any?(cells, &(String.downcase(&1) == String.downcase(col)))) or
      not Enum.any?(cells, &match?({:ok, _}, normalize(kind, &1, opts[:default_region])))
  end

  @doc "The index of `column` in `columns` (a header name, case-insensitive, or `column_<n>`), or nil."
  @spec column_index([String.t()], String.t() | nil) :: non_neg_integer() | nil
  def column_index(_columns, nil), do: 0

  def column_index(columns, column) do
    down = String.downcase(String.trim(column))
    Enum.find_index(columns, &(String.downcase(&1) == down))
  end

  # --- encoding -----------------------------------------------------------------------------------------------------

  @doc "Decodes CSV bytes to UTF-8: `{:ok, text, encoding}`."
  @spec decode(binary(), String.t() | nil) :: {:ok, String.t(), String.t()} | {:error, String.t()}
  def decode(<<0xEF, 0xBB, 0xBF, rest::binary>>, nil), do: decode(rest, "utf-8")
  def decode(<<0xFF, 0xFE, rest::binary>>, nil), do: utf16(rest, :little)
  def decode(<<0xFE, 0xFF, rest::binary>>, nil), do: utf16(rest, :big)
  def decode(<<0xFF, 0xFE, rest::binary>>, "utf-16le"), do: utf16(rest, :little)
  def decode(<<0xFE, 0xFF, rest::binary>>, "utf-16be"), do: utf16(rest, :big)
  def decode(bin, "utf-16le"), do: utf16(bin, :little)
  def decode(bin, "utf-16be"), do: utf16(bin, :big)
  def decode(bin, "latin-1"), do: {:ok, :unicode.characters_to_binary(bin, :latin1), "latin-1"}

  def decode(<<0xEF, 0xBB, 0xBF, rest::binary>>, "utf-8"), do: decode(rest, "utf-8")

  def decode(bin, "utf-8") do
    if String.valid?(bin), do: {:ok, bin, "utf-8"}, else: {:error, "the file is not valid UTF-8"}
  end

  def decode(bin, nil) do
    if String.valid?(bin), do: {:ok, bin, "utf-8"}, else: decode(bin, "latin-1")
  end

  def decode(_bin, enc), do: {:error, "unknown encoding #{inspect(enc)}"}

  defp utf16(bin, endian) do
    case :unicode.characters_to_binary(bin, {:utf16, endian}, :utf8) do
      text when is_binary(text) ->
        {:ok, String.replace_prefix(text, "﻿", ""),
         "utf-16#{if endian == :little, do: "le", else: "be"}"}

      _ ->
        {:error, "the file is not valid UTF-16"}
    end
  end

  # --- CSV ----------------------------------------------------------------------------------------------------------

  defp delimiter(_text, d) when d in @delims, do: {:ok, d}
  defp delimiter(_text, d) when is_binary(d), do: {:error, "delimiter is , ; tab or |"}

  defp delimiter(text, nil) do
    first = text |> binary_part(0, min(byte_size(text), 65_536)) |> first_line()
    counts = for d <- @delims, do: {d, count_outside(first, d)}
    {d, n} = Enum.max_by(counts, &elem(&1, 1))
    {:ok, if(n > 0, do: d, else: ",")}
  end

  defp first_line(s), do: s |> String.split(["\r\n", "\n", "\r"], parts: 2) |> hd()

  defp count_outside(line, d) do
    line
    |> String.split("\"")
    |> Enum.take_every(2)
    |> Enum.map(&(length(String.split(&1, d)) - 1))
    |> Enum.sum()
  end

  @doc "A lazy stream of `{line, cells}` records of RFC 4180 `text` with delimiter `delim`."
  @spec csv(String.t(), String.t()) :: Enumerable.t()
  def csv(text, delim) do
    Stream.unfold({text, 1}, fn
      {"", _} -> nil
      {rest, line} -> record(rest, delim, line)
    end)
  end

  defp record(bin, d, line) do
    <<dc::utf8>> = d
    {cells, rest, nl} = rec(bin, dc, [], [], :fresh, 0)
    {{line, cells}, {rest, line + 1 + nl}}
  end

  # one record: `acc` the finished cells, `cur` the current cell's iodata, `mode` :fresh (cell start), :plain or
  # :quoted; `nl` counts line breaks inside quotes (for the next record's line number)
  defp rec(<<?", rest::binary>>, d, acc, cur, :fresh, nl), do: rec(rest, d, acc, cur, :quoted, nl)

  defp rec(<<?", ?", rest::binary>>, d, acc, cur, :quoted, nl),
    do: rec(rest, d, acc, [cur, ?"], :quoted, nl)

  # a closing quote; text after it is kept as written (lenient, like Excel)
  defp rec(<<?", rest::binary>>, d, acc, cur, :quoted, nl), do: rec(rest, d, acc, cur, :plain, nl)

  defp rec(<<?\n, rest::binary>>, d, acc, cur, :quoted, nl),
    do: rec(rest, d, acc, [cur, ?\n], :quoted, nl + 1)

  defp rec(<<c::utf8, rest::binary>>, d, acc, cur, :quoted, nl),
    do: rec(rest, d, acc, [cur, <<c::utf8>>], :quoted, nl)

  defp rec("", _d, acc, cur, :quoted, nl),
    do: {Enum.reverse([{:unclosed, cell(cur)} | acc]), "", nl}

  defp rec(<<?\r, ?\n, rest::binary>>, _d, acc, cur, _mode, nl), do: {done(acc, cur), rest, nl}

  defp rec(<<c, rest::binary>>, _d, acc, cur, _mode, nl) when c in [?\n, ?\r],
    do: {done(acc, cur), rest, nl}

  defp rec("", _d, acc, cur, _mode, nl), do: {done(acc, cur), "", nl}

  defp rec(<<d::utf8, rest::binary>>, d, acc, cur, _mode, nl),
    do: rec(rest, d, [cell(cur) | acc], [], :fresh, nl)

  defp rec(<<c::utf8, rest::binary>>, d, acc, cur, _mode, nl),
    do: rec(rest, d, acc, [cur, <<c::utf8>>], :plain, nl)

  defp done(acc, cur), do: Enum.reverse([cell(cur) | acc])

  defp cell(io), do: io |> IO.iodata_to_binary() |> cut()

  defp cut(s) when byte_size(s) <= @max_cell, do: s
  defp cut(s), do: binary_part(s, 0, @max_cell)

  @doc "Whether a parsed cell list holds an unclosed quote (an invalid row)."
  def unclosed?(cells), do: Enum.any?(cells, &match?({:unclosed, _}, &1))

  # --- identifiers --------------------------------------------------------------------------------------------------

  @doc "The normalized identifier of `kind`: `{:ok, value}` or `{:error, reason}`."
  @spec normalize(String.t(), term(), String.t() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def normalize(kind, v, region \\ nil)

  def normalize("email", v, _r) when is_binary(v) do
    e = v |> String.trim() |> String.downcase()

    if byte_size(e) <= 320 and Regex.match?(~r/\A[^@\s,;<>"]+@[^@\s,;<>"]+\.[^@\s,;<>".]+\z/u, e),
      do: {:ok, e},
      else: {:error, "invalid email"}
  end

  def normalize("phone", v, region) when is_binary(v) do
    digits = String.replace(v, ~r/[\s().\-\/]/u, "")

    cond do
      Regex.match?(~r/\A\+\d{8,15}\z/, digits) ->
        {:ok, digits}

      Regex.match?(~r/\A00\d{8,15}\z/, digits) ->
        {:ok, "+" <> binary_part(digits, 2, byte_size(digits) - 2)}

      Regex.match?(~r/\A\d{4,14}\z/, digits) ->
        national(digits, region)

      true ->
        {:error, "invalid phone number"}
    end
  end

  def normalize("user_id", v, _r) when is_binary(v) do
    v = String.trim(v)
    if match?({:ok, _}, Ket.ID.decode(v, "usr")), do: {:ok, v}, else: {:error, "not a usr_ id"}
  end

  def normalize(kind, v, _r) when kind in ~w(app_user_id anonymous_id) and is_binary(v) do
    v = String.trim(v)
    if byte_size(v) in 1..200, do: {:ok, v}, else: {:error, "id must be 1..200 bytes"}
  end

  def normalize(_kind, _v, _r), do: {:error, "empty"}

  defp national(digits, region) do
    case @calling[region] do
      nil ->
        {:error, "a national phone number needs the list's default_region (or a + prefix)"}

      cc ->
        e164 = "+" <> cc <> String.replace_prefix(digits, "0", "")

        if Regex.match?(~r/\A\+\d{8,15}\z/, e164),
          do: {:ok, e164},
          else: {:error, "invalid phone number"}
    end
  end

  @doc "The id hash: lowercase hex sha256 of a normalized identifier."
  @spec id_hash(String.t()) :: String.t()
  def id_hash(v), do: :sha256 |> :crypto.hash(v) |> Base.encode16(case: :lower)
end
