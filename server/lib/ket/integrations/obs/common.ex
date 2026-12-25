defmodule Ket.Integrations.Obs.Common do
  @moduledoc """
  What the observability kinds share (#397, #398, #399): the install's HTTP client (`request/4` through
  `Ket.Connectors.HTTP`: the egress guard, the tenant header, bearer or basic auth, a 4 MiB reply cap, `Retry-After`),
  its config schema (the 12 §7.2 data source settings, `export_endpoint`, and
  `Ket.Integrations.Obs.config_properties/1`), checks, vendor paging (`collect/4`), pages and the normalized-query
  plumbing.

  A client call answers `{:ok, json}`, `{:rate_limited, ms | nil}` on a `429`, `{:error, :not_found}` on a `404`,
  `{:error, :too_large}` for a reply over 4 MiB, or `{:error, message}`; `failed/1` turns the atoms into messages.

  A vendor that stopped before it had read everything (a scan limit, a timeout) answers `{:cut, rows, message}`, the
  message with the setting to change. `collect/4` hands it on as `{:cut, message}` in place of `more?`: a page then
  is `{:partial, message}` (the runner asks for a smaller window), a live answer is `partial`.
  """
  alias Ket.Connectors.{HTTP, Observability}
  alias Ket.Error
  alias Ket.Integrations.Kinds
  alias Ket.Integrations.Kinds.DataSources
  alias Ket.Integrations.Obs
  alias Ket.Integrations.Obs.Otlp
  alias Ket.Obs.Query

  @too_large "the reply is larger than 4 MiB; narrow the query or lower page_size"
  # a user's regular expression runs with a bounded number of match steps
  @match_limits [{:match_limit, 100_000}, {:match_limit_recursion, 100_000}]
  # the spans read for one trace search answer
  @max_search_spans 10_000
  # the traces read whole for a search their duration decides
  @candidates 100
  @hour 3_600_000
  # the attributes a vendor that keeps one flat list got from the resource (OpenTelemetry's resource namespaces)
  @resource ~w(service. deployment. host. k8s. cloud. container. process. os. telemetry. faas. device.)

  @severities %{
    "trace" => 1,
    "debug" => 5,
    "info" => 9,
    "information" => 9,
    "notice" => 10,
    "warn" => 13,
    "warning" => 13,
    "error" => 17,
    "err" => 17,
    "fatal" => 21,
    "critical" => 21,
    "panic" => 21
  }

  @doc """
  The config schema of observability kind `mod`: the data source settings plus the pull and export ones. `extra`
  adds settings; a `nil` value removes a shared one.
  """
  def config_schema(mod, example, extra \\ %{}) do
    base = DataSources.config_schema(example)

    props =
      base["properties"]
      |> Map.merge(Obs.config_properties(mod))
      |> Map.put("export_endpoint", %{
        "type" => "string",
        "format" => "uri",
        "maxLength" => 2048,
        "title" => "Export endpoint",
        "description" =>
          "Where Ket sends data, when it is not the base URL (e.g. the collector's :4318)"
      })
      |> Map.merge(extra)
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    Map.put(base, "properties", props)
  end

  @doc "A string setting (`secret` ones go to the credentials)."
  def text_setting(title, description, opts \\ []) do
    %{"type" => "string", "maxLength" => 2048, "title" => title}
    |> Map.merge(if description == "", do: %{}, else: %{"description" => description})
    |> Map.merge(Map.new(Keyword.delete(opts, :secret), fn {k, v} -> {to_string(k), v} end))
    |> then(&if(opts[:secret], do: Map.put(&1, "writeOnly", true), else: &1))
  end

  @doc "GET `path` with `query` on the install (`request/4`); a reply over the cap is a message, not an atom."
  def get(inst, path, query \\ %{}) do
    case request(inst, "GET", path, query: query) do
      {:error, :too_large} -> {:error, @too_large}
      other -> other
    end
  end

  @doc """
  `method path` on the install's base URL, the reply decoded as JSON. `opts`: `:query`, `:json` (the body), `:headers`
  (a map; a vendor's own auth header goes here), `:body` (text, instead of `:json`). The install's bearer or basic credentials are always sent.
  """
  def request(inst, method, path, opts \\ []) do
    with {:ok, reply} <- send_request(inst, method, path, opts), do: decode(reply)
  end

  @doc """
  `request/4` without decoding: `{:ok, %{status, headers, body, truncated}}` whatever the status. With the option
  `unreachable: true` a failure that may pass (DNS, connection, timeout) is `{:unreachable, message}`.
  """
  def send_request(inst, method, path, opts \\ []) do
    settings =
      inst.config
      |> Map.take(["base_url", "tenant", "headers"])
      |> Map.reject(fn {_, v} -> v in [nil, ""] end)

    creds = Map.take(inst.credentials || %{}, ["bearer_token", "username", "password"])
    tenant = if t = settings["tenant"], do: %{"X-Scope-OrgID" => t}, else: %{}

    payload = %{
      "method" => method,
      "path" => path,
      "query" => opts[:query],
      "json" => opts[:json],
      "body" => opts[:body],
      "headers" => Map.merge(tenant, opts[:headers] || %{})
    }

    with :ok <- Observability.validate(settings, creds) do
      # the kinds only send reads; some vendors take theirs as a POST
      cfg = Observability.cfg(settings, creds)

      case HTTP.query(cfg, "request", payload, %{timeout: Obs.timeout_ms(inst), access: :write}) do
        {:ok, reply} ->
          {:ok, reply}

        {:error, %Error{code: c, message: m}} when c in [:connector_error, :deadline_exceeded] ->
          unreachable(m, opts)

        {:error, %Error{message: m}} ->
          {:error, m}

        {:error, {:connect, m}} ->
          unreachable(m, opts)
      end
    end
  end

  defp unreachable(m, opts), do: {if(opts[:unreachable], do: :unreachable, else: :error), m}

  @doc "A `send_request/4` reply as the client's answer (the module doc)."
  def decode(%{status: 429, headers: h}),
    do: {:rate_limited, Kinds.Otlp.retry_after(Map.to_list(h))}

  def decode(%{status: 404}), do: {:error, :not_found}

  def decode(%{status: s}) when s in [401, 403],
    do:
      {:error,
       "authentication failed (HTTP #{s}): check the credentials and their read permission"}

  def decode(%{status: 414}),
    do:
      {:error,
       "HTTP 414: the request URL is longer than a proxy in front of the vendor allows: raise its limit " <>
         "(nginx: large_client_header_buffers 4 64k) or name fewer metrics and services in the settings"}

  def decode(%{status: s, truncated: true}) when s in 200..299, do: {:error, :too_large}

  def decode(%{status: s, body: body}) when s in 200..299 do
    with true <- is_binary(body), {:ok, json} <- Jason.decode(body) do
      {:ok, json}
    else
      _ -> {:error, "the reply is not JSON: check the base URL"}
    end
  end

  def decode(%{status: s, body: body}) do
    case upstream(body) do
      "" -> {:error, "HTTP #{s}"}
      m -> {:error, "HTTP #{s}: #{m}"}
    end
  end

  # {"error": "..."}, {"error": {"message" | "reason": "..."}}, {"message": "..."}, {"errors": ["..."]} or a text body
  defp upstream(body) when is_binary(body) do
    text =
      case Jason.decode(body) do
        {:ok, %{"error" => e}} when is_binary(e) -> e
        {:ok, %{"error" => %{"message" => m}}} when is_binary(m) -> m
        {:ok, %{"error" => %{"reason" => m}}} when is_binary(m) -> m
        {:ok, %{"message" => m}} when is_binary(m) -> m
        {:ok, %{"errors" => [m | _]}} when is_binary(m) -> m
        _ -> body
      end

    text |> String.replace(~r/\s+/, " ") |> String.trim() |> String.slice(0, 300)
  end

  defp upstream(_body), do: ""

  @doc "A client failure with its atoms as messages (`{:rate_limited, ms}` stays, for `pull` and `backfill`)."
  def failed({:error, :not_found}),
    do:
      {:error,
       "not found (HTTP 404): check the base URL and the names in the settings (project, stream, index)"}

  def failed({:error, :too_large}), do: {:error, @too_large}
  def failed({:error, m}) when is_binary(m), do: {:error, m}
  def failed({:rate_limited, ms}), do: {:rate_limited, ms}
  def failed({:partial, m}), do: {:error, m}
  def failed({:cut, _rows, m}), do: {:error, m}

  @doc "`fun` over the rows of a client answer, whole or cut; a failure stays."
  def map_rows({:ok, rows}, fun), do: {:ok, fun.(rows)}
  def map_rows({:cut, rows, m}, fun), do: {:cut, fun.(rows), m}
  def map_rows(failure, _fun), do: failure

  @doc "A client answer of rows as `{:ok, rows, cut?}` or a failure (`labels` queries)."
  def rows({:ok, rows}), do: {:ok, rows, false}
  def rows({:cut, rows, _m}), do: {:ok, rows, true}
  def rows(failure), do: failure

  @doc "The answer of one query for up to `limit` rows as `collect/4` gives it."
  def one_page({:ok, rows}, limit), do: {:ok, rows, length(rows) >= limit}
  def one_page({:cut, rows, m}, _limit), do: {:ok, rows, {:cut, m}}
  def one_page(failure, _limit), do: failed(failure)

  @doc "A client failure as a normalized query's `{:error, message}`."
  def query_failed({:rate_limited, _}), do: {:error, "rate limited (HTTP 429): try again later"}
  def query_failed(other), do: failed(other)

  @doc """
  Reads vendor pages up to `limit` items: `fetch.(cursor, size)` answers `{:ok, items, next}` (`next` nil on the
  last page) or a client failure. Answers `{:ok, items, more?}` (`more?` is `{:cut, message}` when the vendor stopped
  early). `size` is the vendor's page size; a reply over 4 MiB
  is asked again at half of it, so big items shrink the page instead of failing the pull.
  """
  @spec collect(pos_integer(), pos_integer(), term(), (term(), pos_integer() -> term())) ::
          {:ok, [term()], boolean() | {:cut, String.t()}}
          | {:rate_limited, non_neg_integer() | nil}
          | {:error, String.t()}
  def collect(limit, size, cursor, fetch), do: collect([], limit, size, cursor, fetch)

  defp collect(acc, left, size, cursor, fetch) do
    ask = min(size, left)

    case fetch.(cursor, ask) do
      {:ok, items, nil} ->
        {:ok, Enum.concat(Enum.reverse([items | acc])), false}

      {:ok, [], _next} ->
        {:ok, Enum.concat(Enum.reverse(acc)), false}

      {:ok, items, _next} when length(items) >= left ->
        {:ok, Enum.concat(Enum.reverse([items | acc])), true}

      {:ok, items, next} ->
        collect([items | acc], left - length(items), size, next, fetch)

      {:cut, items, m} ->
        {:ok, Enum.concat(Enum.reverse([items | acc])), {:cut, m}}

      {:error, :too_large} when ask > 1 ->
        collect(acc, left, div(ask, 2), cursor, fetch)

      {:error, :too_large} ->
        {:error, "one item is larger than 4 MiB: exclude its service (exclude_services)"}

      other ->
        failed(other)
    end
  end

  @doc "The next offset of an offset-paged read (`collect/4`), nil when the page was short."
  def next_offset(offset, items, size),
    do: if(length(items) >= size, do: offset + length(items))

  @doc """
  `collect/4` for a vendor without a cursor whose rows are ordered by time: `read.({from, to}, size)` answers the
  rows of the half-open window in order `dir` (`:asc`, `:desc`), `time.(row)` gives a row's time in the window's
  unit. No field is sure to tell rows of one time apart, so an offset could repeat some and skip others: a page starts
  again at the last time instead, without the rows of that time already read. `max` is the vendor's row limit.

  shortcut: rows past `max` that share one time are skipped (more than `max` spans in one millisecond), add a second
  sort key to a vendor that has one when that is real data.
  """
  def collect_by_time(limit, size, window, dir, time, read, max \\ 1_000_000) do
    collect(limit, size, {window, []}, fn {window, seen}, n ->
      ask = n + length(seen)

      case read.(window, ask) do
        {:ok, rows} ->
          {:ok, rows -- seen, next_window(rows, ask, window, dir, time, max - size)}

        other ->
          map_rows(other, &(&1 -- seen))
      end
    end)
  end

  defp next_window(rows, ask, _window, _dir, _time, _max) when length(rows) < ask, do: nil

  defp next_window(rows, _ask, {from, to}, dir, time, max) do
    last = time.(List.last(rows))
    seen = Enum.filter(rows, &(time.(&1) == last))

    case {dir, length(seen) > max} do
      {:asc, false} -> {{last, to}, seen}
      {:asc, true} -> {{last + 1, to}, []}
      {:desc, false} -> {{from, last + 1}, seen}
      {:desc, true} -> {{from, last}, []}
    end
  end

  @doc """
  Every span of the traces `ids`, up to `n` (the `whole` of `search_traces/3`): `read.(ids, n)` for each `size` ids,
  which keeps a statement short.
  """
  def whole(ids, size, n, read) do
    ids
    |> Enum.chunk_every(size)
    |> Enum.reduce_while({:ok, [], false}, fn ids, {:ok, acc, cut?} ->
      case read.(ids, n - length(acc)) do
        {:ok, spans, false} ->
          {:cont, {:ok, acc ++ spans, cut?}}

        {:ok, spans, {:cut, _}} when length(acc) + length(spans) < n ->
          {:cont, {:ok, acc ++ spans, true}}

        {:ok, spans, _more?} ->
          {:halt, {:ok, acc ++ spans, true}}

        failure ->
          {:halt, failure}
      end
    end)
  end

  @doc "A kind check: `get/3` of `path` as `:ok` or `{:error, message}`."
  def check(inst, path, query \\ %{}) do
    case get(inst, path, query) do
      {:ok, _} -> :ok
      {:rate_limited, _} -> :ok
      failure -> failed(failure)
    end
  end

  @doc """
  A pull page of normalized items that pass the install's service filter; `full` when the vendor had more,
  `{:partial, message}` when it stopped early.
  """
  def page(_inst, _signal, _items, {:cut, m}), do: {:partial, m}

  def page(inst, signal, items, full) do
    items = keep_services(inst, items)

    {:ok,
     %{
       request: Otlp.request(signal, items),
       count: length(items),
       newest_ms: items |> Enum.map(&time_ms/1) |> Enum.max(fn -> nil end),
       full: full
     }}
  end

  defp time_ms(%{"start_ns" => ns}), do: div(ns, 1_000_000)
  defp time_ms(%{"time_ns" => ns}), do: div(ns, 1_000_000)
  defp time_ms(%{"ts_ms" => ms}), do: ms

  @doc "The newest start (ms) of normalized spans, or nil."
  def newest_span(spans),
    do: spans |> Enum.map(&div(&1["start_ns"], 1_000_000)) |> Enum.max(fn -> nil end)

  @doc "Items whose service passes the install's filter."
  def keep_services(inst, items), do: Enum.filter(items, &Obs.service?(inst, &1["service"]))

  @doc "The install's service filter as `{only, except}`, for a vendor that can apply it itself."
  def service_lists(inst),
    do: {inst.config["services"] || [], inst.config["exclude_services"] || []}

  @doc "A `{:error, message}` for a query shape the kind does not answer."
  def unsupported(kind, query),
    do: {:error, "#{kind} does not answer #{Query.shape(query)} queries"}

  @doc "The `trace_get` result of normalized spans (not_found when empty), `partial` when the vendor stopped early."
  def trace_result(spans, more? \\ false)
  def trace_result([], {:cut, m}), do: {:error, m}
  def trace_result([], _more?), do: {:error, "trace not found"}

  def trace_result(spans, {:cut, _}),
    do: {:ok, %{"spans" => Enum.map(spans, &Otlp.view/1), "partial" => true}}

  def trace_result(spans, _more?), do: {:ok, %{"spans" => Enum.map(spans, &Otlp.view/1)}}

  @doc "Trace summaries from normalized spans grouped by trace, newest first, cut to `limit`."
  def summaries(spans, limit) do
    spans
    |> Enum.group_by(& &1["trace_id"])
    |> Enum.map(fn {tid, ss} ->
      start = ss |> Enum.map(& &1["start_ns"]) |> Enum.min()
      finish = ss |> Enum.map(& &1["end_ns"]) |> Enum.max()
      root = Enum.find(ss, &is_nil(&1["parent_span_id"])) || Enum.min_by(ss, & &1["start_ns"])

      %{
        "trace_id" => tid,
        "root_service" => root["service"],
        "root_name" => root["name"],
        "start_ms" => div(start, 1_000_000),
        "duration_ms" => (finish - start) / 1_000_000,
        "span_count" => length(ss),
        "error_count" => Enum.count(ss, &(&1["status_code"] == 2))
      }
    end)
    |> Enum.sort_by(& &1["start_ms"], :desc)
    |> Enum.take(limit)
  end

  @doc "Whether a trace summary passes a `trace_search`'s duration filters (applied after fetching)."
  def duration?(t, q) do
    (q.min_duration_ms == nil or t["duration_ms"] >= q.min_duration_ms) and
      (q.max_duration_ms == nil or t["duration_ms"] <= q.max_duration_ms)
  end

  @doc """
  The window of a `trace_get`: the query's own hint, else the last `trace_lookback_days` (default 7), for vendors that
  need a time range to find a trace.
  """
  def trace_window(_inst, %{from_ms: from, to_ms: to}) when is_integer(from) and is_integer(to),
    do: {from, to}

  def trace_window(inst, _q) do
    now = System.system_time(:millisecond)

    days =
      case inst.config["trace_lookback_days"] do
        n when is_integer(n) and n in 1..365 -> n
        _ -> 7
      end

    {now - days * 24 * @hour, now + @hour}
  end

  @doc "The `trace_lookback_days` setting (`trace_window/2`)."
  def lookback_property,
    do: %{
      "trace_lookback_days" => %{
        "type" => "integer",
        "title" => "Trace lookup range (days)",
        "minimum" => 1,
        "maximum" => 365,
        "default" => 7,
        "description" => "How far back a trace is looked up by its id"
      }
    }

  @doc """
  The answer of a `trace_search`: `matching.(n, order)` gives up to `n` matching spans (`order`: `:newest` or
  `:longest` first), whose traces are then read whole with `whole.(trace_ids, from_ms, to_ms, n)`; both answer
  `{:ok, spans, more?}` or a failure.

  A trace can be long without a long span, so its duration is checked here, over the whole trace. When the newest
  spans are not all there are and do not settle a search by duration (`min_duration_ms`, `order: "slowest"`), the
  traces of the longest spans are read too; such an answer is good but not proven complete: `partial`.
  """
  def search_traces(%Query.TraceSearch{} = q, matching, whole) do
    n = min(q.limit * 20, @max_search_spans)

    with {:ok, found, more?} <- matching.(n, :newest),
         {ids, left} = found |> trace_ids() |> Enum.split(at_once(q)),
         {:ok, newest, cut?} <- whole_traces(ids, q, whole),
         early? = match?({:cut, _}, more?),
         open? = early? or ((more? or left != []) and unsettled?(newest, q)),
         {:ok, longest, cut_longest?} <-
           longest_traces(open? and long?(q), ids, n, q, matching, whole) do
      kept = (newest ++ longest) |> passing(q) |> Enum.take(q.limit)
      {:ok, %{"traces" => kept, "partial" => cut? or cut_longest? or open?}}
    else
      failure -> query_failed(failure)
    end
  end

  # whether long traces are asked for
  defp long?(q), do: q.order == "slowest" or q.min_duration_ms != nil

  # the traces read whole in one go: more than asked for when their duration decides
  defp at_once(q),
    do: if(by_duration?(q), do: max(q.limit, @candidates), else: q.limit)

  # whether spans that were not read could still change the answer
  defp unsettled?(newest, q),
    do: q.order == "slowest" or length(passing(newest, q)) < q.limit

  defp longest_traces(false, _known, _n, _q, _matching, _whole), do: {:ok, [], false}

  defp longest_traces(true, known, n, q, matching, whole) do
    with {:ok, found, _more?} <- matching.(n, :longest) do
      found
      |> Enum.sort_by(&(&1["start_ns"] - &1["end_ns"]))
      |> trace_ids()
      |> Kernel.--(known)
      |> Enum.take(at_once(q))
      |> whole_traces(q, whole)
    end
  end

  defp trace_ids(spans), do: spans |> Enum.map(& &1["trace_id"]) |> Enum.uniq()

  @doc "Whether the duration of the traces decides which ones answer `q`."
  def by_duration?(q), do: long?(q) or q.max_duration_ms != nil

  @doc "The trace summaries of `spans` that pass the duration filters, in the query's order."
  def passing(spans, q) do
    sums = spans |> summaries(length(spans)) |> Enum.filter(&duration?(&1, q))
    if q.order == "slowest", do: Enum.sort_by(sums, &(-&1["duration_ms"])), else: sums
  end

  defp whole_traces([], _q, _whole), do: {:ok, [], false}

  defp whole_traces(ids, q, whole),
    do: whole.(ids, max(q.from_ms - @hour, 0), q.to_ms + @hour, @max_search_spans)

  @doc """
  The answer of a `log_search` from normalized records: what the vendor could not filter (or filtered loosely) is
  checked here; `partial` when that left the answer short while the vendor had more.
  """
  def log_result({:ok, records, more?}, %Query.LogSearch{} = q) do
    re = q.regex && compile(q.regex)
    kept = Enum.filter(records, &log?(&1, q, re))
    order = if q.direction == "forward", do: :asc, else: :desc
    logs = kept |> Enum.sort_by(& &1["time_ns"], order) |> Enum.take(q.limit)

    # rows of a query that stopped early are not sure to be the first ones
    partial = match?({:cut, _}, more?) or (more? and length(kept) < q.limit)
    {:ok, %{"logs" => Enum.map(logs, &log_view/1), "partial" => partial}}
  end

  def log_result(failure, _q), do: query_failed(failure)

  # `Ket.Obs.Query` checked the pattern; `Regex` would run it without a step limit
  # sobelow_skip ["DOS.Regex"]
  defp compile(pattern) do
    {:ok, re} = :re.compile(pattern, [:unicode])
    re
  end

  defp log?(r, q, re) do
    severity?(r["severity_number"], q) and
      (q.services == [] or r["service"] in q.services) and
      (q.trace_id == nil or r["trace_id"] == q.trace_id) and
      (q.contains == nil or String.contains?(r["body"], q.contains)) and
      (re == nil or :re.run(r["body"], re, [{:capture, :none} | @match_limits]) == :match)
  end

  @doc "Whether a severity number is inside a `log_search`'s range."
  def severity?(n, q),
    do:
      (q.min_severity == nil or n >= q.min_severity) and
        (q.max_severity == nil or n <= q.max_severity)

  @doc "The OTLP severity number of a level name (`info`, `WARN`, `err`), 0 when unknown."
  def severity_number(level) when is_binary(level),
    do: Map.get(@severities, String.downcase(level), 0)

  def severity_number(_level), do: 0

  @doc "The lower-case level names whose severity range a `log_search` touches, nil without a severity filter."
  def levels(%{min_severity: nil, max_severity: nil}), do: nil

  def levels(q) do
    # a level covers four numbers from its own: 17..20 are all errors
    for {name, n} <- Enum.sort(@severities),
        n + 3 >= (q.min_severity || 0) and n <= (q.max_severity || 24),
        do: name
  end

  @doc "A normalized log record as a `Ket.Obs.Query` result record."
  def log_view(r),
    do:
      Map.take(
        r,
        ~w(time_ns service severity_number severity_text body trace_id span_id attributes)
      )

  @doc "Unix nanoseconds of an RFC 3339 time (every fraction digit kept), or nil."
  def iso_ns(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> DateTime.to_unix(dt) * 1_000_000_000 + fraction_ns(s)
      _ -> nil
    end
  end

  def iso_ns(_), do: nil

  # `DateTime` keeps microseconds only
  defp fraction_ns(s) do
    case Regex.run(~r/\.(\d{1,9})/, s) do
      [_, f] -> f |> String.pad_trailing(9, "0") |> String.to_integer()
      _ -> 0
    end
  end

  @doc "Unix milliseconds as an RFC 3339 time."
  def iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  @doc "Unix nanoseconds as an RFC 3339 time with every digit (`iso_ns/1` reads it back)."
  def ns_iso(ns) do
    fraction = ns |> rem(1_000_000_000) |> Integer.to_string() |> String.pad_leading(9, "0")
    seconds = ns |> div(1_000_000_000) |> DateTime.from_unix!() |> DateTime.to_iso8601()
    String.replace_suffix(seconds, "Z", ".#{fraction}Z")
  end

  @doc "A nested object as one level of dotted keys, without nulls and empty strings."
  def flatten(map, prefix \\ "") do
    Enum.reduce(map, %{}, fn
      {_k, v}, acc when v in [nil, ""] -> acc
      {k, %{} = v}, acc -> Map.merge(acc, flatten(v, prefix <> k <> "."))
      {k, v}, acc -> Map.put(acc, prefix <> k, v)
    end)
  end

  @doc "A flat attribute map as `{resource, attributes}`, for a vendor that merges the two (by OpenTelemetry's names)."
  def split_resource(flat) do
    {resource, attributes} =
      Enum.split_with(flat, fn {k, _} -> String.starts_with?(k, @resource) end)

    {resource |> Map.new() |> Map.delete("service.name"), Map.new(attributes)}
  end

  @doc "An attribute value as text (lists and objects as JSON)."
  def text(v) when is_binary(v), do: v
  def text(v) when is_number(v) or is_boolean(v), do: to_string(v)
  def text(v), do: Jason.encode!(v)

  @doc "An OpenTelemetry name as a Prometheus one (`http.route` is `http_route`)."
  def underscored(name), do: String.replace(name, ~r/[^A-Za-z0-9_:]/, "_")

  @doc "A single-quoted SQL string literal; `:backslash` for dialects whose literals read `\\\\` escapes."
  def sql_string(s, mode \\ :standard)
  def sql_string(s, :standard), do: "'" <> String.replace(sql_text(s), "'", "''") <> "'"

  def sql_string(s, :backslash),
    do: "'" <> String.replace(sql_text(s), ["\\", "'"], &("\\" <> &1)) <> "'"

  defp sql_text(s), do: s |> to_string() |> String.replace(<<0>>, "")

  @doc "The base URL Ket exports to: `export_endpoint`, else the base URL (nil without an install)."
  def export_base(nil), do: nil

  def export_base(inst),
    do: String.trim_trailing(inst.config["export_endpoint"] || inst.config["base_url"] || "", "/")

  @doc """
  An OTLP/JSON POST of `req` to `<endpoint><prefix>/v1/<signal>` (`export_base/1`). `opts`: `:headers` (added),
  `:auth` false keeps the install's credentials out (they are for the vendor's read API), `:protobuf` true sends
  `application/x-protobuf`.
  """
  def otlp_wire(inst, signal, req, prefix \\ "", opts \\ []) do
    {type, body} =
      if opts[:protobuf],
        do: {"application/x-protobuf", Kinds.Otlp.protobuf(signal, req)},
        else: {"application/json", Jason.encode!(req)}

    {:ok,
     %{
       method: "POST",
       url: export_base(inst) <> prefix <> "/v1/" <> signal,
       headers: [{"content-type", type} | opts[:headers] || []],
       body: body,
       auth: Keyword.get(opts, :auth, true)
     }}
  end

  @doc "The Alloy body of an `otelcol.exporter.otlphttp` component with `headers` (guides)."
  def alloy_client(endpoint, headers \\ []) do
    lines =
      for {k, v} <- headers, do: "    #{Jason.encode!(k)} = #{Jason.encode!(v)},\n"

    headers = if lines == [], do: "", else: "  headers = {\n#{lines}  }\n"
    "client {\n  endpoint = #{Jason.encode!(endpoint)}\n#{headers}}"
  end

  @doc "The vendor side of a guide that sends OTLP/HTTP to `endpoint` with `headers`."
  def otlp_guide(name, endpoint, headers, notes) do
    config = %{"endpoint" => endpoint}
    config = if headers == [], do: config, else: Map.put(config, "headers", Map.new(headers))

    %{
      "collector" => %{"name" => "otlphttp/" <> name, "config" => config},
      "alloy" => %{
        "component" => "otelcol.exporter.otlphttp",
        "body" => alloy_client(endpoint, headers)
      },
      "notes" => notes
    }
  end

  @doc """
  `values` as one RE2 alternation (Tempo, Loki): only RE2 metacharacters are escaped, since RE2 refuses a backslash
  before a space or `#` (which `Regex.escape/1` adds).
  """
  def re2_alternation(values),
    do: Enum.map_join(values, "|", &String.replace(&1, ~r/[\\.+*?()|\[\]{}^$]/, "\\\\\\0"))

  @doc "A TraceQL / LogQL / PromQL double-quoted string literal."
  def quote_string(s), do: Jason.encode!(s)

  @doc "Microseconds and milliseconds as the vendor APIs take them."
  def us(ms), do: ms * 1000
end
