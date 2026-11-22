defmodule Ket.Flags.Lifecycle do
  @moduledoc """
  Flag lifecycle and stale detection (05 §7.2), code references (`flag_code_refs`, uploaded by `ket flags scan`) and
  the end of an archived flag's 30 days in the payloads (OD-49).

  `report/2` computes per flag of a project, on demand (the `flags.stale_report` Op):

  | Status | Rule |
  |---|---|
  | `archived` | archived (only with `archived: true`) |
  | `new` | created < 7 d ago |
  | `launched` | in production envs, ≥ 99.9 % of the last 14 d's evaluations (else exposures) returned one variant, and no definition or state change in 14 d |
  | `inactive` | no evaluation and no exposure in any env for 30 d |
  | `expired` | temporary and `expires_on` < today |
  | `stale` | temporary and (launched, inactive, expired or `refs_removed`) |
  | `active` | otherwise |

  The status is the first that applies of `archived`, `new`, `stale`, `expired`, `launched`, `inactive`,
  `active`; the booleans `launched`, `inactive`, `expired`, `refs_removed` are reported too. Usage comes from
  ClickHouse `flag_eval_counts` (the SDKs' per-minute `$flag_eval_summary`) and `flag_exposures`. A flag has usage
  data when it tracks exposures in some env or when the project's SDKs sent any evaluation summary in the 30 d;
  without data it is `no_data: true` and never `inactive` or `launched` (an SDK too old to send summaries must not
  make a flag look unused). `refs_removed`: the flag had code references and an upload removed the last one
  (`refs_removed_at`). `safe_to_archive` = stale, no code reference, and launched, inactive or expired (a removed
  last reference alone is not enough: an unscanned repo or an old build may still evaluate the flag).
  `launched` needs evaluations and exposures to agree when both exist (only some SDKs send summaries).

  `check/2` (the daily `Ket.Flags.Jobs.Lifecycle`, and Op `flags.check_lifecycle`) stores each live flag's status
  in `flag_lifecycle_states` (the list badge, `statuses/1`) with `stale_since`, and queues the webhook events
  `flag.stale` (newly stale) and `flag.code_refs_removed` (once per removal). `digest/1` (weekly) queues one
  `flag.stale_digest` per project with stale flags, grouped by owner. `expire_archived/1` (hourly) bumps the config
  version of every env of a project once an archived flag's 30 days end (`Ket.Flags.Payload` drops it from then on,
  but only a config change rebuilds the snapshots and streams) and queues `flag.archive_ended`. Events go to the
  project's first production environment (else its first environment), so org-level endpoints get them too.
  """

  import Ecto.Query

  alias Ket.{Actor, Error, Repo, Tenancy, Webhooks}
  alias Ket.Flags.{CodeRef, EnvState, Flag, LifecycleState, Store}
  alias Ket.Repo.Page

  @day_ms 86_400_000
  @archive_days 30
  @launched_share 0.999
  @max_refs 50_000
  @chunk 1000
  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @sys %Actor{kind: :system, id: "system"}

  @doc """
  The lifecycle status of every live flag of the project (with `archived: true` archived ones too, status
  `archived`). Opts: `:now`, `:conn` (ClickHouse, default `Ket.CH.Read`), `:database`, `:archived`.
  """
  @spec report(String.t(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def report(project_id, opts \\ []) do
    now = opts[:now] || DateTime.utc_now()
    today = DateTime.to_date(now)
    envs = Tenancy.list_environments(project_id)

    flags =
      from(f in Flag,
        where: f.project_id == ^project_id and is_nil(f.deleted_at),
        order_by: f.key
      )
      |> then(&if(opts[:archived], do: &1, else: where(&1, [f], is_nil(f.archived_at))))
      |> Repo.all()

    states =
      Repo.all(
        from s in EnvState,
          join: f in Flag,
          on: f.id == s.flag_id,
          where: f.project_id == ^project_id,
          select: {s.flag_id, s.updated_at, s.track_exposures}
      )
      |> Enum.group_by(&elem(&1, 0))

    refs =
      Repo.all(
        from r in CodeRef,
          where: r.project_id == ^project_id,
          group_by: r.flag_key,
          select: {r.flag_key, count()}
      )
      |> Map.new()

    with {:ok, usage} <- usage(envs, today, opts) do
      prod = for e <- envs, e.kind == :production, do: uuid(e.id)

      ctx = %{
        usage: usage,
        prod: prod,
        refs: refs,
        stored: stored(project_id),
        now: now,
        today: today
      }

      {:ok, Enum.map(flags, &status(&1, states[&1.id] || [], ctx))}
    end
  end

  defp status(flag, states, ctx) do
    u = usage_of(flag, ctx)
    changed = Enum.max([flag.updated_at | Enum.map(states, &elem(&1, 1))], DateTime)
    st = Map.get(ctx.stored, flag.id, %LifecycleState{})
    n_refs = Map.get(ctx.refs, flag.key, 0)

    %{
      data: data,
      launched: launched,
      inactive: inactive,
      expired: expired,
      refs_removed: refs_removed
    } = sig = signals(flag, states, ctx, u, changed, st, n_refs)

    status =
      label(
        flag.archived_at != nil,
        DateTime.diff(ctx.now, flag.inserted_at, :millisecond) < 7 * @day_ms,
        stale_signal?(flag, sig),
        expired,
        launched,
        inactive
      )

    %{
      flag_id: flag.id,
      key: flag.key,
      status: status,
      lifecycle: flag.lifecycle,
      expires_on: flag.expires_on,
      owner_member_id: flag.owner_member_id,
      launched: launched,
      inactive: inactive,
      expired: expired,
      refs_removed: refs_removed,
      refs_removed_at: if(refs_removed, do: st.refs_removed_at),
      no_data: not data,
      exposures_30d: u.exposures,
      evaluations_30d: u.evals,
      dominant_variant: if(launched, do: u.top),
      last_change_at: changed,
      code_refs: n_refs,
      safe_to_archive: safe_to_archive?(status, n_refs, sig),
      stale_since: st.stale_since,
      checked_at: st.checked_at
    }
    |> Map.merge(archive_window(flag, ctx.now))
  end

  defp stale_signal?(flag, s),
    do: flag.lifecycle == :temporary and (s.launched or s.inactive or s.expired or s.refs_removed)

  defp safe_to_archive?(status, n_refs, s),
    do: status == "stale" and n_refs == 0 and (s.launched or s.inactive or s.expired)

  defp signals(flag, states, ctx, u, changed, st, n_refs) do
    data = tracked?(flag, states) or ctx.usage.summaries
    quiet = DateTime.diff(ctx.now, changed, :millisecond) >= 14 * @day_ms

    %{
      data: data,
      launched: data and quiet and u.share >= @launched_share,
      inactive: data and u.exposures + u.evals == 0,
      expired: expired?(flag, ctx.today),
      refs_removed: st.refs_removed_at != nil and n_refs == 0
    }
  end

  # 30-day totals and production's dominant variant: both sources must agree when both have data (summaries come
  # from some SDKs only, exposures from the others)
  defp usage_of(flag, ctx) do
    exp_rows = Map.get(ctx.usage.exposures, flag.key, [])
    eval_rows = Map.get(ctx.usage.evals, flag.key, [])
    {top, share} = agree(dominant(eval_rows, ctx.prod), dominant(exp_rows, ctx.prod))

    %{
      exposures: exp_rows |> Enum.map(& &1.n30) |> Enum.sum(),
      evals: eval_rows |> Enum.map(& &1.n30) |> Enum.sum(),
      top: top,
      share: share
    }
  end

  defp agree({nil, _}, other), do: other
  defp agree(found, {nil, _}), do: found
  defp agree({top, a}, {top, b}), do: {top, min(a, b)}
  defp agree({top, _}, _other), do: {top, 0}

  defp archive_window(%{archived_at: nil}, _now),
    do: %{archived_at: nil, payload_until: nil, served: true}

  defp archive_window(%{archived_at: at}, now) do
    until = DateTime.add(at, @archive_days * 86_400, :second)
    %{archived_at: at, payload_until: until, served: DateTime.compare(now, until) == :lt}
  end

  # a flag never stored per env (no state row) tracks exposures unless it is remote config
  defp tracked?(flag, []), do: flag.value_type != :json
  defp tracked?(_flag, states), do: Enum.any?(states, &elem(&1, 2))

  defp expired?(%{lifecycle: :temporary, expires_on: %Date{} = d}, today),
    do: Date.compare(d, today) == :lt

  defp expired?(_flag, _today), do: false

  # the first status that applies
  defp label(true, _new, _stale, _expired, _launched, _inactive), do: "archived"
  defp label(_, true, _stale, _expired, _launched, _inactive), do: "new"
  defp label(_, _, true, _expired, _launched, _inactive), do: "stale"
  defp label(_, _, _, true, _launched, _inactive), do: "expired"
  defp label(_, _, _, _, true, _inactive), do: "launched"
  defp label(_, _, _, _, _, true), do: "inactive"
  defp label(_, _, _, _, _, _), do: "active"

  # {variant, its share} of production's last 14 days ({nil, 0} without any)
  defp dominant(rows, prod) do
    by_variant =
      rows
      |> Enum.filter(&(&1.env in prod))
      |> Enum.reduce(%{}, fn r, acc -> Map.update(acc, r.variant, r.n14, &(&1 + r.n14)) end)

    n = by_variant |> Map.values() |> Enum.sum()
    {top, top_n} = Enum.max_by(by_variant, &elem(&1, 1), fn -> {nil, 0} end)
    if n > 0, do: {top, top_n / n}, else: {nil, 0}
  end

  # %{exposures: %{key => [%{env, variant, n14, n30}]}, evals: same, summaries: any eval count in the 30 d}
  defp usage([], _today, _opts), do: {:ok, %{exposures: %{}, evals: %{}, summaries: false}}

  defp usage(envs, today, opts) do
    params = %{
      "envs" => Enum.map(envs, &uuid(&1.id)),
      "d14" => Date.add(today, -14),
      "d30" => Date.add(today, -30)
    }

    with {:ok, db} <- database(opts),
         {:ok, exposures} <-
           grouped(opts, params, """
           SELECT toString(env_id), flag_key, variant, sumIf(exposures, day >= {d14:Date}), sum(exposures)
           FROM #{db}.flag_exposures
           WHERE env_id IN {envs:Array(UUID)} AND day >= {d30:Date}
           GROUP BY env_id, flag_key, variant
           """),
         {:ok, evals} <-
           grouped(opts, params, """
           SELECT toString(env_id), flag_key, variant, sumIf(evals, toDate(ts) >= {d14:Date}), sum(evals)
           FROM #{db}.flag_eval_counts
           WHERE env_id IN {envs:Array(UUID)} AND toDate(ts) >= {d30:Date}
           GROUP BY env_id, flag_key, variant
           """) do
      {:ok, %{exposures: exposures, evals: evals, summaries: evals != %{}}}
    end
  end

  defp grouped(opts, params, sql) do
    case Ch.query(Keyword.get(opts, :conn, Ket.CH.Read), sql, params) do
      {:ok, %{rows: rows}} ->
        {:ok,
         rows
         |> Enum.map(fn [env, k, v, n14, n30] ->
           %{env: env, key: k, variant: v, n14: n14, n30: n30}
         end)
         |> Enum.group_by(& &1.key)}

      {:error, _} ->
        {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  end

  # the database `Ket.CH.Migrator` created for KET_CH_URL (`ket` when it names none)
  defp database(opts) do
    db =
      opts[:database] ||
        case Application.get_env(:ket, :boot, [])
             |> Keyword.get(:ch_url)
             |> then(&(&1 && URI.parse(&1).path)) do
          p when p in [nil, "", "/"] -> "ket"
          p -> String.trim_leading(p, "/")
        end

    if db =~ @ident, do: {:ok, db}, else: {:error, Error.new(:internal, "invalid database name")}
  end

  defp uuid(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    Ecto.UUID.load!(bin)
  end

  defp stored(project_id),
    do:
      Repo.all(from s in LifecycleState, where: s.project_id == ^project_id)
      |> Map.new(&{&1.flag_id, &1})

  @doc "The status the last `check/2` stored per flag id of the project (the list badge); `archived` once archived."
  @spec statuses(String.t()) :: %{String.t() => String.t()}
  def statuses(project_id),
    do:
      Repo.all(
        from s in LifecycleState,
          join: f in Flag,
          on: f.id == s.flag_id,
          where: s.project_id == ^project_id and not is_nil(s.status),
          select: {s.flag_id, s.status, f.archived_at}
      )
      |> Map.new(fn {id, st, archived_at} -> {id, if(archived_at, do: "archived", else: st)} end)

  # --- the stored check, notifications, archive expiry ----------------------------------------------------------

  @doc """
  Runs the lifecycle check of one project (`report/2` over its live flags), stores every status and queues the
  `flag.stale` / `flag.code_refs_removed` webhook events. Returns the counts and the keys newly notified.
  """
  @spec check(String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def check(project_id, opts \\ []) do
    now = opts[:now] || DateTime.utc_now()

    with {:ok, rows} <- report(project_id, Keyword.delete(opts, :archived)) do
      env = notify_env(project_id)

      tx(fn ->
        serialize(project_id)
        store_check(project_id, env, rows, stored(project_id), now)
      end)
    end
  end

  defp store_check(project_id, env, rows, stored, now) do
    checked =
      Enum.map(rows, fn r ->
        {r, check_one(project_id, env, r, Map.get(stored, r.flag_id, %LifecycleState{}), now)}
      end)

    upsert(
      for({_, {row, _, _}} <- checked, do: row),
      [:status, :checked_at, :stale_since, :refs_notified_at, :updated_at]
    )

    {:ok,
     %{
       checked: length(rows),
       stale: Enum.count(rows, &(&1.status == "stale")),
       newly_stale: for({r, {_, true, _}} <- checked, do: r.key),
       refs_removed: for({r, {_, _, true}} <- checked, do: r.key)
     }}
  end

  # concurrent checks of a project (daily job, flags.check_lifecycle) must not both notify; SQLite's IMMEDIATE
  # transaction already serializes writers
  defp serialize(project_id) do
    if Repo.dialect() == :postgres,
      do:
        Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
          "ket.flag_lifecycle:" <> project_id
        ])

    :ok
  end

  # one flag's stored row, and whether it is newly stale / its code references newly removed (both notified here)
  defp check_one(project_id, env, r, st, now) do
    newly_stale = r.status == "stale" and st.stale_since == nil
    refs_new = r.refs_removed and notified_before?(st.refs_notified_at, st.refs_removed_at)

    if newly_stale, do: notify(env, "flag.stale", event(project_id, r))

    if refs_new,
      do:
        notify(env, "flag.code_refs_removed", %{
          project_id: project_id,
          flag_id: r.flag_id,
          key: r.key,
          owner_member_id: r.owner_member_id,
          refs_removed_at: r.refs_removed_at
        })

    row = %{
      row(project_id, r.flag_id, st, now)
      | status: r.status,
        checked_at: now,
        stale_since: if(r.status == "stale", do: st.stale_since || now),
        refs_notified_at: if(refs_new, do: now, else: st.refs_notified_at)
    }

    {row, newly_stale, refs_new}
  end

  # a removal not yet notified: never notified, or notified for an earlier removal
  defp notified_before?(nil, _removed_at), do: true
  defp notified_before?(at, removed_at), do: DateTime.compare(at, removed_at) == :lt

  defp event(project_id, r),
    do:
      Map.merge(
        %{project_id: project_id},
        Map.take(r, [
          :flag_id,
          :key,
          :status,
          :owner_member_id,
          :launched,
          :inactive,
          :expired,
          :refs_removed,
          :dominant_variant,
          :code_refs,
          :safe_to_archive
        ])
      )

  @doc """
  Ends the 30 days (OD-49) of every archived flag whose grace passed and was not handled yet (of `opts[:project_id]`
  only, when given): bumps the config version of each env of its project, so every snapshot and stream drops it,
  and queues `flag.archive_ended`. Returns the ended keys per project id.
  """
  @spec expire_archived(keyword()) :: {:ok, %{String.t() => [String.t()]}}
  def expire_archived(opts \\ []) do
    now = opts[:now] || DateTime.utc_now()
    cutoff = DateTime.add(now, -@archive_days * 86_400, :second)

    q =
      from f in Flag,
        left_join: s in LifecycleState,
        on: s.flag_id == f.id,
        where:
          not is_nil(f.archived_at) and f.archived_at <= ^cutoff and is_nil(f.deleted_at) and
            (is_nil(s.archive_ended_for) or s.archive_ended_for != f.archived_at),
        select: {f, s}

    q = if p = opts[:project_id], do: where(q, [f], f.project_id == ^p), else: q

    ended =
      q
      |> Repo.all()
      |> Enum.group_by(fn {f, _} -> f.project_id end)
      |> Map.new(fn {project_id, pairs} -> {project_id, end_archived(project_id, pairs, now)} end)

    {:ok, ended}
  end

  defp end_archived(project_id, pairs, now) do
    env = notify_env(project_id)

    {:ok, keys} =
      tx(fn ->
        Store.republish(project_id)

        rows =
          for {f, s} <- pairs do
            notify(env, "flag.archive_ended", %{
              project_id: project_id,
              flag_id: f.id,
              key: f.key,
              archived_at: f.archived_at
            })

            %{
              row(project_id, f.id, s || %LifecycleState{}, now)
              | archive_ended_for: f.archived_at
            }
          end

        upsert(rows, [:archive_ended_for, :updated_at])
        {:ok, pairs |> Enum.map(fn {f, _} -> f.key end) |> Enum.sort()}
      end)

    keys
  end

  @doc """
  Queues one `flag.stale_digest` per project (of `opts[:project_id]` only, when given) whose stored check found
  live stale flags, grouped by owner. Returns the number of digests queued.
  """
  @spec digest(keyword()) :: {:ok, non_neg_integer()}
  def digest(opts \\ []) do
    q =
      from s in LifecycleState,
        join: f in Flag,
        on: f.id == s.flag_id,
        where: s.status == "stale" and is_nil(f.archived_at) and is_nil(f.deleted_at),
        order_by: [f.project_id, f.key],
        select: {f.project_id, f.owner_member_id, f.key, s.stale_since}

    q = if p = opts[:project_id], do: where(q, [_s, f], f.project_id == ^p), else: q
    rows = Repo.all(q)
    refs = rows |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> refs_by_key()

    n =
      rows
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.count(fn {project_id, flags} ->
        env = notify_env(project_id)

        notify(env, "flag.stale_digest", %{
          project_id: project_id,
          count: length(flags),
          owners: owners(project_id, flags, refs)
        })

        env != nil
      end)

    {:ok, n}
  end

  defp owners(project_id, flags, refs) do
    flags
    |> Enum.group_by(&elem(&1, 1))
    |> Enum.sort_by(fn {owner, _} -> {owner == nil, owner} end)
    |> Enum.map(fn {owner, fs} ->
      %{
        owner_member_id: owner,
        flags:
          for {_, _, key, since} <- fs do
            %{
              key: key,
              status: "stale",
              stale_since: since,
              code_refs: Map.get(refs, {project_id, key}, 0)
            }
          end
      }
    end)
  end

  defp refs_by_key([]), do: %{}

  defp refs_by_key(projects),
    do:
      Repo.all(
        from r in CodeRef,
          where: r.project_id in ^projects,
          group_by: [r.project_id, r.flag_key],
          select: {{r.project_id, r.flag_key}, count()}
      )
      |> Map.new()

  @doc "The projects holding at least one flag (what the daily check walks)."
  @spec projects() :: [String.t()]
  def projects,
    do:
      Repo.all(from f in Flag, where: is_nil(f.deleted_at), distinct: true, select: f.project_id)

  defp row(project_id, flag_id, %LifecycleState{} = st, now),
    do: %{
      flag_id: flag_id,
      project_id: project_id,
      status: st.status,
      checked_at: st.checked_at,
      stale_since: st.stale_since,
      refs_removed_at: st.refs_removed_at,
      refs_notified_at: st.refs_notified_at,
      archive_ended_for: st.archive_ended_for,
      inserted_at: now,
      updated_at: now
    }

  defp upsert(rows, replace) do
    for chunk <- Enum.chunk_every(rows, @chunk),
        do:
          Repo.insert_all(LifecycleState, chunk,
            on_conflict: {:replace, replace},
            conflict_target: [:flag_id]
          )

    :ok
  end

  # the env whose webhook endpoints (and the org-level ones) get a project's lifecycle events
  defp notify_env(project_id) do
    envs = Tenancy.list_environments(project_id)
    env = Enum.find(envs, &(&1.kind == :production)) || List.first(envs)
    env && env.id
  end

  defp notify(nil, _type, _object), do: :ok

  defp notify(env_id, type, object) do
    :telemetry.execute([:ket, :flags, :lifecycle, :notify], %{count: 1}, %{type: type})
    Webhooks.enqueue(type, env_id, @sys, object)
  end

  # --- code references -------------------------------------------------------------------------------------------

  @doc """
  Replaces the code references of one `repo` + `branch` of a project with `refs` (`[%{flag_key, path, line}]`, at
  most #{@max_refs}; the scanner uploads all of a branch at once). A live flag whose last reference in the project
  this removes gets `refs_removed_at` (the next `check/2` reports and notifies it). Returns the number stored.
  """
  @spec put_code_refs(String.t(), String.t(), String.t(), String.t(), [map()]) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def put_code_refs(project_id, repo, branch, commit_sha, refs) do
    with :ok <- valid_refs(repo, branch, commit_sha, refs) do
      now = DateTime.utc_now()
      base = %{project_id: project_id, repo: repo, branch: branch, commit_sha: commit_sha}

      rows =
        refs
        |> Enum.map(
          &Map.merge(base, %{
            flag_key: &1.flag_key,
            path: &1.path,
            line: &1.line,
            inserted_at: now
          })
        )
        |> Enum.uniq_by(&{&1.flag_key, &1.path, &1.line})

      tx(fn -> replace_refs(project_id, repo, branch, rows, now) end)
    end
  end

  defp replace_refs(project_id, repo, branch, rows, now) do
    before = referenced(project_id)

    Repo.delete_all(
      from r in CodeRef,
        where: r.project_id == ^project_id and r.repo == ^repo and r.branch == ^branch
    )

    for chunk <- Enum.chunk_every(rows, @chunk), do: Repo.insert_all(CodeRef, chunk)
    gone = MapSet.difference(before, referenced(project_id)) |> MapSet.to_list()
    mark_removed(project_id, gone, now)
    {:ok, length(rows)}
  end

  defp referenced(project_id),
    do:
      Repo.all(
        from r in CodeRef, where: r.project_id == ^project_id, distinct: true, select: r.flag_key
      )
      |> MapSet.new()

  defp mark_removed(_project_id, [], _now), do: :ok

  defp mark_removed(project_id, keys, now) do
    stored = stored(project_id)

    Repo.all(
      from f in Flag,
        where:
          f.project_id == ^project_id and f.key in ^keys and is_nil(f.archived_at) and
            is_nil(f.deleted_at),
        select: f.id
    )
    |> Enum.map(
      &%{
        row(project_id, &1, Map.get(stored, &1, %LifecycleState{}), now)
        | refs_removed_at: now
      }
    )
    |> upsert([:refs_removed_at, :updated_at])
  end

  defp valid_refs(repo, branch, sha, refs) do
    cond do
      not Enum.all?([repo, branch, sha], &text?/1) ->
        {:error, Error.new(:invalid_input, "repo, branch and commit_sha are 1 to 500 bytes")}

      not (is_list(refs) and length(refs) <= @max_refs) ->
        {:error, Error.new(:invalid_input, "refs: at most #{@max_refs}")}

      not Enum.all?(refs, &ref?/1) ->
        {:error, Error.new(:invalid_input, "each ref is {flag_key, path, line >= 1}")}

      true ->
        :ok
    end
  end

  defp text?(s), do: is_binary(s) and byte_size(s) in 1..500

  defp ref?(%{flag_key: k, path: p, line: l}),
    do: text?(k) and text?(p) and is_integer(l) and l > 0

  defp ref?(_), do: false

  @doc "Code references of `flag_key` in the project, by repo, branch, path and line."
  @spec code_refs(String.t(), String.t()) :: [struct()]
  def code_refs(project_id, flag_key),
    do:
      Repo.all(
        from r in CodeRef,
          where: r.project_id == ^project_id and r.flag_key == ^flag_key,
          order_by: [r.repo, r.branch, r.path, r.line]
      )

  @doc "One page (`Ket.Repo.Page`) of `code_refs/2`: `limit`, `after`."
  @spec page_code_refs(String.t(), String.t(), pos_integer() | nil, String.t() | nil) ::
          {:ok, Page.page()} | {:error, Error.t()}
  def page_code_refs(project_id, flag_key, limit, cursor),
    do:
      Page.query(
        from(r in CodeRef, where: r.project_id == ^project_id and r.flag_key == ^flag_key),
        [asc: :repo, asc: :branch, asc: :path, asc: :line],
        limit,
        cursor
      )

  @doc """
  Daily exposures of `flag_key` in one environment over the last `days` days (today included), per variant:
  `[%{day: "2026-11-20", variant, units, exposures}]` by day and variant, from ClickHouse `flag_exposures`
  (`units` = distinct users). Opts as `report/2`: `:conn`, `:database`, `:now`.
  """
  @spec exposures(String.t(), String.t(), pos_integer(), keyword()) ::
          {:ok, [map()]} | {:error, Error.t()}
  def exposures(env_id, flag_key, days, opts \\ []) do
    db = Keyword.get(opts, :database, "ket")
    true = Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, db)
    today = DateTime.to_date(opts[:now] || DateTime.utc_now())

    sql = """
    SELECT toString(day), variant, uniqExact(user_id), sum(exposures)
    FROM #{db}.flag_exposures
    WHERE env_id = {env:UUID} AND flag_key = {key:String} AND day >= {from:Date}
    GROUP BY day, variant
    ORDER BY day, variant
    """

    params = %{"env" => uuid(env_id), "key" => flag_key, "from" => Date.add(today, 1 - days)}

    case Ch.query(Keyword.get(opts, :conn, Ket.CH.Read), sql, params) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Enum.map(rows, fn [day, v, units, n] ->
           %{day: day, variant: v, units: units, exposures: n}
         end)}

      {:error, _} ->
        {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  end

  defp tx(fun), do: if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun))
end
