defmodule Ket.Backups.Lifecycle do
  @moduledoc """
  What happens to a backup after its file is written (13 §6, §7): the upload to an integration destination
  (status `uploading`, then `verifying`), the after-upload verification (`header`: `HeadObject` size, the header
  region read back byte for byte and its MAC; `full`: also `processedHash` over the re-read body), the download
  TTL, the weekly deep verification, GFS retention after a successful run (never after a failed one), the catalog
  rescan of a destination, the `backup.age` values, the webhook events and the Prometheus metrics.

  Events (org webhook events, and the internal bus the event alert rules listen on): `backup.succeeded`,
  `backup.failed`, `backup.verify_failed`; `data.object` names the backup, its plan (`name` is the plan's name, or
  the backup id without a plan, so alert incidents are per plan) and the outcome.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Backups.{Backup, Destination, Format, Plan, Plans, Retention}
  alias Ket.Backups.Jobs.Verify
  alias Ket.ObjectStore.S3
  alias Ket.Repo

  @ok ~w(ok ok_with_warnings)

  # --- after the run ----------------------------------------------------------------------------------------------

  @doc """
  Delivers a finished run (`Ket.Backups.Run.run/3`'s result) to its destination, verifies it, records the outcome,
  emits the events and, for a plan, applies retention. Opts: `staging_dir`, `upload` (`part_size`, tests).
  """
  @spec after_run({:ok, Backup.t()} | {:error, Ket.Error.t()}, String.t(), map(), keyword()) ::
          {:ok, Backup.t()} | {:error, Ket.Error.t()}
  def after_run(result, id, spec, opts \\ [])

  def after_run({:ok, %Backup{} = row}, _id, spec, opts) do
    case deliver(row, spec, opts) do
      {:ok, row} ->
        succeeded(row, spec, opts)

      {:error, %Ket.Error{} = e, row, event} ->
        row = update(row, status: "failed", error: e.message, finished_at: DateTime.utc_now())
        finished(row, event)
        {:error, e}
    end
  end

  def after_run({:error, e}, id, _spec, _opts) do
    if row = Repo.get(Backup, id), do: finished(row, "backup.failed")
    {:error, e}
  end

  defp succeeded(row, spec, opts) do
    finished(row, "backup.succeeded")

    if plan_id = spec["plan_id"] do
      with %Plan{} = plan <- Repo.get(Plan, plan_id), do: prune(plan, opts)
    end

    {:ok, row}
  end

  # the staged file is the run's own, under the staging directory
  # sobelow_skip ["Traversal.FileModule"]
  defp deliver(%Backup{destination: %{"kind" => "integration"} = dest} = row, spec, opts) do
    file = Destination.local_path(row, opts)
    final = row.status
    row = update(row, status: "uploading")

    try do
      with {:ok, s3} <- Destination.store(target(row), dest),
           {:ok, key} <- upload(s3, row, file, opts) do
        row = update(row, status: "verifying", location: key)
        level = get_in(spec, ["verify", "after_upload"]) || "header"

        case verify_upload(s3, row, file, level, spec["passphrase"]) do
          :ok ->
            {:ok,
             update(row,
               status: final,
               verify_level: level,
               verify_status: "ok",
               verified_at: now()
             )}

          {:error, e} ->
            row = update(row, verify_level: level, verify_status: "failed", verified_at: now())
            {:error, e, row, "backup.verify_failed"}
        end
      else
        {:error, e} -> {:error, e, row, "backup.failed"}
      end
    after
      _ = File.rm(file)
    end
  end

  defp deliver(%Backup{destination: %{"kind" => "download"} = dest} = row, spec, _opts) do
    ttl = spec["download_ttl_h"] || 24
    expires = DateTime.add(row.finished_at || now(), ttl * 3600)
    {:ok, update(row, destination: Map.put(dest, "expires_at", DateTime.to_iso8601(expires)))}
  end

  defp deliver(row, _spec, _opts), do: {:ok, row}

  defp upload(s3, row, file, opts) do
    started = System.monotonic_time(:millisecond)
    result = Destination.upload(s3, row, file, opts[:upload] || [])

    Logger.info(
      "backup #{row.id} uploaded in #{System.monotonic_time(:millisecond) - started} ms"
    )

    result
  end

  # 13 §7.4 after upload: `header` (size, the header region byte for byte, its MAC), `full` (+ processedHash)
  defp verify_upload(_s3, _row, _file, "none", _pw), do: :ok

  # sobelow_skip ["Traversal.FileModule"]
  defp verify_upload(s3, row, file, level, pw) do
    n = Format.region_size()
    %File.Stat{size: size} = File.stat!(file)
    local = File.open!(file, [:read, :binary], &IO.binread(&1, n))

    with {:ok, %{size: ^size}} <- head(s3, row.location, size),
         {:ok, ^local} <- region(s3, row.location, local),
         {:ok, _} <- Format.check_header({:binary, local}, passphrase: pw) do
      if level == "full", do: processed(s3, row.location, local), else: :ok
    end
  end

  defp head(s3, key, size) do
    case S3.head(s3, key) do
      {:ok, %{size: ^size}} = ok ->
        ok

      {:ok, %{size: other}} ->
        mismatch("the stored file has #{inspect(other)} bytes, #{size} were written")

      e ->
        e
    end
  end

  defp region(s3, key, local) do
    case S3.get_object(s3, key, range: {0, Format.region_size() - 1}, max: Format.region_size()) do
      {:ok, ^local} = ok -> ok
      {:ok, _} -> mismatch("the stored header region differs from the one written")
      e -> e
    end
  end

  defp processed(s3, key, local) do
    {:ok, info} = Format.read_header({:binary, local})
    hash = fn d, h -> :crypto.hash_update(h, d) end

    with {:ok, h, _} <-
           S3.stream(s3, key, :crypto.hash_init(:sha256), hash,
             range: {Format.region_size(), nil}
           ) do
      if "sha256:" <> Base.encode16(:crypto.hash_final(h), case: :lower) ==
           info.header["processedHash"],
         do: :ok,
         else: mismatch("processedHash of the stored body does not match")
    end
  end

  defp mismatch(message),
    do: {:error, Ket.Error.new(:backup_hash_mismatch, "verification: " <> message)}

  # --- events and metrics -----------------------------------------------------------------------------------------

  defp finished(row, type) do
    plan = row.plan_id && Repo.get(Plan, row.plan_id)
    emit(type, row, plan)

    duration =
      if row.finished_at,
        do: DateTime.diff(row.finished_at, row.started_at, :millisecond) / 1000,
        else: 0

    :telemetry.execute(
      [:ket, :backup, :finish],
      %{duration_s: duration, last_success_ts: System.os_time(:second)},
      %{plan: row.plan_id || "adhoc", status: row.status, ok: row.status in @ok}
    )

    for {kind, n} <- [raw: row.raw_bytes, processed: row.processed_bytes],
        n,
        do: :telemetry.execute([:ket, :backup, :bytes], %{bytes: n}, %{kind: kind})
  end

  @doc "Queues org webhook event `type` for `row` (of `plan`, or nil)."
  @spec emit(String.t(), Backup.t(), Plan.t() | nil) :: :ok
  def emit(type, row, plan) do
    Ket.Webhooks.enqueue_org(
      type,
      row.org_id,
      %Ket.Actor{kind: :system, id: "system"},
      object(row, plan)
    )
  end

  defp object(row, plan) do
    %{
      backup_id: row.id,
      plan_id: row.plan_id,
      name: if(plan, do: plan.name, else: row.id),
      scope: row.scope,
      project_id: row.project_id,
      env_id: row.env_id,
      status: row.status,
      location: row.location,
      processed_bytes: row.processed_bytes,
      raw_bytes: row.raw_bytes,
      verify_level: row.verify_level,
      verify_status: row.verify_status,
      error: row.error
    }
  end

  # --- verification -----------------------------------------------------------------------------------------------

  @doc """
  Verifies a catalog row now (13 §7.4, Op `backups.verify`): `header` and `full` as after upload (a local file:
  `full` checks `processedHash`), `deep` streams the file, checks `processedHash`, decrypts, decompresses and
  checks `rawHash`, every entry and the manifest, writing nothing. A key that is not at hand ends `no_key`. Records
  `verified_at`, `verify_level`, `verify_status` and emits `backup.verify_failed` on a failure.
  """
  @spec verify(Backup.t(), String.t(), keyword()) :: {:ok, Backup.t()} | {:error, Ket.Error.t()}
  def verify(row, level, opts \\ [])

  def verify(%Backup{status: s} = row, level, opts)
      when s in @ok and level in ~w(header full deep) do
    result = with_file(row, level, opts, &check(&1, level, opts))

    {status, error} =
      case result do
        :ok -> {"ok", row.error}
        {:error, %Ket.Error{code: :backup_key_failed}} -> {"no_key", row.error}
        {:error, %Ket.Error{message: m}} -> {"failed", "verification (#{level}): " <> m}
      end

    row =
      update(row, verified_at: now(), verify_level: level, verify_status: status, error: error)

    if status == "failed",
      do: emit("backup.verify_failed", row, row.plan_id && Repo.get(Plan, row.plan_id))

    {:ok, row}
  end

  def verify(%Backup{}, _level, _opts),
    do:
      {:error,
       Ket.Error.new(
         :invalid_input,
         "only finished backups (ok) can be verified; levels header, full, deep"
       )}

  # a remote file is read through a staging copy for full and deep checks (the reader works on files)
  # sobelow_skip ["Traversal.FileModule"]
  defp with_file(row, level, opts, fun) do
    cond do
      Destination.local?(row.destination) ->
        fun.(Destination.local_path(row, opts))

      level == "header" ->
        with {:ok, region} <- Destination.region(row, target(row), opts),
             do: fun.({:binary, region})

      true ->
        tmp =
          Path.join(
            Ket.Backups.staging_dir(opts),
            "verify-#{row.id}-#{System.unique_integer([:positive])}"
          )

        File.mkdir_p!(Path.dirname(tmp))

        try do
          with {:ok, _} <- Destination.fetch(row, target(row), tmp), do: fun.(tmp)
        after
          File.rm(tmp)
        end
    end
  end

  defp check(src, "header", opts), do: ok(Format.check_header(src, passphrase: opts[:passphrase]))
  defp check(src, "full", opts), do: ok(Format.verify(src, passphrase: opts[:passphrase]))

  defp check(src, "deep", opts),
    do: ok(Format.verify(src, deep: true, passphrase: opts[:passphrase]))

  defp ok({:ok, _}), do: :ok
  defp ok(e), do: e

  @doc "Queues the deep verification of the newest finished backup of `plan` (its `verify.deep_cron`)."
  @spec deep_verify_plan(Plan.t()) :: :ok
  def deep_verify_plan(%Plan{} = plan) do
    newest =
      Repo.one(
        from(b in Backup,
          where: b.plan_id == ^plan.id and b.status in @ok,
          order_by: [desc: b.started_at],
          limit: 1
        )
      )

    if newest,
      do:
        {:ok, _} =
          Oban.insert(Verify.new(%{"backup_id" => newest.id, "level" => "deep"}))

    :ok
  end

  # --- retention --------------------------------------------------------------------------------------------------

  @doc """
  Applies `plan`'s retention (13 §7.3) after a successful run: of its successful scheduled backups (and manual
  ones with `include_manual`), those `Ket.Backups.Retention.keep/3` does not keep become `expired` and their
  files are deleted. Nothing happens when the plan's newest run failed. Backups that failed verification neither
  take a retention slot nor expire (they are evidence). Returns the expired ids.
  """
  @spec prune(Plan.t(), keyword()) :: [String.t()]
  def prune(%Plan{} = plan, opts \\ []) do
    latest =
      Repo.one(
        from(b in Backup, where: b.plan_id == ^plan.id, order_by: [desc: b.started_at], limit: 1)
      )

    if latest && latest.status in @ok do
      sources =
        if plan.retention["include_manual"], do: ["schedule", "manual"], else: ["schedule"]

      candidates =
        Repo.all(
          from(b in Backup,
            where: b.plan_id == ^plan.id and b.status in @ok and b.source in ^sources,
            where: is_nil(b.verify_status) or b.verify_status != "failed"
          )
        )

      keep =
        candidates
        |> Enum.map(&%{id: &1.id, at: &1.finished_at || &1.started_at})
        |> Retention.keep(plan.retention, plan.timezone)

      for row <- candidates, not MapSet.member?(keep, row.id) do
        expire(row, opts)
        row.id
      end
    else
      []
    end
  end

  defp expire(row, opts) do
    case Destination.delete(row, target(row), opts) do
      :ok -> update(row, status: "expired")
      {:error, e} -> Logger.warning("backup #{row.id} could not be deleted: #{e.message}")
    end
  end

  @doc "Expires downloadable files past their `expires_at` (the minute tick); returns how many."
  @spec expire_downloads(DateTime.t(), keyword()) :: non_neg_integer()
  def expire_downloads(now, opts \\ []) do
    rows =
      Repo.all(
        from(b in Backup,
          where: b.status in @ok and fragment("?->>'kind' = 'download'", b.destination)
        )
      )

    for %{destination: %{"kind" => "download", "expires_at" => at}} = row <- rows,
        {:ok, t, _} <- [DateTime.from_iso8601(at)],
        DateTime.compare(t, now) != :gt,
        reduce: 0 do
      n ->
        _ = Destination.delete(row, target(row), opts)
        update(row, status: "expired")
        n + 1
    end
  end

  # --- catalog ----------------------------------------------------------------------------------------------------

  @doc """
  Rescans `plan`'s destination (13 §7.1 `backup_plans.rescan`): files it holds that the catalog does not know are
  added as `source: discovered` (status ok, their header, sizes and hashes). Returns `%{files, added, skipped}`.
  """
  @spec rescan(Plan.t(), String.t()) :: {:ok, map()} | {:error, Ket.Error.t()}
  def rescan(%Plan{destination: %{"kind" => "integration"} = dest} = plan, created_by) do
    with {:ok, %{files: files, skipped: skipped}} <- Destination.list(Plans.target(plan), dest) do
      known =
        MapSet.new(
          Repo.all(from(b in Backup, where: b.org_id == ^plan.org_id, select: b.location))
        )

      added =
        for f <- files, not MapSet.member?(known, f.key) do
          discovered(plan, f, created_by)
        end

      {:ok, %{files: length(files), added: length(added), skipped: skipped}}
    end
  end

  def rescan(%Plan{}, _by),
    do: {:error, Ket.Error.new(:invalid_input, "only integration destinations can be rescanned")}

  defp discovered(plan, f, created_by) do
    h = f.header
    scope = h["scope"] || %{}
    at = parse_time(h["finishedAt"]) || now()

    Repo.insert!(%Backup{
      id: Ket.ID.generate("bkp"),
      plan_id: plan.id,
      org_id: plan.org_id,
      project_id: scope["projectId"],
      env_id: scope["envId"],
      scope: scope["kind"] || plan.scope,
      source: "discovered",
      status: "ok",
      destination: plan.destination,
      location: f.key,
      processed_bytes: h["processedSize"],
      raw_bytes: h["rawSize"],
      processed_sha256: sha(h["processedHash"]),
      raw_sha256: sha(h["rawHash"]),
      header: h,
      consistency: h["consistency"],
      cut_at: parse_time(h["cutAt"]),
      started_at: parse_time(h["createdAt"]) || at,
      finished_at: at,
      created_by: created_by
    })
  end

  defp parse_time(nil), do: nil

  defp parse_time(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> DateTime.add(t, 0, :microsecond)
      _ -> nil
    end
  end

  defp sha("sha256:" <> hex), do: Base.decode16!(hex, case: :lower)
  defp sha(_), do: nil

  # --- backup.age -------------------------------------------------------------------------------------------------

  @doc """
  `backup.age` (13 §7.5): per enabled scheduled plan of `org_id`, hours since its newest successful backup (since
  the plan was created when it has none). `[%{plan_id, name, project_id, env_id, age_h}]`.
  """
  @spec ages(String.t(), DateTime.t()) :: [map()]
  def ages(org_id, now \\ DateTime.utc_now()) do
    plans =
      Repo.all(
        from(p in Plan,
          where:
            p.org_id == ^org_id and p.enabled and is_nil(p.deleted_at) and not is_nil(p.schedule)
        )
      )

    newest =
      Map.new(
        Repo.all(
          from(b in Backup,
            where: b.org_id == ^org_id and b.status in @ok and not is_nil(b.plan_id),
            group_by: b.plan_id,
            select: {b.plan_id, max(b.finished_at)}
          )
        )
      )

    for p <- plans do
      since = newest[p.id] || p.inserted_at

      %{
        plan_id: p.id,
        name: p.name,
        project_id: p.project_id,
        env_id: p.env_id,
        age_h: DateTime.diff(now, since, :second) / 3600
      }
    end
  end

  # --- helpers ----------------------------------------------------------------------------------------------------

  defp target(row), do: Destination.target(row)

  defp update(row, changes), do: row |> Ecto.Changeset.change(changes) |> Repo.update!()

  defp now, do: DateTime.utc_now()
end
