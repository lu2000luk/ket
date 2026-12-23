defmodule Ket.Crashes.Pipeline do
  @moduledoc """
  The crash processing pipeline (06 §2.4) after the WAL ack. It runs as the `prepare` step of the edge node's
  `crash_occurrences` batcher (`Ket.Ingest.Batcher`, wired in `Ket.Roles`): each `{:crash_raw, record}` it reads
  from the WAL is processed before it is encoded, so the WAL checkpoint moves only once the grouped row is in
  ClickHouse and a node crash replays the crash (step 11).

  Per crash:
    1. decode the normalized event (`record.payload`, zstd JSON);
    2. symbolication: seam for `Ket.Crashes.Symbolicator` (#86), before grouping;
    3. grouping (`Ket.Crashes.Grouping` with the env's `Ket.Crashes.Grouping.Rules`): fingerprint → the merge map,
       else the derived `iss_` id; the new-issue storm guard (below);
    4. the default priority (06 §2.9.2): 4 for a fatal or unhandled crash of a server platform (node, python, go,
       elixir, cloudflare-worker), 3 for other fatal or unhandled ones, 2 for a handled `error`, 1 below; 5 is left to
       hooks and triage;
    5. the issue upsert, regression check and `$crash` event (`Ket.Crashes.IssueWriter`, coalesced, async);
    6. the row: `issue_id`, `fingerprint`, `priority` set, and the payload gains `issue_id` and `grouping`
       (`version`, `fingerprint` hex, `components`) with the stack rules' `in_app` marks;
    7. when the env has `crash.*` hooks or alert rules, a report for `Ket.Crashes.Alerts` rides with the touch: the
       `crash.report` hook and the alert rules run after the writer's commit (06 §2.9, §2.10, #88).
    8. (#89) `flags`: the SDK's `$active_flags` (`Ket.Crashes.Context.active_flags/1`), also on the `$crash` event
       as `$active_flags` ("crashes by variant", 05 §7.1); the spooled attachments are uploaded to object storage
       (`Ket.Crashes.Attachments.store/2`) and their payload entries gain `key` and `stored`.

  Deterministic for a given rule set, so a replayed batch encodes to the same rows (the batcher's insert dedupe);
  the storm guard is the exception (a replay during a storm may route differently). A record that fails to process
  is kept ungrouped (zero `issue_id`) and logged, it never blocks the table.

  New-issue storm guard (06 §2.6): when an env sees more than 100 issue ids new to this node in one minute, further
  new fingerprints that minute go to the env's catch-all issue (`Ket.Crashes.Grouping.overflow/0`). "Known" ids live
  in a node table (owned by `Ket.Crashes.Janitor`, filled by this step and preloaded by the writer with the issues
  seen in the last hour); without the table the guard is off.
  """
  require Logger

  alias Ket.Crashes.{Alerts, Attachments, Context, Grouping, IssueWriter}
  alias Ket.Crashes.Grouping.Rules
  alias Ket.Otel.Export

  @known :ket_crash_known
  @storm :ket_crash_storm
  @storm_max 100
  @known_ttl_ms 3_600_000
  @server ~w(node python go elixir cloudflare-worker)

  @doc "The batcher `prepare` step: processes the `crash_raw` entries of one WAL record, passes the rest through."
  @spec prepare(String.t(), list()) :: list()
  def prepare(env_id, entries), do: Enum.map(entries, &entry(env_id, &1))

  defp entry(env_id, {:crash_raw, rec} = e) do
    {:crash_raw, process(env_id, rec)}
  rescue
    ex ->
      Logger.error(
        "crash pipeline: kept a crash ungrouped in env #{env_id}: #{Exception.message(ex)}"
      )

      e
  end

  defp entry(_env_id, e), do: e

  @doc "Processes one `crash_raw` record (`%{columns, payload, attachments}`) of `env_id`."
  @spec process(String.t(), map()) :: map()
  def process(env_id, rec) do
    event = rec.payload |> :zstd.decompress() |> IO.iodata_to_binary() |> Jason.decode!()
    %{rules: rules, merges: merges} = Rules.get(env_id)
    # seam: Ket.Crashes.Symbolicator (#86) symbolicates `event` here, before grouping
    g = Grouping.group(event, rules)
    {fp, issue_id, title} = route(env_id, g, merges, imported?(rec, event))
    hex = Base.encode16(fp, case: :lower)
    priority = default_priority(event)
    {:ok, issue_bin} = Ket.ID.decode(issue_id, "iss")
    cols = rec.columns
    flags = Context.active_flags(g.event)

    payload =
      g.event
      |> attachments(env_id, Map.get(rec, :attachments, []))
      |> Map.merge(%{
        "issue_id" => issue_id,
        "flags" => flags,
        "grouping" => %{
          "version" => Grouping.version(),
          "fingerprint" => hex,
          "components" => g.components
        }
      })

    IssueWriter.seen(%{
      env_id: env_id,
      issue_id: issue_id,
      fingerprint: hex,
      title: title,
      culprit: g.culprit,
      platform: cols.platform,
      level: cols.level,
      priority: priority,
      ts: cols.ts,
      release: cols.release,
      paths: frame_paths(g.event),
      assignee: Rules.owner(rules, g.event),
      event: crash_event(issue_id, g.event, cols, flags),
      report:
        if(Alerts.wanted?(env_id), do: Alerts.report(env_id, issue_id, payload, cols, priority))
    })

    export(env_id, issue_id, title, g.culprit, cols)

    %{
      rec
      | columns: %{cols | issue_id: issue_bin, fingerprint: fp, priority: priority},
        payload: IO.iodata_to_binary(:zstd.compress(Jason.encode!(payload)))
    }
  end

  @max_paths 30

  @doc false
  # suspect commits (14 §5.3): the distinct file paths of the in-app frames, innermost first
  def frame_paths(event) do
    for(
      x <- Enum.reverse(List.wrap(event["exception"])),
      f <- Enum.reverse(get_in(x, ["stacktrace", "frames"]) || []),
      f["in_app"] == true,
      p = f["abs_path"] || f["filename"],
      is_binary(p) and p != "",
      do: String.slice(p, 0, 500)
    )
    |> Enum.uniq()
    |> Enum.take(@max_paths)
  end

  # 12 §6.3: the occurrence as an OTLP log record, for exports that turned on `crash_logs`
  defp export(env_id, issue_id, title, culprit, cols) do
    if Export.wanted?(env_id),
      do:
        Export.crash(env_id, %{
          ts: cols.ts,
          trace_id: Map.get(cols, :trace_id, ""),
          issue_id: issue_id,
          crash_id: Ket.ID.encode("crs", cols.uuid),
          title: title,
          culprit: culprit,
          exception_type: cols.exception_type,
          level: cols.level,
          platform: cols.platform,
          release: cols.release,
          handled: cols.handled == 1
        })
  end

  defp attachments(event, _env_id, []), do: event

  defp attachments(event, env_id, refs),
    do: Map.put(event, "attachments", Attachments.store(env_id, refs))

  # Sentry/GlitchTip imports (12 §10.2, `Ket.Crashes.Ingest.import_event/3` marks the record) keep the source's
  # grouping: a backfill is not a new-issue storm
  defp imported?(%{import: true}, %{"fingerprint" => ["$import" | _]}), do: true
  defp imported?(_rec, _event), do: false

  defp route(env_id, g, merges, imported?) do
    hex = Base.encode16(g.fingerprint, case: :lower)

    case merges do
      %{^hex => target} ->
        {g.fingerprint, target, g.title}

      _ ->
        new_issue(env_id, g, Ket.ID.derive_issue(env_id, g.fingerprint), imported?)
    end
  end

  defp new_issue(_env_id, g, id, true), do: {g.fingerprint, id, g.title}

  defp new_issue(env_id, g, id, false) do
    case storm(env_id, id) do
      :ok ->
        {g.fingerprint, id, g.title}

      :overflow ->
        fp = Grouping.overflow()
        {fp, Ket.ID.derive_issue(env_id, fp), Grouping.overflow_title()}
    end
  end

  @doc false
  # `:ok` or `:overflow` for issue `id` of `env_id`; a hit refreshes the id, so the sweep expires by last use
  def storm(env_id, id) do
    now = System.monotonic_time(:millisecond)

    if :ets.insert_new(@known, {id, now}) do
      minute = div(System.os_time(:second), 60)
      key = {env_id, minute}

      if :ets.update_counter(@storm, key, 1, {key, 0}) > @storm_max do
        :ets.delete(@known, id)
        :overflow
      else
        :ok
      end
    else
      :ets.insert(@known, {id, now})
      :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc "Marks issue ids as known to this node (the writer's preload); a no-op without the table."
  @spec remember([String.t()]) :: :ok
  def remember(ids) do
    now = System.monotonic_time(:millisecond)
    :ets.insert(@known, Enum.map(ids, &{&1, now}))
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  def create do
    :ets.new(@known, [:set, :public, :named_table])
    :ets.new(@storm, [:set, :public, :named_table])
  end

  @doc "Drops known ids unused for an hour and storm counters of past minutes (the janitor's sweep)."
  @spec sweep() :: :ok
  def sweep do
    cutoff = System.monotonic_time(:millisecond) - @known_ttl_ms
    minute = div(System.os_time(:second), 60)
    :ets.select_delete(@known, [{{:_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
    :ets.select_delete(@storm, [{{{:_, :"$1"}, :_}, [{:<, :"$1", minute}], [true]}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "The default occurrence priority of a normalized crash (06 §2.9.2)."
  @spec default_priority(map()) :: 1..4
  def default_priority(event) do
    severe? = event["level"] == "fatal" or event["handled"] == false

    cond do
      severe? and event["platform"] in @server -> 4
      severe? -> 3
      event["level"] == "error" -> 2
      true -> 1
    end
  end

  # the `$crash` slim event (06 §2.3) for cohorts like "users who crashed"; only for crashes with a user
  defp crash_event(issue_id, event, cols, flags) do
    user = event["user"] || %{}

    if user["app_user_id"] || user["anonymous_id"] do
      %{
        "event" => "$crash",
        "ts" => DateTime.to_unix(cols.ts, :millisecond),
        "uuid" => event["event_id"],
        "app_user_id" => user["app_user_id"],
        "anonymous_id" => user["anonymous_id"],
        "properties" =>
          %{
            "crash_id" => Ket.ID.encode("crs", cols.uuid),
            "issue_id" => issue_id,
            "exception_type" => cols.exception_type,
            "handled" => cols.handled == 1,
            "level" => cols.level,
            "release" => cols.release
          }
          |> with_flags(flags)
      }
    end
  end

  defp with_flags(props, flags) when map_size(flags) == 0, do: props
  defp with_flags(props, flags), do: Map.put(props, "$active_flags", flags)
end
