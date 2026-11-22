defmodule Ket.Flags.Lifecycle do
  @moduledoc """
  Flag lifecycle and stale detection (05 §7.2) and code references (`flag_code_refs`, uploaded by `ket flags scan`).

  `report/2` computes per live flag of a project, on demand (the `flags.stale_report` Op; the daily
  `Ket.Flags.Jobs.Lifecycle` job, its digest and badges come with the alerts subsystem):

  | Status | Rule |
  |---|---|
  | `new` | created < 7 d ago |
  | `launched` | in production envs, ≥ 99.9 % of the last 14 d's exposures went to one variant, and no definition or state change in 14 d |
  | `inactive` | no exposure in any env for 30 d |
  | `expired` | temporary and `expires_on` < today |
  | `stale` | temporary and (launched, inactive or expired) |
  | `active` | otherwise |

  The status is the first that applies of `new`, `stale`, `expired`, `launched`, `inactive`, `active`; the
  booleans `launched`, `inactive`, `expired` are reported too. Usage comes from ClickHouse `flag_exposures`
  (exposures, deduplicated per unit and hour, stand in for `flag_eval_counts`, which ingest does not fill yet): a
  flag that tracks exposures in no env has no usage data, so it is reported `no_data: true` and never `inactive`
  or `launched`. `safe_to_archive` = stale and no code reference.
  """

  import Ecto.Query

  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Flags.{CodeRef, EnvState, Flag}
  alias Ket.Repo.Page

  @day_ms 86_400_000
  @launched_share 0.999
  @max_refs 50_000
  @chunk 1000

  @spec report(String.t(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def report(project_id, opts \\ []) do
    now = opts[:now] || DateTime.utc_now()
    today = DateTime.to_date(now)
    envs = Tenancy.list_environments(project_id)

    flags =
      Repo.all(
        from f in Flag,
          where: f.project_id == ^project_id and is_nil(f.archived_at) and is_nil(f.deleted_at),
          order_by: f.key
      )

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
      {:ok, Enum.map(flags, &status(&1, states[&1.id] || [], usage, prod, refs, now, today))}
    end
  end

  defp status(flag, states, usage, prod, refs, now, today) do
    rows = Map.get(usage, flag.key, [])
    total = rows |> Enum.map(& &1.e30) |> Enum.sum()
    {top, share} = dominant(rows, prod)

    tracked = tracked?(flag, states)
    changed = Enum.max([flag.updated_at | Enum.map(states, &elem(&1, 1))], DateTime)
    quiet = DateTime.diff(now, changed, :millisecond) >= 14 * @day_ms
    expired = expired?(flag, today)
    launched = tracked and quiet and share >= @launched_share
    inactive = tracked and total == 0
    n_refs = Map.get(refs, flag.key, 0)

    status =
      label(
        DateTime.diff(now, flag.inserted_at, :millisecond) < 7 * @day_ms,
        flag.lifecycle == :temporary and (launched or inactive or expired),
        expired,
        launched,
        inactive
      )

    %{
      key: flag.key,
      status: status,
      lifecycle: flag.lifecycle,
      expires_on: flag.expires_on,
      owner_member_id: flag.owner_member_id,
      launched: launched,
      inactive: inactive,
      expired: expired,
      no_data: not tracked,
      exposures_30d: total,
      dominant_variant: if(launched, do: top),
      last_change_at: changed,
      code_refs: n_refs,
      safe_to_archive: status == "stale" and n_refs == 0
    }
  end

  # a flag never stored per env (no state row) tracks exposures unless it is remote config
  defp tracked?(flag, []), do: flag.value_type != :json
  defp tracked?(_flag, states), do: Enum.any?(states, &elem(&1, 2))

  defp expired?(%{lifecycle: :temporary, expires_on: %Date{} = d}, today),
    do: Date.compare(d, today) == :lt

  defp expired?(_flag, _today), do: false

  # the first status that applies
  defp label(true, _stale, _expired, _launched, _inactive), do: "new"
  defp label(_, true, _expired, _launched, _inactive), do: "stale"
  defp label(_, _, true, _launched, _inactive), do: "expired"
  defp label(_, _, _, true, _inactive), do: "launched"
  defp label(_, _, _, _, true), do: "inactive"
  defp label(_, _, _, _, _), do: "active"

  # {variant, its share} of production's last 14 days of exposures ({nil, 0} without any)
  defp dominant(rows, prod) do
    by_variant =
      rows
      |> Enum.filter(&(&1.env in prod))
      |> Enum.reduce(%{}, fn r, acc -> Map.update(acc, r.variant, r.e14, &(&1 + r.e14)) end)

    n = by_variant |> Map.values() |> Enum.sum()
    {top, top_n} = Enum.max_by(by_variant, &elem(&1, 1), fn -> {nil, 0} end)
    if n > 0, do: {top, top_n / n}, else: {nil, 0}
  end

  # %{flag_key => [%{env, variant, e14, e30}]} from the last 30 days of flag_exposures
  defp usage([], _today, _opts), do: {:ok, %{}}

  defp usage(envs, today, opts) do
    db = Keyword.get(opts, :database, "ket")
    true = Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, db)

    sql = """
    SELECT toString(env_id), flag_key, variant, sumIf(exposures, day >= {d14:Date}), sum(exposures)
    FROM #{db}.flag_exposures
    WHERE env_id IN {envs:Array(UUID)} AND day >= {d30:Date}
    GROUP BY env_id, flag_key, variant
    """

    params = %{
      "envs" => Enum.map(envs, &uuid(&1.id)),
      "d14" => Date.add(today, -14),
      "d30" => Date.add(today, -30)
    }

    case Ch.query(Keyword.get(opts, :conn, Ket.CH.Read), sql, params) do
      {:ok, %{rows: rows}} ->
        {:ok,
         rows
         |> Enum.map(fn [env, k, v, e14, e30] ->
           %{env: env, key: k, variant: v, e14: e14, e30: e30}
         end)
         |> Enum.group_by(& &1.key)}

      {:error, _} ->
        {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  end

  defp uuid(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    Ecto.UUID.load!(bin)
  end

  @doc """
  Replaces the code references of one `repo` + `branch` of a project with `refs` (`[%{flag_key, path, line}]`, at
  most #{@max_refs}; the scanner uploads all of a branch at once). Returns the number stored.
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

      tx(fn -> replace_refs(project_id, repo, branch, rows) end)
    end
  end

  defp replace_refs(project_id, repo, branch, rows) do
    Repo.delete_all(
      from r in CodeRef,
        where: r.project_id == ^project_id and r.repo == ^repo and r.branch == ^branch
    )

    for chunk <- Enum.chunk_every(rows, @chunk), do: Repo.insert_all(CodeRef, chunk)
    {:ok, length(rows)}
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

  @doc "A page of `code_refs/2` (`Ket.Repo.Page` cursor over repo, branch, path, line)."
  @spec code_refs_page(String.t(), String.t(), pos_integer() | nil, String.t() | nil) ::
          {:ok, Page.page()} | {:error, Error.t()}
  def code_refs_page(project_id, flag_key, limit, cursor),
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
