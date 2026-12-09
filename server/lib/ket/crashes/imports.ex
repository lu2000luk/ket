defmodule Ket.Crashes.Imports do
  @moduledoc """
  Sentry and GlitchTip crash import (12 §10.2, #246): the shared code of the integration kinds `sentry`
  (`Ket.Crashes.Imports.Sentry`) and `glitchtip` (`Ket.Crashes.Imports.GlitchTip`).

  - **History and polling** (`sync/4`): issues of the organization (optionally some projects) whose events fall in a
    time window, `GET /api/0/organizations/{org}/issues/?query=&start&end&sort=date&limit=100` (an empty query keeps
    resolved issues), paged by the `Link` header cursor; a `Link` header that does not parse (one GlitchTip code
    path) falls back to time-window paging (the next page ends at the oldest `lastSeen`). For each issue its events,
    newest first, up to `events_per_issue` (0 = all) and only those newer than the window start: Sentry
    `…/issues/{id}/events/?full=true`, GlitchTip the list then `/api/0/issues/{id}/events/{event_id}/json/` per event.
    A `backfill` run (`integrations.backfill`) takes `from` / `to`; a `sync` run (the 2-minute poll, `sync_now`) continues
    from the cursor's `since` (first run: `history_days` back). `X-Sentry-Rate-Limit-Remaining: 0` waits until
    `X-Sentry-Rate-Limit-Reset` (at most 60 s, counted in `rate_limit_waits`).
  - **Webhooks** (`receive/3`): Sentry internal-integration webhooks verified by `Sentry-Hook-Signature` (the
    endpoint's `hmac` scheme; its secret is set to the integration's client secret): `issue` (created, resolved,
    ignored/archived, unresolved, assigned) drives state, `error.created` and `event_alert.triggered` carry a full
    event. GlitchTip's alert webhooks carry no event: they start a poll.
  - **Conversion**: an API event (`entries` of type exception, threads, breadcrumbs, request, message; camelCase
    frames; `tags` as `[{key, value}]`; `release` as an object) or an ingest-shaped one (webhooks, GlitchTip's JSON
    view) becomes the Sentry ingest event `Ket.Crashes.Ingest.import_event/3` takes (normalize, consent, PII, DSR,
    WAL, then the pipeline: occurrence, `$crash` event, alert rules, `crash.report` hooks). The fingerprint is
    `["$import", <int_ id>, <source issue id>]`, so one source issue is one Ket issue; an `imported_from` tag names
    the source. `user.id` becomes the app user id; email, username and IP are dropped by normalization.
  - **Dedupe**: the occurrence id is the source's `event_id`; an event already in Ket (sent to a Ket DSN too, or
    imported before) is skipped: the edge's dedupe window, then one occurrence lookup per event.
  - **State**: the Ket issue gets the source issue as a link (`provider` sentry/glitchtip, `external_id`,
    `integration_id`) and its status (`Ket.Crashes.Jobs.ImportState`, retried until the pipeline created the issue;
    a Ket change newer than the source's wins). Ket → source: a status change by anyone but an integration is sent
    back with `PUT …/issues/{id}/` when the install has `write_back` (`Ket.Crashes.Jobs.ImportWriteBack`); the echo
    of the integration's own change is ignored.
  - **Out**: as a `notification_channel`, a crash alert's occurrence is forwarded to the install's `dsn` as an
    envelope (the normalized event when it is still stored, else a message event).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Crashes.{Grouping, Ingest, Issue, IssueActivity, Issues, Normalize, Occurrences}
  alias Ket.Crashes.Jobs.{ImportState, ImportWriteBack}
  alias Ket.Integrations.Integration
  alias Ket.Repo

  require Logger

  @kinds ~w(sentry glitchtip)
  @page 100
  @max_pages 50
  @timeout 15_000
  @max_wait_s 60
  @default_history_days 7
  @frame_keys %{
    "absPath" => "abs_path",
    "lineNo" => "lineno",
    "colNo" => "colno",
    "inApp" => "in_app",
    "rawFunction" => "raw_function",
    "instructionAddr" => "instruction_addr",
    "symbolAddr" => "symbol_addr",
    "imageAddr" => "image_addr",
    "addrMode" => "addr_mode"
  }

  @type flavor :: :sentry | :glitchtip

  @doc "The kind keys."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  # --- kind callbacks ------------------------------------------------------------------------------------------------

  @doc false
  def meta(:sentry),
    do: %{
      title: "Sentry",
      category: :crashes,
      description: "Crashes from sentry.io or self-hosted Sentry: history, webhooks and polling.",
      inbound: [scheme: :hmac, signature_header: "sentry-hook-signature"],
      docs: "docs/guides/integrations/crash-imports.md"
    }

  def meta(:glitchtip),
    do: %{
      title: "GlitchTip",
      category: :crashes,
      description: "Crashes from GlitchTip: history and polling; alert webhooks trigger a poll.",
      inbound: [scheme: :none],
      docs: "docs/guides/integrations/crash-imports.md"
    }

  @doc false
  def config_schema(flavor),
    do: %{
      "type" => "object",
      "properties" => %{
        "base_url" => %{
          "type" => "string",
          "format" => "uri",
          "maxLength" => 2048,
          "title" => "URL",
          "default" => default_url(flavor)
        },
        "organization" => %{
          "type" => "string",
          "title" => "Organization slug",
          "minLength" => 1,
          "maxLength" => 100
        },
        "projects" => %{
          "type" => "array",
          "title" => "Project ids",
          "items" => %{"type" => "string", "maxLength" => 40},
          "maxItems" => 50,
          "description" => "Empty: every project"
        },
        "events_per_issue" => %{
          "type" => "integer",
          "title" => "Events per issue",
          "minimum" => 0,
          "maximum" => 100_000,
          "default" => 100,
          "description" => "Newest events imported per issue; 0 imports all"
        },
        "history_days" => %{
          "type" => "integer",
          "title" => "History on first sync (days)",
          "minimum" => 0,
          "maximum" => 90,
          "default" => @default_history_days
        },
        "poll" => %{
          "type" => "boolean",
          "title" => "Poll every 2 minutes",
          "default" => true
        },
        "write_back" => %{
          "type" => "boolean",
          "title" => "Send status changes back",
          "default" => false,
          "description" => "Needs a token with event:write"
        },
        "token" => %{
          "type" => "string",
          "title" => "Auth token",
          "writeOnly" => true,
          "maxLength" => 512
        },
        "dsn" => %{
          "type" => "string",
          "title" => "DSN for forwarding",
          "writeOnly" => true,
          "maxLength" => 2048,
          "description" => "Crash alerts sent to this integration forward the occurrence here"
        }
      },
      "required" => ["organization"]
    }

  defp default_url(:sentry), do: "https://sentry.io"
  defp default_url(:glitchtip), do: "https://app.glitchtip.com"

  @doc false
  def capabilities, do: ["event_source", "notification_channel"]

  @doc false
  def test(flavor, inst) do
    with {:ok, issues, _link} <- get(inst, issues_path(inst), %{"limit" => "1", "query" => ""}) do
      {:ok, %{"flavor" => to_string(flavor), "issues_visible" => length(issues)}}
    end
  end

  @doc false
  def health(inst) do
    case get(inst, issues_path(inst), %{"limit" => "1", "query" => ""}) do
      {:ok, _, _} -> :ok
      {:error, _} = e -> e
    end
  end

  # --- sync ----------------------------------------------------------------------------------------------------------

  @doc """
  One import run: `%{kind: :sync | :backfill, params, cursor}` → `{:ok, stats, cursor}`. Crashes land in the
  install's environment.
  """
  @spec sync(flavor(), map(), map(), keyword()) :: {:ok, map(), map()} | {:error, String.t()}
  def sync(flavor, %{env_id: env_id} = inst, args, _opts) when is_binary(env_id) do
    now = DateTime.utc_now()
    {from, to} = window(inst, args, now)
    stats = %{issues: 0, events: 0, imported: 0, deduped: 0, skipped: 0, pages: 0}

    case import_window(flavor, inst, from, to, stats) do
      {:ok, stats} ->
        cursor =
          if args.kind == :sync,
            do: Map.put(args.cursor || %{}, "since", DateTime.to_iso8601(to)),
            else: args.cursor || %{}

        {:ok, stats, cursor}

      {:error, _} = e ->
        e
    end
  end

  def sync(_flavor, _inst, _args, _opts),
    do: {:error, "run the import in an environment (install the integration in one, or pick one)"}

  defp window(inst, %{kind: :backfill, params: p}, now) do
    days = inst.config["history_days"] || @default_history_days
    {date(p["from"]) || DateTime.add(now, -days * 86_400, :second), date(p["to"]) || now}
  end

  defp window(inst, %{cursor: cursor}, now) do
    days = inst.config["history_days"] || @default_history_days
    {date((cursor || %{})["since"]) || DateTime.add(now, -days * 86_400, :second), now}
  end

  defp date(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp date(_), do: nil

  defp import_window(flavor, inst, from, to, stats) do
    query = %{
      "query" => "",
      "sort" => "date",
      "limit" => Integer.to_string(page_size()),
      "start" => DateTime.to_iso8601(from),
      "end" => DateTime.to_iso8601(to)
    }

    projects = inst.config["projects"]
    query = if projects in [nil, []], do: query, else: Map.put(query, "project", projects)

    pages(flavor, inst, query, from, stats, 0)
  end

  defp pages(_flavor, _inst, _query, _from, stats, n) when n >= @max_pages, do: {:ok, stats}

  defp pages(flavor, inst, query, from, stats, n) do
    with {:ok, issues, link} <- get(inst, issues_path(inst), query),
         {:ok, stats} <- each_issue(flavor, inst, issues, from, %{stats | pages: stats.pages + 1}) do
      case next_page(link, issues, query) do
        nil -> {:ok, stats}
        query -> pages(flavor, inst, query, from, stats, n + 1)
      end
    end
  end

  # the Link cursor; a malformed header with a full page: the next page ends at the oldest lastSeen
  defp next_page(link, issues, query) do
    full? = length(issues) >= page_size()

    case parse_link(link) do
      {:ok, nil} ->
        nil

      {:ok, cursor} ->
        Map.put(query, "cursor", cursor)

      :error when full? ->
        oldest =
          issues
          |> Enum.map(&date(&1["lastSeen"]))
          |> Enum.reject(&is_nil/1)
          |> Enum.min(DateTime, fn -> nil end)

        prev = date(query["end"])

        if oldest && (prev == nil or DateTime.compare(oldest, prev) == :lt),
          do: query |> Map.delete("cursor") |> Map.put("end", DateTime.to_iso8601(oldest)),
          else: nil

      :error ->
        nil
    end
  end

  @doc """
  The `next` cursor of a Sentry `Link` header: `{:ok, cursor}`, `{:ok, nil}` when there is no further page (or no
  header), `:error` when the header does not parse.
  """
  @spec parse_link(String.t() | nil) :: {:ok, String.t() | nil} | :error
  def parse_link(nil), do: {:ok, nil}

  def parse_link(header) do
    parts = String.split(header, ",")

    parsed = Enum.map(parts, &link_part/1)

    cond do
      Enum.any?(parsed, &(&1 == :error)) -> :error
      next = Enum.find(parsed, &(&1["rel"] == "next")) -> next_cursor(next)
      true -> {:ok, nil}
    end
  end

  defp link_part(part) do
    case Regex.run(~r/^\s*<([^>]*)>((?:\s*;\s*[a-z]+="[^"]*")+)\s*$/, part) do
      [_, _url, params] -> Map.new(Regex.scan(~r/([a-z]+)="([^"]*)"/, params), &link_param/1)
      _ -> :error
    end
  end

  defp link_param([_, k, v]), do: {k, v}

  defp next_cursor(%{"results" => "true", "cursor" => c}) when c != "", do: {:ok, c}
  defp next_cursor(%{"results" => _}), do: {:ok, nil}
  defp next_cursor(_), do: :error

  defp each_issue(flavor, inst, issues, from, stats) do
    Enum.reduce_while(issues, {:ok, stats}, fn issue, {:ok, stats} ->
      case import_issue(flavor, inst, issue, from, %{stats | issues: stats.issues + 1}) do
        {:ok, stats} -> {:cont, {:ok, stats}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp import_issue(flavor, inst, %{"id" => id} = issue, from, stats) when is_binary(id) do
    limit = inst.config["events_per_issue"] || 100

    with {:ok, events, stats} <- issue_events(flavor, inst, id, from, limit, stats),
         {:ok, stats} <- import_events(inst, id, events, stats) do
      state(inst, issue, DateTime.utc_now())
      {:ok, stats}
    end
  end

  defp import_issue(_flavor, _inst, _issue, _from, stats),
    do: {:ok, %{stats | skipped: stats.skipped + 1}}

  # newest first, until `limit` (0 = all) or an event older than the window
  defp issue_events(flavor, inst, id, from, limit, stats) do
    query = if flavor == :sentry, do: %{"full" => "true"}, else: %{}
    path = "/api/0/organizations/#{org(inst)}/issues/#{seg(id)}/events/"
    c = %{flavor: flavor, inst: inst, id: id, path: path, from: from, limit: limit}
    collect(c, query, stats, [], 0)
  end

  defp collect(_c, _query, stats, acc, n) when n >= @max_pages,
    do: {:ok, Enum.reverse(acc), stats}

  defp collect(c, query, stats, acc, n) do
    with {:ok, page, link} <- get(c.inst, c.path, query) do
      {fresh, done?} = take_fresh(page, c.from)
      {acc, full?} = add(acc, fresh, c.limit)

      case {done? or full?, parse_link(link)} do
        {false, {:ok, cursor}} when is_binary(cursor) ->
          collect(c, Map.put(query, "cursor", cursor), stats, acc, n + 1)

        _ ->
          bodies(c.flavor, c.inst, c.id, Enum.reverse(acc), stats)
      end
    end
  end

  defp take_fresh(page, from) do
    {fresh, old} =
      Enum.split_while(page, fn e ->
        case date(e["dateCreated"] || e["timestamp"]) do
          nil -> true
          at -> DateTime.compare(at, from) == :gt
        end
      end)

    {fresh, old != []}
  end

  defp add(acc, fresh, 0), do: {Enum.reverse(fresh, acc), false}

  defp add(acc, fresh, limit) do
    acc = Enum.reverse(Enum.take(fresh, limit - length(acc)), acc)
    {acc, length(acc) >= limit}
  end

  # GlitchTip's list has no full bodies: each comes from the event's JSON view
  defp bodies(:sentry, _inst, _id, events, stats), do: {:ok, events, stats}

  defp bodies(:glitchtip, inst, id, events, stats) do
    Enum.reduce_while(events, {:ok, [], stats}, fn e, {:ok, acc, stats} ->
      eid = e["eventID"] || e["id"]

      case get(inst, "/api/0/issues/#{seg(id)}/events/#{seg(eid)}/json/", %{}) do
        {:ok, %{} = body, _} -> {:cont, {:ok, [body | acc], stats}}
        {:ok, _, _} -> {:cont, {:ok, acc, stats}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, acc, stats} -> {:ok, Enum.reverse(acc), stats}
      e -> e
    end
  end

  defp import_events(inst, issue_id, events, stats) do
    Enum.reduce_while(events, {:ok, stats}, fn e, {:ok, stats} ->
      stats = %{stats | events: stats.events + 1}

      case import_one(inst, issue_id, e) do
        :imported -> {:cont, {:ok, %{stats | imported: stats.imported + 1}}}
        :duplicate -> {:cont, {:ok, %{stats | deduped: stats.deduped + 1}}}
        :skipped -> {:cont, {:ok, %{stats | skipped: stats.skipped + 1}}}
        {:error, msg} -> {:halt, {:error, msg}}
      end
    end)
  end

  @doc """
  Imports one source event of source issue `issue_id` into the install's environment: `:imported`, `:duplicate`
  (already in Ket), `:skipped` (not an event) or `{:error, message}` (the WAL is unavailable: the run stops and the
  next one continues from its cursor).
  """
  @spec import_one(map(), String.t(), map()) ::
          :imported | :duplicate | :skipped | {:error, String.t()}
  def import_one(inst, issue_id, raw) do
    event = to_ingest(raw, inst, issue_id)

    cond do
      not is_binary(inst.env_id) -> {:error, "the install has no environment"}
      Normalize.event_id(event["event_id"]) == nil -> :skipped
      stored?(inst.env_id, event["event_id"]) -> :duplicate
      true -> append(inst, event)
    end
  end

  defp stored?(env_id, event_id), do: match?({:ok, _}, Occurrences.get(env_id, event_id))

  # the WAL is on edge nodes
  defp append(inst, event) do
    nodes = Ket.Cluster.members(:edge)

    result =
      if nodes == [] or node() in nodes,
        do: Ingest.import_event(inst.env_id, event, inst.id || "import"),
        else:
          :erpc.call(
            Enum.random(nodes),
            Ingest,
            :import_event,
            [inst.env_id, event, inst.id || "import"],
            30_000
          )

    case result do
      {:ok, %{duplicate: true}} -> :duplicate
      {:ok, %{accepted: 1}} -> :imported
      {:ok, _} -> :skipped
      {:error, %{message: m}} -> {:error, "ingest refused the crash: #{m}"}
    end
  catch
    _, _ -> {:error, "no edge node took the crash"}
  end

  # --- conversion ----------------------------------------------------------------------------------------------------

  @doc """
  A source event (API shape with `entries`, or ingest shape) as a Sentry ingest event for `Ket.Crashes.Ingest`,
  grouped under source issue `issue_id` of install `inst`.
  """
  @spec to_ingest(map(), map(), String.t()) :: map()
  def to_ingest(%{} = raw, inst, issue_id) do
    base = if is_list(raw["entries"]), do: from_entries(raw), else: raw
    tags = tags(raw["tags"])

    base
    |> Map.take(
      ~w(platform level logentry message exception threads breadcrumbs request contexts user sdk dist
                   transaction debug_meta extra environment)
    )
    |> Map.merge(%{
      "event_id" => raw["eventID"] || raw["event_id"] || raw["id"],
      "timestamp" => raw["dateCreated"] || raw["timestamp"] || raw["datetime"],
      "release" => release(raw["release"]),
      "environment" => raw["environment"] || tags["environment"],
      "level" => base["level"] || tags["level"],
      "transaction" => base["transaction"] || tags["transaction"],
      "tags" => Map.put(tags, "imported_from", inst.kind),
      "fingerprint" => fingerprint(inst, issue_id)
    })
    |> Map.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp from_entries(raw) do
    Enum.reduce(raw["entries"], Map.take(raw, ~w(platform contexts user sdk dist level)), fn
      %{"type" => "exception", "data" => %{"values" => vs}}, acc when is_list(vs) ->
        Map.put(acc, "exception", %{"values" => Enum.map(vs, &exception/1)})

      %{"type" => "threads", "data" => %{"values" => vs}}, acc when is_list(vs) ->
        Map.put(acc, "threads", %{"values" => Enum.map(vs, &thread/1)})

      %{"type" => "breadcrumbs", "data" => %{"values" => vs}}, acc when is_list(vs) ->
        Map.put(acc, "breadcrumbs", %{"values" => vs})

      %{"type" => "request", "data" => %{} = r}, acc ->
        Map.put(acc, "request", request(r))

      %{"type" => "message", "data" => %{} = m}, acc ->
        Map.put(acc, "logentry", %{"formatted" => m["formatted"] || m["message"]})

      _, acc ->
        acc
    end)
    |> then(fn acc ->
      if acc["logentry"] || raw["message"] in [nil, ""],
        do: acc,
        else: Map.put(acc, "message", raw["message"])
    end)
  end

  defp exception(%{} = v) do
    v
    |> Map.take(~w(type value module mechanism))
    |> Map.put("thread_id", v["threadId"] || v["thread_id"])
    |> put_stack(v["stacktrace"])
  end

  defp exception(v), do: v

  defp thread(%{} = t) do
    t
    |> Map.take(~w(id name crashed current))
    |> put_stack(t["stacktrace"])
  end

  defp thread(t), do: t

  defp put_stack(map, %{"frames" => frames}) when is_list(frames),
    do: Map.put(map, "stacktrace", %{"frames" => Enum.map(frames, &frame/1)})

  defp put_stack(map, _), do: map

  defp frame(%{} = f) do
    f = Map.new(f, fn {k, v} -> {Map.get(@frame_keys, k, k), v} end)

    case {f["context"], f["lineno"]} do
      {ctx, n} when is_list(ctx) and is_integer(n) ->
        line =
          Enum.find_value(ctx, fn
            [^n, l] -> l
            _ -> nil
          end)

        f |> Map.delete("context") |> Map.put("context_line", line)

      _ ->
        Map.delete(f, "context")
    end
  end

  defp frame(f), do: f

  defp request(r) do
    r
    |> Map.take(~w(url method query_string fragment env))
    |> Map.put("headers", pairs(r["headers"]))
    |> Map.put("query_string", r["query_string"] || query(r["query"]))
  end

  defp query(q) when is_list(q), do: q |> pairs() |> URI.encode_query()
  defp query(q) when is_binary(q), do: q
  defp query(_), do: nil

  defp pairs(l) when is_list(l),
    do: for([k, v] <- l, is_binary(k), into: %{}, do: {k, v})

  defp pairs(%{} = m), do: m
  defp pairs(_), do: %{}

  defp tags(l) when is_list(l) do
    Enum.reduce(l, %{}, fn
      %{"key" => k, "value" => v}, acc when is_binary(k) -> Map.put(acc, k, v)
      [k, v], acc when is_binary(k) -> Map.put(acc, k, v)
      _, acc -> acc
    end)
  end

  defp tags(%{} = m), do: m
  defp tags(_), do: %{}

  defp release(%{"version" => v}), do: v
  defp release(v) when is_binary(v), do: v
  defp release(_), do: nil

  @doc "The fingerprint of source issue `issue_id` of install `inst`."
  @spec fingerprint(map(), String.t()) :: [String.t()]
  def fingerprint(inst, issue_id), do: ["$import", inst.id || "", to_string(issue_id)]

  @doc "The Ket issue id a source issue maps to in `env_id` (merged issues aside)."
  @spec issue_id(String.t(), map(), String.t()) :: String.t()
  def issue_id(env_id, inst, source_id),
    do: Ket.ID.derive_issue(env_id, Grouping.hash(fingerprint(inst, source_id)))

  # --- state ---------------------------------------------------------------------------------------------------------

  @doc false
  # queues the Ket side of source issue `issue` (link + status), applied once the pipeline created the Ket issue
  def state(inst, %{"id" => id} = issue, at) when is_binary(inst.id) do
    args = %{
      "env_id" => inst.env_id,
      "int" => inst.id,
      "kind" => inst.kind,
      "source_id" => id,
      "issue_id" => issue_id(inst.env_id, inst, id),
      "status" => issue["status"],
      "short_id" => issue["shortId"],
      "permalink" => issue["permalink"] || issue["web_url"] || permalink(inst, id),
      "at" => DateTime.to_iso8601(at)
    }

    case Oban.insert(ImportState.new(args)) do
      {:ok, _} -> :ok
      {:error, e} -> Logger.warning("crash import: state job not queued: #{inspect(e)}")
    end
  end

  def state(_inst, _issue, _at), do: :ok

  defp permalink(inst, id) do
    base = String.trim_trailing(inst.config["base_url"] || default_url(flavor(inst.kind)), "/")
    "#{base}/organizations/#{org(inst)}/issues/#{seg(id)}/"
  end

  @doc """
  Applies a queued source state (`Ket.Crashes.Jobs.ImportState` args): `:ok`, or `:missing` while the Ket issue does
  not exist yet. Links the source issue, then sets the status unless it is the same, unknown, or the Ket issue
  changed after the source did.
  """
  @spec apply_state(map()) :: :ok | :missing
  def apply_state(%{"env_id" => env_id, "issue_id" => id} = a) do
    case Repo.get(Issue, id) do
      %Issue{env_id: ^env_id} = issue ->
        link(issue, a)
        status = status(a["status"])
        at = date(a["at"]) || DateTime.utc_now()

        if status && status != issue.status && not changed_in_ket_since?(id, at),
          do:
            Issues.update(env_id, scope(issue), id, %{status: status}, {"integration", a["int"]})

        :ok

      _ ->
        :missing
    end
  end

  defp scope(issue), do: %{org_id: nil, project_id: issue.project_id}

  # conflicts resolve by the latest timestamp: a status set in Ket (not by an integration) after the source's wins
  defp changed_in_ket_since?(issue_id, at),
    do:
      Repo.exists?(
        from a in IssueActivity,
          where:
            a.issue_id == ^issue_id and a.kind == "status" and a.actor_kind != "integration" and
              a.inserted_at > ^at
      )

  defp link(issue, a) do
    links = issue.links || []

    if Enum.any?(
         links,
         &(&1["integration_id"] == a["int"] and &1["external_id"] == a["source_id"])
       ) do
      issue
    else
      entry = %{
        "url" => a["permalink"],
        "provider" => a["kind"],
        "title" => a["short_id"],
        "external_id" => a["source_id"],
        "integration_id" => a["int"],
        "added_at" => DateTime.to_iso8601(DateTime.utc_now())
      }

      Repo.update_all(from(i in Issue, where: i.id == ^issue.id), set: [links: links ++ [entry]])
      issue
    end
  end

  defp status("resolved"), do: "resolved"
  defp status(s) when s in ~w(ignored archived muted), do: "ignored"
  defp status("unresolved"), do: "unresolved"
  defp status(_), do: nil

  @doc """
  Ket → source (`Ket.Crashes.Issues` after a status change): queues a write-back for every source link of
  `issue`, unless the change came from an integration (the echo of an imported state).
  """
  @spec status_changed(Issue.t(), String.t(), {String.t(), String.t() | nil}) :: :ok
  def status_changed(_issue, _status, {"integration", _}), do: :ok

  def status_changed(issue, status, _actor) do
    for %{"integration_id" => int, "external_id" => ext} <- issue.links || [], is_binary(int) do
      Oban.insert(
        ImportWriteBack.new(%{
          "int" => int,
          "env_id" => issue.env_id,
          "source_id" => ext,
          "status" => status
        })
      )
    end

    :ok
  end

  @doc """
  Sends a Ket status to the source issue (`Ket.Crashes.Jobs.ImportWriteBack`): `:ok` (also when the install is gone,
  not a crash import or has `write_back` off) or `{:error, message}` (retried).
  """
  @spec write_back(map()) :: :ok | {:error, String.t()}
  def write_back(%{"int" => int, "env_id" => env_id, "source_id" => ext, "status" => status}) do
    with %Integration{deleted_at: nil, enabled: true, kind: kind} = i when kind in @kinds <-
           Repo.get(Integration, int),
         {:ok, inst} <- Ket.Integrations.resolved(i, env_id),
         true <- inst.config["write_back"] == true do
      path =
        if kind == "sentry",
          do: "/api/0/organizations/#{org(inst)}/issues/#{seg(ext)}/",
          else: "/api/0/issues/#{seg(ext)}/"

      case request(inst, "PUT", path, %{}, Jason.encode!(%{"status" => status})) do
        {:ok, %{status: s}} when s in 200..299 -> :ok
        {:ok, %{status: s}} -> {:error, "the source answered HTTP #{s}"}
        {:error, msg} -> {:error, msg}
      end
    else
      _ -> :ok
    end
  end

  # --- webhooks -------------------------------------------------------------------------------------------------------

  @doc false
  def receive(:glitchtip, inst, _request) do
    # GlitchTip's alerts carry only a title and a link: poll now
    target = %{org_id: inst.org_id, project_id: inst.project_id, env_id: inst.env_id}

    case inst.id &&
           Ket.Integrations.start_run(target, inst.id, :sync, %{"trigger" => "webhook"}, "system") do
      {:ok, run} -> {:ok, %{"run" => run.id}}
      _ -> {:ok, %{"run" => nil}}
    end
  end

  def receive(:sentry, inst, %{headers: h, body: body}) do
    case Jason.decode(body) do
      {:ok, %{} = payload} ->
        hook(h["sentry-hook-resource"], payload, inst, sentry_time(h["sentry-hook-timestamp"]))

      _ ->
        {:error, "the webhook body is not a JSON object"}
    end
  end

  defp sentry_time(ts) when is_binary(ts) do
    case Integer.parse(ts) do
      {n, _} -> DateTime.from_unix!(n)
      :error -> DateTime.utc_now()
    end
  end

  defp sentry_time(_), do: DateTime.utc_now()

  defp hook(
         "issue",
         %{"action" => action, "data" => %{"issue" => %{"id" => id} = issue}},
         inst,
         at
       ) do
    issue = if action == "archived", do: Map.put(issue, "status", "ignored"), else: issue
    state(inst, Map.put(issue, "id", to_string(id)), at)
    {:ok, %{"issue" => to_string(id), "action" => action}}
  end

  defp hook("error", %{"data" => %{"error" => %{} = e}}, inst, at), do: event_hook(e, inst, at)

  defp hook("event_alert", %{"data" => %{"event" => %{} = e}}, inst, at),
    do: event_hook(e, inst, at)

  defp hook(resource, _payload, _inst, _at), do: {:ok, %{"ignored" => resource}}

  defp event_hook(e, inst, at) do
    case e["issue_id"] || e["groupID"] do
      nil ->
        {:ok, %{"ignored" => "event without an issue"}}

      id ->
        id = to_string(id)

        case import_one(inst, id, e) do
          {:error, msg} ->
            {:error, msg}

          result ->
            state(inst, %{"id" => id, "permalink" => e["web_url"] || e["issue_url"]}, at)
            {:ok, %{"issue" => id, "result" => to_string(result)}}
        end
    end
  end

  # --- forwarding out (notification_channel) -------------------------------------------------------------------------

  @doc false
  # a crash alert's occurrence as an envelope on the install's DSN; resolve notices are not crashes
  def deliver(_inst, %{action: :resolve}), do: :ok

  def deliver(inst, msg) do
    with {:ok, url, auth} <- dsn(inst.credentials["dsn"]) do
      event = forwarded(inst, msg)

      body = [
        Jason.encode!(%{"event_id" => event["event_id"], "dsn" => inst.credentials["dsn"]}),
        "\n",
        ~s({"type":"event"}),
        "\n",
        Jason.encode!(event)
      ]

      headers = [{"content-type", "application/x-sentry-envelope"}, {"x-sentry-auth", auth}]

      case Ket.Egress.request("POST", url, headers, IO.iodata_to_binary(body), egress()) do
        {:ok, %{status: s}} when s in 200..299 -> :ok
        {:ok, %{status: s}} -> {:error, "the DSN answered HTTP #{s}"}
        {:error, _} -> {:error, "the DSN is unreachable"}
      end
    end
  end

  defp forwarded(inst, msg) do
    data = msg[:data] || %{}
    crash = get_in(data, ["crash", "id"])

    stored =
      with id when is_binary(id) and is_binary(inst.env_id) <- crash,
           {:ok, %{payload: %{} = p}} <- Occurrences.get(inst.env_id, id),
           do: p,
           else: (_ -> nil)

    base =
      stored ||
        %{
          "message" => msg[:title],
          "level" => level(msg[:severity]),
          "platform" => "other",
          "extra" => %{"text" => msg[:text], "url" => msg[:url]}
        }

    base
    |> Map.take(
      ~w(message exception threads breadcrumbs contexts tags extra level platform release dist request
                   transaction sdk logentry)
    )
    |> Map.merge(%{
      "event_id" => String.replace(Ecto.UUID.generate(), "-", ""),
      "timestamp" => System.os_time(:millisecond) / 1000,
      "tags" => Map.merge(stored_tags(base), %{"forwarded_from" => "ket"})
    })
  end

  defp stored_tags(%{"tags" => %{} = t}), do: t
  defp stored_tags(_), do: %{}

  defp level("critical"), do: "fatal"
  defp level("error"), do: "error"
  defp level("warning"), do: "warning"
  defp level(_), do: "info"

  @doc "The envelope URL and `X-Sentry-Auth` header of a DSN, or `{:error, message}`."
  @spec dsn(String.t() | nil) :: {:ok, String.t(), String.t()} | {:error, String.t()}
  def dsn(dsn) when is_binary(dsn) do
    with {:ok, %URI{scheme: s, userinfo: key, host: host, path: path} = u}
         when s in ["http", "https"] and is_binary(key) and is_binary(host) and is_binary(path) <-
           URI.new(dsn),
         [project | prefix] when project != "" <- path |> String.split("/") |> Enum.reverse() do
      key = key |> String.split(":") |> hd()
      port = if u.port in [80, 443, nil], do: "", else: ":#{u.port}"
      base = Enum.join(Enum.reverse(prefix), "/")

      {:ok, "#{s}://#{host}#{port}#{base}/api/#{project}/envelope/",
       "Sentry sentry_version=7, sentry_client=ket/1, sentry_key=#{key}"}
    else
      _ -> {:error, "the DSN is not a valid Sentry DSN"}
    end
  end

  def dsn(_), do: {:error, "set a DSN to forward crashes"}

  # --- HTTP ----------------------------------------------------------------------------------------------------------

  defp issues_path(inst), do: "/api/0/organizations/#{org(inst)}/issues/"

  defp org(inst), do: seg(inst.config["organization"] || "")

  defp seg(s), do: URI.encode(to_string(s), &URI.char_unreserved?/1)

  # GET a JSON page: `{:ok, body, link_header}`; waits out an exhausted rate limit before the next request
  defp get(inst, path, query) do
    case request(inst, "GET", path, query, "") do
      {:ok, %{status: 200, body: body, headers: h}} ->
        rate_wait(h)

        case Jason.decode(body) do
          {:ok, data} -> {:ok, data, header(h, "link")}
          _ -> {:error, "the source answered invalid JSON"}
        end

      {:ok, %{status: 429, headers: h}} ->
        {:error, "rate limited by the source (retry after #{header(h, "retry-after") || "?"} s)"}

      {:ok, %{status: s}} when s in [401, 403] ->
        {:error, "the token was refused (HTTP #{s})"}

      {:ok, %{status: s}} ->
        {:error, "the source answered HTTP #{s}"}

      {:error, msg} ->
        {:error, msg}
    end
  end

  # shortcut: the wait blocks the run's job (≤ 60 s per page); move it to a snoozed job if long waits show up
  defp rate_wait(h) do
    with "0" <- header(h, "x-sentry-rate-limit-remaining"),
         {reset, _} <- Integer.parse(header(h, "x-sentry-rate-limit-reset") || ""),
         wait when wait > 0 <- min(reset - System.os_time(:second), @max_wait_s) do
      Process.sleep(wait * 1000)
    end

    :ok
  end

  defp request(inst, method, path, query, body) do
    base = String.trim_trailing(inst.config["base_url"] || default_url(flavor(inst.kind)), "/")
    qs = if query == %{}, do: "", else: "?" <> encode_query(query)

    headers = [{"accept", "application/json"}, {"content-type", "application/json"} | auth(inst)]

    case Ket.Egress.request(method, base <> path <> qs, headers, body, egress()) do
      {:ok, resp} -> {:ok, resp}
      {:error, {:blocked, r}} -> {:error, "blocked target (#{r})"}
      {:error, :invalid_url} -> {:error, "invalid URL"}
      {:error, _} -> {:error, "the source is unreachable"}
    end
  end

  defp auth(inst) do
    case inst.credentials["token"] do
      t when is_binary(t) and t != "" -> [{"authorization", "Bearer " <> t}]
      _ -> []
    end
  end

  # `project` may repeat
  defp encode_query(q) do
    q
    |> Enum.flat_map(fn
      {k, l} when is_list(l) -> Enum.map(l, &{k, &1})
      kv -> [kv]
    end)
    |> URI.encode_query()
  end

  defp flavor("glitchtip"), do: :glitchtip
  defp flavor(_), do: :sentry

  defp egress,
    do: [
      timeout: setting(:timeout, @timeout),
      allow_private: true,
      allow_hosts: setting(:allow_hosts, [])
    ]

  defp header(h, name) do
    case List.keyfind(h, name, 0) do
      {_, v} -> v
      nil -> nil
    end
  end

  defp page_size, do: setting(:page, @page)

  defp setting(key, default),
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), key, default)
end
