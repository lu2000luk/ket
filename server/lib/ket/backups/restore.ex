defmodule Ket.Backups.Restore do
  @moduledoc """
  Restore (13 §8): one engine for the Op `restores.create` (queued as `Ket.Backups.Jobs.Restore` on `backups`) and
  `ket backup restore` on a stopped instance (`execute/3` in the CLI process).

    1. **Validation** before anything is written (§8.2): the header (`Ket.Backups.Format.read_header/2`), the key and
       the header MAC (a key mismatch is `backup_key_failed`; `auth: none` needs `accept_unauthenticated`), the scope
       (any scope the backup contains; never a wider one or another id), the schema plan
       (`Ket.Backups.Restore.Schema`), the target (`empty`: the scope's ids absent; `replace`: present), then a
       verify pass that reads the whole file once (every hash) and learns a partial restore's scope
       (`Ket.Backups.Restore.Filter`). `skip_preverify` drops that pass for a full-scope restore; `replace` allows
       it only with a `pre_restore` backup.
    2. **`dry_run`** reads the stream once more without writing and reports per-table counts (backup, kept for the
       scope, target now), the schema steps, missing objects and the warnings; only the `restore_runs` row is
       written.
    3. **`empty` / `replace`**: maintenance on the scope (live target), a `pre_restore` backup of the target scope
       (`replace`, unless `skip_pre_restore`), the schema put at the backup's version (`empty`), the scope deleted
       (`replace`: app DB in reverse FK order, analytics by env, objects under the scope's prefixes; audit rows,
       backup plans, members and the scope's own org/project/env rows are kept and the latter overwritten), the
       load (`Ket.Backups.Restore.Loader`), the schema migrated forward, then the verification (counts per table
       under the scope and sampled rows by key; `restore_mismatch` on a difference, nothing rolled back: the
       `pre_restore` backup is the undo), cache invalidation, maintenance off (unless `keep_maintenance`), the
       `restore.started` / `restore.finished` audit entries and webhooks.

  Every step is checkpointed in the target's `ket_migrate_runs` under the run id, so a killed restore resumes with
  `resume` (same id): the delete is not repeated and committed batches are skipped.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Analytics.Migrate
  alias Ket.Backups.{Backup, Destination, Format, RestoreRun, Tables, URL}
  alias Ket.Backups.Jobs.Restore, as: Job
  alias Ket.Backups.Restore.{Filter, Loader, Schema}
  alias Ket.Backups.Sources.{AppDB, Objects}
  alias Ket.Flags.Snapshot
  alias Ket.Ingest.EnvConfig
  alias Ket.Migrate.AppDB.{Conn, Copy}
  alias Ket.Repo.Page

  @modes ~w(dry_run empty replace)
  @kinds ~w(instance org project env)a
  @rank %{instance: 0, org: 1, project: 2, env: 3}
  @self %{org: "orgs", project: "projects", env: "environments"}
  # rows the target keeps when the backup has the same key (13 §8.3, §8.7)
  @ignore ~w(audit_entries audit_checkpoints members oban_jobs instance_settings)
  # never deleted by a replace; the scope's own rows are overwritten instead, since kept rows reference them
  @kept ~w(audit_entries audit_checkpoints backup_plans members oban_jobs orgs projects environments)
  @prepared "#prepared"

  @type params :: %{
          optional(:mode) => String.t(),
          optional(:scope) => map | nil,
          optional(:passphrase) => String.t() | nil,
          optional(atom) => term
        }

  # --- queued restores (Ops) ----------------------------------------------------------------------------------------

  @doc """
  Records a restore of catalog backup `backup` (or a destination URL in `params.url`) as `validating` and queues
  it (`Ket.Backups.Jobs.Restore`); `restores.create`. A passphrase reaches the job wrapped by the vault.
  """
  @spec start(Backup.t() | nil, map, String.t(), String.t() | nil) ::
          {:ok, RestoreRun.t()} | {:error, Ket.Error.t()}
  def start(backup, params, created_by, org_id) do
    {pw, params} = Map.pop(params, "passphrase")

    with :ok <- idle(params["resume_id"]),
         {:ok, id} <- run_id(params["resume_id"], org_id, params),
         {:ok, args} <- job_args(id, params, pw) do
      row =
        Ket.Repo.insert!(
          %RestoreRun{
            id: id,
            backup_id: backup && backup.id,
            org_id: org_id,
            source: source(backup, params),
            target_scope: params["scope"] || %{},
            mode: params["mode"],
            status: "validating",
            stats: %{},
            started_at: DateTime.utc_now(),
            created_by: created_by
          },
          # a resumed restore keeps its row (and its checkpoints in the target)
          on_conflict: {:replace, [:status, :error, :finished_at]},
          conflict_target: :id
        )

      {:ok, _} = Oban.insert(Job.new(args))
      {:ok, row}
    end
  end

  defp run_id(nil, _org_id, _params), do: {:ok, Ket.ID.generate("rst")}

  defp run_id(id, org_id, params) do
    case get(org_id, id) do
      {:ok, %RestoreRun{status: s} = row} when s in ["failed", "running", "verifying"] ->
        same_run(row, params)

      {:ok, _} ->
        {:error, Ket.Error.new(:conflict, "restore #{id} cannot be resumed (finished or queued)")}

      error ->
        error
    end
  end

  # a resume continues the stored run's checkpoints: other parameters would load on top of them differently
  defp same_run(row, params) do
    if row.mode == params["mode"] and json(row.target_scope) == json(params["scope"] || %{}),
      do: {:ok, row.id},
      else:
        {:error,
         Ket.Error.new(
           :invalid_input,
           "resume #{row.id} with its own mode (#{row.mode}) and scope; start a new restore for other ones"
         )}
  end

  defp json(x), do: x |> Jason.encode!() |> Jason.decode!()

  defp source(nil, %{"url" => url}), do: %{"kind" => "url", "url" => url}
  defp source(%Backup{} = b, _), do: %{"kind" => b.source || "backup", "backup_id" => b.id}

  # a killed restore stays `running`: its own resume is not blocked by it
  defp idle(except) do
    q =
      from(r in RestoreRun,
        where: r.status in ["validating", "running", "verifying"] and r.mode != "dry_run"
      )

    running = Ket.Repo.exists?(if except, do: from(r in q, where: r.id != ^except), else: q)

    if running,
      do: {:error, Ket.Error.new(:conflict, "another restore is running; one runs at a time")},
      else: :ok
  end

  defp job_args(id, params, nil), do: {:ok, %{"restore_id" => id, "params" => params}}

  defp job_args(id, params, pw) do
    if Ket.Vault.backend() == nil do
      {:error,
       Ket.Error.new(
         :invalid_input,
         "a passphrase restore through the API needs KET_ENCRYPTION_KEYS or KET_KMS_URI; use ket backup restore"
       )}
    else
      {:ok, env, _kid} = Ket.Vault.encrypt(pw, "ket-restore-job:" <> id)

      {:ok, %{"restore_id" => id, "params" => params, "passphrase_enc" => Base.encode64(env)}}
    end
  end

  @doc "The vault context of a queued restore's passphrase."
  @spec passphrase_context(String.t()) :: String.t()
  def passphrase_context(id), do: "ket-restore-job:" <> id

  @doc """
  Runs queued restore `id` (the job's body): fetches the file of its source to staging when it is remote, then
  `execute/3`. Returns the report or the error (also on the row).
  """
  @spec run(String.t(), map, keyword) :: {:ok, map} | {:error, Ket.Error.t()}
  def run(id, params, opts \\ []) do
    case Ket.Repo.get!(RestoreRun, id) do
      %RestoreRun{status: "cancelled"} ->
        {:error, Ket.Error.new(:conflict, "restore #{id} was cancelled")}

      row ->
        run_row(row, params, opts)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  # removes the restore's own staging copy (a path this module made, never caller input)
  defp run_row(row, params, opts) do
    id = row.id
    params = Map.merge(params, %{"created_by" => row.created_by, "org_id" => row.org_id})

    case file(row, opts) do
      {:ok, path, tmp?} ->
        try do
          execute(path, Map.put(params, "backup_id", row.backup_id), Keyword.put(opts, :id, id))
        after
          if tmp?, do: File.rm(path)
        end

      {:error, e} ->
        fail(id, e)
        {:error, e}
    end
  end

  # the staging dir is the operator's; the name is the restore id
  # sobelow_skip ["Traversal.FileModule"]
  defp file(%RestoreRun{source: %{"backup_id" => bid}} = row, opts) when is_binary(bid) do
    case Ket.Repo.get(Backup, bid) do
      nil -> {:error, Ket.Error.new(:not_found, "backup #{bid} is gone")}
      b -> catalog_file(b, row, opts)
    end
  end

  defp file(%RestoreRun{source: %{"url" => url}} = row, opts) do
    tmp = tmp_path(row.id, opts)

    with {:ok, s3, key} <- URL.parse(url, System.get_env()),
         {:ok, _} <- URL.download(s3, key, tmp),
         do: {:ok, tmp, true}
  end

  defp file(_row, _opts), do: {:error, Ket.Error.new(:invalid_input, "the restore has no source")}

  defp catalog_file(b, row, opts) do
    if Destination.local?(b.destination) do
      {:ok, Destination.local_path(b, opts), false}
    else
      tmp = tmp_path(row.id, opts)
      with {:ok, _} <- Destination.fetch(b, Destination.target(b), tmp), do: {:ok, tmp, true}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp tmp_path(id, opts) do
    dir = Ket.Backups.staging_dir(opts)
    File.mkdir_p!(dir)
    Path.join(dir, "restore-#{id}.ketbak")
  end

  @doc "Marks a queued restore failed."
  @spec fail(String.t(), Ket.Error.t() | String.t()) :: :ok
  def fail(id, e) do
    message = if is_binary(e), do: e, else: e.message

    Ket.Repo.update_all(from(r in RestoreRun, where: r.id == ^id),
      set: [status: "failed", error: message, finished_at: DateTime.utc_now()]
    )

    :ok
  end

  @doc "Cancels a restore that has not started writing (`validating`); a running one is refused."
  @spec cancel(RestoreRun.t()) :: {:ok, RestoreRun.t()} | {:error, Ket.Error.t()}
  # the queued job finds its row cancelled and stops (`run/3`)
  def cancel(%RestoreRun{status: "validating"} = row) do
    row
    |> Ecto.Changeset.change(status: "cancelled", finished_at: DateTime.utc_now())
    |> Ket.Repo.update()
  end

  def cancel(%RestoreRun{status: s}) when s in ["running", "verifying"],
    do:
      {:error,
       Ket.Error.new(
         :conflict,
         "a running restore cannot be cancelled halfway: let it finish, then restore its pre_restore backup"
       )}

  def cancel(%RestoreRun{}),
    do: {:error, Ket.Error.new(:conflict, "the restore has already finished")}

  @doc "A restore of `org_id`."
  @spec get(String.t() | nil, String.t()) :: {:ok, RestoreRun.t()} | {:error, Ket.Error.t()}
  def get(org_id, id) do
    case Ket.Repo.get(RestoreRun, id) do
      %RestoreRun{org_id: ^org_id} = row -> {:ok, row}
      _ -> {:error, Ket.Error.new(:not_found, "restore #{id} not found")}
    end
  rescue
    Ecto.Query.CastError -> {:error, Ket.Error.new(:not_found, "restore #{id} not found")}
  end

  @doc "The restores of `org_id`, newest first, keyset-paged."
  @spec list(String.t(), pos_integer | nil, String.t() | nil) ::
          {:ok, map} | {:error, Ket.Error.t()}
  def list(org_id, limit, cursor) do
    from(r in RestoreRun, where: r.org_id == ^org_id)
    |> Page.query([desc: :started_at, desc: :id], limit, cursor)
  end

  # --- the engine -----------------------------------------------------------------------------------------------------

  @doc """
  Restores backup file `file` (13 §8). `params` (string or atom keys): `mode` (`dry_run`, `empty`, `replace`),
  `scope` (`%{kind, org_id, project_id, env_id}`, prefixed ids; default the backup's own), `passphrase`,
  `accept_unauthenticated`, `skip_preverify`, `skip_pre_restore`, `keep_maintenance`, `resume`, `created_by`,
  `org_id` (the restore's org), `backup_id`. Options: `:id` (the `rst_` id; `resume` continues it), `:app` (the
  target app DB, a `Ket.Migrate.AppDB.Conn`; default the node's repo), `:analytics` (the target side; default the
  node's pools when analytics run, nil for none), `:staging_dir`, `:maintenance` (false: never set),
  `:keyring_out` (a path the backup's keyring is written to, mode 0600), `:record` (false: no `restore_runs`
  row), and for tests `:stop_after` (a simulated kill after that many committed batches), `:versions`, `:contract`.
  """
  @spec execute(Path.t(), map, keyword) :: {:ok, map} | {:error, Ket.Error.t()}
  def execute(file, params, opts \\ []) do
    p = normalize(params)
    id = opts[:id] || Ket.ID.generate("rst")
    run = %{id: id, p: p, opts: opts, file: file, started_at: DateTime.utc_now()}

    record(run, %{status: "validating"})
    telemetry(1, run)

    result =
      try do
        with :ok <- check_params(p), do: steps(run)
      rescue
        e ->
          Logger.error("restore #{id} failed: " <> Exception.message(e))
          {:error, Ket.Error.new(:unavailable, "restore failed: " <> Exception.message(e))}
      catch
        {:restore_stopped, n} -> {:stopped, n}
      after
        telemetry(0, run)
      end

    finish(run, result)
  end

  defp telemetry(n, run),
    do:
      :telemetry.execute([:ket, :restore, :state], %{running: n}, %{id: run.id, mode: run.p.mode})

  @bools ~w(accept_unauthenticated skip_preverify skip_pre_restore keep_maintenance resume)a

  defp normalize(params) do
    get = fn k -> Map.get(params, k, Map.get(params, to_string(k))) end

    %{
      mode: get.(:mode) || "dry_run",
      scope: scope(get.(:scope)),
      passphrase: get.(:passphrase),
      created_by: get.(:created_by) || "system",
      org_id: get.(:org_id),
      backup_id: get.(:backup_id),
      # queued runs (an org's Op): whether the caller may restore the instance or another org's scope
      instance_admin: get.(:instance_admin) != false
    }
    |> Map.merge(Map.new(@bools, &{&1, get.(&1) == true}))
  end

  defp scope(nil), do: nil

  defp scope(s) do
    get = fn k -> Map.get(s, k, Map.get(s, to_string(k))) end
    kind = get.(:kind)

    %{
      kind: Enum.find(@kinds, &(to_string(&1) == to_string(kind))) || kind,
      org_id: get.(:org_id),
      project_id: get.(:project_id),
      env_id: get.(:env_id)
    }
  end

  defp check_params(p) do
    cond do
      p.mode not in @modes ->
        invalid("mode: dry_run, empty or replace")

      p.scope != nil and p.scope.kind not in @kinds ->
        invalid("scope.kind: instance, org, project or env")

      p.mode == "replace" and p.skip_preverify and p.skip_pre_restore ->
        invalid("replace without the verify pass needs the pre_restore backup (13 §8.2)")

      true ->
        :ok
    end
  end

  defp invalid(message, details \\ %{}),
    do: {:error, Ket.Error.new(:invalid_input, message, details)}

  defp steps(run) do
    with {:ok, v} <- validate(run),
         {:ok, t} <- target(run, v),
         {:ok, schema} <-
           Schema.plan(
             v.header,
             run.p.mode,
             v.scope.kind != :instance,
             t.version,
             Keyword.take(run.opts, [:versions, :contract, :analytics_version])
           ),
         {:ok, filter} <- prepass(run, v) do
      v = %{v | filter: filter}

      if run.p.mode == "dry_run",
        do: dry_run(run, v, t, schema),
        else: write(run, v, t, schema)
    end
  end

  # --- 1. validation ----------------------------------------------------------------------------------------------

  defp fmt_opts(run),
    do: [passphrase: run.p.passphrase, allow_dev_format: run.opts[:allow_dev_format]]

  defp validate(run) do
    with {:ok, info} <- Format.read_header(run.file, fmt_opts(run)),
         {:ok, rep} <- Format.check_header(run.file, fmt_opts(run)),
         :ok <- auth_ok(rep, run.p),
         {:ok, bscope} <- backup_scope(info.header),
         {:ok, scope} <- restore_scope(run.p.scope, bscope),
         :ok <- allowed(run.p, scope) do
      {:ok,
       %{
         header: info.header,
         auth: rep.auth,
         backup_scope: bscope,
         scope: scope,
         partial: @rank[scope.kind] > @rank[bscope.kind],
         filter: nil
       }}
    end
  end

  # the effective scope (the header's when the caller named none) of a non-admin's restore stays in its org
  defp allowed(%{org_id: org, instance_admin: false}, scope) when is_binary(org) do
    cond do
      scope.kind == :instance ->
        {:error, Ket.Error.new(:forbidden, "restoring the instance scope needs instance admin")}

      not is_binary(scope.org_id) or Filter.raw(scope.org_id) != Filter.raw(org) ->
        {:error,
         Ket.Error.new(
           :forbidden,
           "the backup's scope belongs to another org: needs instance admin"
         )}

      true ->
        :ok
    end
  end

  defp allowed(_p, _scope), do: :ok

  defp auth_ok(%{auth: :verified}, _p), do: :ok

  defp auth_ok(%{auth: :unverified, reason: reason}, _p),
    do:
      {:error,
       Ket.Error.new(:backup_key_failed, "no key opens this backup (#{reason})", %{
         reason: "no_key"
       })}

  defp auth_ok(%{auth: :unauthenticated}, %{accept_unauthenticated: true}), do: :ok

  defp auth_ok(%{auth: :unauthenticated}, _p),
    do:
      invalid(
        "the backup's header is not authenticated (auth none): confirm with accept_unauthenticated " <>
          "(--accept-unauthenticated)"
      )

  defp backup_scope(%{"scope" => %{"kind" => kind} = s}) do
    case Enum.find(@kinds, &(to_string(&1) == kind)) do
      nil ->
        invalid("the backup's scope #{inspect(kind)} is unknown")

      k ->
        {:ok, %{kind: k, org_id: s["orgId"], project_id: s["projectId"], env_id: s["envId"]}}
    end
  end

  defp backup_scope(_), do: invalid("the backup's header has no scope")

  defp restore_scope(nil, b), do: {:ok, b}

  defp restore_scope(s, b) do
    cond do
      @rank[s.kind] < @rank[b.kind] ->
        invalid("a #{b.kind} backup cannot restore the wider scope #{s.kind}")

      other_ids?(s, b) ->
        invalid(
          "the backup holds #{own_id(b)}, not #{own_id(s)}: restoring under other ids is not supported"
        )

      s.kind == :instance ->
        {:ok, %{s | org_id: nil}}

      true ->
        {:ok, inherit(s, b)}
    end
  end

  defp other_ids?(s, b),
    do: @rank[s.kind] == @rank[b.kind] and s.kind != :instance and own_id(s) != own_id(b)

  # the coarser ids of a scope inside the backup's come from the backup's own scope
  defp inherit(s, b) do
    project = if s.kind in [:project, :env], do: s.project_id || b.project_id
    %{s | org_id: s.org_id || b.org_id, project_id: project}
  end

  defp own_id(%{kind: :org} = s), do: s.org_id
  defp own_id(%{kind: :project} = s), do: s.project_id
  defp own_id(%{kind: :env} = s), do: s.env_id
  defp own_id(_), do: nil

  # the target: its app DB (schema version, tables), analytics side and whether the scope exists
  defp target(run, v) do
    app = run.opts[:app] || live_conn()
    version = Loader.on(app, fn -> app_version(app) end)
    tables = if version, do: Loader.on(app, fn -> Conn.tables(app) end), else: %{}
    scope = if version, do: complete(app, v.scope), else: v.scope
    exists = version != nil and exists?(app, scope)

    t = %{
      app: app,
      version: version,
      tables: tables,
      scope: scope,
      exists: exists,
      analytics: Keyword.get_lazy(run.opts, :analytics, &live_side/0)
    }

    # a resumed run already passed these checks and may have loaded part of the scope
    if version != nil and checkpoints(app, run.id) != %{},
      do: {:ok, t},
      else: target_ok(run.p.mode, scope.kind, t)
  end

  defp target_ok("empty", :instance, %{version: v} = t) when v != nil do
    if orgs(t.app) > 0,
      do: invalid("empty mode needs a target without orgs: use replace, or a fresh install"),
      else: {:ok, t}
  end

  defp target_ok("empty", kind, %{exists: true} = t),
    do: invalid("the #{kind} #{own_id(t.scope)} exists in the target: use replace")

  defp target_ok("replace", :instance, %{version: nil}),
    do: invalid("the target has no Ket schema: use empty")

  defp target_ok("replace", kind, %{exists: false} = t) when kind != :instance,
    do:
      {:error,
       Ket.Error.new(
         :not_found,
         "the #{kind} #{own_id(t.scope)} does not exist in the target: use empty"
       )}

  defp target_ok(_mode, _kind, t), do: {:ok, t}

  @doc false
  # the node's own app DB as a migrate side
  def live_conn do
    repo = Ket.Repo.impl()
    dialect = Ket.Repo.dialect()

    %Conn{
      kind: if(dialect == :postgres, do: "postgres", else: "sqlite"),
      repo: repo,
      pid: repo,
      dialect: dialect
    }
  end

  defp live_side do
    if Ket.Analytics.running?(),
      do: Migrate.target(Ket.Analytics.name(), :write, Application.get_env(:ket, :boot, []))
  rescue
    _ -> nil
  end

  defp app_version(app) do
    case Conn.query(app, "SELECT max(version) FROM schema_migrations") do
      {:ok, %{rows: [[v]]}} when is_integer(v) -> v
      _ -> nil
    end
  end

  defp orgs(app), do: Loader.on(app, fn -> Copy.count(app, "orgs", nil) end)

  defp exists?(_app, %{kind: :instance}), do: true

  defp exists?(app, scope) do
    match?({:ok, _, _}, AppDB.scope_sets(%{conn: app}, raw_scope(scope)))
  end

  @doc false
  # the parents of a scope named only by its own id (`ket backup create --scope env:<id>`), from `app`
  def complete_scope(app, scope), do: complete(app, scope)

  # the parents of a scope the request named only by its own id, from the target
  defp complete(app, %{kind: :env, project_id: nil, env_id: e} = s) when is_binary(e) do
    case parent(app, "environments", "project_id", e) do
      nil -> s
      raw -> complete(app, %{s | project_id: Ket.ID.encode("prj", raw)})
    end
  end

  defp complete(app, %{kind: k, org_id: nil, project_id: p} = s)
       when k in [:project, :env] and is_binary(p) do
    case parent(app, "projects", "org_id", p) do
      nil -> s
      raw -> %{s | org_id: Ket.ID.encode("org", raw)}
    end
  end

  defp complete(_app, s), do: s

  defp parent(app, table, col, id) do
    with {:ok, {_, raw}} <- Ket.ID.decode(id),
         %{rows: [[v]]} <-
           AppDB.query!(app, "SELECT #{col} FROM #{table} WHERE id = #{AppDB.lit(app, raw)}") do
      Filter.raw(v)
    else
      _ -> nil
    end
  end

  defp raw_scope(scope) do
    Map.new(scope, fn
      {:kind, k} -> {:kind, k}
      {k, nil} -> {k, nil}
      {k, id} -> {k, Filter.raw(id)}
    end)
  end

  # the verify pass: every hash once (Format.reduce checks them), the scope of a partial restore learned, and the
  # restore scope's own row found in the backup
  defp prepass(run, v) do
    if v.partial or not run.p.skip_preverify or run.p.mode == "dry_run",
      do: verify_pass(run, v),
      else: {:ok, nil}
  end

  defp verify_pass(run, v) do
    f0 = if v.partial, do: Filter.new(v.scope)
    self = @self[v.scope.kind]
    want = own_id(v.scope) && Filter.raw(own_id(v.scope))

    fun = fn ev, {f, found} ->
      {f && Filter.learn(ev, f), found or holds?(ev, self, want)}
    end

    case Format.reduce(run.file, {f0, not v.partial}, fun, fmt_opts(run)) do
      {:ok, {_f, false}, _} ->
        {:error, Ket.Error.new(:not_found, "the backup does not hold #{own_id(v.scope)}")}

      {:ok, {f, true}, _} ->
        {:ok, f}

      {:error, _} = e ->
        e
    end
  end

  defp holds?({:rows, %{"source" => "app_db", "table" => t, "columns" => cols}, rows}, t, want) do
    i = Enum.find_index(cols, &(&1["name"] == "id"))
    i != nil and Enum.any?(rows, &(Filter.raw(Enum.at(&1, i)) == want))
  end

  defp holds?(_ev, _self, _want), do: false

  # --- 2. dry run ---------------------------------------------------------------------------------------------------

  defp dry_run(run, v, t, schema) do
    {_order, deferred} = Copy.order(t.tables)
    ctx = ctx(run, v, t, deferred, false, %{})

    with {:ok, acc, _rep} <-
           Format.reduce(run.file, Loader.init(ctx), &Loader.event/2, fmt_opts(run)) do
      targets = if t.version, do: target_counts(t, Map.keys(acc.kept)), else: %{}
      {:ok, report(run, v, t, schema, acc, %{target_before: targets})}
    end
  end

  # --- 3. writes ------------------------------------------------------------------------------------------------------

  defp write(run, v, t, schema) do
    record(run, %{status: "running"})
    maintenance = maintenance_on(run, t)

    result =
      try do
        write_steps(run, v, t, schema, maintenance)
      rescue
        e ->
          Logger.error("restore #{run.id} failed: " <> Exception.message(e))
          {:error, Ket.Error.new(:unavailable, "restore failed: " <> Exception.message(e))}
      end

    with {:error, %Ket.Error{details: d} = e} when not is_map_key(d, :report) <- result,
         do: audit_failed(run, e)

    after_write(result, maintenance, run.p.keep_maintenance)
  end

  # a failed write leaves the scope half deleted or loaded: it stays closed until a resume or a restore of the
  # pre_restore backup (13 §8.3); maintenance.set ends it by hand
  defp after_write({:ok, _} = ok, [_ | _] = maintenance, false) do
    maintenance_off(maintenance)
    ok
  end

  defp after_write({:error, %Ket.Error{} = e}, [_ | _], _keep),
    do:
      {:error,
       %{
         e
         | message:
             e.message <>
               " (maintenance stays on: resume the restore, restore its pre_restore backup or end it with maintenance.set)"
       }}

  defp after_write(result, _maintenance, _keep), do: result

  defp write_steps(run, v, t, schema, _maintenance) do
    app = t.app

    # the checkpoints of a resumed run: a done prepare is not repeated (its pre_restore backup neither)
    done = if t.version, do: checkpoints(app, run.id), else: %{}
    prepared? = Map.get(done, @prepared, %{done: false}).done
    before = if t.version, do: target_counts(t, nil), else: %{}

    with {:ok, pre_id} <- pre_restore(run, t, prepared?),
         :ok <- schema_before(app, schema),
         t = refresh(t),
         :ok <- Loader.on(app, fn -> Copy.ensure_runs(app) end),
         done = checkpoints(app, run.id),
         _ = unless(prepared?, do: prepare(run, v, t)),
         {:ok, acc} <- load(run, v, t, done) do
      :ok = schema_after(app, schema)
      record(run, %{status: "verifying"})
      t = refresh(t)
      mismatches = verify(t, acc)
      invalidate(t)

      extra = %{target_before: before, pre_restore_backup_id: pre_id, mismatches: mismatches}
      report = report(run, v, t, schema, acc, extra)
      audit(run, report)

      with {:ok, _} = ok <- verified(report, mismatches) do
        keyring(run, acc)
        ok
      end
    end
  end

  defp load(run, v, t, done) do
    {_order, deferred} = Copy.order(t.tables)
    ctx = ctx(run, v, t, deferred, true, done)

    with {:ok, acc, _rep} <-
           Format.reduce(run.file, Loader.init(ctx), &Loader.event/2, fmt_opts(run)) do
      Loader.fixup(acc)
      Loader.objects_done(acc)
      {:ok, acc}
    end
  end

  defp verified(report, []), do: {:ok, report}

  defp verified(report, mismatches),
    do:
      {:error,
       Ket.Error.new(
         :restore_mismatch,
         "the restored target differs from the backup in #{length(mismatches)} table(s)",
         %{mismatches: mismatches, report: report}
       )}

  defp refresh(t) do
    version = Loader.on(t.app, fn -> app_version(t.app) end)
    %{t | version: version, tables: Loader.on(t.app, fn -> Conn.tables(t.app) end)}
  end

  defp checkpoints(app, id) do
    state = if runs_table?(app), do: Loader.on(app, fn -> Copy.run_state(app, id) end)

    case state do
      {^id, map} ->
        Map.new(map, fn {k, c} ->
          {k,
           %{
             batches: if(is_integer(c.last_key), do: c.last_key, else: 0),
             rows: c.rows_done,
             done: c.done
           }}
        end)

      _ ->
        %{}
    end
  end

  # asked first: a failed query would abort an enclosing Postgres transaction
  defp runs_table?(%{dialect: :postgres} = app),
    do: AppDB.query!(app, "SELECT to_regclass('ket_migrate_runs') IS NOT NULL").rows == [[true]]

  defp runs_table?(app),
    do:
      AppDB.query!(
        app,
        "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'ket_migrate_runs'"
      ).rows == [[1]]

  defp ctx(run, v, t, deferred, write?, done) do
    %{
      run: run.id,
      app: t.app,
      tables: t.tables,
      deferred: deferred,
      analytics: t.analytics,
      filter: v.filter,
      write: write?,
      conflict:
        Map.merge(Map.new(@ignore, &{&1, :ignore}), Map.new(Map.values(@self), &{&1, :update})),
      skip: if(run.p.mode == "replace", do: ["backup_plans"], else: []),
      done: done,
      staging: Ket.Backups.staging_dir(run.opts),
      stop_after: run.opts[:stop_after]
    }
  end

  # schema steps before the load (13 §8.4): the target put at the backup's version
  defp schema_before(app, %{steps: steps}) do
    Enum.each(steps, fn
      %{"step" => "migrate_to", "version" => v} ->
        Loader.on(app, fn -> Conn.migrate(app, :up, to: v) end)

      %{"step" => "rollback_to", "versions" => [first | _]} ->
        Loader.on(app, fn -> Conn.migrate(app, :down, to: first) end)

      _ ->
        :ok
    end)
  end

  defp schema_after(app, %{steps: steps}) do
    if Enum.any?(steps, &(&1["step"] == "migrate_up")),
      do: Loader.on(app, fn -> Conn.migrate(app) end)

    :ok
  end

  # --- maintenance ----------------------------------------------------------------------------------------------------

  defp maintenance_on(run, t) do
    live? = t.app.pid == Ket.Repo.impl()

    if run.opts[:maintenance] == false or not live? do
      []
    else
      for s <- maintenance_scopes(t), maintenance_set?(s, run.id), do: s
    end
  end

  defp maintenance_scopes(%{scope: %{kind: :instance}}), do: [:instance]
  defp maintenance_scopes(t), do: for(e <- env_ids(t), do: {:env, Ket.ID.encode("env", e)})

  defp maintenance_set?(scope, id),
    do: match?({:ok, _}, Ket.Maintenance.set(scope, true, "restore:" <> id, "restore #{id}"))

  defp maintenance_off(scopes) do
    for s <- scopes, do: Ket.Maintenance.set(s, false, "restore")
    :ok
  end

  # the raw env ids of the scope in the target
  defp env_ids(%{version: nil}), do: []

  defp env_ids(t) do
    case AppDB.scope_sets(%{conn: t.app}, raw_scope(t.scope)) do
      {:ok, _, ids} when is_list(ids) -> ids
      _ -> []
    end
  end

  # --- pre_restore ------------------------------------------------------------------------------------------------

  defp pre_restore(%{p: %{mode: "replace"}} = run, t, false) do
    if run.p.skip_pre_restore do
      {:ok, nil}
    else
      do_pre_restore(run, t)
    end
  end

  defp pre_restore(_run, _t, _prepared?), do: {:ok, nil}

  defp do_pre_restore(run, t) do
    {:ok, spec} = Ket.Backups.normalize(%{"destination" => %{"kind" => "staging"}})
    s = t.scope

    opts =
      [source: "pre_restore", wait: true, inline: true] ++
        Keyword.take(run.opts, [:staging_dir]) ++
        if(t.analytics, do: [analytics: t.analytics], else: [])

    scope = %{s | org_id: s.org_id || run.p.org_id}

    case Ket.Backups.create(scope, spec, "restore:" <> run.id, opts) do
      {:ok, %Backup{status: status} = row} when status not in ["failed", "cancelled"] ->
        {:ok, row.id}

      {:ok, row} ->
        {:error, Ket.Error.new(:unavailable, "the pre_restore backup failed: #{row.error}")}

      {:error, e} ->
        {:error, Ket.Error.new(:unavailable, "the pre_restore backup failed: " <> e.message)}
    end
  end

  # --- delete / clear -------------------------------------------------------------------------------------------------

  # `replace`: the scope's rows, analytics and objects; `empty` of an instance: the seeded instance rows. Then the
  # `#prepared` checkpoint, so a resume never deletes what it already loaded.
  defp prepare(%{p: %{mode: "replace"}} = run, v, t) do
    delete_app(t)
    delete_analytics(v, t)
    delete_objects(t)
    Loader.on(t.app, fn -> Copy.checkpoint(t.app, run.id, @prepared, nil, 0, true) end)
  end

  defp prepare(%{p: %{mode: "empty"}} = run, _v, %{scope: %{kind: :instance}} = t) do
    delete_app(t)
    Loader.on(t.app, fn -> Copy.checkpoint(t.app, run.id, @prepared, nil, 0, true) end)
  end

  defp prepare(run, _v, t),
    do: Loader.on(t.app, fn -> Copy.checkpoint(t.app, run.id, @prepared, nil, 0, true) end)

  defp delete_app(t) do
    app = t.app
    {order, deferred} = Copy.order(t.tables)
    columns = Map.new(t.tables, fn {n, x} -> {n, Enum.map(x.columns, &elem(&1, 0))} end)

    sets =
      case AppDB.scope_sets(%{conn: app}, raw_scope(t.scope)) do
        {:ok, sets, _} -> sets
        {:error, _} -> %{org: [], project: [], env: []}
      end

    doomed =
      for name <- Enum.reverse(order),
          Tables.included?(name, t.scope.kind),
          name not in @kept,
          do: name

    where = fn name ->
      case Tables.scope_sql(name, sets, columns) do
        nil -> instance_where(name)
        sql -> " WHERE " <> sql
      end
    end

    Loader.on(app, fn ->
      {:ok, _} = Conn.transaction(app, fn -> delete_rows(app, doomed, deferred, where) end)
    end)

    :ok
  end

  defp delete_rows(app, doomed, deferred, where) do
    # a cycle's deferred columns would block the delete on Postgres
    for name <- doomed, c <- Map.get(deferred, name, []) do
      Conn.query!(
        app,
        "UPDATE #{Conn.quote_id(name)} SET #{Conn.quote_id(c)} = NULL#{where.(name)}"
      )
    end

    for name <- doomed, do: Conn.query!(app, "DELETE FROM #{Conn.quote_id(name)}#{where.(name)}")
  end

  # the maintenance state itself survives an instance restore
  defp instance_where("instance_settings"), do: " WHERE key <> '_maintenance'"
  defp instance_where(_), do: ""

  defp delete_analytics(_v, %{analytics: nil}), do: :ok

  defp delete_analytics(v, %{analytics: side} = t) do
    tables = Migrate.base_tables() ++ Migrate.rollup_tables()

    case t.scope.kind do
      :instance ->
        side = %{side | role: :target}
        Migrate.ensure_runs(side)
        Migrate.restart(side, tables)

      _ ->
        ids = Enum.uniq(env_ids(t) ++ if(v.filter, do: Filter.env_ids(v.filter), else: []))
        if ids != [], do: Migrate.delete_envs(side, tables, ids)
    end

    :ok
  end

  defp delete_objects(t) do
    keys =
      Enum.flat_map(prefixes(t), fn
        :all ->
          ok_list(Ket.Storage.list_all())

        prefix ->
          ok_list(Ket.Storage.list(prefix, limit: :infinity))
      end)

    Enum.each(keys, &Ket.Storage.delete/1)
  end

  defp ok_list({:ok, keys}), do: keys
  defp ok_list(_), do: []

  defp prefixes(%{scope: %{kind: :instance}}), do: [:all]

  defp prefixes(%{scope: %{kind: :env} = s}) when is_binary(s.org_id) and is_binary(s.project_id),
    do: ["#{s.org_id}/#{s.project_id}/#{s.env_id}"]

  defp prefixes(%{scope: %{kind: :project} = s}) when is_binary(s.org_id),
    do: ["#{s.org_id}/#{s.project_id}", "git-objects/#{s.project_id}"]

  defp prefixes(%{scope: %{kind: :org} = s} = t) do
    {:ok, {_, raw}} = Ket.ID.decode(s.org_id)

    projects =
      for [p] <-
            AppDB.query!(t.app, "SELECT id FROM projects WHERE org_id = #{AppDB.lit(t.app, raw)}").rows,
          do: "git-objects/" <> Ket.ID.encode("prj", Filter.raw(p))

    [s.org_id | projects]
  end

  defp prefixes(_t), do: []

  # --- verify -----------------------------------------------------------------------------------------------------

  # row counts of every restored table under the scope (`>=` where the target keeps rows), then the sampled rows
  # by key (`Copy.rows_present?/3`); `[%{table, reason}]`
  defp verify(t, acc) do
    counts = target_counts(t, Map.keys(acc.kept))
    loose = @ignore ++ Map.values(@self)

    count_diffs =
      for {"app_db/" <> table = path, kept} <- acc.kept,
          n = counts[path],
          n != nil,
          table not in acc.ctx.skip,
          bad?(table in loose, n, kept),
          do: %{"table" => table, "reason" => "#{kept} restored rows, #{n} in the target"}

    sample_diffs =
      for {table, rows} <- acc.samples,
          not Loader.on(t.app, fn -> Copy.rows_present?(t.app, acc.specs[table], rows) end),
          do: %{"table" => table, "reason" => "sampled rows differ"}

    analytics_diffs =
      for {"analytics/" <> table = path, kept} <- acc.kept,
          t.analytics != nil,
          table in Migrate.base_tables(),
          {:ok, n} <- [Migrate.count(t.analytics, table)],
          n < kept,
          do: %{"table" => path, "reason" => "#{kept} restored rows, #{n} in the target"}

    count_diffs ++ sample_diffs ++ analytics_diffs
  end

  defp bad?(true, n, kept), do: n < kept
  defp bad?(false, n, kept), do: n != kept

  # rows per app-DB table under the scope (`app_db/<t>` paths, nil when the target lacks the table)
  defp target_counts(%{version: nil}, _paths), do: %{}

  defp target_counts(t, paths) do
    columns = Map.new(t.tables, fn {n, x} -> {n, Enum.map(x.columns, &elem(&1, 0))} end)

    sets =
      case AppDB.scope_sets(%{conn: t.app}, raw_scope(t.scope)) do
        {:ok, sets, _} -> sets
        {:error, _} -> %{org: [], project: [], env: []}
      end

    names =
      if paths,
        do: for("app_db/" <> n <- paths, do: n),
        else: Map.keys(t.tables)

    Loader.on(t.app, fn ->
      Map.new(names, fn name ->
        {"app_db/" <> name, count(t, name, sets, columns)}
      end)
    end)
  end

  defp count(t, name, sets, columns) do
    cond do
      not Map.has_key?(t.tables, name) ->
        nil

      not Tables.included?(name, t.scope.kind) ->
        nil

      true ->
        filter =
          [Tables.scope_sql(name, sets, columns), Tables.filter(name)]
          |> Enum.reject(&is_nil/1)
          |> Enum.map_join(" AND ", &"(#{&1})")

        Copy.count(t.app, name, if(filter == "", do: nil, else: filter))
    end
  end

  # --- after the load ---------------------------------------------------------------------------------------------

  # the backup's keyring, only where the operator asked (`--keyring-out`); never in the report
  # sobelow_skip ["Traversal.FileModule"]
  defp keyring(%{opts: opts}, %{keyring: json}) when is_binary(json) do
    if path = opts[:keyring_out] do
      # created empty and exclusive, made 0600, only then written: never readable by others with the keys in it
      _ = File.rm(path)

      File.open!(path, [:write, :exclusive, :binary], fn f ->
        File.chmod!(path, 0o600)
        IO.binwrite(f, json)
      end)
    end

    :ok
  end

  defp keyring(_run, _acc), do: :ok

  # config snapshots, key ETS, flag snapshots and cached insight results (13 §8.5), each best effort
  defp invalidate(t) do
    safely(fn -> Ket.Keys.Cache.reload_now(:check) end)
    safely(fn -> Snapshot.recheck() end)

    for e <- env_ids(t) do
      id = Ket.ID.encode("env", e)
      safely(fn -> EnvConfig.invalidate(id) end)
      safely(fn -> Ket.Insights.Cache.clear(id) end)
    end

    :ok
  end

  defp safely(fun) do
    fun.()
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  # restore.started / restore.finished after the load, so the record of the restore survives it (13 §8.7)
  defp audit(run, report) do
    for org <- audit_orgs(run, report),
        {op, at} <- [{"restore.started", run.started_at}, {"restore.finished", nil}] do
      safely(fn ->
        Ket.Audit.record(%{
          org_id: org,
          project_id: report["scope"]["project_id"],
          env_id: report["scope"]["env_id"],
          actor_kind: "system",
          actor_id: run.p.created_by,
          op: op,
          resource_type: "restore",
          resource_id: run.id,
          changes:
            %{
              "backup_id" => run.p.backup_id,
              "backup" => report["backup"],
              "mode" => run.p.mode,
              "scope" => report["scope"],
              "counts" => report["counts"]
            }
            |> then(&if at, do: Map.put(&1, "at", DateTime.to_iso8601(at)), else: &1)
        })
      end)
    end

    :ok
  end

  # a write that failed before its report (a crash mid-load included) is still recorded (13 §8.7)
  defp audit_failed(run, e) do
    scope = run.p.scope || %{}

    for org <- audit_orgs(run, %{}) do
      safely(fn ->
        Ket.Audit.record(%{
          org_id: org,
          project_id: scope[:project_id],
          env_id: scope[:env_id],
          actor_kind: "system",
          actor_id: run.p.created_by,
          op: "restore.failed",
          resource_type: "restore",
          resource_id: run.id,
          changes: %{
            "backup_id" => run.p.backup_id,
            "mode" => run.p.mode,
            "error" => e.message,
            "at" => DateTime.to_iso8601(run.started_at)
          }
        })
      end)
    end

    :ok
  end

  # the restore's org, else the scope's (the backup's own), else every org of an instance restore
  defp audit_orgs(%{p: %{org_id: org}}, _report) when is_binary(org), do: [org]
  defp audit_orgs(_run, %{"scope" => %{"org_id" => org}}) when is_binary(org), do: [org]
  defp audit_orgs(%{p: %{scope: %{org_id: org}}}, _report) when is_binary(org), do: [org]

  defp audit_orgs(_run, _report) do
    for [id] <- Ket.Repo.query!("SELECT id FROM orgs").rows,
        do: Ket.ID.encode("org", Filter.raw(id))
  rescue
    _ -> []
  end

  defp report(run, v, t, schema, acc, extra) do
    h = v.header
    before = extra[:target_before] || %{}

    tables =
      acc.backup
      |> Map.new(fn {path, n} ->
        {path,
         %{"backup" => n, "kept" => Map.get(acc.kept, path, n), "target_before" => before[path]}}
      end)

    %{
      "id" => run.id,
      "mode" => run.p.mode,
      "scope" => scope_json(t.scope),
      "backup_scope" => scope_json(v.backup_scope),
      "partial" => v.partial,
      "backup" => %{
        "id" => h["backupId"],
        "processed_hash" => h["processedHash"],
        "raw_hash" => h["rawHash"],
        "cut_at" => h["cutAt"],
        "auth" => to_string(v.auth)
      },
      "schema" => %{
        "steps" => schema.steps,
        "app_db" => Map.new(schema.app_db, fn {k, x} -> {to_string(k), x} end),
        "analytics" => Map.new(schema.analytics, fn {k, x} -> {to_string(k), x} end)
      },
      "tables" => tables,
      "counts" => %{
        "rows" => acc.kept |> Map.values() |> Enum.sum(),
        "tables" => map_size(acc.kept),
        "objects" => acc.objects
      },
      "objects" => %{
        "restored" => acc.objects,
        "bytes" => acc.object_bytes,
        "missing" => get_in(h, ["contents", "objects", "missing"]) || 0
      },
      "config" => config_diff(acc.config),
      "keyring" => acc.keyring != nil,
      "warnings" => Enum.uniq(acc.warnings ++ analytics_warnings(h, t)),
      "mismatches" => extra[:mismatches] || [],
      "pre_restore_backup_id" => extra[:pre_restore_backup_id]
    }
  end

  defp scope_json(s),
    do:
      %{
        "kind" => to_string(s.kind),
        "org_id" => s.org_id,
        "project_id" => s[:project_id],
        "env_id" => s[:env_id]
      }
      |> Map.reject(fn {_, x} -> x == nil end)

  defp analytics_warnings(h, t) do
    rows = get_in(h, ["contents", "analytics", "rows"]) || 0
    from = get_in(h, ["schema", "analyticsKind"])

    cond do
      rows > 0 and t.analytics == nil ->
        ["the backup holds analytics rows but this target has no analytics backend: not restored"]

      t.analytics != nil and from != nil and from != to_string(t.analytics.kind) and
          t.analytics.kind != :duckdb ->
        [
          "analytics restored from #{from} into #{t.analytics.kind}: rollups were rebuilt from the base rows"
        ]

      true ->
        []
    end
  end

  # the backup's instance config against this node's (both redacted): the keys that differ
  defp config_diff(nil), do: nil

  defp config_diff(json) do
    with {:ok, %{"config" => theirs}} <- Jason.decode(json),
         %{data: [ours_json]} <- Objects.config_entry(),
         {:ok, %{"config" => ours}} <- Jason.decode(ours_json) do
      keys = Enum.uniq(Map.keys(theirs) ++ Map.keys(ours))
      %{"differs" => Enum.sort(for k <- keys, theirs[k] != ours[k], do: k)}
    else
      _ -> %{"differs" => []}
    end
  end

  # --- the row ------------------------------------------------------------------------------------------------------

  defp finish(run, {:ok, report}) do
    record(run, %{
      status: "ok",
      report: report,
      stats: report["counts"],
      finished_at: DateTime.utc_now()
    })

    emit(run, "restore.finished", "ok", report, nil)
    {:ok, report}
  end

  # a simulated kill (tests): the row stays as a killed process leaves it
  defp finish(run, {:stopped, n}),
    do:
      {:error,
       Ket.Error.new(:unavailable, "restore #{run.id} stopped after #{n} batches", %{stopped: n})}

  defp finish(run, {:error, %Ket.Error{} = e}) do
    report = e.details[:report]

    record(run, %{
      status: "failed",
      error: e.message,
      report: report,
      finished_at: DateTime.utc_now()
    })

    emit(run, "restore.failed", "failed", report, e.message)
    {:error, e}
  end

  defp emit(%{p: %{mode: "dry_run"}}, _type, _status, _report, _error), do: :ok

  defp emit(run, type, status, report, error) do
    object = %{
      restore_id: run.id,
      backup_id: run.p.backup_id,
      mode: run.p.mode,
      scope: run.p.scope && to_string(run.p.scope.kind),
      project_id: run.p.scope && run.p.scope.project_id,
      env_id: run.p.scope && run.p.scope.env_id,
      status: status,
      pre_restore_backup_id: report && report["pre_restore_backup_id"],
      error: error
    }

    for org <- audit_orgs(run, report || %{}) do
      safely(fn ->
        Ket.Webhooks.enqueue_org(type, org, %Ket.Actor{kind: :system, id: "system"}, object)
      end)
    end

    :ok
  end

  # the restore_runs row (best effort: a CLI restore into a fresh app DB has no table until the schema is up)
  defp record(%{opts: opts} = run, changes) do
    if Keyword.get(opts, :record, true) do
      safely(fn ->
        base = %RestoreRun{
          id: run.id,
          backup_id: run.p.backup_id,
          org_id: run.p.org_id,
          source: opts[:source] || %{"kind" => "file"},
          target_scope: (run.p.scope && scope_json(run.p.scope)) || %{},
          mode: run.p.mode,
          status: "validating",
          stats: %{},
          started_at: run.started_at,
          created_by: run.p.created_by
        }

        Ket.Repo.insert(struct(base, changes),
          on_conflict: {:replace, Map.keys(changes)},
          conflict_target: :id
        )
      end)
    end

    :ok
  end
end
