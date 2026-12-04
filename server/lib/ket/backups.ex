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
      keyring, into a staging or local file. Destinations, plans and restore build on it (#252, #253).
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Config,
      Ket.Error,
      Ket.ID,
      Ket.Ingest,
      Ket.Migrate.AppDB.Conn,
      Ket.Migrate.AppDB.Copy,
      Ket.Repo,
      Ket.Storage,
      Ket.Types.JSON,
      Ket.Vault
    ],
    exports: [Backup, Format, Tables]

  import Ecto.Query, only: [from: 2]

  alias Ket.Analytics.Freeze
  alias Ket.Backups.{Backup, Codec, Run}
  alias Ket.Backups.Jobs.{Create, Reap}
  alias Ket.Repo.Page

  @scopes ~w(instance org project env)
  @encryptions ~w(none keyring passphrase keyring+passphrase)
  @analytics ~w(logical native skip)
  # a run refreshes its GC hold every minute: none for this long (and no queued job) means it died
  @live_ms 300_000

  @doc """
  The Oban queues of backups: `backups`, one run at a time per node (13 §4 step 1), and the reaper of runs that died
  (`reap/0`, every 5 min).
  """
  @spec jobs() :: keyword
  def jobs, do: [queues: [backups: 1], crontab: [Reap.cron()]]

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
  `destination` (`{kind: staging}` or `{kind: local, path: <absolute dir>}`).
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
         :ok <- destination(destination),
         do: {:ok, spec}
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

  defp destination(%{"kind" => "staging"}), do: :ok

  defp destination(%{"kind" => "local", "path" => path}) when is_binary(path),
    do:
      check(
        Path.type(path) == :absolute and ".." not in Path.split(path),
        "destination.path: an absolute directory"
      )

  defp destination(_),
    do:
      {:error,
       Ket.Error.new(:invalid_input, "destination: {kind: staging} or {kind: local, path}")}

  defp check(true, _message), do: :ok
  defp check(_, message), do: {:error, Ket.Error.new(:invalid_input, message)}

  @doc """
  Records a backup of `scope` (`%{kind, org_id, project_id, env_id}`, prefixed ids) in the catalog as `running` and
  queues its run. `spec` from `normalize/1`. Refused with `conflict` while another backup runs (13 §4).
  """
  @spec create(map, map, String.t()) :: {:ok, Backup.t()} | {:error, Ket.Error.t()}
  def create(scope, spec, created_by) do
    id = Ket.ID.generate("bkp")

    reap()

    with :ok <- idle(),
         {:ok, args} <- job_args(id, spec),
         {:ok, row} <-
           insert_running(%Backup{
             id: id,
             org_id: scope.org_id,
             project_id: scope[:project_id],
             env_id: scope[:env_id],
             scope: to_string(scope.kind),
             source: "manual",
             status: "running",
             destination: spec["destination"],
             started_at: DateTime.utc_now(),
             created_by: created_by
           }) do
      {:ok, _} = Oban.insert(Create.new(args))
      {:ok, row}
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

  @doc "Runs a queued backup (the job's body; tests call it directly). Options: `Ket.Backups.Run.run/3`."
  @spec run(String.t(), map, keyword) :: {:ok, Backup.t()} | {:error, Ket.Error.t()}
  defdelegate run(id, spec, opts \\ []), to: Run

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
    Page.query(q, [desc: :started_at, desc: :id], limit, cursor)
  end

  @doc "The scopes a backup can have."
  @spec scopes() :: [String.t()]
  def scopes, do: @scopes
end
