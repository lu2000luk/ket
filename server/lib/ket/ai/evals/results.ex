defmodule Ket.AI.Evals.Results do
  @moduledoc """
  ClickHouse `ai_eval_results` (04 §15.3): `write/1` inserts score rows (RowBinary, pool `:write`), `list/3`
  pages a run's or an online eval's rows (pool `:read`). `config :ket, Ket.AI.Evals, write_conn: ...,
  read_conn: ...` picks other pools (tests).
  """
  alias Ket.Error

  @columns ~w(env_id ts run_id online_eval_id item_id request_id subject subject_index evaluator_id evaluator_kind
    score passed reason error output subject_cost_micros eval_cost_micros latency_ms)
  @types [
    "UUID",
    "DateTime64(3, 'UTC')",
    "String",
    "String",
    "String",
    "String",
    "String",
    "UInt8",
    "String",
    "LowCardinality(String)",
    "Nullable(Float64)",
    "Nullable(UInt8)",
    "String",
    "String",
    "String",
    "Int64",
    "Int64",
    "UInt32"
  ]
  @zero <<0::128>>
  @output_max 65_536

  @type row :: %{
          required(:env_id) => String.t(),
          optional(atom()) => term()
        }

  @doc "Inserts rows (maps with the column names as atom keys; missing ones are empty)."
  @spec write([row()]) :: :ok | {:error, term()}
  def write([]), do: :ok

  def write(rows) do
    now = DateTime.utc_now()
    data = rows |> Enum.map(&encode(&1, now)) |> Ket.Analytics.encode(@types)

    Ket.Analytics.insert_encoded("ai_eval_results", data,
      columns: @columns,
      conn: conn(:write_conn, :write)
    )
  end

  defp encode(r, now), do: encode_subject(r, now) ++ encode_score(r) ++ encode_cost(r)

  defp encode_subject(r, now) do
    [
      uuid(r.env_id),
      r[:ts] || now,
      r[:run_id] || "",
      r[:online_eval_id] || "",
      r[:item_id] || "",
      r[:request_id] || "",
      r[:subject] || ""
    ]
  end

  defp encode_score(r) do
    [
      min(r[:subject_index] || 0, 255),
      r[:evaluator_id] || "",
      r[:evaluator_kind] || "",
      r[:score] && r.score / 1,
      bool(r[:passed]),
      r[:reason] || "",
      r[:error] || ""
    ]
  end

  defp encode_cost(r) do
    [
      cut(r[:output] || ""),
      r[:subject_cost_micros] || 0,
      r[:eval_cost_micros] || 0,
      r[:latency_ms] |> Kernel.||(0) |> max(0) |> min(4_294_967_295)
    ]
  end

  defp bool(true), do: 1
  defp bool(false), do: 0
  defp bool(nil), do: nil

  defp uuid(id) do
    case Ket.ID.decode(id, "env") do
      {:ok, bin} -> bin
      :error -> @zero
    end
  end

  defp cut(s) when byte_size(s) <= @output_max, do: s

  defp cut(s) do
    c = binary_part(s, 0, @output_max)
    if String.valid?(c), do: c, else: String.slice(c, 0, String.length(c) - 1)
  end

  @doc """
  A page of `env_id`'s rows of one run (`%{run_id: id}`) or online eval (`%{online_eval_id: id}`), oldest first.
  Opts `limit` (1..200, default 50), `after` (the previous page's `next`).
  """
  @spec list(String.t(), map(), keyword()) ::
          {:ok, {[map()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, filter, opts) do
    limit = (opts[:limit] || 50) |> max(1) |> min(200)

    with {:ok, offset} <- offset(opts[:after]),
         {:ok, env} <- env_uuid(env_id) do
      sql = """
      SELECT run_id, online_eval_id, item_id, request_id, subject, subject_index, evaluator_id, evaluator_kind,
             score, passed, reason, error, output, subject_cost_micros, eval_cost_micros, latency_ms,
             toUnixTimestamp64Milli(ts)
      FROM ai_eval_results
      WHERE env_id = {env:UUID} AND run_id = {run:String} AND online_eval_id = {online:String}
      ORDER BY ts, item_id, subject_index, evaluator_id
      LIMIT {limit:UInt32} OFFSET {offset:UInt64}
      """

      params = %{
        "env" => env,
        "run" => filter[:run_id] || "",
        "online" => filter[:online_eval_id] || "",
        "limit" => limit + 1,
        "offset" => offset
      }

      page(query(sql, params), limit, offset)
    end
  end

  defp page({:ok, rows}, limit, offset) do
    page = rows |> Enum.take(limit) |> Enum.map(&view/1)
    next = if length(rows) > limit, do: cursor(offset + limit)
    {:ok, {page, next}}
  end

  defp page({:error, _}, _limit, _offset),
    do: {:error, Error.new(:unavailable, "ClickHouse did not answer the results query")}

  defp query(sql, params) do
    case Ket.Analytics.query({sql, params}, conn: conn(:read_conn, :read)) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> {:error, e}
    end
  catch
    :exit, e -> {:error, e}
  end

  defp view([
         run,
         online,
         item,
         req,
         subject,
         si,
         evl,
         kind,
         score,
         passed,
         reason,
         error,
         output,
         sc,
         ec,
         ms,
         ts
       ]),
       do: %{
         run_id: blank(run),
         online_eval_id: blank(online),
         item_id: blank(item),
         request_id: blank(req),
         subject: subject,
         subject_index: si,
         evaluator_id: evl,
         evaluator_kind: kind,
         score: score,
         passed: if(passed == nil, do: nil, else: passed == 1),
         reason: reason,
         error: blank(error),
         output: output,
         subject_cost_micros: sc,
         eval_cost_micros: ec,
         latency_ms: ms,
         ts: DateTime.from_unix!(ts, :millisecond)
       }

  defp blank(""), do: nil
  defp blank(s), do: s

  defp env_uuid(env_id) do
    case Ket.ID.decode(env_id, "env") do
      {:ok, bin} -> {:ok, Ecto.UUID.cast!(bin)}
      :error -> {:error, Error.new(:not_found, "no environment #{inspect(env_id)}")}
    end
  end

  defp cursor(n), do: Base.url_encode64(Jason.encode!([n]), padding: false)

  defp offset(nil), do: {:ok, 0}

  defp offset(c) when is_binary(c) do
    with {:ok, json} <- Base.url_decode64(c, padding: false),
         {:ok, [n]} when is_integer(n) and n >= 0 <- Jason.decode(json) do
      {:ok, n}
    else
      _ -> {:error, Error.new(:invalid_input, "after is not a cursor from this list")}
    end
  end

  defp conn(key, default),
    do: Keyword.get(Application.get_env(:ket, Ket.AI.Evals, []), key, default)
end
