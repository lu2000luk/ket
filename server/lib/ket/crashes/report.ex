defmodule Ket.Crashes.Report do
  @moduledoc """
  The `crash.report` hook's side (06 §2.9, 03 §7 `CrashContext`): `ctx/4` builds the JSON ctx of one occurrence
  (`client`, `crash`, `issue`, `user`), `full_content/2` renders `ctx.crash.fullContent`, and `effects/1` +
  `apply_effects/4` turn the hook's effects into issue changes.

  `fullContent` (stable, ≤ 256 KiB): per exception, outermost first, `"<type>: <value>"` and its frames newest
  first as `"  at <function> (<filename>:<lineno>:<colno>)"`, then `Release:`, `Client:`, `User:` (the app user id
  or `anonymous`), `URL:` and `Breadcrumbs:` lines `"  [hh:mm:ss.mmm] <type> <message>"` (UTC). The payload is
  already normalized (frame vars, cookies, auth headers and user emails/IPs are never kept, 06 §2.2.2); the
  `Ket.Compliance.PII` scrubber seam is the ingest's `protect/2`.

  Effects (the last of each type wins, tags merge; both the 06 §2.9.1 `v` shape and the shim's named fields are
  read): `crash.set_priority` (1..5) raises the issue's priority to at least that value (a manual override still
  wins in views) and is the occurrence priority alert rules see; `crash.add_tags` (≤ 10, key ≤ 32 B, value ≤ 200 B)
  is recorded as a `tags` issue activity; `crash.assign` (`mem_` id or email of a member) and `crash.ignore`
  (`until_ms` or forever) go through `Ket.Crashes.Issues.update/5` as actor `script`; `crash.skip_alerts` makes the
  built-in rules skip the occurrence.
  """
  require Logger

  import Ecto.Query, only: [from: 2]

  alias Ket.Crashes.{Issue, IssueActivity, Issues, Normalize}
  alias Ket.Repo
  alias Ket.Scripts.HookUser

  @max_content 256 * 1024
  @max_tags 10

  @doc """
  The ctx of occurrence `r` (a pipeline report) of `issue`; `st` is the issue's flush state (`new?`, `regressed?`,
  `stats`, `first_in_release`) and `cfg` the env's `Ket.Crashes.AlertRules` snapshot.
  """
  @spec ctx(map(), Issue.t(), map(), map()) :: map()
  def ctx(cfg, issue, st, r) do
    %{
      "client" => r.client,
      "crash" => crash(r),
      "issue" => %{
        "id" => issue.id,
        "shortId" => short_id(cfg.slug, issue),
        "title" => issue.title,
        "priority" => issue.priority_override || issue.priority,
        "status" => issue.status,
        "isNew" => st.new?,
        "isRegression" => st.regressed?,
        "newInRelease" => new_in_release?(st, r),
        "occurrences24h" => Map.get(st.stats, :day, 0),
        "users24h" => Map.get(st.stats, :users_day, 0),
        "firstSeenAt" => DateTime.to_unix(issue.first_seen_at, :millisecond)
      },
      "user" => user(cfg.env_id, r)
    }
  end

  defp crash(%{event: e} = r) do
    %{
      "id" => r.crash_id,
      "ts" => r.ts,
      "release" => blank(r.release),
      "platform" => e["platform"],
      "level" => r.level,
      "handled" => r.handled,
      "exceptions" => Enum.map(List.wrap(e["exception"]), &exception/1),
      "tags" => r.tags,
      "fingerprint" => List.wrap(e["fingerprint"]),
      "breadcrumbs" => Enum.map(List.wrap(e["breadcrumbs"]), &breadcrumb/1),
      "fullContent" => full_content(e, r.client),
      "symbolicated" => "none",
      "attachments" => Enum.map(List.wrap(e["attachments"]), &attachment/1)
    }
  end

  defp breadcrumb(b),
    do: %{
      "ts" => b["ts"],
      "category" => b["category"] || b["type"] || "",
      "message" => b["message"] || ""
    }

  defp attachment(a),
    do: %{
      "id" => a["id"],
      "name" => a["name"],
      "size" => a["size"],
      "contentType" => a["content_type"]
    }

  @doc "`WEB-12`: the project slug upper-cased and the issue's short number."
  @spec short_id(String.t(), Issue.t()) :: String.t()
  def short_id(slug, issue), do: "#{String.upcase(slug)}-#{issue.short_number}"

  @doc "Whether `r` is the first occurrence of its issue in its release (the flush state's ClickHouse minima)."
  @spec new_in_release?(map(), map()) :: boolean()
  def new_in_release?(_st, %{release: ""}), do: false

  def new_in_release?(st, r) do
    case Map.get(st.first_in_release, {r.issue_id, r.release}) do
      first when is_integer(first) -> first >= r.ts
      _ -> true
    end
  end

  defp exception(x) do
    %{
      "type" => x["type"],
      "value" => x["value"],
      "frames" =>
        for(
          f <- get_in(x, ["stacktrace", "frames"]) || [],
          do: %{
            "function" => f["function"],
            "filename" => f["filename"] || f["abs_path"],
            "module" => f["module"],
            "lineno" => f["lineno"],
            "colno" => f["colno"],
            "inApp" => f["in_app"] == true
          }
        )
    }
  end

  defp user(env_id, %{app_user_id: app, anonymous_id: anon} = r)
       when is_binary(app) or is_binary(anon) do
    {kind, id} = if app, do: {:app_user, app}, else: {:anonymous, anon}

    HookUser.build(env_id, %{
      id: Ket.ID.derive_user(env_id, kind, id),
      app_id: app,
      anonymous_id: anon,
      verified: r.verified
    })
  end

  defp user(_env_id, _r), do: nil

  defp blank(""), do: nil
  defp blank(s), do: s

  # -- fullContent

  @doc "The `ctx.crash.fullContent` rendering of a normalized crash `event` from client `client` (see moduledoc)."
  @spec full_content(map(), String.t() | nil) :: String.t()
  def full_content(event, client) do
    tail = [
      "\nRelease: ",
      event["release"] || "",
      "\nClient: ",
      client || "",
      "\nUser: ",
      get_in(event, ["user", "app_user_id"]) || "anonymous",
      "\nURL: ",
      get_in(event, ["request", "url"]) || "",
      "\nBreadcrumbs:\n",
      Enum.map(List.wrap(event["breadcrumbs"]), &render_breadcrumb/1)
    ]

    [exceptions(event) | tail] |> IO.iodata_to_binary() |> Normalize.cut(@max_content)
  end

  defp exceptions(%{"exception" => [_ | _] = xs}),
    do: xs |> Enum.reverse() |> Enum.map_join("\n", &render_exception/1)

  defp exceptions(event), do: (event["message"] || "Crash") <> "\n"

  defp render_exception(x) do
    frames = get_in(x, ["stacktrace", "frames"]) || []

    [
      "#{x["type"] || "Error"}: #{x["value"] || ""}\n"
      | for(f <- Enum.reverse(frames), do: render_frame(f))
    ]
    |> IO.iodata_to_binary()
  end

  defp render_frame(f) do
    file = f["filename"] || f["abs_path"] || f["module"] || "?"
    "  at #{f["function"] || "?"} (#{file}:#{f["lineno"] || 0}:#{f["colno"] || 0})\n"
  end

  defp render_breadcrumb(b) do
    at =
      case b["ts"] do
        ms when is_integer(ms) ->
          ms
          |> DateTime.from_unix!(:millisecond)
          |> Calendar.strftime("%H:%M:%S.%f")
          |> String.slice(0, 12)

        _ ->
          "--:--:--.---"
      end

    "  [#{at}] #{b["category"] || b["type"] || "default"} #{b["message"] || ""}\n"
  end

  # -- effects

  @doc "The effects of one occurrence's hooks folded: `%{priority, tags, assign, ignore, skip}`."
  @spec effects([map()]) :: map()
  def effects(effects) do
    Enum.reduce(effects, %{priority: nil, tags: %{}, assign: nil, ignore: nil, skip: false}, fn
      %{"t" => "crash.set_priority"} = e, acc ->
        case value(e, "v") do
          p when is_integer(p) and p in 1..5 -> %{acc | priority: p}
          _ -> acc
        end

      %{"t" => "crash.add_tags"} = e, acc ->
        %{acc | tags: Map.merge(acc.tags, tags(value(e, "tags")))}

      %{"t" => "crash.assign"} = e, acc ->
        case value(e, "member") do
          who when is_binary(who) -> %{acc | assign: who}
          _ -> acc
        end

      %{"t" => "crash.ignore"} = e, acc ->
        until =
          case e["v"] do
            %{} = v -> v["until_ms"]
            _ -> e["until_ms"]
          end

        %{acc | ignore: %{until_ms: if(is_integer(until), do: until)}}

      %{"t" => "crash.skip_alerts"}, acc ->
        %{acc | skip: true}

      _, acc ->
        acc
    end)
  end

  defp value(e, field), do: if(Map.has_key?(e, "v"), do: e["v"], else: e[field])

  defp tags(%{} = t) do
    for {k, v} <- Enum.take(t, @max_tags),
        is_binary(k) and byte_size(k) in 1..32,
        v = scalar(v),
        into: %{},
        do: {k, Normalize.cut(v, 200)}
  end

  defp tags(_), do: %{}

  defp scalar(v) when is_binary(v), do: v
  defp scalar(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp scalar(_), do: nil

  @doc """
  Applies folded effects `fx` to `issue` (see the moduledoc). `scope` is `%{org_id, project_id}`. Returns the issue
  with its new priority.
  """
  @spec apply_effects(map(), Issue.t(), map(), String.t()) :: Issue.t()
  def apply_effects(scope, issue, fx, hook) do
    actor = {"script", hook}
    issue = priority(issue, fx.priority)
    if fx.tags != %{}, do: tag(issue, fx.tags, actor)
    if fx.assign, do: change(issue, scope, %{assignee: fx.assign}, actor)
    if fx.ignore, do: change(issue, scope, %{ignore: ignore(fx.ignore)}, actor)
    issue
  end

  defp priority(issue, p) when is_integer(p) and p > issue.priority do
    Repo.update_all(from(i in Issue, where: i.id == ^issue.id and i.priority < ^p),
      set: [priority: p]
    )

    %{issue | priority: p}
  end

  defp priority(issue, _p), do: issue

  defp tag(issue, tags, actor) do
    Repo.insert_all(IssueActivity, [
      IssueActivity.row(issue.id, "tags", actor, %{"tags" => tags}, DateTime.utc_now())
    ])
  end

  defp ignore(%{until_ms: ms}) when is_integer(ms),
    do: %{
      mode: "until_date",
      until: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
    }

  defp ignore(_), do: %{mode: "forever"}

  defp change(issue, scope, params, actor) do
    case Issues.update(issue.env_id, scope, issue.id, params, actor) do
      {:ok, _, _} -> :ok
      {:error, e} -> Logger.info("crash.report effect skipped on #{issue.id}: #{e.message}")
    end
  rescue
    e -> Logger.warning("crash.report effect failed on #{issue.id}: #{Exception.message(e)}")
  end
end
