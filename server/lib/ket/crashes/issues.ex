defmodule Ket.Crashes.Issues do
  @moduledoc """
  Issue reads and workflow (06 §2.7, §2.13), behind the `issues.*` Ops: `list/3` (filters and the `is:` /
  `release:` / `tag:` / `assigned:` / `level:` query mini-language), `get/3` (with exact ClickHouse counts),
  `update/5` (the `Ket.Crashes.IssueState` machine, assignment, priority override), `merge/5`, `comment/5`,
  `link/5` (external tracker links: GitHub, Linear, Jira, other) and `activities/3`. Every mutation writes
  `issue_activities` rows and broadcasts `{:issue_updated, env_id, issue_id}` on `"iss:<env_id>"` after commit.

  Merged issues (`merged_into_id`) are hidden from lists; their fingerprints route to the target
  (`issue_fingerprints`, `Ket.Crashes.Grouping.Rules` merge map) and the target's counts include them.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Crashes.{
    Alerts,
    Grouping,
    Imports,
    Issue,
    IssueActivity,
    IssueFingerprint,
    IssueState,
    Occurrences,
    Releases
  }

  alias Ket.Crashes.Grouping.Rules
  alias Ket.{Error, Repo}
  alias Ket.Repo.Page

  @statuses ~w(unresolved resolved ignored)
  @substatuses ~w(new ongoing regressed escalating)
  @levels ~w(debug info warning error fatal)
  @sorts %{
    "last_seen" => [desc: :last_seen_at, desc: :id],
    "first_seen" => [desc: :first_seen_at, desc: :id],
    "times_seen" => [desc: :times_seen, desc: :id],
    "priority" => [desc: :priority, desc: :id]
  }
  @ch_window_days 90
  @max_links 20
  @providers ~w(github linear jira other)

  # -- reads

  @doc """
  A page of the environment's issues. `params`: `status`, `substatus`, `level`, `assignee` (`mem_...`, `me`,
  `none`), `priority_min` (effective priority), `release`, `first_release` (issues first seen in it), `client_id`, `query`, `sort` (`last_seen` default,
  `first_seen`, `times_seen`, `priority`), `limit`, `after`. Without a status (in `status` or `is:`) only unresolved
  issues are listed. `opts`: `:member_id` (for `me`) plus the ClickHouse `:conn` / `:database`.
  """
  @spec list(String.t(), map(), keyword()) ::
          {:ok, {[Issue.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, params, opts \\ []) do
    with {:ok, f} <- filters(params, opts),
         {:ok, ids} <- ch_ids(env_id, f, opts),
         {:ok, order} <- sort(params[:sort]) do
      q = from(i in Issue, where: i.env_id == ^env_id and is_nil(i.merged_into_id))
      q = Enum.reduce(f, q, &filter/2)
      q = if ids, do: from(i in q, where: i.id in ^ids), else: q
      Page.query(q, order, params[:limit], params[:after])
    end
  end

  defp sort(nil), do: {:ok, @sorts["last_seen"]}

  defp sort(s) do
    case @sorts do
      %{^s => order} -> {:ok, order}
      _ -> invalid("sort must be one of #{Enum.join(Map.keys(@sorts), ", ")}")
    end
  end

  # params and query tokens to `[{field, value}]`; free text is `{:text, s}`
  defp filters(params, opts) do
    tokens = String.split(params[:query] || "", ~r/\s+/, trim: true)

    from_params =
      for {k, f} <- [status: :status, substatus: :substatus, level: :level, assignee: :assignee],
          v = params[k],
          do: {f, v}

    from_params =
      from_params ++
        for {k, f} <- [
              priority_min: :priority_min,
              release: :release,
              first_release: :first_release,
              client_id: :client_id
            ],
            v = params[k],
            do: {f, v}

    with {:ok, from_query} <- tokens(tokens, []) do
      f = from_params ++ from_query
      f = if Keyword.has_key?(f, :status), do: f, else: [{:status, "unresolved"} | f]
      resolve_me(f, opts[:member_id])
    end
  end

  defp tokens([], acc), do: {:ok, Enum.reverse(acc)}

  defp tokens([t | rest], acc) do
    with {:ok, item} <- token(String.split(t, ":", parts: 2), t),
         do: tokens(rest, [item | acc])
  end

  defp token(["is", v], _t) when v in @statuses, do: {:ok, {:status, v}}
  defp token(["is", v], _t) when v in @substatuses, do: {:ok, {:substatus, v}}
  defp token(["is", "assigned"], _t), do: {:ok, {:assignee, :any}}
  defp token(["is", "unassigned"], _t), do: {:ok, {:assignee, "none"}}
  defp token(["is", v], _t), do: invalid("unknown is:#{v}")
  defp token(["release", v], _t) when v != "", do: {:ok, {:release, v}}
  defp token(["assigned", v], _t) when v != "", do: {:ok, {:assignee, v}}
  defp token(["level", v], _t) when v in @levels, do: {:ok, {:level, v}}
  defp token(["tag", kv], _t), do: tag(kv)
  defp token(_parts, t), do: {:ok, {:text, t}}

  defp tag(kv) do
    case String.split(kv, "=", parts: 2) do
      [k, v] when k != "" -> {:ok, {:tag, {k, v}}}
      _ -> invalid("tag: needs key=value")
    end
  end

  defp resolve_me(f, member_id) do
    if Enum.any?(f, &(&1 == {:assignee, "me"})) and is_nil(member_id),
      do: invalid("assignee me needs a member caller"),
      else:
        {:ok,
         Enum.map(f, fn
           {:assignee, "me"} -> {:assignee, member_id}
           x -> x
         end)}
  end

  defp filter({:status, v}, q), do: from(i in q, where: i.status == ^v)
  defp filter({:substatus, v}, q), do: from(i in q, where: i.substatus == ^v)
  defp filter({:level, v}, q), do: from(i in q, where: i.level == ^v)
  defp filter({:assignee, "none"}, q), do: from(i in q, where: is_nil(i.assignee_member_id))
  defp filter({:assignee, :any}, q), do: from(i in q, where: not is_nil(i.assignee_member_id))

  defp filter({:assignee, id}, q) do
    case Ket.ID.decode(id, "mem") do
      {:ok, _} -> from(i in q, where: i.assignee_member_id == ^id)
      :error -> from(i in q, where: false)
    end
  end

  defp filter({:priority_min, n}, q),
    do:
      from(i in q,
        where:
          (not is_nil(i.priority_override) and i.priority_override >= ^n) or
            (is_nil(i.priority_override) and i.priority >= ^n)
      )

  defp filter({:first_release, v}, q), do: from(i in q, where: i.first_release == ^v)

  defp filter({:text, t}, q) do
    pattern = "%" <> Releases.escape_like(t) <> "%"

    from(i in q,
      where:
        fragment("lower(?) LIKE lower(?) ESCAPE '\\'", i.title, ^pattern) or
          fragment("lower(coalesce(?, '')) LIKE lower(?) ESCAPE '\\'", i.culprit, ^pattern)
    )
  end

  # release, client and tags are occurrence facts: the matching issue ids come from ClickHouse
  defp filter({k, _}, q) when k in [:release, :client_id, :tag], do: q

  defp ch_ids(env_id, f, opts) do
    tags = for {:tag, kv} <- f, do: kv

    ch = %{
      release: f[:release],
      client_id: f[:client_id],
      tags: tags,
      since: DateTime.add(DateTime.utc_now(), -@ch_window_days * 86_400, :second)
    }

    if ch.release || ch.client_id || tags != [],
      do: Occurrences.issue_ids(env_id, ch, opts),
      else: {:ok, nil}
  end

  @doc "One issue of the environment, or `not_found`."
  @spec fetch(String.t(), String.t()) :: {:ok, Issue.t()} | {:error, Error.t()}
  def fetch(env_id, id) do
    with {:ok, _} <- decode(id),
         %Issue{env_id: ^env_id} = i <- Repo.get(Issue, id) do
      {:ok, i}
    else
      _ -> {:error, Error.new(:not_found, "issue not found")}
    end
  end

  defp decode(id) do
    case Ket.ID.decode(id, "iss") do
      {:ok, bin} -> {:ok, bin}
      :error -> {:error, :invalid}
    end
  end

  @doc """
  One issue with `stats` (exact ClickHouse counts over the issue and the issues merged into it,
  `Ket.Crashes.Occurrences.issue_stats/3`; nil when ClickHouse is unavailable) and `merged_ids`.
  """
  @spec get(String.t(), String.t(), keyword()) :: {:ok, {Issue.t(), map()}} | {:error, Error.t()}
  def get(env_id, id, opts \\ []) do
    with {:ok, issue} <- fetch(env_id, id) do
      merged = merged_ids(issue.id)

      stats =
        case Occurrences.issue_stats(env_id, [issue.id | merged], opts) do
          {:ok, s} -> s
          {:error, _} -> nil
        end

      {:ok, {issue, %{stats: stats, merged_ids: merged}}}
    end
  end

  @doc "Stores the suspect commits of issue `id` (14 §5.3, ranked by `Ket.Forges.Suspects`)."
  @spec put_suspect_commits(String.t(), map()) :: :ok
  def put_suspect_commits(id, suspects) do
    from(i in Issue, where: i.id == ^id) |> Repo.update_all(set: [suspect_commits: suspects])
    :ok
  end

  @doc "The ids of an issue and of the issues merged into it."
  @spec with_merged(String.t(), String.t()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def with_merged(env_id, id) do
    with {:ok, issue} <- fetch(env_id, id),
         do: {:ok, [issue.id | merged_ids(issue.id)]}
  end

  defp merged_ids(id),
    do: Repo.all(from(i in Issue, where: i.merged_into_id == ^id, select: i.id))

  @doc "A page of an issue's activity, oldest first."
  @spec activities(String.t(), String.t(), map()) ::
          {:ok, {[IssueActivity.t()], String.t() | nil}} | {:error, Error.t()}
  def activities(env_id, id, params) do
    with {:ok, issue} <- fetch(env_id, id) do
      from(a in IssueActivity, where: a.issue_id == ^issue.id)
      |> Page.query([asc: :inserted_at, asc: :id], params[:limit], params[:after])
    end
  end

  # -- writes (run inside the Op's transaction)

  @doc """
  Applies `params` (see `Ket.Crashes.IssueState.update/3`; `assignee` a member id or email of the org, or nil to
  unassign) to one issue as `actor` (`{kind, id}`); `scope` (`%{org_id, project_id}`) bounds the assignee to the
  members with a role there. `{:ok, issue, changes}` (`changes` for the audit row).
  """
  @spec update(String.t(), map(), String.t(), map(), {String.t(), String.t() | nil}) ::
          {:ok, Issue.t(), map()} | {:error, Error.t()}
  def update(env_id, scope, id, params, actor) do
    now = DateTime.utc_now()

    with {:ok, issue} <- fetch(env_id, id),
         {:ok, params} <- assignee(params, scope),
         {:ok, changes, acts} <- IssueState.update(issue, params, now) do
      apply_changes(issue, changes, acts, actor, now)
    end
  end

  defp apply_changes(issue, changes, _acts, _actor, _now) when map_size(changes) == 0,
    do: {:ok, issue, %{}}

  defp apply_changes(issue, changes, acts, actor, now) do
    Repo.update_all(from(i in Issue, where: i.id == ^issue.id),
      set: Map.to_list(Map.put(changes, :updated_at, now))
    )

    activities(issue.id, acts, actor, now)
    broadcast(issue)

    if changes[:status] == "resolved",
      do: Repo.after_commit(fn -> Alerts.resolved(issue.env_id, issue) end)

    # 12 §10.2: Sentry/GlitchTip write-back of a status set in Ket
    if status = changes[:status],
      do: Repo.after_commit(fn -> Imports.status_changed(issue, status, actor) end)

    audit = Map.new(changes, fn {k, v} -> {k, [Map.get(issue, k), v]} end)
    {:ok, Repo.get!(Issue, issue.id), audit}
  end

  defp activities(_issue_id, [], _actor, _now), do: :ok

  defp activities(issue_id, acts, actor, now) do
    # one microsecond apart: the log orders by inserted_at
    rows =
      for {{k, d}, i} <- Enum.with_index(acts),
          do: IssueActivity.row(issue_id, k, actor, d, DateTime.add(now, i, :microsecond))

    Repo.insert_all(IssueActivity, rows)
    :ok
  end

  defp broadcast(issue) do
    Repo.after_commit(fn ->
      Phoenix.PubSub.broadcast(
        Ket.PubSub,
        "iss:" <> issue.env_id,
        {:issue_updated, issue.env_id, issue.id}
      )
    end)
  end

  # `assignee`: a member id or email with a role in the org or project; nil unassigns
  defp assignee(params, scope) do
    case Map.fetch(params, :assignee) do
      :error ->
        {:ok, params}

      {:ok, nil} ->
        {:ok, params |> Map.delete(:assignee) |> Map.put(:assignee_member_id, nil)}

      {:ok, who} when is_binary(who) ->
        case member(who, scope) do
          nil -> invalid("assignee is not an enabled member of this organization")
          m -> {:ok, params |> Map.delete(:assignee) |> Map.put(:assignee_member_id, m.id)}
        end
    end
  end

  defp member(who, scope) do
    m =
      if String.contains?(who, "@"),
        do: Ket.Tenancy.member_by_email(who),
        else: if(match?({:ok, _}, Ket.ID.decode(who, "mem")), do: Ket.Tenancy.enabled_member(who))

    if m && Ket.Tenancy.member_roles(m.id, scope.org_id, scope.project_id) != [], do: m
  end

  @doc "`update/5` over up to 1000 ids: `%{updated: [id], not_found: [id]}`."
  @spec bulk_update(String.t(), map(), [String.t()], map(), {String.t(), String.t() | nil}) ::
          {:ok, map()} | {:error, Error.t()}
  def bulk_update(env_id, scope, ids, params, actor) do
    ids
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, %{updated: [], not_found: []}}, fn id, {:ok, acc} ->
      case update(env_id, scope, id, params, actor) do
        {:ok, _issue, _changes} ->
          {:cont, {:ok, %{acc | updated: [id | acc.updated]}}}

        {:error, %Error{code: :not_found}} ->
          {:cont, {:ok, %{acc | not_found: [id | acc.not_found]}}}

        {:error, _} = e ->
          {:halt, e}
      end
    end)
    |> case do
      {:ok, acc} ->
        {:ok, %{updated: Enum.reverse(acc.updated), not_found: Enum.reverse(acc.not_found)}}

      e ->
        e
    end
  end

  @doc """
  Merges `source_ids` into `target_id` (same environment): their fingerprints (and those already merged into them)
  route to the target from now on, their issues are hidden and the target's counters absorb theirs.
  """
  @spec merge(String.t(), String.t(), [String.t()], {String.t(), String.t() | nil}, keyword()) ::
          {:ok, Issue.t()} | {:error, Error.t()}
  def merge(env_id, target_id, source_ids, actor, _opts \\ []) do
    now = DateTime.utc_now()
    source_ids = Enum.uniq(source_ids) -- [target_id]

    with {:ok, target} <- fetch(env_id, target_id),
         :ok <- if(target.merged_into_id, do: invalid("the target is itself merged"), else: :ok),
         {:ok, sources} <- sources(env_id, source_ids) do
      for s <- sources, do: merge_one(target, s, actor, now)

      first = Enum.min([target.first_seen_at | Enum.map(sources, & &1.first_seen_at)], DateTime)
      last = Enum.max([target.last_seen_at | Enum.map(sources, & &1.last_seen_at)], DateTime)
      seen = Enum.sum(Enum.map(sources, & &1.times_seen))

      # inc, not set: the writer may add occurrences to the target concurrently
      Repo.update_all(from(i in Issue, where: i.id == ^target.id),
        set: [first_seen_at: first, last_seen_at: last, updated_at: now],
        inc: [times_seen: seen]
      )

      activities(target.id, [{"merge", %{"sources" => Enum.map(sources, & &1.id)}}], actor, now)
      Rules.changed(env_id)
      broadcast(target)
      {:ok, Repo.get!(Issue, target.id)}
    end
  end

  defp sources(_env_id, []), do: invalid("source_ids must name at least one other issue")

  defp sources(env_id, ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case fetch(env_id, id) do
        {:ok, %Issue{merged_into_id: nil} = s} -> {:cont, {:ok, [s | acc]}}
        {:ok, _} -> {:halt, invalid("#{id} is already merged")}
        error -> {:halt, error}
      end
    end)
  end

  defp merge_one(target, s, actor, now) do
    Repo.insert_all(
      IssueFingerprint,
      [%{env_id: s.env_id, fingerprint: s.fingerprint, issue_id: target.id, inserted_at: now}],
      on_conflict: {:replace, [:issue_id]},
      conflict_target: [:env_id, :fingerprint]
    )

    Repo.update_all(from(f in IssueFingerprint, where: f.issue_id == ^s.id),
      set: [issue_id: target.id]
    )

    Repo.update_all(from(i in Issue, where: i.merged_into_id == ^s.id),
      set: [merged_into_id: target.id]
    )

    Repo.update_all(from(i in Issue, where: i.id == ^s.id),
      set: [merged_into_id: target.id, updated_at: now]
    )

    activities(s.id, [{"merge", %{"into" => target.id}}], actor, now)
  end

  @doc "Adds a comment (≤ 10 000 bytes) to an issue's activity."
  @spec comment(String.t(), String.t(), String.t(), {String.t(), String.t() | nil}, DateTime.t()) ::
          {:ok, IssueActivity.t()} | {:error, Error.t()}
  def comment(env_id, id, text, actor, now \\ DateTime.utc_now()) do
    with {:ok, issue} <- fetch(env_id, id),
         :ok <- if(String.trim(text) == "", do: invalid("text is empty"), else: :ok) do
      row = IssueActivity.row(issue.id, "comment", actor, %{"text" => text}, now)
      Repo.insert_all(IssueActivity, [row])
      broadcast(issue)
      {:ok, struct(IssueActivity, row)}
    end
  end

  @doc """
  Adds (or with `remove: true` removes) an external tracker link `%{url, provider?, title?}` (http(s), at most 20
  per issue; `provider` defaults from the host: github.com, linear.app, *.atlassian.net → jira, else other).
  """
  @spec link(String.t(), String.t(), map(), {String.t(), String.t() | nil}, DateTime.t()) ::
          {:ok, Issue.t()} | {:error, Error.t()}
  def link(env_id, id, params, actor, now \\ DateTime.utc_now()) do
    with {:ok, issue} <- fetch(env_id, id),
         {:ok, url, host} <- url(params[:url]),
         {:ok, links} <- links(issue.links || [], url, host, params, now) do
      Repo.update_all(from(i in Issue, where: i.id == ^issue.id),
        set: [links: links, updated_at: now]
      )

      data = %{"url" => url, "removed" => params[:remove] == true}
      activities(issue.id, [{"link", data}], actor, now)
      broadcast(issue)
      {:ok, Repo.get!(Issue, issue.id)}
    end
  end

  defp url(u) when is_binary(u) and byte_size(u) <= 2000 do
    case URI.new(u) do
      {:ok, %URI{scheme: s, host: h}} when s in ["http", "https"] and is_binary(h) and h != "" ->
        {:ok, u, String.downcase(h)}

      _ ->
        invalid("url must be an http(s) URL of at most 2000 bytes")
    end
  end

  defp url(_), do: invalid("url must be an http(s) URL of at most 2000 bytes")

  defp links(links, url, _host, %{remove: true}, _now),
    do: {:ok, Enum.reject(links, &(&1["url"] == url))}

  defp links(links, url, host, params, now) do
    provider = params[:provider] || provider(host)

    cond do
      provider not in @providers ->
        invalid("provider must be one of #{Enum.join(@providers, ", ")}")

      length(Enum.reject(links, &(&1["url"] == url))) >= @max_links ->
        invalid("an issue has at most #{@max_links} links")

      true ->
        link = %{
          "url" => url,
          "provider" => provider,
          "title" => params[:title] && String.slice(params[:title], 0, 200),
          "added_at" => DateTime.to_iso8601(now)
        }

        {:ok, Enum.reject(links, &(&1["url"] == url)) ++ [link]}
    end
  end

  defp provider("github.com"), do: "github"
  defp provider("linear.app"), do: "linear"

  defp provider(host) do
    if String.ends_with?(host, ".atlassian.net"), do: "jira", else: "other"
  end

  # -- views

  @doc "The API view of an issue; `slug` is the project's slug (the short id prefix)."
  @spec view(Issue.t(), String.t()) :: map()
  def view(i, slug) do
    %{
      id: i.id,
      short_id: "#{String.upcase(slug)}-#{i.short_number}",
      env_id: i.env_id,
      title: i.title,
      culprit: i.culprit,
      platform: i.platform,
      level: i.level,
      status: i.status,
      substatus: i.substatus,
      resolution: i.resolution,
      ignore_condition: i.ignore_condition,
      priority: i.priority_override || i.priority,
      priority_auto: i.priority,
      priority_override: i.priority_override,
      assignee_id: i.assignee_member_id,
      first_seen_at: i.first_seen_at,
      last_seen_at: i.last_seen_at,
      times_seen: i.times_seen,
      first_release: i.first_release,
      last_release: i.last_release,
      resolved_at: i.resolved_at,
      regressed_at: i.regressed_at,
      merged_into_id: i.merged_into_id,
      links: i.links || [],
      fingerprint: i.fingerprint,
      grouping_version: i.grouping_version,
      overflow: i.fingerprint == Base.encode16(Grouping.overflow(), case: :lower)
    }
  end

  @doc "The API view of an activity entry."
  @spec activity_view(IssueActivity.t()) :: map()
  def activity_view(a),
    do: %{
      id: a.id,
      issue_id: a.issue_id,
      kind: a.kind,
      actor_kind: a.actor_kind,
      actor_id: a.actor_id,
      data: a.data,
      inserted_at: a.inserted_at
    }

  @doc "The actor tuple activities record for an `%Ket.Actor{}`."
  @spec actor(map()) :: {String.t(), String.t() | nil}
  def actor(%{kind: kind} = a), do: {to_string(kind), a.id}

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}
end
