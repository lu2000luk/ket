defmodule Ket.Railway.RailQL do
  @moduledoc """
  RailQL as a data source (27 §16 idea 11, #574): `integrations.query` on a `railway` install runs one RailQL query
  through `railqlQuery` (a Railway preview API **[verify]**), off until the install's `config.railql` is true.

  The query map (string or atom keys): `query` (RailQL text, required, ≤ 4 000 characters, sent as a variable),
  `environment_id` (default the install's), `workspace_id`, `from` / `to` (Unix ms or ISO 8601; default the last
  hour to now), `step_s` (1..86 400), `rows` (`older` 1..1 000, `cursor`, `columns`). The answer is
  `%{"kind" => "series", "unit", "step_s", "timestamps", "series" => [%{"labels", "values"}], "warnings"}` or
  `%{"kind" => "rows", "columns", "rows" => [[value]], "display", "cursor", "more"}`; Railway's errors come back as
  `{:error, message}` (the token never appears in one).
  """
  alias Ket.Railway.{Client, Kind}

  @max_query 4_000
  @hour_ms 3_600_000

  @doc "Runs `query` for the resolved install `inst`; `{:ok, result}` or `{:error, message}`."
  @spec run(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def run(inst, query) when is_map(query) do
    q = Map.new(query, fn {k, v} -> {to_string(k), v} end)

    with :ok <- enabled(inst),
         {:ok, vars} <- vars(inst, q, System.system_time(:millisecond)) do
      case Client.run(Kind.conn(inst), :railql, vars) do
        {:ok, %{"railqlQuery" => r}, _} when is_map(r) -> {:ok, result(r)}
        {:ok, _, _} -> {:error, "Railway answered no RailQL result"}
        {:error, e} -> {:error, e.message}
      end
    end
  end

  def run(_inst, _query), do: {:error, "the query is an object with a RailQL `query`"}

  defp enabled(inst) do
    if inst.config["railql"] == true,
      do: :ok,
      else:
        {:error,
         "RailQL is off for this install: set config.railql to true (a Railway preview API)"}
  end

  @doc false
  # the railqlQuery variables of a query map, `now` in ms
  def vars(inst, q, now) do
    text = q["query"]

    with true <-
           (is_binary(text) and String.trim(text) != "") || "query: the RailQL text is required",
         true <- String.length(text) <= @max_query || "query: at most #{@max_query} characters",
         {:ok, to} <- time(q["to"], now, "to"),
         {:ok, from} <- time(q["from"], to - @hour_ms, "from"),
         true <- from < to || "from must be before to",
         {:ok, step} <- step(q["step_s"]),
         {:ok, rows} <- rows(q["rows"]) do
      {:ok,
       %{
         "query" => text,
         "environmentId" => q["environment_id"] || inst.config["environment_id"],
         "workspaceId" => q["workspace_id"],
         "startDate" => iso(from),
         "endDate" => iso(to),
         "stepSeconds" => step,
         "rows" => rows
       }}
    else
      message when is_binary(message) -> {:error, message}
      {:error, _} = e -> e
    end
  end

  defp time(nil, default, _name), do: {:ok, default}
  defp time(ms, _default, _name) when is_integer(ms) and ms >= 0, do: {:ok, ms}

  defp time(s, _default, name) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> {:ok, DateTime.to_unix(dt, :millisecond)}
      _ -> {:error, "#{name}: Unix ms or ISO 8601"}
    end
  end

  defp time(_v, _default, name), do: {:error, "#{name}: Unix ms or ISO 8601"}

  defp step(nil), do: {:ok, nil}
  defp step(s) when is_integer(s) and s in 1..86_400, do: {:ok, s}
  defp step(_s), do: {:error, "step_s: 1..86400 seconds"}

  defp rows(nil), do: {:ok, nil}

  defp rows(%{} = r) do
    r = Map.new(r, fn {k, v} -> {to_string(k), v} end)

    cond do
      not older?(r["older"]) ->
        {:error, "rows.older: 1..1000"}

      not (is_nil(r["cursor"]) or is_binary(r["cursor"])) ->
        {:error, "rows.cursor: a cursor string"}

      not columns?(r["columns"]) ->
        {:error, "rows.columns: a list of column names"}

      true ->
        {:ok, Map.reject(Map.take(r, ["older", "cursor", "columns"]), fn {_, v} -> is_nil(v) end)}
    end
  end

  defp rows(_r), do: {:error, "rows: an object (older, cursor, columns)"}

  defp older?(n), do: is_nil(n) or (is_integer(n) and n in 1..1_000)
  defp columns?(c), do: is_nil(c) or (is_list(c) and Enum.all?(c, &is_binary/1))

  @doc false
  # Railway's union answer as Ket's flat result
  def result(%{"__typename" => "RailqlRowsResult"} = r) do
    rows = r["rows"] || []

    %{
      "kind" => "rows",
      "columns" => r["columns"] || [],
      "rows" => Enum.map(rows, &(&1["values"] || [])),
      "display" => Enum.map(rows, &(&1["display"] || [])),
      "cursor" => get_in(r, ["cursors", "oldest"]),
      "more" => get_in(r, ["hasMore", "older"]) == true
    }
  end

  def result(r) do
    %{
      "kind" => "series",
      "unit" => r["unit"],
      "step_s" => r["stepSeconds"],
      "timestamps" => r["timestamps"] || [],
      "series" =>
        for s <- r["series"] || [] do
          %{
            "labels" => Map.new(s["labels"] || [], &{&1["key"], &1["value"]}),
            "values" => s["values"] || []
          }
        end,
      "warnings" => r["warnings"] || []
    }
  end

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
