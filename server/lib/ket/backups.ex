defmodule Ket.Backups do
  @moduledoc """
  Ket-made backups (plan 13, R-31).

    * **Format** (#250): `Ket.Backups.Format` writes and reads `.ketbak` files (13 §5): the frozen 52-byte prefix with
      the format version at offset 8, the canonical JSON header with `processedHash`, `rawHash`, `compression` and
      `encrypted`, the frame payload (`Ket.Backups.Frames`), zstd/gzip (`Ket.Backups.Codec`) and AES-256-GCM STREAM
      encryption with keyring/KMS and Argon2id passphrase recipients (`Ket.Backups.Crypto`).
    * **Sources and snapshot** (#251): `create/2` records a `bkp_` catalog row and queues the run on the Oban queue
      `backups` (one at a time); `Ket.Backups.Run` reads the app DB in one snapshot by the table registry
      (`Ket.Backups.Tables`), analytics under the write freeze, objects as stored, the config and optionally the
      keyring, into a staging or local file.
    * **Destinations and plans** (#252): `Ket.Backups.Destination` (staging, download, local, or an `s3`, `r2`,
      `hf_bucket` integration through `Ket.ObjectStore.S3`), `Ket.Backups.Plans` (cron, GFS retention
      `Ket.Backups.Retention`, verification), `Ket.Backups.Lifecycle` (upload, verify, retention, rescan, events,
      `backup.age`), `Ket.Backups.Transfer` (presigned download with `Range`, chunked resumable upload) and the
      minute tick `Ket.Backups.Jobs.Tick`.
    * **Restore** (#253): `Ket.Backups.Restore` (validation, dry run, `empty` and `replace` by scope with a
      `pre_restore` backup, schema rules, cross-kind writers, checkpoint resume, verification), queued as
      `Ket.Backups.Jobs.Restore`; maintenance mode is `Ket.Maintenance`.
    * **Check** (#124): `Ket.Backups.Check` compares what two instances hold (rows, event checksums, flag
      evaluations, script deployments): `ket backup check`, the restore drill's assertions.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Analytics,
      Ket.Audit,
      Ket.Config,
      Ket.Error,
      Ket.Flags,
      Ket.ID,
      Ket.Ingest,
      Ket.Insights,
      Ket.Integrations,
      Ket.Keys,
      Ket.Maintenance,
      Ket.Migrate.AppDB.Conn,
      Ket.Migrate.AppDB.Copy,
      Ket.Migrate.AppDB.Values,
      Ket.ObjectStore,
      Ket.Repo,
      Ket.Scripts,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Vault,
      Ket.Webhooks
    ],
    exports: [
      Backup,
      Check,
      Destination,
      Format,
      Lifecycle,
      Plan,
      Plans,
      Restore,
      RestoreRun,
      Retention,
      Tables,
      Transfer,
      URL,
      Jobs.Restore,
      Jobs.Tick,
      Jobs.Verify
    ]

  import Ecto.Query, only: [from: 2]

  alias Ket.Analytics.Freeze
  alias Ket.Backups.{Backup, Codec, Destination, Lifecycle, Plans, Run}
  alias Ket.Backups.Jobs.{Create, Reap, Tick, Verify}
  alias Ket.ObjectStore.S3
  alias Ket.Repo.Page

  @scopes ~w(instance org project env)
  @encryptions ~w(none keyring passphrase keyring+passphrase)
  @analytics ~w(logical native skip)
  # a run refreshes its GC hold every minute: none for this long (and no queued job) means it died
  @live_ms 300_000

  @doc """
  The Oban queues of backups (`backups`, one run at a time per node, 13 §4 step 1), the reaper of runs that died
  (`reap/0`, every 5 min) and the minute tick (schedules, deep verification, download expiry, the default plan).
  """
  @spec jobs() :: keyword
  def jobs, do: [queues: [backups: 1], crontab: [Reap.cron(), Tick.cron()]]

  @doc """
  The staging directory (`KET_BACKUP_STAGING_DIR`, default `<KET_DATA_DIR>/backups`): staging backups, `VACUUM
  INTO` copies. `opts[:staging_dir]` overrides it (tests).
  """
  @spec staging_dir(keyword) :: String.t()
  def staging_dir(opts \\ []) do
    opts[:staging_dir] || Application.get_env(:ket, __MODULE__, [])[:staging_dir] ||
      Application.get_env(:ket, :boot, [])[:backup_staging_dir] || "/var/lib/ket/backups"
  end

  @doc """
  Validates and fills a backup request (string keys): `include` (`analytics` logical|native|skip, `objects`,
  `request_traces`, `keyring`), `compression` (`{algo: zstd 1-19 | gzip 1-9 | none}`), `encryption`
  (none|keyring|passphrase|keyring+passphrase, with `passphrase` ≥ 12 characters when one is a recipient),
  `destination` (`Ket.Backups.Destination.normalize/1`: staging, download, local or an integration).
  """
  @spec normalize(map) :: {:ok, map} | {:error, Ket.Error.t()}
  def normalize(input) do
    include =
      Map.merge(
        %{
          "analytics" => "logical",
          "objects" => true,
          "request_traces" => false,
          "keyring" => false
        },
        input["include"] || %{}
      )

    comp = input["compression"] || %{}
    algo = comp["algo"] || "zstd"
    level = comp["level"] || %{"zstd" => 3, "gzip" => 6, "none" => 0}[algo]
    encryption = input["encryption"] || if(Ket.Vault.backend(), do: "keyring", else: "none")
    destination = input["destination"] || %{"kind" => "staging"}

    spec = %{
      "include" => include,
      "compression" => %{"algo" => algo, "level" => level},
      "encryption" => encryption,
      "destination" => destination,
      "passphrase" => input["passphrase"]
    }

    with :ok <-
           check(include["analytics"] in @analytics, "include.analytics: logical, native or skip"),
         :ok <-
           check(
             Codec.normalize(compression(algo, level)) != :error,
             "compression: zstd 1-19, gzip 1-9 or none"
           ),
         :ok <-
           check(
             encryption in @encryptions,
             "encryption: none, keyring, passphrase or keyring+passphrase"
           ),
         :ok <- passphrase(spec),
         :ok <- keyring(spec),
         {:ok, destination} <- Destination.normalize(destination),
         do: {:ok, %{spec | "destination" => destination}}
  end

  defp compression("none", _), do: :none

  defp compression(algo, level) when algo in ["zstd", "gzip"],
    do: {String.to_existing_atom(algo), level}

  defp compression(_, _), do: :bad

  defp passphrase(%{"encryption" => e, "passphrase" => pw})
       when e in ["passphrase", "keyring+passphrase"],
       do: check(is_binary(pw) and String.length(pw) >= 12, "passphrase: at least 12 characters")

  defp passphrase(_spec), do: :ok

  # the keyring inside the file needs a recipient the keyring itself does not open (13 §5.9)
  defp keyring(%{"include" => %{"keyring" => true}, "encryption" => e}),
    do:
      check(
        e in ["passphrase", "keyring+passphrase"],
        "include.keyring needs a passphrase recipient (encryption passphrase or keyring+passphrase)"
      )

  defp keyring(_spec), do: :ok

  defp check(true, _message), do: :ok
  defp check(_, message), do: {:error, Ket.Error.new(:invalid_input, message)}

  @doc """
  Records a backup of `scope` (`%{kind, org_id, project_id, env_id}`, prefixed ids) in the catalog as `running` and
  queues its run. `spec` from `normalize/1` (or `Ket.Backups.Plans.spec/1`). Refused with `conflict` while another
  backup runs (13 §4), unless `wait: true` (a scheduled run queues behind it). Opts: `source` (default manual),
  `plan_id`, `wait`, `inline` (run in this process instead of the job: `true` with delivery and events, as a
  restore's `pre_restore` backup; `:file` only the file, as `ket backup create` on a stopped instance), plus the
  `Ket.Backups.Run.run/3` options for an inline run.
  """
  @spec create(map, map, String.t(), keyword) :: {:ok, Backup.t()} | {:error, Ket.Error.t()}
  def create(scope, spec, created_by, opts \\ []) do
    id = Ket.ID.generate("bkp")

    reap()

    # a waiting (scheduled) run skips the check; the `backups_one_running` index still refuses a second running row
    with :ok <- if(opts[:wait], do: :ok, else: idle()),
         {:ok, args} <- job_args(id, spec),
         {:ok, row} <-
           insert_running(%Backup{
             id: id,
             org_id: scope.org_id,
             project_id: scope[:project_id],
             env_id: scope[:env_id],
             scope: to_string(scope.kind),
             plan_id: opts[:plan_id],
             source: opts[:source] || "manual",
             status: "running",
             destination: spec["destination"],
             started_at: DateTime.utc_now(),
             created_by: created_by
           }) do
      case opts[:inline] do
        nil ->
          {:ok, _} = Oban.insert(Create.new(args))
          {:ok, row}

        :file ->
          Run.run(id, spec, opts)

        true ->
          run(id, spec, opts)
      end
    end
  end

  # the partial unique index `backups_one_running` closes the race between two `idle/0` checks
  defp insert_running(row) do
    {:ok, Ket.Repo.insert!(row)}
  rescue
    Ecto.ConstraintError -> conflict()
  end

  defp conflict,
    do: {:error, Ket.Error.new(:conflict, "another backup is running; one runs at a time")}

  defp idle do
    if running?(), do: conflict(), else: :ok
  end

  # the passphrase reaches the job wrapped by the vault, never as plaintext in the jobs table
  defp job_args(id, spec) do
    {pw, spec} = Map.pop(spec, "passphrase")

    cond do
      pw == nil ->
        {:ok, %{"backup_id" => id, "spec" => spec}}

      Ket.Vault.backend() == nil ->
        {:error,
         Ket.Error.new(
           :invalid_input,
           "a passphrase backup through the API needs KET_ENCRYPTION_KEYS or KET_KMS_URI; use ket backup create"
         )}

      true ->
        {:ok, env, _kid} = Ket.Vault.encrypt(pw, "ket-backup-job:" <> id)
        {:ok, %{"backup_id" => id, "spec" => spec, "passphrase_enc" => Base.encode64(env)}}
    end
  end

  @doc """
  Runs a queued backup (the job's body; tests call it directly): the file (`Ket.Backups.Run.run/3`, its options),
  then delivery, verification, events and retention (`Ket.Backups.Lifecycle.after_run/4`; option `upload`).
  A native analytics section goes to the integration destination (not to an HF bucket, 13 §3.5).
  """
  @spec run(String.t(), map, keyword) :: {:ok, Backup.t()} | {:error, Ket.Error.t()}
  def run(id, spec, opts \\ []) do
    result =
      case native_target(id, spec, opts) do
        {:ok, opts} ->
          Run.run(id, spec, opts)

        {:error, e} ->
          fail(id, e.message)
          {:error, e}
      end

    Lifecycle.after_run(result, id, spec, opts)
  end

  defp native_target(
         id,
         %{
           "include" => %{"analytics" => "native"},
           "destination" => %{"kind" => "integration"} = d
         },
         opts
       ) do
    row = Ket.Repo.get!(Backup, id)

    with {:ok, s3} <- Destination.store(%{org_id: row.org_id, project_id: nil, env_id: nil}, d),
         {:ok, target} <- native_s3(s3),
         do: {:ok, Keyword.put_new(opts, :native_target, target)}
  end

  defp native_target(_id, _spec, opts), do: {:ok, opts}

  defp native_s3(%{profile: :hf}),
    do:
      {:error,
       Ket.Error.new(
         :invalid_input,
         "native analytics backups are not offered for Hugging Face buckets"
       )}

  defp native_s3(s3) do
    url = S3.base_url(s3) <> if(s3.prefix == "", do: "", else: "/" <> s3.prefix)
    {:ok, %{url: url, access_key_id: s3.key, secret_access_key: s3.secret, region: s3.region}}
  end

  @doc "Starts a run of `plan` now (Op `backup_plans.run_now`, the scheduler): a catalog row and its job."
  @spec run_plan(Ket.Backups.Plan.t(), String.t(), keyword) ::
          {:ok, Backup.t()} | {:error, Ket.Error.t()}
  def run_plan(plan, created_by, opts \\ []) do
    spec = Plans.spec(plan)

    spec =
      cond do
        is_binary(opts[:passphrase]) -> Map.put(spec, "passphrase", opts[:passphrase])
        plan.passphrase_enc != nil -> Map.put(spec, "plan_passphrase", true)
        true -> spec
      end

    with :ok <- passphrase_at_hand(spec) do
      create(Plans.scope(plan), spec, created_by,
        source: opts[:source] || "manual",
        plan_id: plan.id,
        wait: opts[:wait]
      )
    end
  end

  defp passphrase_at_hand(%{"encryption" => e} = spec)
       when e in ["passphrase", "keyring+passphrase"] do
    if spec["passphrase"] || spec["plan_passphrase"],
      do: :ok,
      else:
        {:error, Ket.Error.new(:invalid_input, "this plan stores no passphrase: pass passphrase")}
  end

  defp passphrase_at_hand(_spec), do: :ok

  @doc "Queues a verification of catalog row `row` (`header`, `full` or `deep`), run on the `backups` queue."
  @spec verify_later(Backup.t(), String.t()) :: :ok
  def verify_later(row, level) do
    {:ok, _} = Oban.insert(Verify.new(%{"backup_id" => row.id, "level" => level}))
    :ok
  end

  @doc "Deletes a catalog row's file at its destination and marks it `deleted` (Op `backups.delete`)."
  @spec delete(Backup.t()) :: {:ok, Backup.t()} | {:error, Ket.Error.t()}
  def delete(%Backup{status: s}) when s in ["running", "uploading", "verifying"],
    do: {:error, Ket.Error.new(:conflict, "the backup is still running")}

  def delete(%Backup{} = row) do
    with :ok <- Destination.delete(row, Destination.target(row)),
         do: {:ok, row |> Ecto.Changeset.change(status: "deleted") |> Ket.Repo.update!()}
  end

  @doc "Marks catalog row `id` failed with `message` (a run that could not start)."
  @spec fail(String.t(), String.t()) :: :ok
  def fail(id, message) do
    Ket.Repo.update_all(from(b in Backup, where: b.id == ^id),
      set: [status: "failed", error: message, finished_at: DateTime.utc_now()]
    )

    :ok
  end

  @doc "True while a backup runs (or waits for its job)."
  @spec running?() :: boolean
  def running?, do: Ket.Repo.exists?(from(b in Backup, where: b.status == "running"))

  @doc """
  Cleans up after runs that died (node killed or redeployed mid-run; the run's own cleanup never ran): a `running`
  row with no queued job, no GC hold refreshed in the last 5 min and started more than 5 min ago becomes `failed`;
  the analytics freeze such a run stored is lifted; the GC holds of backups no longer running are released (the
  deferred deletes run once no live hold remains). Returns the ids it failed.
  """
  @spec reap() :: [String.t()]
  def reap do
    now = System.os_time(:millisecond)

    running =
      Ket.Repo.all(from(b in Backup, where: b.status == "running", select: {b.id, b.started_at}))

    holds = Map.new(Ket.Repo.all(from(h in "storage_gc_holds", select: {h.holder, h.held_at_ms})))
    queued = queued_runs()

    {alive, dead} =
      Enum.split_with(running, fn {id, started} ->
        MapSet.member?(queued, id) or DateTime.to_unix(started, :millisecond) > now - @live_ms or
          Map.get(holds, id, 0) > now - @live_ms
      end)

    alive = MapSet.new(alive, &elem(&1, 0))
    dead = Enum.map(dead, &elem(&1, 0))

    for id <- dead,
        do: fail(id, "the backup run stopped before it finished (node restart or crash)")

    for {"bkp_" <> _ = holder, _} <- holds,
        not MapSet.member?(alive, holder),
        do: Ket.Storage.release_gc(holder)

    unfreeze_dead(alive)
    dead
  end

  defp unfreeze_dead(alive) do
    case Freeze.stored() do
      {:ok, %{by: "backup:" <> id}} ->
        unless MapSet.member?(alive, id), do: Freeze.unfreeze("backup reaper")

      _ ->
        :ok
    end
  end

  # the backup ids whose job waits in the queue
  defp queued_runs do
    from(j in Oban.Job,
      where: j.worker == ^inspect(Create) and j.state in ["available", "scheduled", "retryable"],
      select: j.args
    )
    |> Ket.Repo.all()
    |> MapSet.new(& &1["backup_id"])
  end

  @doc "The catalog row `id` of `org_id`'s backups (instance backups belong to the owner's org)."
  @spec get(String.t(), String.t()) :: {:ok, Backup.t()} | {:error, Ket.Error.t()}
  def get(org_id, id) do
    case Ket.Repo.get_by(Backup, id: id, org_id: org_id) do
      nil -> {:error, Ket.Error.new(:not_found, "backup not found")}
      row -> {:ok, row}
    end
  rescue
    Ecto.Query.CastError -> {:error, Ket.Error.new(:not_found, "backup not found")}
  end

  @doc "A page of `org_id`'s catalog, newest first; `filters`: `scope`, `status`, `env_id`."
  @spec list(String.t(), map, pos_integer | nil, String.t() | nil) ::
          {:ok, {[Backup.t()], String.t() | nil}} | {:error, Ket.Error.t()}
  def list(org_id, filters, limit, cursor) do
    q = from(b in Backup, where: b.org_id == ^org_id)
    q = if s = filters[:scope], do: from(b in q, where: b.scope == ^s), else: q
    q = if s = filters[:status], do: from(b in q, where: b.status == ^s), else: q
    q = if e = filters[:env_id], do: from(b in q, where: b.env_id == ^e), else: q
    q = if p = filters[:plan_id], do: from(b in q, where: b.plan_id == ^p), else: q
    Page.query(q, [desc: :started_at, desc: :id], limit, cursor)
  end

  @doc "The scopes a backup can have."
  @spec scopes() :: [String.t()]
  def scopes, do: @scopes
end
