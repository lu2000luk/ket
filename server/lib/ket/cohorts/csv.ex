defmodule Ket.Cohorts.CSV do
  @moduledoc """
  CSV upload for static cohorts (02 §10.6): one id per row, read line by line (`String.splitter/2`, so the input is
  never split into one big list) and stopped at the bounds.

    * fields are comma-separated (`;` or tab with `:delimiter`), RFC 4180 quotes (`"a ""b\"""`); a quoted field cannot
      hold a line break; blank lines are skipped
    * `:column`: a header name (the first row is then the header) or a 0-based index (default 0); with an index, a
      first row whose cell is `app_user_id`, `distinct_id`, `user_id` or `id` is taken as a header and skipped
    * ids are trimmed; a row is rejected when the cell is missing or empty, longer than 200 bytes, not a `usr_` id
      for `id_type` `user_id`, or the quotes do not balance; repeated ids are counted, not rejected
    * at most #{100_000} distinct ids and #{8 * 1024 * 1024} bytes

  Returns `%{ids, accepted, duplicates, rejected_count, rejected: [%{line, reason}]}` (the first 100 rejections,
  1-based line numbers), or `invalid_input` when the input breaks a bound or names an unknown column.
  """
  alias Ket.Error

  @max_ids 100_000
  @max_bytes 8 * 1024 * 1024
  @max_report 100
  @headers ~w(app_user_id distinct_id user_id id)

  @spec parse(binary, keyword) :: {:ok, map} | {:error, Error.t()}
  def parse(csv, opts \\ []) when is_binary(csv) do
    delim = Keyword.get(opts, :delimiter, ",")
    id_type = Keyword.get(opts, :id_type, "app_user_id")

    with :ok <- check_size(csv),
         :ok <- check_delim(delim) do
      # Excel's "CSV UTF-8" starts with a BOM, which String.trim/1 keeps
      lines =
        csv
        |> String.replace_prefix("﻿", "")
        |> String.splitter(["\r\n", "\n"])
        |> Stream.with_index(1)

      acc = %{
        col: opts[:column] || 0,
        first: true,
        seen: MapSet.new(),
        n: 0,
        dup: 0,
        rej: 0,
        report: []
      }

      Enum.reduce_while(lines, {:ok, acc}, fn {line, no}, {:ok, acc} ->
        row(line, no, delim, id_type, acc)
      end)
      |> finish()
    end
  end

  defp check_size(csv) when byte_size(csv) <= @max_bytes, do: :ok
  defp check_size(_), do: bad("the CSV is larger than #{@max_bytes} bytes")

  defp check_delim(d) when d in [",", ";", "\t"], do: :ok
  defp check_delim(_), do: bad("delimiter is , ; or tab")

  defp row(line, no, delim, id_type, acc) do
    if String.trim(line) == "" do
      {:cont, {:ok, acc}}
    else
      case fields(line, delim) do
        {:ok, fs} -> cells(fs, no, id_type, acc)
        :error -> {:cont, {:ok, reject(acc, no, "unbalanced quotes")}}
      end
    end
  end

  # the first non-blank row may be the header
  defp cells(fs, _no, _id_type, %{first: true, col: col} = acc) when is_binary(col) do
    case Enum.find_index(fs, &(String.trim(&1) == col)) do
      nil -> {:halt, bad("no column #{inspect(col)} in the header row")}
      i -> {:cont, {:ok, %{acc | first: false, col: i}}}
    end
  end

  defp cells(fs, no, id_type, %{first: true, col: col} = acc) do
    if String.trim(Enum.at(fs, col, "")) in @headers,
      do: {:cont, {:ok, %{acc | first: false}}},
      else: id(fs, no, id_type, %{acc | first: false})
  end

  defp cells(fs, no, id_type, acc), do: id(fs, no, id_type, acc)

  defp id(fs, no, id_type, acc) do
    v = fs |> Enum.at(acc.col, "") |> String.trim()

    cond do
      v == "" ->
        {:cont, {:ok, reject(acc, no, "empty id")}}

      byte_size(v) > 200 ->
        {:cont, {:ok, reject(acc, no, "id longer than 200 bytes")}}

      id_type == "user_id" and not match?({:ok, _}, Ket.ID.decode(v, "usr")) ->
        {:cont, {:ok, reject(acc, no, "not a usr_ id")}}

      MapSet.member?(acc.seen, v) ->
        {:cont, {:ok, %{acc | dup: acc.dup + 1}}}

      acc.n >= @max_ids ->
        {:halt, bad("more than #{@max_ids} distinct ids")}

      true ->
        {:cont, {:ok, %{acc | seen: MapSet.put(acc.seen, v), n: acc.n + 1}}}
    end
  end

  defp reject(acc, no, reason) do
    report =
      if length(acc.report) < @max_report,
        do: [%{line: no, reason: reason} | acc.report],
        else: acc.report

    %{acc | rej: acc.rej + 1, report: report}
  end

  defp finish({:ok, acc}) do
    {:ok,
     %{
       ids: acc.seen |> MapSet.to_list() |> Enum.sort(),
       accepted: acc.n,
       duplicates: acc.dup,
       rejected_count: acc.rej,
       rejected: Enum.reverse(acc.report)
     }}
  end

  defp finish(error), do: error

  # RFC 4180 fields of one line
  defp fields(line, delim), do: fields(line, delim, [], "")

  defp fields("", _d, acc, cur), do: {:ok, Enum.reverse([cur | acc])}

  defp fields(<<?", rest::binary>>, d, acc, "") do
    case quoted(rest, "") do
      {:ok, v, ""} -> {:ok, Enum.reverse([v | acc])}
      {:ok, v, <<c::binary-size(1), rest::binary>>} when c == d -> fields(rest, d, [v | acc], "")
      _ -> :error
    end
  end

  defp fields(<<c::binary-size(1), rest::binary>>, d, acc, cur) when c == d,
    do: fields(rest, d, [cur | acc], "")

  defp fields(<<?", _::binary>>, _d, _acc, _cur), do: :error

  defp fields(<<c::utf8, rest::binary>>, d, acc, cur),
    do: fields(rest, d, acc, cur <> <<c::utf8>>)

  defp fields(<<c, rest::binary>>, d, acc, cur), do: fields(rest, d, acc, cur <> <<c>>)

  defp quoted(<<?", ?", rest::binary>>, v), do: quoted(rest, v <> "\"")
  defp quoted(<<?", rest::binary>>, v), do: {:ok, v, rest}
  defp quoted(<<c, rest::binary>>, v), do: quoted(rest, v <> <<c>>)
  defp quoted("", _v), do: :error

  defp bad(msg), do: {:error, Error.new(:invalid_input, "invalid CSV: #{msg}")}
end
