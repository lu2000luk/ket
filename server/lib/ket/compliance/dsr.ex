defmodule Ket.Compliance.DSR do
  @moduledoc """
  Data subject requests (06 §5.6): access, erase, object, restrict, rectify, opt_out_sale, limit_sensitive, and the
  member-worked manual and appeal, from `dsr.create` to the completion report.

  Lifecycle (`status`): `received` → `resolving` (`Jobs.ResolveSubject`: `Ket.Compliance.Subject.resolve/3`, the
  set stored `Ket.Vault`-encrypted in object storage) → `processing` → `logically_complete` → `complete`, or
  `failed` / `canceled`.

    * **erase**: an erasure watermark per id (`Ket.Compliance.Suppression`: the edge drops their events with
      `ts ≤ requested_at`), a tombstone per id for the Ket instances that synced the env
      (`Ket.Compliance.Tombstones`), one `dsr_tasks` row per registered store (`Ket.Compliance.DSR.Registry`); app-DB
      stores erase at once (`Jobs.EraseStore`), ClickHouse stores join the env's delete batch
      (`Ket.Compliance.DeleteBatcher`). When every task is done, `verify/1` of every store must find 0 rows
      (else the store runs again, up to its attempts): `logically_complete`, webhook `dsr.logically_complete`, the
      `users.deleted` hook (`Jobs.UserDeleted`). `Jobs.SweepLate` (24 h after the request) re-runs every store for
      data that arrived late (ClickHouse tables with a timestamp only up to the request time), and the weekly
      `Jobs.PhysicalPurge` applies the lightweight-delete masks, then marks the request `complete` with its
      report (JSON + HTML in object storage) and webhook `dsr.completed`.
    * **access**: `Jobs.Export` runs every store's `export/2` into an `Ket.Compliance.ExportSink`, stores the zip
      (`exports/`, `exr_` id, deleted after 7 days), webhook `dsr.export_ready` with a 7-day download link;
      `dsr.download` gives a 15-minute link.
    * **object** / **restrict**: permanent edge suppressions (and `restrict/2` of every store that supports it)
      until `cancel/2` withdraws them; complete at once.
    * **opt_out_sale** (14 §14.1): a `$consent` record per id with `source: "dsr"` and marketing denied, and the
      `marketing_opt_out` suppression the edge, messaging and audience syncs honour, until withdrawn.
    * **limit_sensitive**: the `limit_sensitive` suppression, and the properties tagged `special` or `sensitive`
      removed from the person's stored events and profile (`CH.drop_properties/3`), until withdrawn.
    * **appeal** / **manual** (and any request filed with `manual: true`): no automation; members move it with
      `update_status/4` (`received` → `processing` → `complete` | `rejected`).
    * **rectify**: the profile `$set` is applied by the Op (`users.set_properties` path); complete at once.

  The deadline defaults to the request's SLA (`region` `gdpr` 30 days, the default; `ccpa` 45; `lgpd` 15). An
  open request of the same type for the same subject is returned instead of a second one. `reapply/2`
  (`compliance.reapply_erasures`, `mix ket.compliance.reapply_erasures`) re-runs every erasure since a backup
  time after a restore.
  """
  import Ecto.Query, only: [from: 2]
  require Logger

  alias Ket.{Actor, Error, Repo, Storage}

  alias Ket.Compliance.{
    DeleteBatcher,
    ExportSink,
    Jurisdictions,
    Records,
    Subject,
    Suppression,
    Tombstones
  }

  alias Ket.Compliance.DSR.{CH, Registry, Request, Task}
  alias Ket.Compliance.Jobs.{Deadline, EraseStore, Export, ResolveSubject, SweepLate, UserDeleted}

  @types ~w(access erase object restrict rectify opt_out_sale limit_sensitive appeal manual)
  # member-worked, no store tasks
  @manual ~w(appeal manual)
  # in force until withdrawn (`cancel/2`), never purged while active
  @standing ~w(object restrict opt_out_sale limit_sensitive)
  @open ~w(received resolving processing logically_complete)
  @regions ~w(ccpa gdpr lgpd)
  @kinds Map.new(Subject.kinds(), &{Atom.to_string(&1), &1})
  @max_attempts 10
  @export_days 7
  @consent_batch 500
  @system %Actor{kind: :system, id: "dsr"}

  @doc "The request types."
  def types, do: @types

  @doc "The request statuses."
  def statuses,
    do: ~w(received resolving processing logically_complete complete failed canceled rejected)

  @doc "The `region` values, older names of the jurisdictions they equal (`Ket.Compliance.Jurisdictions`)."
  def regions, do: @regions

  # -- requests

  @doc """
  Creates a request in `env` (an environment struct) for `actor`. `attrs`: `type`, `subject` (exactly one of
  `app_user_id`, `anonymous_id`, `user_id`, `email`), optional `reference`, `deadline_at`, `jurisdiction` (or
  its alias `region`; default gdpr), `options` (`retain_consent_proof`, `include_derived`; both default true),
  `manual` (true: members work it, nothing runs), and from a data request form `submission_id` and `contact`
  (`email`: the requester is written to). `{:ok, request, :created | :existing}`; manual and appeal requests are
  never merged into an open one.
  """
  @spec create(map(), map(), Actor.t()) ::
          {:ok, Request.t(), :created | :existing} | {:error, Error.t()}
  def create(env, attrs, %Actor{} = actor) do
    with {:ok, type} <- check_type(attrs[:type]),
         manual = type in @manual or attrs[:manual] == true,
         :ok <- if(manual, do: :ok, else: check_backend()),
         {:ok, {kind, value}} <- subject(attrs[:subject]),
         :ok <- if(manual, do: :ok, else: check_rectify(type, kind)),
         {:ok, jurisdiction} <- check_jurisdiction(attrs) do
      hash = Subject.hash(env.id, Atom.to_string(kind) <> ":", value)
      attrs = Map.put(attrs, :manual, manual)

      open = if not manual, do: existing(env.id, type, hash)

      if open,
        do: {:ok, adopt(open, attrs), :existing},
        else: insert(env, type, kind, value, hash, jurisdiction, attrs, actor)
    end
  end

  # a submission joining an open request filed another way still gets its messages
  defp adopt(%Request{submission_id: nil} = r, %{submission_id: "dss_" <> _ = id} = attrs),
    do: update!(r, submission_id: id, contact: attrs[:contact] || r.contact)

  defp adopt(r, _attrs), do: r

  defp insert(env, type, kind, value, hash, jurisdiction, attrs, actor) do
    id = Ket.ID.generate("dsr")
    now = DateTime.utc_now()

    with {:ok, ct} <- encrypt(value, "dsr:" <> id) do
      r =
        Repo.insert!(%Request{
          id: id,
          env_id: env.id,
          type: type,
          subject_kind: Atom.to_string(kind),
          subject_value: ct,
          subject_hash: hash,
          status: "received",
          options: options(attrs[:options], attrs[:manual]),
          reference: attrs[:reference],
          region: if(jurisdiction in @regions, do: jurisdiction),
          jurisdiction: jurisdiction,
          submission_id: attrs[:submission_id],
          contact: attrs[:contact] || "none",
          requested_by: actor.id || to_string(actor.kind),
          requested_at: now,
          deadline_at: attrs[:deadline_at] || Jurisdictions.deadline(type, jurisdiction, now)
        })

      for {stage, at} <- Jurisdictions.notices(r.deadline_at, now),
          do: insert_job(Deadline.new(%{"dsr_id" => id, "stage" => stage}, scheduled_at: at))

      if not attrs[:manual], do: insert_job(ResolveSubject.new(%{"dsr_id" => id}))
      {:ok, r, :created}
    end
  end

  defp existing(env_id, type, hash) do
    Repo.one(
      from(r in Request,
        where:
          r.env_id == ^env_id and r.type == ^type and r.subject_hash == ^hash and
            r.status in ^open(type),
        order_by: [desc: r.id],
        limit: 1
      )
    )
  end

  # a logically complete erasure covers data up to its request only: a new request erases what came after
  defp open("erase"), do: @open -- ["logically_complete"]
  defp open(_type), do: @open

  # shortcut: subject resolution (`Ket.Users.Identity.Store`) still reads ClickHouse SQL, so a request on another
  # backend would be accepted and stall; refuse it until #194/#207 port the identity reads, then drop this check
  defp check_backend do
    if Ket.Analytics.capabilities().name == :clickhouse,
      do: :ok,
      else:
        {:error,
         Error.new(
           :unsupported_feature,
           "data subject requests need the ClickHouse analytics database"
         )}
  end

  defp check_type(t) when t in @types, do: {:ok, t}
  defp check_type(_), do: invalid("type must be one of #{Enum.join(@types, ", ")}")

  defp subject(%{} = s) do
    given =
      for k <- Subject.kinds(),
          v = Map.get(s, k) || Map.get(s, Atom.to_string(k)),
          is_binary(v) and v != "",
          do: {k, v}

    case given do
      [{_, v} = one] when byte_size(v) <= 512 -> {:ok, one}
      [_] -> invalid("the subject id is longer than 512 bytes")
      _ -> invalid("give exactly one of subject.app_user_id, anonymous_id, user_id, email")
    end
  end

  defp subject(_), do: invalid("subject is required")

  defp check_rectify("rectify", kind) when kind not in [:app_user_id, :anonymous_id],
    do: invalid("rectify names the person by app_user_id or anonymous_id")

  defp check_rectify(_, _), do: :ok

  defp check_jurisdiction(attrs) do
    j = attrs[:jurisdiction] || attrs[:region] || "gdpr"

    if j in Jurisdictions.names(),
      do: {:ok, j},
      else: invalid("jurisdiction must be one of #{Enum.join(Jurisdictions.names(), ", ")}")
  end

  defp options(o, manual) do
    o = o || %{}
    get = fn k -> Map.get(o, k, Map.get(o, Atom.to_string(k))) end

    %{
      "retain_consent_proof" => get.(:retain_consent_proof) != false,
      "include_derived" => get.(:include_derived) != false
    }
    |> then(&if(manual, do: Map.put(&1, "manual", true), else: &1))
  end

  @doc "The request `id` of `env_id`."
  @spec get(String.t(), String.t()) :: {:ok, Request.t()} | {:error, Error.t()}
  def get(env_id, id) do
    with {:ok, _} <- decode_id(id),
         %Request{} = r <- Repo.get_by(Request, id: id, env_id: env_id) do
      {:ok, r}
    else
      _ -> {:error, Error.new(:not_found, "data subject request not found")}
    end
  end

  defp decode_id(id) do
    case Ket.ID.decode(id, "dsr") do
      {:ok, _} -> {:ok, id}
      :error -> :error
    end
  end

  @doc """
  A page of `env_id`'s requests, newest first. Filters: `status`, `type`, `subjects` (`[{kind, value}]`, e.g.
  `[{:user_id, "usr_..."}]`: requests naming any of them, matched by subject hash), `limit`, `after`.
  """
  @spec list(String.t(), map()) :: {:ok, {[Request.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, filters) do
    q = from(r in Request, where: r.env_id == ^env_id)
    q = if s = filters[:status], do: from(r in q, where: r.status == ^s), else: q
    q = if t = filters[:type], do: from(r in q, where: r.type == ^t), else: q

    q =
      case filters[:subjects] do
        [_ | _] = subjects ->
          hashes = for {k, v} <- subjects, do: Subject.hash(env_id, "#{k}:", v)
          from(r in q, where: r.subject_hash in ^hashes)

        _ ->
          q
      end

    Repo.Page.query(q, [desc: :id], filters[:limit], filters[:after])
  end

  @doc "The tasks of request `id`, by store."
  @spec tasks(String.t()) :: [Task.t()]
  def tasks(id), do: Repo.all(from(t in Task, where: t.dsr_id == ^id, order_by: t.store))

  @doc """
  Cancels a request before its work ran (`received`, `resolving`; a member-worked one until it is closed), or
  withdraws an object, restrict, opt_out_sale or limit_sensitive request (its suppressions go; what a limit erased
  stays erased and the profile's `$marketing_opt_out` stays until the person's next consent choice). An erasure
  already running cannot be undone: `conflict`.
  """
  @spec cancel(String.t(), String.t()) :: {:ok, Request.t()} | {:error, Error.t()}
  def cancel(env_id, id) do
    with {:ok, r} <- get(env_id, id), do: do_cancel(r)
  end

  defp do_cancel(%Request{type: type, status: status} = r)
       when type in @standing and status not in ~w(canceled rejected received resolving) do
    Suppression.remove(r.env_id, r.id)
    if type == "restrict", do: restrict(r, false)
    {:ok, update!(r, status: "canceled")}
  end

  defp do_cancel(%Request{status: status} = r) when status in ~w(received resolving) do
    Repo.update_all(from(t in Task, where: t.dsr_id == ^r.id), set: [state: "skipped"])
    {:ok, update!(r, status: "canceled")}
  end

  defp do_cancel(%Request{status: "processing", options: %{"manual" => true}} = r),
    do: {:ok, update!(r, status: "canceled")}

  defp do_cancel(r),
    do:
      {:error,
       Error.new(:conflict, "a #{r.type} request that is #{r.status} cannot be canceled", %{
         status: r.status
       })}

  @doc """
  Moves a member-worked request (manual, appeal, or one filed with `manual: true`) to `processing`, `complete` or
  `rejected`; `note` is what the requester is told. Any other request runs by itself: `conflict`.
  """
  @spec update_status(String.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, Request.t()} | {:error, Error.t()}
  def update_status(env_id, id, status, note \\ nil) do
    with {:ok, r} <- get(env_id, id), do: move(r, status, note)
  end

  defp move(%Request{status: from, options: %{"manual" => true}} = r, to, note)
       when from in ~w(received processing) and to in ~w(processing complete rejected) do
    r = if note, do: update!(r, options: Map.put(r.options, "note", note)), else: r

    case to do
      "processing" ->
        {:ok, update!(r, status: "processing")}

      "complete" ->
        done(r)
        get(r.env_id, r.id)

      "rejected" ->
        r = update!(r, status: "rejected", completed_at: DateTime.utc_now()) |> write_report()
        progress(r, "rejected")
        {:ok, r}
    end
  end

  defp move(%Request{options: %{"manual" => true}} = r, _to, _note),
    do: {:error, Error.new(:conflict, "the request is already #{r.status}", %{status: r.status})}

  defp move(r, _to, _note),
    do:
      {:error,
       Error.new(
         :conflict,
         "a #{r.type} request runs by itself: only manual and appeal requests are moved by members",
         %{type: r.type}
       )}

  @doc """
  `Jobs.Deadline`: `dsr.overdue` when the request is still open 7 days before its deadline (`due_soon`) or at it
  (`overdue`). A failed request is still owed an answer.
  """
  @spec deadline(String.t(), String.t()) :: :ok
  def deadline(id, stage) do
    case Repo.get(Request, id) do
      %Request{status: s} = r when s in ~w(received resolving processing failed) ->
        notify("dsr.overdue", r, %{stage: stage, submission_id: r.submission_id})

      _ ->
        :ok
    end
  end

  @doc "A download link of an access request's export, 15 minutes by default: `{:ok, %{url, expires_at}}`."
  @spec download(String.t(), String.t(), pos_integer()) :: {:ok, map()} | {:error, Error.t()}
  def download(env_id, id, ttl_s \\ 900) do
    with {:ok, r} <- get(env_id, id) do
      now = DateTime.utc_now()

      if r.type == "access" and is_binary(r.export_key) and
           DateTime.compare(r.export_expires_at, now) == :gt do
        link(r.export_key, ttl_s, "dsr-#{r.id}.zip")
      else
        {:error, Error.new(:not_found, "no export is ready for this request")}
      end
    end
  end

  defp link(key, ttl, filename) do
    now = System.os_time(:second)

    case Storage.presign_get(key, ttl, filename: filename, now: now) do
      {:ok, url} -> {:ok, %{url: url, expires_at: DateTime.from_unix!(now + ttl)}}
      {:error, _} -> {:error, Error.new(:unavailable, "object storage unavailable")}
    end
  end

  @doc "The report link of a completed request (15 minutes), nil without a report."
  @spec report_url(Request.t()) :: String.t() | nil
  def report_url(%Request{report_key: nil}), do: nil

  def report_url(%Request{report_key: key, id: id}) do
    case link(key, 900, "dsr-#{id}-report.json") do
      {:ok, %{url: url}} -> url
      _ -> nil
    end
  end

  @doc "The subject value (decrypted), for callers with `pii:read`."
  @spec subject_value(Request.t()) :: String.t() | nil
  def subject_value(%Request{} = r) do
    case decrypt(r) do
      {:ok, v} -> v
      _ -> nil
    end
  end

  # -- pipeline (jobs)

  @doc "`Jobs.ResolveSubject`: resolves the subject and starts the request's work."
  @spec resolve(String.t(), keyword()) :: :ok | {:error, Error.t()}
  def resolve(id, opts \\ []) do
    case Repo.get(Request, id) do
      %Request{status: s} = r when s in ["received", "resolving"] ->
        r = update!(r, status: "resolving")

        with {:ok, value} <- decrypt(r),
             {:ok, set} <- Subject.resolve(r.env_id, {@kinds[r.subject_kind], value}, opts),
             :ok <- found(set),
             {:ok, key} <- store_set(r, set) do
          start(update!(r, resolved_set_key: key), set)
        else
          # a verified requester gets their answer: nothing is stored about them
          {:error, %Error{code: :not_found}} when is_binary(r.submission_id) ->
            done(update!(r, options: Map.put(r.options, "no_data", true)))

          {:error, %Error{code: :unavailable} = e} ->
            {:error, e}

          {:error, e} ->
            fail(r, message(e))
            :ok
        end

      _ ->
        :ok
    end
  end

  defp start(%Request{type: "erase"} = r, set) do
    stores = Registry.stores()

    Repo.transact_write(fn ->
      Suppression.put(set, :erasure_watermark, r.id, ms(r.requested_at))
      Tombstones.put(set, r.reference)
      new_tasks(r, stores)
      {:ok, update!(r, status: "processing")}
    end)

    run_stores(r, stores, false)

    insert_job(
      SweepLate.new(%{"dsr_id" => r.id}, scheduled_at: DateTime.add(r.requested_at, 1, :day))
    )

    :ok
  end

  defp start(%Request{type: "access"} = r, _set) do
    new_tasks(r, Registry.stores())
    update!(r, status: "processing")
    insert_job(Export.new(%{"dsr_id" => r.id}))
    :ok
  end

  defp start(%Request{type: type} = r, set) when type in ~w(object restrict) do
    Suppression.put(set, String.to_existing_atom(type), r.id, 0)
    if type == "restrict", do: restrict(r, true, set)
    done(r)
  end

  defp start(%Request{type: "opt_out_sale"} = r, set) do
    with :ok <- record_opt_out(r, set) do
      Suppression.put(set, :marketing_opt_out, r.id, 0)
      done(r)
    end
  end

  # the suppression first: no new sensitive value lands while the stored ones go
  defp start(%Request{type: "limit_sensitive"} = r, set) do
    keys = Suppression.sensitive_keys(r.env_id)
    Suppression.put(set, :limit_sensitive, r.id, 0)

    with {:ok, n} <- CH.drop_properties(set, keys) do
      # events accepted before the suppression reached the edge, written since
      insert_job(SweepLate.new(%{"dsr_id" => r.id}, schedule_in: 3_600))

      done(
        update!(r,
          options: Map.merge(r.options, %{"properties" => length(keys), "rows_changed" => n})
        )
      )
    end
  end

  defp start(%Request{type: "rectify"} = r, _set), do: done(r)

  # the decision as a `$consent` per app user id (per anonymous id when the person has none): marketing denied, the
  # other purposes as last recorded, so the ledger never claims a grant nobody gave. Appended before the
  # suppression: a retry records it again, which the ledger allows
  defp record_opt_out(r, set) do
    ids =
      case set do
        %{app_user_ids: [_ | _] = ids} -> Enum.map(ids, &{"app_user_id", &1})
        %{anonymous_ids: ids} -> Enum.map(ids, &{"anonymous_id", &1})
      end

    ids
    |> Enum.chunk_every(@consent_batch)
    |> Enum.reduce_while(:ok, fn chunk, :ok ->
      case append(r.env_id, Enum.map(chunk, &opt_out_event(r, &1))) do
        {:ok, _} -> {:cont, :ok}
        _ -> {:halt, {:error, Error.new(:unavailable, "the consent record was not written")}}
      end
    end)
  end

  # every purpose bit but marketing, and "a choice was recorded"
  @other_purposes 0x1D
  @present 0x4000
  defp opt_out_event(r, {key, id}) do
    last = last_consent(r.env_id, id)

    %{
      "event" => "$consent",
      "uuid" => Ecto.UUID.generate(),
      key => id,
      "consent" => Bitwise.bor(Bitwise.band(last, @other_purposes), @present),
      "properties" => %{"purposes" => %{"marketing" => false}, "source" => "dsr"}
    }
  end

  defp last_consent(env_id, id) do
    case Records.list(env_id, %{user: id, limit: 1}, conn: CH.conn([])) do
      {:ok, %{records: [%{consent: c} | _]}} when is_integer(c) -> c
      _ -> 0
    end
  end

  @doc "Appends server events (the consent record of an opt-out, a rectification's `$set`) through an edge node."
  @spec append(String.t(), [map()]) :: {:ok, map()} | {:error, term()}
  def append(env_id, events),
    do: (Application.get_env(:ket, __MODULE__, [])[:emit] || (&append_events/2)).(env_id, events)

  # server ingest runs where the WAL is: an edge node (this one when it is one, or there is no cluster). Ingest
  # depends on Compliance: it is reached as a module name, like the DSR stores of other contexts
  defp append_events(env_id, events) do
    nodes = Ket.Cluster.members(:edge)
    target = if nodes == [] or node() in nodes, do: node(), else: Enum.random(nodes)
    :erpc.call(target, Ket.Ingest, :append_server, [env_id, events, [key_id: "dsr"]], 60_000)
  catch
    kind, e -> {:error, {kind, e}}
  end

  defp done(r) do
    now = DateTime.utc_now()
    r = update!(r, status: "complete", logically_done_at: now, completed_at: now)
    r = write_report(r)
    notify("dsr.completed", r)
    :ok
  end

  defp new_tasks(r, stores) do
    now = DateTime.utc_now()

    Repo.insert_all(
      Task,
      for(
        m <- stores,
        do: %{dsr_id: r.id, store: m.name(), env_id: r.env_id, state: "pending", updated_at: now}
      ),
      on_conflict: :nothing
    )
  end

  # immediate stores get a job each, batched ones join the env's delete batch
  defp run_stores(r, stores, sweep) do
    {batched, immediate} = Enum.split_with(stores, &(&1.mode() == :batched))
    names = Enum.map(immediate, & &1.name())

    Repo.update_all(from(t in Task, where: t.dsr_id == ^r.id and t.store in ^names),
      set: [state: "pending", updated_at: DateTime.utc_now()]
    )

    for m <- immediate,
        do: insert_job(EraseStore.new(%{"dsr_id" => r.id, "store" => m.name(), "sweep" => sweep}))

    if batched != [],
      do: DeleteBatcher.join(r.env_id, r.id, Enum.map(batched, & &1.name()), sweep: sweep)

    :ok
  end

  @doc "`Jobs.EraseStore` for an immediate store: erases the subject there, then advances the request."
  @spec erase_store(String.t(), String.t(), keyword()) :: :ok | {:error, Error.t()}
  def erase_store(id, store, opts \\ []) do
    with %Request{status: status} = r when status in ~w(processing logically_complete complete) <-
           Repo.get(Request, id),
         %Task{} = t <- Repo.get_by(Task, dsr_id: id, store: store),
         {:ok, mod} <- Registry.fetch(store),
         {:ok, set} <- subject_set(r) do
      erased(t, mod.erase([set], opts))
    else
      {:error, %Error{}} = e -> e
      _ -> :ok
    end
  end

  defp erased(t, {:ok, n}) do
    set_task(t, state: "done", rows_affected: n, error: nil)
    advance(t.dsr_id)
  end

  # a failed store retries with the job's backoff; out of attempts it fails the request
  defp erased(t, {:error, e}) do
    state = if t.attempts + 1 >= @max_attempts, do: "failed", else: "pending"
    set_task(t, state: state, error: String.slice(e.message, 0, 500))
    if state == "failed", do: advance(t.dsr_id), else: {:error, e}
  end

  defp set_task(t, fields) do
    Repo.update_all(
      from(x in Task, where: x.dsr_id == ^t.dsr_id and x.store == ^t.store),
      set: Keyword.put(fields, :updated_at, DateTime.utc_now()),
      inc: [attempts: 1]
    )
  end

  @doc """
  Moves an erase request on once its tasks are settled: verified empty everywhere → `logically_complete`; a store
  with rows left runs again; a failed task fails the request.
  """
  @spec advance(String.t()) :: :ok | {:error, Error.t()}
  def advance(id) do
    case Repo.get(Request, id) do
      %Request{status: "processing", type: "erase"} = r -> settle(r, tasks(id))
      _ -> :ok
    end
  end

  defp settle(r, tasks) do
    failed = for t <- tasks, t.state == "failed", do: t.store

    cond do
      Enum.any?(tasks, &(&1.state in ~w(pending queued running))) -> :ok
      failed != [] -> fail(r, "erasure failed in #{Enum.join(failed, ", ")}")
      true -> verify(r, tasks)
    end
  end

  defp verify(r, tasks) do
    with {:ok, set} <- subject_set(r),
         {:ok, left} <- remaining(tasks, set, before: ms(r.requested_at)) do
      case left do
        [] -> logically_complete(r)
        stores -> rerun(r, stores)
      end
    end
  end

  # only rows up to the request: the edge keeps accepting the subject's later events (watermark = requested_at)
  defp remaining(tasks, set, opts) do
    Enum.reduce_while(tasks, {:ok, []}, fn t, {:ok, acc} ->
      with {:ok, mod} <- Registry.fetch(t.store),
           true <- t.state == "done",
           {:ok, n} <- mod.verify(set, opts) do
        {:cont, {:ok, if(n > 0, do: [{mod, t} | acc], else: acc)}}
      else
        {:error, %Error{}} = e -> {:halt, e}
        _ -> {:cont, {:ok, acc}}
      end
    end)
  end

  defp rerun(r, stores) do
    {exhausted, again} = Enum.split_with(stores, fn {_, t} -> t.attempts >= @max_attempts end)

    if exhausted != [] do
      fail(
        r,
        "rows remain after erasure in #{Enum.map_join(exhausted, ", ", &elem(&1, 1).store)}"
      )
    else
      Logger.info("ket dsr: #{r.id} re-runs #{length(again)} store(s) with rows left")
      run_stores(r, Enum.map(again, &elem(&1, 0)), false)
    end
  end

  defp logically_complete(r) do
    now = DateTime.utc_now()

    {n, _} =
      Repo.update_all(from(x in Request, where: x.id == ^r.id and x.status == "processing"),
        set: [status: "logically_complete", logically_done_at: now, updated_at: now]
      )

    if n == 1 do
      r = Repo.get!(Request, r.id)
      notify("dsr.logically_complete", r)
      insert_job(UserDeleted.new(%{"dsr_id" => r.id}))
    end

    :ok
  end

  @doc """
  `Jobs.SweepLate` (24 h after the request): a request still `processing` is advanced (a lost verify); an erased
  one runs every store again, ClickHouse tables only up to the request time (late offline queues, WAL replays). A
  limit_sensitive request clears the stored properties once more, an hour after it ran.
  """
  @spec sweep_late(String.t()) :: :ok | {:error, Error.t()}
  def sweep_late(id) do
    case Repo.get(Request, id) do
      %Request{status: "processing"} ->
        advance(id)

      %Request{status: s, type: "erase"} = r when s in ~w(logically_complete complete) ->
        run_stores(r, Registry.stores(), true)

      %Request{status: "complete", type: "limit_sensitive"} = r ->
        with {:ok, set} <- subject_set(r),
             {:ok, _} <- CH.drop_properties(set, Suppression.sensitive_keys(r.env_id)),
             do: :ok

      _ ->
        :ok
    end
  end

  @doc """
  `Jobs.PhysicalPurge` (weekly): `APPLY DELETED MASK` on every partition of the DSR stores' tables that holds
  lightweight-deleted rows, one partition at a time (ClickHouse; DuckDB rebuilds its file once when a DSR write
  left a mark, `Ket.Analytics.DuckDB.Compact`); then every request logically complete before the run started
  (and with its SweepLate run and no store task left) is `complete`, with its report and webhook. Returns the
  partitions (DuckDB: tables) purged.
  """
  @spec physical_purge(keyword()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def physical_purge(opts \\ []) do
    started = DateTime.utc_now()

    tables =
      Enum.uniq(
        for(m <- Registry.stores(), m.mode() == :batched, t <- m.tables(), do: t) ++
          CH.linked_tables()
      )

    with {:ok, purged} <- purge_tables(opts, tables) do
      for r <-
            Repo.all(
              from(r in Request,
                where: r.status == "logically_complete" and r.logically_done_at < ^started
              )
            ),
          ts = tasks(r.id),
          # SweepLate (requested_at + 1 d) must have run: its deletes are masked by this purge
          Enum.any?(ts, & &1.sweep),
          not Enum.any?(ts, &(&1.state in ~w(pending queued running))) do
        r = r |> update!(status: "complete", completed_at: DateTime.utc_now()) |> write_report()
        notify("dsr.completed", r)
      end

      {:ok, purged}
    end
  end

  # ClickHouse (`physical_purge: :mask`): every partition holding lightweight-deleted rows; returns how many. Other
  # backends purge per table (`Ket.Analytics.purge_physical/2`: DuckDB rewrites the tables a delete marked);
  # returns how many tables were handled.
  defp purge_tables(opts, tables) do
    if Ket.Analytics.capabilities().physical_purge == :mask do
      sql = """
      SELECT table, partition_id FROM system.parts
      WHERE database = currentDatabase() AND active AND has_lightweight_delete AND table IN {ts:Array(String)}
      GROUP BY table, partition_id ORDER BY table, partition_id
      """

      with {:ok, %{rows: parts}} <- ch(opts, sql, %{"ts" => tables}),
           :ok <- apply_masks(opts, parts),
           do: {:ok, length(parts)}
    else
      Enum.reduce_while(tables, {:ok, 0}, &purge_table(opts, &1, &2))
    end
  end

  defp purge_table(opts, table, {:ok, n}) do
    case Ket.Analytics.purge_physical(table, conn: CH.conn(opts)) do
      :ok -> {:cont, {:ok, n + 1}}
      {:error, e} -> {:halt, {:error, Error.ch_unavailable(__MODULE__, e)}}
    end
  end

  defp apply_masks(opts, parts) do
    # partition ids are ClickHouse's own (digits, letters, `_`, `-`); anything else is never inlined
    parts
    |> Enum.filter(fn [_, part] -> part =~ ~r/\A[A-Za-z0-9_-]{1,64}\z/ end)
    |> Enum.reduce_while(:ok, fn [table, part], :ok ->
      sql = "ALTER TABLE #{table} APPLY DELETED MASK IN PARTITION ID '#{part}'"

      case ch(opts, sql, %{}, settings: [mutations_sync: 2]) do
        {:ok, _} -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp ch(opts, sql, params, ch_opts \\ []) do
    case Ket.Analytics.query({sql, params}, [conn: CH.conn(opts)] ++ ch_opts) do
      {:ok, _} = ok -> ok
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  @doc "`Jobs.Export`: the access export of request `id` (every store's rows and objects)."
  @spec export(String.t()) :: :ok | {:error, Error.t()}
  def export(id) do
    with %Request{status: "processing", type: "access"} = r <- Repo.get(Request, id),
         {:ok, set} <- subject_set(r) do
      sink = ExportSink.new(id)

      case export_stores(set, sink) do
        {:ok, counts} ->
          store_export(r, sink, counts)

        {:error, _} = e ->
          ExportSink.discard(sink)
          e
      end
    else
      {:error, %Error{}} = e -> e
      _ -> :ok
    end
  end

  defp export_stores(set, sink) do
    Enum.reduce_while(Registry.stores(), {:ok, %{}}, fn m, {:ok, acc} ->
      case m.export(set, sink) do
        {:ok, n} -> {:cont, {:ok, Map.put(acc, m.name(), n)}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp store_export(r, sink, counts) do
    now = DateTime.utc_now()
    meta = %{dsr_id: r.id, env_id: r.env_id, generated_at: now, stores: counts}

    with {:ok, zip} <- ExportSink.finish(sink, meta),
         key = Storage.key(scope(r.env_id), "exports", Ket.ID.generate("exr"), "zip", now),
         {:ok, _} <- put(key, zip) do
      for {store, n} <- counts,
          do:
            Repo.update_all(from(t in Task, where: t.dsr_id == ^r.id and t.store == ^store),
              set: [state: "done", rows_affected: n, updated_at: now]
            )

      expires = DateTime.add(now, @export_days, :day)

      r =
        r
        |> update!(
          status: "complete",
          export_key: key,
          export_expires_at: expires,
          logically_done_at: now,
          completed_at: now
        )
        |> write_report()

      insert_job(Export.new(%{"dsr_id" => r.id, "expire" => true}, scheduled_at: expires))

      url =
        case link(key, @export_days * 86_400 - 60, "dsr-#{r.id}.zip") do
          {:ok, %{url: u}} -> u
          _ -> nil
        end

      notify("dsr.export_ready", r, %{download_url: url, download_expires_at: expires})
      notify("dsr.completed", r)
      :ok
    end
  end

  @doc "The 7-day expiry of an access export: deletes the zip."
  @spec expire_export(String.t()) :: :ok
  def expire_export(id) do
    with %Request{export_key: key} = r when is_binary(key) <- Repo.get(Request, id) do
      _ = Storage.delete(key)
      update!(r, export_key: nil)
    end

    :ok
  end

  @doc """
  After a restore (06 §5.6.3 Backups): every erase request since `since` (in `env_id`, or every env for nil)
  runs again from subject resolution. Returns how many.
  """
  @spec reapply(DateTime.t(), String.t() | nil) :: {:ok, non_neg_integer()}
  def reapply(%DateTime{} = since, env_id \\ nil) do
    q =
      from(r in Request,
        where: r.type == "erase" and r.requested_at > ^since and r.status != "canceled"
      )

    q = if env_id, do: from(r in q, where: r.env_id == ^env_id), else: q
    ids = Repo.all(from(r in q, select: r.id))

    for id <- ids do
      Repo.delete_all(from(t in Task, where: t.dsr_id == ^id))

      Repo.update_all(from(r in Request, where: r.id == ^id),
        set: [status: "received", logically_done_at: nil, completed_at: nil, error: nil]
      )

      insert_job(ResolveSubject.new(%{"dsr_id" => id}))
    end

    {:ok, length(ids)}
  end

  @doc "`Jobs.UserDeleted`: the person's `usr_` ids and app user id, for the `users.deleted` hook."
  @spec deleted_users(String.t()) :: {:ok, Request.t(), [{String.t(), String.t() | nil}]} | :none
  def deleted_users(id) do
    with %Request{type: "erase", status: s} = r when s in ~w(logically_complete complete) <-
           Repo.get(Request, id),
         {:ok, set} <- subject_set(r) do
      app = List.first(set.app_user_ids)
      {:ok, r, for(u <- set.user_ids, do: {u, app})}
    else
      _ -> :none
    end
  end

  @doc """
  Retention of `dsr_records` (06 §5.5.1, `PurgeAppData`): deletes requests older than `cutoff` in `env_id` (or
  every env but `except`), with their tasks, suppressions and objects. Returns how many.
  """
  @spec purge({:env, String.t()} | {:except, [String.t()]}, DateTime.t()) :: non_neg_integer()
  def purge(scope, cutoff) do
    # standing suppressions are permanent until withdrawn (06 §5.6.5): never purged while active
    q =
      from(r in Request,
        where: r.requested_at < ^cutoff,
        where: r.type not in ^@standing or r.status == "canceled",
        limit: 1_000
      )

    q =
      case scope do
        {:env, env} -> from(r in q, where: r.env_id == ^env)
        {:except, envs} -> from(r in q, where: r.env_id not in ^envs)
      end

    rows = Repo.all(q)

    for r <- rows do
      for k <- [r.resolved_set_key, r.report_key, html_key(r.report_key), r.export_key],
          is_binary(k),
          do: Storage.delete(k)

      Suppression.remove(r.env_id, r.id)
      Repo.delete_all(from(t in Task, where: t.dsr_id == ^r.id))
      Repo.delete_all(from(x in Request, where: x.id == ^r.id))
    end

    length(rows)
  end

  # -- subject sets, reports, helpers

  @doc "The resolved subject set of a request (decrypted from object storage)."
  @spec subject_set(Request.t()) :: {:ok, Subject.t()} | {:error, Error.t()}
  def subject_set(%Request{resolved_set_key: nil}),
    do: {:error, Error.new(:not_found, "subject not resolved yet")}

  def subject_set(%Request{resolved_set_key: key, id: id}) do
    with {:ok, ct} <- get_object(key),
         {:ok, json} <- Ket.Vault.decrypt(ct, "dsr-set:" <> id) |> vault() do
      Subject.decode(json)
    end
  end

  defp get_object(key) do
    case Storage.get(key) do
      {:ok, _} = ok -> ok
      {:error, _} -> {:error, Error.new(:unavailable, "subject set unreadable")}
    end
  end

  defp store_set(r, set) do
    key = Storage.key(scope(r.env_id), "dsr", r.id, "json", r.requested_at)

    with {:ok, ct} <- encrypt(Subject.encode(set), "dsr-set:" <> r.id),
         {:ok, _} <- put(key, ct),
         do: {:ok, key}
  end

  defp put(key, data) do
    case Storage.put(key, data) do
      {:ok, _} = ok -> ok
      {:error, _} -> {:error, Error.new(:unavailable, "object storage unavailable")}
    end
  end

  defp encrypt(plain, aad) do
    case Ket.Vault.encrypt(plain, aad) do
      {:ok, ct, _kid} ->
        {:ok, ct}

      {:error, _} ->
        {:error, Error.new(:unavailable, "encryption keys unavailable (KET_ENCRYPTION_KEYS)")}
    end
  end

  defp decrypt(%Request{subject_value: ct, id: id}),
    do: ct |> Ket.Vault.decrypt("dsr:" <> id) |> vault()

  defp vault({:ok, v}), do: {:ok, v}
  defp vault(_), do: {:error, Error.new(:unavailable, "encrypted value unreadable")}

  defp write_report(r) do
    tasks = tasks(r.id)

    report = %{
      dsr_id: r.id,
      env_id: r.env_id,
      type: r.type,
      status: r.status,
      reference: r.reference,
      requested_at: r.requested_at,
      deadline_at: r.deadline_at,
      logically_done_at: r.logically_done_at,
      completed_at: r.completed_at,
      stores:
        for(
          t <- tasks,
          do: %{
            store: t.store,
            state: t.state,
            rows_affected: t.rows_affected,
            batch_id: t.batch_id
          }
        ),
      exempt: for({t, {:exempt, why}} <- CH.headers(), do: %{table: t, reason: why}),
      destinations: destinations(r.env_id),
      backups:
        "Backups cannot be edited: run compliance.reapply_erasures after a restore; the backup retention bounds " <>
          "how long erased data survives in backups."
    }

    key = Storage.key(scope(r.env_id), "dsr-reports", r.id, "json", r.requested_at)

    with {:ok, _} <- put(key, Jason.encode!(report, pretty: true)),
         {:ok, _} <- put(html_key(key), report_html(report)) do
      update!(r, report_key: key)
    else
      _ ->
        Logger.warning("ket dsr: report of #{r.id} not stored")
        r
    end
  end

  defp html_key(nil), do: nil
  defp html_key(key), do: String.replace_suffix(key, ".json", ".html")

  # downstream copies are outside Ket's reach (06 §5.6.3): the report names where data went
  defp destinations(env_id) do
    case Ket.Tenancy.get_environment(env_id) do
      nil ->
        []

      env ->
        org = Ket.Tenancy.get_project(env.project_id).org_id

        for e <- Ket.Webhooks.list_endpoints(%{org_id: org, env_id: env_id}),
            do: %{kind: "webhook", url: e.url, enabled: e.enabled}
    end
  end

  defp report_html(rep) do
    rows =
      Enum.map_join(rep.stores, "", fn s ->
        "<tr><td>#{esc(s.store)}</td><td>#{esc(s.state)}</td><td>#{s.rows_affected || 0}</td></tr>"
      end)

    exempt = Enum.map_join(rep.exempt, "", &"<li>#{esc(&1.table)}: #{esc(&1.reason)}</li>")
    dest = Enum.map_join(rep.destinations, "", &"<li>#{esc(&1.url)}</li>")

    """
    <!doctype html><html><head><meta charset="utf-8"><title>Data subject request #{esc(rep.dsr_id)}</title></head>
    <body><h1>Data subject request #{esc(rep.dsr_id)}</h1>
    <p>Type #{esc(rep.type)}, status #{esc(rep.status)}, requested #{rep.requested_at}, completed #{rep.completed_at}.</p>
    <h2>Stores</h2><table border="1" cellpadding="4"><tr><th>Store</th><th>State</th><th>Rows</th></tr>#{rows}</table>
    <h2>Kept (no recoverable identifier)</h2><ul>#{exempt}</ul>
    <h2>Destinations data may have been sent to</h2><ul>#{dest}</ul>
    <p>#{esc(rep.backups)}</p></body></html>
    """
  end

  defp esc(nil), do: ""

  defp esc(s),
    do:
      s
      |> to_string()
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")

  defp restrict(r, on) do
    with {:ok, set} <- subject_set(r), do: restrict(r, on, set)
  end

  defp restrict(_r, on, set) do
    for m <- Registry.stores(), function_exported?(m, :restrict, 2), do: m.restrict(set, on)
    :ok
  end

  # an empty set (an email nobody has) must not report the person as erased or exported
  defp found(set) do
    if Subject.empty?(set),
      do: {:error, Error.new(:not_found, "no data found for the subject")},
      else: :ok
  end

  defp fail(r, why) do
    r = update!(r, status: "failed", error: String.slice(why, 0, 500))
    notify("dsr.failed", r)
    :ok
  end

  defp update!(r, fields), do: r |> Ecto.Changeset.change(fields) |> Repo.update!()

  @doc "The webhook / Op view of a request (no subject value)."
  @spec object(Request.t()) :: map()
  def object(%Request{} = r) do
    %{
      id: r.id,
      type: r.type,
      status: r.status,
      subject_kind: r.subject_kind,
      reference: r.reference,
      region: r.region,
      jurisdiction: r.jurisdiction,
      submission_id: r.submission_id,
      requested_by: r.requested_by,
      requested_at: r.requested_at,
      deadline_at: r.deadline_at,
      logically_done_at: r.logically_done_at,
      completed_at: r.completed_at,
      error: r.error
    }
  end

  defp notify(type, r, extra \\ %{}) do
    if Oban.whereis(Oban) != nil,
      do: Ket.Webhooks.enqueue(type, r.env_id, @system, Map.merge(object(r), extra))

    if type == "dsr.completed", do: progress(r, "completed")
    :ok
  end

  # a request from a data request form: its submission writes to the requester (`Ket.DataRequests`, which depends on
  # Compliance, so the job is named, not called)
  defp progress(%Request{submission_id: "dss_" <> _} = r, event),
    do:
      insert_job(
        Oban.Job.new(%{"dsr_id" => r.id, "event" => event},
          worker: "Ket.DataRequests.Jobs.Progress",
          queue: :default,
          max_attempts: 10
        )
      )

  defp progress(_r, _event), do: :ok

  defp insert_job(changeset) do
    # every node with an app DB runs Oban (`Ket.Jobs`); only tests run without one
    if Oban.whereis(Oban) != nil, do: {:ok, _} = Oban.insert(changeset)
    :ok
  end

  defp scope(env_id) do
    env = Ket.Tenancy.get_environment(env_id)

    %{
      org_id: Ket.Tenancy.get_project(env.project_id).org_id,
      project_id: env.project_id,
      env_id: env_id
    }
  end

  defp ms(%DateTime{} = t), do: DateTime.to_unix(t, :millisecond)

  defp message(%Error{message: m}), do: m
  defp message(other), do: inspect(other)

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}
end
