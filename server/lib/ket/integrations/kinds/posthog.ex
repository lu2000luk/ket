defmodule Ket.Integrations.Kinds.PostHog do
  @moduledoc """
  Kind `posthog` (12 §9.2, #243): PostHog (Cloud or self-hosted) keeps collecting and Ket imports its events
  continuously through `Ket.Integrations.Imports` (`events.source = 'import:posthog'`).

  - **Live** (push): a PostHog CDP "HTTP Webhook" destination POSTs each event to the install's inbound URL with
    `Authorization: Bearer <secret>` (scheme `bearer`). The body is the destination's default template
    `{"event": "{event}", "person": "{person}"}` (or a list of them, or raw PostHog events, or `{"batch": [...]}`):
    the person's properties become `$set`, `$identify` with `$anon_distinct_id` merges like the PostHog compat
    endpoint (02 §5.1), and a redelivery has the same uuid.
  - **History**: a backfill run (`integrations.backfill`, `from`/`to`) reads a PostHog **batch export** in an
    S3-compatible bucket (`history: s3`, JSON Lines, gzip or plain; the events model and the persons model, whose
    rows become `$set` events), newest file first, and saves the cursor after every file, so an interrupted backfill
    with the same window resumes where it stopped. Small projects use HogQL instead (`history: hogql`,
    `POST /api/projects/:id/query/` with keyset pages on `timestamp`, `uuid`; `personal_api_key` with `query:read`).
  - **Catch-up**: a sync run (`integrations.sync_now`) pulls what is newer than the cursor with HogQL when it is
    configured (the first one the last hour), e.g. after the destination was paused.

  HogQL pages are capped by `page_size` (default 10 000, PostHog allows 50 000) and 50 pages per run, one request at
  a time; a `429` waits its `Retry-After` (at most 60 s) once, then the run ends with what it has and the next run
  continues from the cursor. Parquet and Brotli export files, and files whose key names an interval outside the
  window, are skipped (counted in `skipped_files`).
  """
  @behaviour Ket.Integrations.Kind

  alias Ket.Ingest.Compat
  alias Ket.Integrations
  alias Ket.Integrations.Imports
  alias Ket.ObjectStore.S3

  @page_size 10_000
  @max_pages 50
  @max_body 256 * 1_048_576
  @batch 1000

  @impl true
  def meta,
    do: %{
      title: "PostHog",
      category: :analytics,
      description:
        "Imports PostHog events live from a webhook destination and history from a batch export or HogQL.",
      inbound: [scheme: :bearer],
      docs: "docs/guides/ket-as-non-collector.md"
    }

  @impl true
  def config_schema,
    do: %{
      "type" => "object",
      "properties" =>
        Map.merge(Imports.config_properties(), %{
          "history" => %{
            "type" => "string",
            "title" => "History from",
            "enum" => ["s3", "hogql"],
            "default" => "s3",
            "description" =>
              "s3: a PostHog batch export bucket; hogql: the query API (small projects)"
          },
          "host" => %{
            "type" => "string",
            "format" => "uri",
            "maxLength" => 2048,
            "title" => "PostHog URL",
            "default" => "https://us.posthog.com",
            "examples" => ["https://eu.posthog.com"]
          },
          "project_id" => %{
            "type" => "string",
            "pattern" => "^[0-9]{1,20}$",
            "title" => "Project id"
          },
          "personal_api_key" => %{
            "type" => "string",
            "writeOnly" => true,
            "maxLength" => 512,
            "title" => "Personal API key",
            "description" => "Scope query:read"
          },
          "page_size" => %{
            "type" => "integer",
            "minimum" => 100,
            "maximum" => 50_000,
            "title" => "HogQL page size",
            "default" => @page_size
          },
          "s3_endpoint" => %{
            "type" => "string",
            "format" => "uri",
            "maxLength" => 2048,
            "title" => "Bucket endpoint",
            "description" => "Empty for AWS"
          },
          "s3_region" => %{"type" => "string", "maxLength" => 64, "title" => "Bucket region"},
          "s3_bucket" => %{"type" => "string", "maxLength" => 255, "title" => "Bucket"},
          "s3_prefix" => %{"type" => "string", "maxLength" => 1024, "title" => "Key prefix"},
          "s3_access_key_id" => %{
            "type" => "string",
            "writeOnly" => true,
            "maxLength" => 256,
            "title" => "Access key id"
          },
          "s3_secret_access_key" => %{
            "type" => "string",
            "writeOnly" => true,
            "maxLength" => 512,
            "title" => "Secret access key"
          }
        })
    }

  @impl true
  def capabilities, do: ["event_source"]

  @impl true
  def test(inst, _opts) do
    checks =
      [s3: s3?(inst), hogql: hogql?(inst)]
      |> Enum.filter(&elem(&1, 1))
      |> Enum.map(&elem(&1, 0))

    Enum.reduce_while(checks, {:ok, %{"live" => "destination"}}, &probe_step(inst, &1, &2))
  end

  defp probe_step(inst, check, {:ok, acc}) do
    case probe(check, inst) do
      {:ok, details} -> {:cont, {:ok, Map.merge(acc, details)}}
      error -> {:halt, error}
    end
  end

  defp probe(:s3, inst) do
    with {:ok, objects} <- S3.list(store(inst), prefix(inst), max: 1) do
      {:ok, %{"bucket_objects" => length(objects)}}
    end
    |> s3_error()
  end

  defp probe(:hogql, inst) do
    case hogql(inst, "SELECT 1", %{}) do
      {:ok, _} -> {:ok, %{"hogql" => "ok"}}
      {:rate_limited, _} -> {:ok, %{"hogql" => "rate limited"}}
      error -> error
    end
  end

  # the push path has no cheap check: status follows the deliveries and runs
  @impl true
  def health(_inst, _opts), do: :skip

  @impl true
  def receive(inst, %{body: body}, _opts) do
    case Jason.decode(body) do
      {:ok, json} -> inst |> Imports.write(convert(records(json)), :live) |> received()
      _ -> {:error, "the body is not JSON"}
    end
  end

  defp received({:ok, stats}), do: {:ok, stats}
  defp received(error), do: error

  @impl true
  def sync(inst, %{kind: :backfill, params: params, cursor: cursor}, _opts) do
    with {:ok, window} <- window(params) do
      if (inst.config["history"] || "s3") == "s3" and s3?(inst),
        do: s3_backfill(inst, window, cursor || %{}),
        else: hogql_backfill(inst, window, cursor || %{})
    end
  end

  def sync(inst, %{cursor: cursor}, _opts) do
    cursor = cursor || %{}

    if hogql?(inst), do: live_pull(inst, cursor), else: {:ok, %{"read" => 0}, cursor}
  end

  defp live_pull(inst, cursor) do
    state = cursor["hogql"] || %{"ts" => iso(DateTime.add(DateTime.utc_now(), -3600, :second))}
    window = %{"from" => nil, "to" => nil}

    with {:ok, stats, c, _} <-
           pull(inst, window, state, :live, fn st -> Map.put(cursor, "hogql", st) end),
         do: {:ok, stats, c}
  end

  # --- records ------------------------------------------------------------------------------------------------------

  @doc false
  # every PostHog event a body carries: destination payloads, raw events, `{"batch": [...]}` and lists of them
  def records(list) when is_list(list), do: Enum.flat_map(list, &records/1)
  def records(%{"batch" => list}) when is_list(list), do: records(list)

  def records(%{"event" => %{} = ev} = payload) do
    person = payload["person"]
    pp = if is_map(person), do: json_map(person["properties"]), else: %{}
    [Map.put(ev, "person_properties", pp)]
  end

  def records(%{"event" => name} = ev) when is_binary(name), do: [ev]
  def records(%{"person_id" => _} = person), do: [person]
  def records(_), do: []

  @doc false
  # `{source_id, ket_event}` for `Ket.Integrations.Imports.write/3`, through the PostHog compat mapping
  def convert([]), do: []

  def convert(records) do
    raws = Enum.map(records, &raw/1)
    {:ok, _key, events} = Compat.posthog(%{"batch" => raws})
    Enum.zip(Enum.map(raws, & &1["uuid"]), events)
  end

  # a persons-model row of a batch export: the person's properties as a `$set`
  defp raw(%{"person_id" => pid} = r) when not is_map_key(r, "event") do
    version = r["person_version"] || r["version"] || 0

    %{
      "uuid" => "person:#{pid}:#{version}",
      "event" => "$set",
      "distinct_id" => r["distinct_id"],
      "timestamp" => timestamp(r["created_at"] || r["_inserted_at"]),
      "properties" => %{
        "$set" => json_map(r["properties"]),
        "$is_identified" => r["is_identified"] in [true, 1]
      }
    }
  end

  defp raw(r) do
    props = json_map(r["properties"])

    set =
      json_map(r["person_properties"])
      |> Map.merge(json_map(props["$set"]))
      |> Map.merge(json_map(r["set"]))

    set_once = Map.merge(json_map(props["$set_once"]), json_map(r["set_once"]))
    chain = r["elements_chain"]

    props =
      props
      |> put_some("$set", set)
      |> put_some("$set_once", set_once)
      |> put_some("$elements_chain", if(is_binary(chain) and chain != "", do: chain, else: %{}))

    %{
      "uuid" => to_string(r["uuid"] || hash(r)),
      "event" => r["event"],
      "distinct_id" => r["distinct_id"],
      "timestamp" => timestamp(r["timestamp"]),
      "properties" => props
    }
  end

  defp put_some(map, _k, v) when v in [%{}, nil], do: map
  defp put_some(map, k, v), do: Map.put(map, k, v)

  defp hash(r),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(r)) |> Base.encode16(case: :lower)

  defp json_map(%{} = m), do: m

  defp json_map(s) when is_binary(s) and s != "" do
    case Jason.decode(s) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  defp json_map(_), do: %{}

  # ISO 8601 with a zone; ClickHouse-style `2026-12-01 10:00:00.123` (batch exports, HogQL) is UTC
  defp timestamp(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} ->
        iso(dt)

      _ ->
        case NaiveDateTime.from_iso8601(s) do
          {:ok, n} -> n |> DateTime.from_naive!("Etc/UTC") |> iso()
          _ -> s
        end
    end
  end

  defp timestamp(other), do: other

  # always milliseconds, so cursor values compare as text with what HogQL returns
  defp iso(%DateTime{microsecond: {us, _}} = dt),
    do: DateTime.to_iso8601(%{dt | microsecond: {div(us, 1000) * 1000, 3}})

  defp ms(nil), do: nil

  defp ms(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp window(%{"from" => from} = p) when is_binary(from) do
    to = p["to"] || iso(DateTime.utc_now())

    if ms(from) && ms(to),
      do: {:ok, %{"from" => timestamp(from), "to" => timestamp(to)}},
      else: {:error, "from and to must be ISO 8601 times"}
  end

  defp window(_), do: {:error, "a backfill needs from"}

  defp in_window?(raw, %{"from" => from, "to" => to}) do
    t = ms(raw["timestamp"])
    t != nil and t >= ms(from) and t < ms(to)
  end

  # --- batch export in S3 ---------------------------------------------------------------------------------------------

  defp s3?(%{config: c, credentials: k}),
    do:
      is_binary(c["s3_bucket"]) and is_binary(k["s3_access_key_id"]) and
        is_binary(k["s3_secret_access_key"])

  defp store(%{config: c, credentials: k}) do
    S3.new(%{
      "profile" => "s3",
      "endpoint" => c["s3_endpoint"],
      "region" => c["s3_region"],
      "bucket" => c["s3_bucket"],
      "key" => k["s3_access_key_id"],
      "secret" => k["s3_secret_access_key"]
    })
  end

  defp prefix(%{config: c}), do: c["s3_prefix"] || ""

  defp s3_error({:error, %Ket.Error{message: m}}), do: {:error, "the bucket refused: #{m}"}
  defp s3_error(other), do: other

  defp s3_backfill(inst, window, cursor) do
    state = cursor["backfill"]
    key = Map.put(window, "via", "s3")
    resume = state && Map.take(state, ~w(from to via)) == key && state["done"] != true
    below = if resume, do: state["below"]
    cfg = store(inst)

    with {:ok, objects} <- inst |> prefix() |> then(&S3.list(cfg, &1)) |> s3_error() do
      keys =
        objects
        |> Enum.map(& &1.key)
        |> Enum.reject(&String.ends_with?(&1, "/"))
        |> Enum.filter(&(below == nil or &1 < below))
        |> Enum.sort(:desc)

      start = %{
        "files" => 0,
        "skipped_files" => 0,
        "read" => 0,
        "written" => 0,
        "outside_window" => 0
      }

      keys
      |> Enum.reduce_while({:ok, start}, &s3_step({inst, cfg, window, cursor, key}, &1, &2))
      |> case do
        {:ok, st} -> {:ok, st, Map.put(cursor, "backfill", Map.put(key, "done", true))}
        error -> error
      end
    end
  end

  # one export file; the cursor then says every key from this one down is done
  defp s3_step({inst, cfg, window, cursor, key}, k, {:ok, st}) do
    case s3_file(inst, cfg, k, window) do
      {:ok, file} ->
        Integrations.save_cursor(inst.id, Map.put(cursor, "backfill", Map.put(key, "below", k)))
        {:cont, {:ok, add(st, file)}}

      error ->
        {:halt, error}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  # the path is a file name this run makes under the temp dir, never input
  defp s3_file(inst, cfg, key, window) do
    if String.ends_with?(key, [".parquet", ".br"]) or outside_interval?(key, window) do
      {:ok, %{"skipped_files" => 1}}
    else
      path = Path.join(System.tmp_dir!(), "ket_posthog_#{System.unique_integer([:positive])}")

      try do
        with {:ok, _} <- cfg |> S3.download(key, path) |> s3_error() do
          read_lines(inst, path, window)
        end
      after
        File.rm(path)
      end
    end
  end

  # PostHog batch-export keys name their interval (`<start>-<end>.jsonl`); one outside the window is not downloaded.
  # Keys without an interval are read and filtered per row.
  defp outside_interval?(key, %{"from" => from, "to" => to}) do
    with [_, s, e] <-
           Regex.run(
             ~r/(\d{4}-\d\d-\d\dT[\d:.]+(?:Z|[+-]\d\d:\d\d))-(\d{4}-\d\d-\d\dT[\d:.]+(?:Z|[+-]\d\d:\d\d))/,
             Path.basename(key)
           ),
         s when is_integer(s) <- ms(s),
         e when is_integer(e) <- ms(e) do
      e <= ms(from) or s >= ms(to)
    else
      _ -> false
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  # the path is a file this run created under the temp dir, never input
  defp read_lines(inst, path, window) do
    path
    |> File.stream!([:compressed])
    |> Stream.map(&String.trim/1)
    |> Stream.reject(&(&1 == ""))
    |> Stream.chunk_every(@batch)
    |> Enum.reduce_while({:ok, %{"files" => 1}}, &lines_step(inst, window, &1, &2))
  end

  defp lines_step(inst, window, lines, {:ok, st}) do
    recs = lines |> Enum.map(&decode_line/1) |> Enum.flat_map(&records/1)
    {inside, outside} = Enum.split_with(recs, &in_window?(raw(&1), window))

    case Imports.write(inst, convert(inside), :backfill) do
      {:ok, stats} ->
        {:cont, {:ok, st |> add(stats) |> add(%{"outside_window" => length(outside)})}}

      error ->
        {:halt, error}
    end
  end

  defp decode_line(line) do
    case Jason.decode(line) do
      {:ok, m} -> m
      _ -> nil
    end
  end

  defp add(a, b), do: Map.merge(a, b, fn _k, x, y -> x + y end)

  # --- HogQL ----------------------------------------------------------------------------------------------------------

  defp hogql?(%{config: c, credentials: k}),
    do: is_binary(c["project_id"]) and is_binary(k["personal_api_key"])

  defp hogql_backfill(inst, window, cursor) do
    if hogql?(inst) do
      key = Map.put(window, "via", "hogql")
      state = cursor["backfill"]
      resume = state && Map.take(state, ~w(from to via)) == key && state["done"] != true
      start = if resume, do: Map.take(state, ~w(ts uuid)), else: %{"ts" => window["from"]}

      wrap = fn st -> Map.put(cursor, "backfill", Map.merge(key, st)) end

      case pull(inst, window, start, :backfill, wrap) do
        {:ok, stats, c, :done} -> {:ok, stats, put_in(c, ["backfill", "done"], true)}
        {:ok, stats, c, :more} -> {:ok, stats, c}
        error -> error
      end
    else
      {:error,
       "set up a batch export bucket or HogQL (project_id and personal_api_key) for history"}
    end
  end

  # keyset pages after `state` (`ts`, `uuid`) up to `@max_pages`; `wrap` builds the install cursor of a state
  defp pull(inst, window, state, mode, wrap) do
    size = inst.config["page_size"] || @page_size

    step = &pull_page({inst, window, mode, wrap, size}, &1, &2)
    result = Enum.reduce_while(1..@max_pages, {:ok, %{"pages" => 0, "read" => 0}, state}, step)

    case result do
      {:ok, st, s} -> {:ok, st, wrap.(s), :more}
      {:ok, st, s, done} -> {:ok, st, wrap.(s), done}
      error -> error
    end
  end

  defp pull_page({inst, window, mode, wrap, size}, _n, {:ok, st, s}) do
    with {:ok, rows} <- page(inst, window, s, size),
         recs = Enum.map(rows, &hogql_record/1),
         {:ok, stats} <- Imports.write(inst, convert(recs), mode) do
      s = next_state(s, recs)
      Integrations.save_cursor(inst.id, wrap.(s))
      st = st |> add(stats) |> add(%{"pages" => 1})
      if length(rows) < size, do: {:halt, {:ok, st, s, :done}}, else: {:cont, {:ok, st, s}}
    else
      {:rate_limited, _} -> {:halt, {:ok, add(st, %{"rate_limited" => 1}), s, :more}}
      error -> {:halt, error}
    end
  end

  defp next_state(s, []), do: s

  defp next_state(_s, recs),
    do: recs |> List.last() |> then(&%{"ts" => &1["timestamp"], "uuid" => &1["uuid"]})

  defp page(inst, window, state, size) do
    conds =
      ["timestamp >= toDateTime({after_ts})"] ++
        if(state["uuid"],
          do: ["(timestamp > toDateTime({after_ts}) OR toString(uuid) > {after_uuid})"],
          else: []
        ) ++
        if(window["to"], do: ["timestamp < toDateTime({to})"], else: [])

    query = """
    SELECT uuid, event, distinct_id, properties, timestamp, person.properties
    FROM events WHERE #{Enum.join(conds, " AND ")}
    ORDER BY timestamp, toString(uuid) LIMIT #{size}
    """

    values =
      %{"after_ts" => state["ts"], "after_uuid" => state["uuid"], "to" => window["to"]}
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    with {:ok, %{"results" => rows}} when is_list(rows) <- hogql(inst, query, values),
         do: {:ok, rows}
  end

  defp hogql_record([uuid, event, did, props, ts, person | _]),
    do: %{
      "uuid" => to_string(uuid),
      "event" => event,
      "distinct_id" => did,
      "properties" => props,
      "timestamp" => timestamp(ts),
      "person_properties" => person
    }

  defp hogql_record(_), do: %{}

  defp hogql(inst, query, values, retried \\ false) do
    host = String.trim_trailing(inst.config["host"] || "https://us.posthog.com", "/")
    url = "#{host}/api/projects/#{inst.config["project_id"]}/query/"

    body =
      Jason.encode!(%{
        "query" => %{"kind" => "HogQLQuery", "query" => query, "values" => values},
        "name" => "ket import"
      })

    headers = [
      {"authorization", "Bearer " <> inst.credentials["personal_api_key"]},
      {"content-type", "application/json"},
      {"accept", "application/json"}
    ]

    opts = [
      timeout: 60_000,
      max_body: @max_body,
      overflow: :error,
      allow_private: true,
      allow_hosts: Keyword.get(Application.get_env(:ket, __MODULE__, []), :allow_hosts, [])
    ]

    inst |> answer(query, values, retried, Ket.Egress.request("POST", url, headers, body, opts))
  end

  defp answer(_inst, _query, _values, _retried, {:ok, %{status: 200, body: b}}) do
    case Jason.decode(b) do
      {:ok, json} -> {:ok, json}
      _ -> {:error, "PostHog answered with a body that is not JSON"}
    end
  end

  defp answer(inst, query, values, retried, {:ok, %{status: 429} = r}) do
    wait = retry_after(r.headers)

    if retried or wait > 60,
      do: {:rate_limited, wait},
      else: wait_retry(inst, query, values, wait)
  end

  defp answer(_inst, _query, _values, _retried, {:ok, %{status: s}}) when s in [401, 403],
    do: {:error, "PostHog refused the personal API key (#{s})"}

  defp answer(_inst, _query, _values, _retried, {:ok, %{status: s}}),
    do: {:error, "PostHog answered #{s}"}

  defp answer(_inst, _query, _values, _retried, {:error, reason}),
    do: {:error, "PostHog is unreachable: #{inspect(reason)}"}

  defp wait_retry(inst, query, values, wait) do
    Process.sleep(wait * 1000)
    hogql(inst, query, values, true)
  end

  defp retry_after(headers) do
    with {_, v} <- List.keyfind(headers, "retry-after", 0),
         {n, _} <- Integer.parse(v) do
      max(n, 0)
    else
      _ -> 1
    end
  end
end
