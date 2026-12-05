defmodule Ket.Messaging.Sync do
  @moduledoc """
  CRM sync (05 §14.3, R-28, roadmap #120): cohort membership and selected person properties of an environment
  written to a signed webhook (reverse-ETL), HubSpot, Salesforce, Intercom or Twenty.

    * destinations (`Ket.Messaging.Sync.SyncDestination`, `sdn_`): kind, `config`, credentials sealed in
      `Ket.Vault` (write-only); `test_destination/2` checks them with one harmless read and sets `verified_at`;
    * syncs (`Ket.Messaging.Sync.AudienceSync`, `asy_`, kind `crm`): cohort → destination, membership mode, mapped
      properties, match key, `on_exit`, schedule; `ad_audience` is later (OD-52) and refused;
    * runs (`Ket.Messaging.Sync.Engine`): `Ket.Messaging.Sync.Jobs.AudienceSync` (queue `audience_sync`) runs each
      due sync on its schedule (a 15-minute tick, one job per sync at a time) and on `run_sync/2`. A run whose
      writes all failed, or that failed as a whole, counts toward `failure_streak`; the third in a row marks the
      sync `failing` and emits the `crm_sync.failing` event (event alert rules and webhooks), a good run after that
      `crm_sync.recovered`. `preview_sync/2` shows the diff without writing.
    * DSR (`Ket.Messaging.Sync.DSRStore`, `app:audience_sync_members`): an erased user's rows are marked and a
      DSR-only run of each affected sync is queued at once; it deletes the records Ket created and removes the
      membership of the others, then forgets the remote id.

  Every function takes the Op target (`%{org_id, project_id, env_id}`); rows of another env are not found.

  As built (#120): a top-level Boundary inside the `Ket.Messaging` namespace (built beside #116); the state table
  is in the app DB (see the migration); the job is `Ket.Messaging.Sync.Jobs.AudienceSync`; Salesforce also takes the
  JWT bearer flow; destinations get `sync_destinations.get` and syncs `audiences.resume_sync`.
  """
  use Boundary,
    top_level?: true,
    deps: [
      Ket.Actor,
      Ket.Cohorts,
      Ket.Compliance,
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Repo,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Vault,
      Ket.Webhooks
    ],
    exports: [
      AudienceSync,
      Destination,
      DSRStore,
      Engine,
      Jobs.AudienceSync,
      Member,
      SyncDestination
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ecto.Changeset
  alias Ket.{Error, Repo}
  alias Ket.Messaging.Sync.{AudienceSync, Destination, Engine, Member, SyncDestination}
  alias Ket.Messaging.Sync.Destinations.Webhook
  alias Ket.Messaging.Sync.Jobs.AudienceSync, as: Job

  @failing_after 3

  @type target :: %{org_id: String.t(), project_id: String.t(), env_id: String.t()}

  @doc "This context's `Ket.Jobs` contribution: queue `audience_sync` and the 15-minute tick."
  def jobs, do: [queues: [audience_sync: 2], crontab: [Job.cron()]]

  # ---- destinations ----

  @doc """
  Creates a destination: `name`, `kind`, `config`, `secrets`. A webhook without `secrets.signing_secret` gets a new
  one, returned once as the third element (else nil).
  """
  @spec create_destination(target(), map()) ::
          {:ok, SyncDestination.t(), String.t() | nil} | {:error, Error.t() | Changeset.t()}
  def create_destination(target, attrs) do
    kind = kind(attrs[:kind])
    secrets = strings(attrs[:secrets] || %{})

    generated =
      if kind == :webhook and secrets["signing_secret"] in [nil, ""], do: Webhook.new_secret()

    secrets = if generated, do: Map.put(secrets, "signing_secret", generated), else: secrets
    config = strings(attrs[:config] || %{})
    id = Ket.ID.generate("sdn")

    with {:ok, kind} <- known_kind(kind),
         :ok <- validate(kind, config, secrets),
         {:ok, ct} <- seal(id, secrets),
         {:ok, d} <-
           %SyncDestination{id: id, env_id: target.env_id, secret_ct: ct}
           |> SyncDestination.changeset(%{name: attrs[:name], kind: kind, config: config})
           |> Repo.insert() do
      {:ok, d, generated}
    end
  end

  @doc """
  Updates `name`, `config` (merged; a nil value removes a field) and `secrets` (merged; nil removes) of a
  destination. Changed config or secrets clear `verified_at`.
  """
  @spec update_destination(target(), String.t(), map()) ::
          {:ok, SyncDestination.t()} | {:error, Error.t() | Changeset.t()}
  def update_destination(target, id, attrs) do
    with {:ok, d} <- get_destination(target, id),
         {:ok, old} <- secrets(d),
         config = merge(d.config, attrs[:config]),
         secrets = merge(old, attrs[:secrets]),
         :ok <- validate(d.kind, config, secrets),
         {:ok, ct} <- if(attrs[:secrets], do: seal(d.id, secrets), else: {:ok, d.secret_ct}) do
      d
      |> SyncDestination.changeset(%{name: attrs[:name] || d.name, config: config})
      |> Changeset.put_change(:secret_ct, ct)
      |> unverify(config != d.config or attrs[:secrets] != nil)
      |> Repo.update()
    end
  end

  defp unverify(cs, true), do: Changeset.put_change(cs, :verified_at, nil)
  defp unverify(cs, false), do: cs

  defp merge(old, nil), do: old

  defp merge(old, new) do
    new
    |> strings()
    |> Enum.reduce(old || %{}, fn
      {k, nil}, acc -> Map.delete(acc, k)
      {k, v}, acc -> Map.put(acc, k, v)
    end)
  end

  @doc "One live destination of the env."
  @spec get_destination(target(), String.t()) :: {:ok, SyncDestination.t()} | {:error, Error.t()}
  def get_destination(target, id) do
    with {:ok, id} when is_binary(id) <-
           Ecto.Type.cast(SyncDestination.__schema__(:type, :id), id),
         %SyncDestination{} = d <-
           Repo.one(from d in live_destinations(target), where: d.id == ^id) do
      {:ok, d}
    else
      _ -> {:error, Error.new(:not_found, "sync destination not found")}
    end
  end

  @doc "A page of the env's live destinations, oldest first (`limit`, `after`; `kind` filters)."
  @spec page_destinations(target(), keyword()) ::
          {:ok, {[SyncDestination.t()], String.t() | nil}} | {:error, Error.t()}
  def page_destinations(target, opts) do
    q = live_destinations(target)
    q = if k = kind(opts[:kind]), do: from(d in q, where: d.kind == ^k), else: q
    Repo.Page.query(q, [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])
  end

  @doc "Soft-deletes a destination; refused while a live sync writes to it."
  @spec remove_destination(target(), String.t()) ::
          {:ok, SyncDestination.t()} | {:error, Error.t() | Changeset.t()}
  def remove_destination(target, id) do
    with {:ok, d} <- get_destination(target, id) do
      if Repo.exists?(from s in live_syncs(target), where: s.destination_id == ^d.id),
        do: {:error, Error.new(:conflict, "delete the syncs of this destination first")},
        else: d |> Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update()
    end
  end

  @doc """
  Connects to the destination and makes one harmless read (`%{ok, error, latency_ms, info}`; Salesforce reports
  its daily API quota in `info`). Success sets `verified_at`. Nothing else is written.
  """
  @spec test_destination(target(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def test_destination(target, id) do
    with {:ok, d} <- get_destination(target, id),
         {:ok, secrets} <- secrets(d) do
      adapter = Destination.adapter(d.kind)
      t0 = System.monotonic_time(:millisecond)

      result =
        with {:ok, ctx} <- adapter.connect(d, secrets), do: adapter.test(ctx)

      ms = System.monotonic_time(:millisecond) - t0

      case result do
        {:ok, info} ->
          now = DateTime.utc_now()

          Repo.update_all(from(x in SyncDestination, where: x.id == ^d.id),
            set: [verified_at: now]
          )

          {:ok, %{ok: true, error: nil, latency_ms: ms, info: info, verified_at: now}}

        {:error, m} ->
          {:ok, %{ok: false, error: m, latency_ms: ms, info: %{}, verified_at: d.verified_at}}
      end
    end
  end

  @doc "The decrypted credentials of a destination."
  @spec secrets(SyncDestination.t()) :: {:ok, map()} | {:error, Error.t()}
  def secrets(%SyncDestination{id: id, secret_ct: ct}) do
    with {:ok, json} <- Ket.Vault.decrypt(ct, aad(id)),
         {:ok, map} when is_map(map) <- Jason.decode(json) do
      {:ok, map}
    else
      _ -> {:error, Error.new(:unavailable, "the destination's credentials cannot be decrypted")}
    end
  end

  @doc "The names of the credential fields that are set (never their values)."
  @spec secret_keys(SyncDestination.t()) :: [String.t()]
  def secret_keys(d) do
    case secrets(d) do
      {:ok, s} -> s |> Map.keys() |> Enum.sort()
      _ -> []
    end
  end

  defp seal(id, secrets) do
    case Ket.Vault.encrypt(Jason.encode!(secrets), aad(id)) do
      {:ok, ct, _kid} -> {:ok, ct}
      {:error, _} -> {:error, Error.new(:unavailable, "no encryption key is configured")}
    end
  end

  defp aad(id), do: "sync-destination:" <> id

  defp validate(kind, config, secrets) do
    case Destination.adapter(kind).validate(config, secrets) do
      :ok -> :ok
      {:error, m} -> {:error, Error.new(:invalid_input, m)}
    end
  end

  defp known_kind(nil),
    do:
      {:error,
       Error.new(:invalid_input, "kind is webhook, hubspot, salesforce, intercom or twenty")}

  defp known_kind(k), do: {:ok, k}

  defp kind(k) when is_atom(k) and not is_nil(k), do: if(k in SyncDestination.kinds(), do: k)

  defp kind(k) when is_binary(k),
    do: Enum.find(SyncDestination.kinds(), &(Atom.to_string(&1) == k))

  defp kind(_k), do: nil

  # Op input maps arrive with atom keys: config and secrets are stored with string keys
  defp strings(m) when is_map(m), do: m |> Jason.encode!() |> Jason.decode!()

  defp live_destinations(%{env_id: env_id}) when is_binary(env_id),
    do: from(d in SyncDestination, where: d.env_id == ^env_id and is_nil(d.deleted_at))

  # ---- syncs ----

  @doc """
  Creates a sync: `destination_id`, `cohort_id` (a cohort of the project), `membership`, `properties`, `match_on`,
  `on_exit`, `schedule`, `kind` (`crm`; `ad_audience` is not available). The membership mode must be one the
  destination supports.
  """
  @spec create_sync(target(), map()) ::
          {:ok, AudienceSync.t()} | {:error, Error.t() | Changeset.t()}
  def create_sync(target, attrs) do
    attrs = json_attrs(attrs)

    with :ok <- crm_kind(attrs[:kind]),
         {:ok, d} <- get_destination(target, attrs[:destination_id] || ""),
         {:ok, _} <- cohort(target, attrs[:cohort_id]),
         cs = AudienceSync.changeset(%AudienceSync{}, attrs),
         :ok <- mode_supported(d, Changeset.get_field(cs, :membership)) do
      cs
      |> Changeset.change(
        env_id: target.env_id,
        destination_id: d.id,
        kind: :crm,
        status: :active
      )
      |> Repo.insert()
    end
  end

  @doc """
  Updates `cohort_id`, `membership`, `properties`, `match_on`, `on_exit` and `schedule` of a sync. A new
  membership mode or name clears `destination_ref` (the next run creates or finds the new list or tag).
  """
  @spec update_sync(target(), String.t(), map()) ::
          {:ok, AudienceSync.t()} | {:error, Error.t() | Changeset.t()}
  def update_sync(target, id, attrs) do
    attrs = json_attrs(attrs)

    with {:ok, s} <- get_sync(target, id),
         {:ok, _} <-
           if(attrs[:cohort_id], do: cohort(target, attrs[:cohort_id]), else: {:ok, nil}),
         {:ok, d} <- get_destination(target, s.destination_id),
         cs = AudienceSync.changeset(s, attrs),
         :ok <- mode_supported(d, Changeset.get_field(cs, :membership)) do
      cs
      |> reset_ref(Changeset.get_change(cs, :membership))
      |> Repo.update()
    end
  end

  defp reset_ref(cs, nil), do: cs
  defp reset_ref(cs, _membership), do: Changeset.put_change(cs, :destination_ref, nil)

  defp crm_kind(k) when k in [nil, "crm", :crm], do: :ok

  defp crm_kind(k) when k in ["ad_audience", :ad_audience],
    do: {:error, Error.new(:invalid_input, "ad audience sync is not available; kind must be crm")}

  defp crm_kind(_k), do: {:error, Error.new(:invalid_input, "kind must be crm")}

  defp mode_supported(d, %{"mode" => mode}) do
    modes = Destination.adapter(d.kind).modes()

    if mode in modes,
      do: :ok,
      else:
        {:error,
         Error.new(
           :invalid_input,
           "#{d.kind} supports membership mode #{Enum.join(modes, " or ")}"
         )}
  end

  # the changeset reports a missing or malformed membership
  defp mode_supported(_d, _membership), do: :ok

  defp json_attrs(attrs) do
    Enum.reduce([:membership, :properties], attrs, fn k, acc ->
      case Map.fetch(acc, k) do
        {:ok, v} when is_map(v) or is_list(v) ->
          Map.put(acc, k, v |> Jason.encode!() |> Jason.decode!())

        _ ->
          acc
      end
    end)
  end

  defp cohort(target, id) when is_binary(id), do: Ket.Cohorts.get(target.project_id, id)
  defp cohort(_target, _id), do: {:error, Error.new(:invalid_input, "cohort_id is required")}

  @doc "One live sync of the env."
  @spec get_sync(target(), String.t()) :: {:ok, AudienceSync.t()} | {:error, Error.t()}
  def get_sync(target, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(AudienceSync.__schema__(:type, :id), id),
         %AudienceSync{} = s <- Repo.one(from s in live_syncs(target), where: s.id == ^id) do
      {:ok, s}
    else
      _ -> {:error, Error.new(:not_found, "audience sync not found")}
    end
  end

  @doc "A page of the env's live syncs, oldest first (`limit`, `after`; `destination_id`, `cohort_id`, `status`)."
  @spec page_syncs(target(), keyword()) ::
          {:ok, {[AudienceSync.t()], String.t() | nil}} | {:error, Error.t()}
  def page_syncs(target, opts) do
    q =
      live_syncs(target)
      |> filter_id(:destination_id, opts[:destination_id])
      |> filter_id(:cohort_id, opts[:cohort_id])

    q =
      case Enum.find([:active, :paused, :failing], &(Atom.to_string(&1) == opts[:status])) do
        nil -> q
        st -> from(s in q, where: s.status == ^st)
      end

    Repo.Page.query(q, [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])
  end

  defp filter_id(q, _field, nil), do: q

  defp filter_id(q, field, id) do
    case Ecto.Type.cast(AudienceSync.__schema__(:type, field), id) do
      {:ok, id} when is_binary(id) -> from(s in q, where: field(s, ^field) == ^id)
      _ -> from(s in q, where: false)
    end
  end

  @doc "Pauses a sync: no scheduled runs (DSR removals and manual runs still run)."
  @spec pause_sync(target(), String.t()) :: {:ok, AudienceSync.t()} | {:error, Error.t()}
  def pause_sync(target, id) do
    with {:ok, s} <- get_sync(target, id),
         do: s |> Changeset.change(status: :paused) |> Repo.update()
  end

  @doc "Resumes a paused (or failing) sync: `active`, failure streak reset."
  @spec resume_sync(target(), String.t()) :: {:ok, AudienceSync.t()} | {:error, Error.t()}
  def resume_sync(target, id) do
    with {:ok, s} <- get_sync(target, id),
         do: s |> Changeset.change(status: :active, failure_streak: 0) |> Repo.update()
  end

  @doc """
  Soft-deletes a sync and forgets its synced state; the remote records, list and fields stay as they are (create
  the sync again with `on_exit` and run it first to clean them up). Refused while DSR removals are pending: the
  DSR run must delete the erased users' remote records first.
  """
  @spec delete_sync(target(), String.t()) :: {:ok, AudienceSync.t()} | {:error, Error.t()}
  def delete_sync(target, id) do
    with {:ok, s} <- get_sync(target, id),
         :ok <- no_pending_dsr(s) do
      Repo.delete_all(from m in Member, where: m.sync_id == ^s.id)
      s |> Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update()
    end
  end

  defp no_pending_dsr(s) do
    if Repo.exists?(
         from m in Member, where: m.sync_id == ^s.id and m.dsr and m.id_hash != "erased"
       ),
       do:
         {:error, Error.new(:conflict, "data subject erasures are pending; run the sync first")},
       else: :ok
  end

  @doc "Queues a run of a sync now (also when paused or manual); a run already queued absorbs it."
  @spec run_sync(target(), String.t()) :: {:ok, AudienceSync.t()} | {:error, Error.t()}
  def run_sync(target, id) do
    with {:ok, s} <- get_sync(target, id) do
      {:ok, _} = Oban.insert(Job.new(%{"sync_id" => s.id}))
      {:ok, s}
    end
  end

  @doc "The diff the next run would write (`Ket.Messaging.Sync.Engine.preview/3`); calls no destination."
  @spec preview_sync(target(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def preview_sync(target, id, opts \\ []) do
    with {:ok, s} <- get_sync(target, id),
         {:ok, c} <- cohort(target, s.cohort_id) do
      case Engine.preview(s, c, ch: ch_opts(opts)) do
        {:ok, p} -> {:ok, p}
        {:error, m} -> {:error, Error.new(:unavailable, m)}
      end
    end
  end

  @doc "Synced users of a sync (state rows): `%{user_id, remote_id, ket_created, dsr, updated_at}`, paged by user."
  @spec page_members(target(), String.t(), keyword()) ::
          {:ok, {[Member.t()], String.t() | nil}} | {:error, Error.t()}
  def page_members(target, id, opts) do
    with {:ok, s} <- get_sync(target, id),
         do:
           Repo.Page.query(
             from(m in Member, where: m.sync_id == ^s.id),
             [asc: :user_id],
             opts[:limit],
             opts[:after]
           )
  end

  defp live_syncs(%{env_id: env_id}) when is_binary(env_id),
    do: from(s in AudienceSync, where: s.env_id == ^env_id and is_nil(s.deleted_at))

  # ---- runs ----

  @doc """
  Runs sync `id` (the job). `opts`: `:dsr_only` (only the DSR removals; the sync's status and result stay), `:ch`
  (ClickHouse options of `Ket.Cohorts`, tests). Returns the updated sync, or the error of a run that could not
  start (deleted sync).
  """
  @spec run(String.t(), keyword()) :: {:ok, AudienceSync.t()} | {:error, Error.t()}
  def run(id, opts \\ []) do
    with %AudienceSync{deleted_at: nil} = s <- Repo.get(AudienceSync, id),
         %SyncDestination{deleted_at: nil} = d <- Repo.get(SyncDestination, s.destination_id) do
      outcome =
        with {:ok, secrets} <- secrets(d),
             {:ok, cohort} <- run_cohort(s, opts) do
          Engine.run(s, d, secrets, cohort, dsr_only: opts[:dsr_only], ch: ch_opts(opts))
        else
          {:error, %Error{message: m}} -> {:error, m, %{}}
        end

      if opts[:dsr_only], do: {:ok, s}, else: record(s, d, outcome)
    else
      _ -> {:error, Error.new(:not_found, "audience sync not found")}
    end
  end

  defp ch_opts(opts), do: opts[:ch] || Application.get_env(:ket, __MODULE__, [])[:ch] || []

  defp run_cohort(s, opts) do
    with {:dsr, false} <- {:dsr, opts[:dsr_only] == true},
         %{project_id: p} <- Ket.Tenancy.get_environment(s.env_id),
         {:ok, c} <- Ket.Cohorts.get(p, s.cohort_id) do
      materialized(s, c)
    else
      {:dsr, true} -> {:ok, nil}
      {:error, %Error{}} -> {:error, Error.new(:not_found, "the sync's cohort was deleted")}
      _ -> {:error, Error.new(:not_found, "the sync's environment was deleted")}
    end
  end

  # never diff against a cohort the env has not materialized yet: every synced user would look like a leaver
  defp materialized(s, c) do
    if Enum.any?(Ket.Cohorts.states(c.id), &(&1.env_id == s.env_id and &1.version > 0)),
      do: {:ok, c},
      else:
        {:error,
         Error.new(:unavailable, "the cohort is not materialized in this environment yet")}
  end

  # a run that wrote nothing and failed (as a whole or for every record) extends the streak
  defp bad_run?(result, error) do
    writes =
      Enum.sum(for k <- [:added, :updated, :removed, :dsr_removed], do: Map.get(result, k, 0))

    error != nil or (Map.get(result, :failed, 0) > 0 and writes == 0)
  end

  defp next_status(:paused, _streak), do: :paused
  defp next_status(_status, streak) when streak >= @failing_after, do: :failing
  defp next_status(_status, 0), do: :active
  defp next_status(status, _streak), do: status

  defp record(s, d, outcome) do
    now = DateTime.utc_now()

    {result, error, ref} =
      case outcome do
        {:ok, r, ref} -> {r, nil, ref}
        {:error, m, r} -> {r, m, s.destination_ref}
      end

    streak = if bad_run?(result, error), do: s.failure_streak + 1, else: 0
    status = next_status(s.status, streak)

    last =
      result
      |> Map.put(:error, error)
      |> Map.put(:finished_at, now)
      |> Jason.encode!()
      |> Jason.decode!()

    if error, do: Logger.warning("audience sync #{s.id} failed: #{error}")

    Repo.transact_write(fn ->
      {:ok, s2} =
        s
        |> Changeset.change(
          status: status,
          failure_streak: streak,
          last_synced_at: now,
          last_result: last,
          destination_ref: ref
        )
        |> Repo.update()

      event(s, s2, d, error || first_error(result))
      {:ok, s2}
    end)
  end

  defp first_error(%{errors: [%{"error" => e} | _]}), do: e
  defp first_error(_result), do: nil

  defp event(%{status: old}, %{status: new} = s, d, error)
       when old != new and new in [:failing, :active] do
    type = if new == :failing, do: "crm_sync.failing", else: "crm_sync.recovered"

    if new == :failing or old == :failing do
      Ket.Webhooks.enqueue(type, s.env_id, %Ket.Actor{kind: :system, id: "system"}, %{
        sync_id: s.id,
        destination_id: d.id,
        destination: d.name,
        kind: to_string(d.kind),
        cohort_id: s.cohort_id,
        status: to_string(new),
        failures: s.failure_streak,
        error: if(new == :failing, do: error)
      })
    end
  end

  defp event(_old, _new, _d, _error), do: :ok

  @doc false
  # the 15-minute tick: one job per due sync (active or failing, scheduled, last run older than its interval)
  def enqueue_due(now \\ DateTime.utc_now()) do
    from(s in AudienceSync,
      where: is_nil(s.deleted_at) and s.status in [:active, :failing] and s.schedule != :manual
    )
    |> Repo.all()
    |> Enum.filter(fn s ->
      # one minute of slack so a run that took a while is not skipped for a whole interval
      is_nil(s.last_synced_at) or
        DateTime.diff(now, s.last_synced_at) >= AudienceSync.interval(s.schedule) - 60
    end)
    |> Enum.each(&Oban.insert(Job.new(%{"sync_id" => &1.id})))
  end

  @doc false
  # DSR: queue a DSR-only run of every sync that holds one of the erased rows
  def enqueue_dsr(sync_ids) do
    Enum.each(Enum.uniq(sync_ids), &Oban.insert(Job.new(%{"sync_id" => &1, "dsr" => true})))
  end
end
