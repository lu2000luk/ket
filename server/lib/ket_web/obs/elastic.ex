defmodule KetWeb.Obs.Elastic do
  @moduledoc """
  The Elasticsearch API over Ket's data (21 §5.3.5), base `/obs/v1/es`, as Grafana's Elasticsearch data source and
  ES clients call it: `GET /` (the version), `GET /_cluster/health`, `GET /<index>/_mapping` and `/_mapping`, `GET|POST /<index>/_field_caps`
  and `/_field_caps` (`fields`), `GET|POST /<index>/_search` (a JSON body, or `q`, `size`, `from`) and
  `POST /_msearch`, `/<index>/_msearch` (NDJSON). Each search, mapping and field caps request is one
  `obs.es_search` Op call. Every answer carries `X-Elastic-Product: Elasticsearch`; errors are
  `{"error": {"root_cause", "type", "reason"}, "status"}`.
  """

  import Plug.Conn

  alias Ket.Error
  alias Ket.Obs.{Access, ES}
  alias KetWeb.Obs

  @max_body 4_000_000
  @max_searches 100

  @doc false
  def error(conn, %Error{} = e) do
    type = (e.details || %{})[:type] || type(e.code)
    cause = %{type: type, reason: e.message}

    conn
    |> product()
    |> Obs.retry_after(e)
    |> Obs.json(e.status, %{error: Map.put(cause, :root_cause, [cause]), status: e.status})
  end

  defp type(:forbidden), do: "security_exception"
  defp type(:unauthenticated), do: "security_exception"
  defp type(:not_found), do: "resource_not_found_exception"
  defp type(:rate_limited), do: "es_rejected_execution_exception"
  defp type(:payload_too_large), do: "content_too_long_exception"
  defp type(:deadline_exceeded), do: "search_phase_execution_exception"
  defp type(_code), do: "illegal_argument_exception"

  defp product(conn), do: put_resp_header(conn, "x-elastic-product", "Elasticsearch")

  @doc false
  def handle(conn, method, path, ctx) when method in ["GET", "HEAD", "POST"],
    do: route(conn, method, path, ctx)

  def handle(conn, _method, _path, _ctx),
    do: error(conn, Error.new(:method_not_allowed, "method not allowed"))

  defp route(conn, _method, [], _ctx), do: ok(conn, ES.info())
  # Grafana's health check
  defp route(conn, _method, ["_cluster", "health"], _ctx), do: ok(conn, health())
  defp route(conn, _method, ["_mapping"], ctx), do: mapping(conn, "*", ctx)
  defp route(conn, _method, [index, "_mapping"], ctx), do: mapping(conn, index, ctx)
  defp route(conn, _method, ["_field_caps"], ctx), do: field_caps(conn, "*", ctx)
  defp route(conn, _method, [index, "_field_caps"], ctx), do: field_caps(conn, index, ctx)
  defp route(conn, _method, ["_search"], ctx), do: search(conn, "*", ctx)
  defp route(conn, _method, [index, "_search"], ctx), do: search(conn, index, ctx)
  defp route(conn, "POST", ["_msearch"], ctx), do: msearch(conn, nil, ctx)
  defp route(conn, "POST", [index, "_msearch"], ctx), do: msearch(conn, index, ctx)

  defp route(conn, method, path, _ctx),
    do:
      error(
        conn,
        Error.new(
          :invalid_input,
          "no handler found for uri [/#{Enum.join(path, "/")}] and method [#{method}]"
        )
      )

  defp ok(conn, body), do: conn |> product() |> Obs.json(200, body)

  defp health do
    n = length(ES.Indices.names())

    %{
      cluster_name: "ket",
      status: "green",
      timed_out: false,
      number_of_nodes: 1,
      number_of_data_nodes: 1,
      active_primary_shards: n,
      active_shards: n,
      relocating_shards: 0,
      initializing_shards: 0,
      unassigned_shards: 0,
      active_shards_percent_as_number: 100.0
    }
  end

  defp op(conn, ctx, input) do
    case Obs.op(conn, ctx, "obs.es_search", input) do
      {:ok, %{result: result}} -> {:ok, result}
      {:error, e} -> {:error, e}
    end
  end

  defp mapping(conn, index, ctx) do
    case op(conn, ctx, %{"kind" => "mapping", "index" => index}) do
      {:ok, res} -> ok(conn, res)
      {:error, e} -> error(conn, e)
    end
  end

  defp field_caps(conn, index, ctx) do
    with {:ok, body, conn} <- body(conn),
         {:ok, json} <- json(body),
         fields = fields(conn.query_params["fields"] || json["fields"]),
         {:ok, res} <-
           op(conn, ctx, %{"kind" => "field_caps", "index" => index, "fields" => fields}) do
      ok(conn, res)
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp fields(nil), do: nil
  defp fields(l) when is_list(l), do: Enum.join(l, ",")
  defp fields(s) when is_binary(s), do: s

  defp search(conn, index, ctx) do
    with {:ok, body, conn} <- body(conn),
         {:ok, json} <- json(body),
         {:ok, json} <- url_params(json, conn.query_params),
         {:ok, res} <- op(conn, ctx, %{"kind" => "search", "index" => index, "body" => json}) do
      ok(conn, res)
    else
      {:error, e} -> error(conn, e)
    end
  end

  # `q` (a query_string), `size`, `from` and `track_total_hits` in the URL
  defp url_params(json, q) do
    json =
      case q["q"] do
        s when is_binary(s) and s != "" ->
          Map.put(json, "query", %{"query_string" => %{"query" => s}})

        _ ->
          json
      end

    Enum.reduce_while(~w(size from), {:ok, json}, fn k, {:ok, acc} ->
      case Obs.int(q[k], 0, 1_000_000) do
        nil -> {:cont, {:ok, acc}}
        :error -> {:halt, {:error, ES.es_error(:illegal_argument_exception, "invalid #{k}")}}
        n -> {:cont, {:ok, Map.put(acc, k, n)}}
      end
    end)
  end

  # ---- _msearch ----

  defp msearch(conn, path_index, ctx) do
    started = System.monotonic_time(:millisecond)

    with {:ok, body, conn} <- body(conn),
         {:ok, pairs} <- ndjson(body),
         # the request took one token; each further search takes one more
         :ok <- extra_charge(ctx, length(pairs) - 1) do
      responses = Enum.map(pairs, &msearch_one(conn, ctx, path_index, &1))
      ok(conn, %{took: System.monotonic_time(:millisecond) - started, responses: responses})
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp extra_charge(_ctx, n) when n < 1, do: :ok
  defp extra_charge(ctx, n), do: Access.charge(ctx.actor, ctx.settings, n)

  defp msearch_one(conn, ctx, path_index, {header, search}) do
    result =
      case header_index(header["index"]) || path_index do
        nil -> {:error, ES.es_error(:action_request_validation_exception, "index is missing")}
        index -> op(conn, ctx, %{"kind" => "search", "index" => index, "body" => search})
      end

    case result do
      {:ok, res} -> Map.put(res, "status", 200)
      {:error, e} -> item_error(e)
    end
  end

  defp header_index(l) when is_list(l), do: Enum.join(l, ",")
  defp header_index(s) when is_binary(s) and s != "", do: s
  defp header_index(_), do: nil

  defp item_error(%Error{} = e) do
    cause = %{type: (e.details || %{})[:type] || type(e.code), reason: e.message}
    %{"error" => Map.put(cause, :root_cause, [cause]), "status" => e.status}
  end

  @doc false
  # an _msearch body: header and body lines in pairs
  def ndjson(body) do
    lines = body |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    with {:ok, docs} <- decode_lines(lines),
         true <-
           rem(length(docs), 2) == 0 ||
             {:error, ES.es_error(:parsing_exception, "a header without a body")},
         pairs = docs |> Enum.chunk_every(2) |> Enum.map(&List.to_tuple/1),
         true <-
           length(pairs) <= @max_searches ||
             {:error,
              ES.es_error(:illegal_argument_exception, "at most #{@max_searches} searches")} do
      {:ok, pairs}
    end
  end

  defp decode_lines(lines) do
    Enum.reduce_while(lines, {:ok, []}, fn line, {:ok, acc} ->
      case Jason.decode(line) do
        {:ok, m} when is_map(m) -> {:cont, {:ok, [m | acc]}}
        _ -> {:halt, {:error, ES.es_error(:parsing_exception, "a line is not a JSON object")}}
      end
    end)
    |> case do
      {:ok, docs} -> {:ok, Enum.reverse(docs)}
      e -> e
    end
  end

  # ---- body ----

  defp body(conn) do
    case read_body(conn, length: @max_body) do
      {:ok, body, conn} -> {:ok, body, conn}
      {:more, _, _} -> {:error, Error.new(:payload_too_large, "the request body is too large")}
      {:error, _} -> {:error, Error.new(:invalid_input, "the request body could not be read")}
    end
  end

  defp json(""), do: {:ok, %{}}

  defp json(body) do
    case Jason.decode(body) do
      {:ok, m} when is_map(m) -> {:ok, m}
      _ -> {:error, ES.es_error(:parsing_exception, "the request body is not a JSON object")}
    end
  end
end
