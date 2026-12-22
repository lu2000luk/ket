defmodule Ket.AdSpend do
  @moduledoc """
  Ad spend sources (22 §9, R-41/R-41b, #422): where an environment's ad spend comes from and the `ad_spend`
  analytics table it lands in.

    * **Sources** (`Ket.AdSpend.Source`, `ads_`): `integration` (an install of `google_ads`, `meta_ads` or
      `linkedin_ads`, `Ket.Integrations.AdSpend`), `upload`, `sheet`, `script`, `object_store` (files in S3, R2,
      GCS or Azure Blob, `Ket.AdSpend.Bucket`, credentials sealed in the vault) and `table` (an analytics table
      or view read through the SQL editor, `Ket.AdSpend.Table`).
    * **Test mapping** (`test_mapping/2`, `Ket.AdSpend.MappingPreview`): a column map against an uploaded file,
      the sheet URL, the newest object-store file or the table, normalized without writing.
    * **Sync** (`Ket.AdSpend.Sync`): API and sheet sources sync every `schedule_hours` (the 15-minute tick
      `Ket.AdSpend.Jobs.Schedule`) over the restatement window `[last_synced_day − restatement_days, today]`, so
      restated days replace earlier rows; `backfill/4` runs month windows with resume. Runs are `isr_` rows of
      `ad_spend_runs` (`Ket.AdSpend.Run`) with their own cursors until the import framework (#243) absorbs them.
    * **Script sources** run on the script's own cron job (`schedules.cron`, `Ket.Scripts.Schedules`, until jobs
      as crons, #367): `sync/3` runs the named job now; the script writes with `upsert/4` (bridge Op
      `ad_spend.upsert`) and keeps `script_state` (`get_state/2`, `set_state/3`, a `Ket.Vault` envelope).
    * **Rows** (`Ket.AdSpend.Rows`, `Ket.AdSpend.Files`, `Ket.AdSpend.Store`): validation, FX to the env's
      reporting currency at import (`recompute_fx/2` rewrites it), CSV/XLSX with column maps and presets.
    * **Daily job** (`Ket.AdSpend.Jobs.Daily`): token refresh of the installs
      (`Ket.Integrations.AdSpend.refresh_tokens/1`), version sunsets (`check_versions/1`: `degraded` 30 days
      before, `ad_spend.api_version_sunsetting` once, and sources on a version a release dropped repinned to the
      default with a `repin` run), old runs pruned.

  Webhook events: `ad_spend.sync_failed`, `ad_spend.source_degraded`, `ad_spend.api_version_sunsetting` (env)
  and `ad_spend.token_refresh_failed` (org, from the installs). Alert metric `ad_spend.freshness_hours`
  (`freshness/2`).
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Analytics,
      Ket.Config,
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Insights,
      Ket.Integrations,
      Ket.ObjectStore,
      Ket.Query,
      Ket.Repo,
      Ket.Revenue,
      Ket.Scripts,
      Ket.Types.JSON,
      Ket.Vault,
      Ket.Webhooks
    ],
    exports: [
      Audit,
      Bucket,
      CampaignMap,
      Diagnose,
      Explorer,
      Files,
      Fixes,
      Goals,
      Mapping,
      MappingPreview,
      Report,
      Roas,
      Rows,
      Run,
      Settings,
      Source,
      Store,
      Table,
      Templates,
      Jobs.Daily,
      Jobs.Run,
      Jobs.Schedule
    ]

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Error, Repo, Webhooks}

  alias Ket.AdSpend.{
    Bucket,
    Files,
    MappingPreview,
    Rows,
    Run,
    Source,
    Store,
    Sync,
    Table,
    Templates
  }

  alias Ket.AdSpend.Jobs.{Daily, Schedule}
  alias Ket.AdSpend.Jobs.Run, as: RunJob
  alias Ket.Integrations.AdSpend, as: Kinds
  alias Ket.Integrations.AdSpend.Versions
  alias Ket.Repo.Page

  @type target :: %{
          required(:org_id) => String.t(),
          required(:project_id) => String.t(),
          required(:env_id) => String.t(),
          optional(atom()) => term()
        }

  @upsert_max 10_000
  @state_max 16_384
  @run_days 90
  @backfill_months %{"google_ads" => 37, "meta_ads" => 37, "linkedin_ads" => 24}
  @system %Actor{kind: :system, id: "system"}
  @scheduled ~w(integration sheet object_store table)
  @mappable ~w(upload sheet object_store table)
  @preview_days 90

  @doc "Oban queue and crons (`Ket.Application.jobs/0`)."
  def jobs, do: [queues: [ad_spend: 3], crontab: [Schedule.cron(), Daily.cron()]]

  # --- sources ------------------------------------------------------------------------------------------------------

  @doc "A page of the env's sources by name (`limit`, `after`, `q` on name and platform, `kind`)."
  @spec page(target(), keyword()) :: {:ok, {[Source.t()], String.t() | nil}} | {:error, Error.t()}
  def page(target, opts) do
    q = from(s in Source, where: s.env_id == ^target.env_id)
    q = if opts[:kind], do: from(s in q, where: s.kind == ^opts[:kind]), else: q

    q =
      case opts[:q] do
        s when is_binary(s) and s != "" ->
          like = "%" <> String.replace(String.downcase(s), ~r/[%_\\]/, "") <> "%"

          from(x in q,
            where: like(fragment("lower(?)", x.name), ^like) or like(x.platform, ^like)
          )

        _ ->
          q
      end

    Page.query(q, [asc: :name, asc: :id], opts[:limit], opts[:after])
  end

  @doc "The env's sources made from a template of the pack: `%{template_id => Source}` (the oldest per template)."
  @spec by_template(target()) :: %{String.t() => Source.t()}
  def by_template(target) do
    from(s in Source,
      where: s.env_id == ^target.env_id and not is_nil(s.template),
      order_by: [desc: s.inserted_at, desc: s.id]
    )
    |> Repo.all()
    |> Map.new(&{&1.template, &1})
  end

  @doc "One source by `ads_` id or name in the env, or `not_found`."
  @spec get(target(), String.t()) :: {:ok, Source.t()} | {:error, Error.t()}
  def get(target, ref) do
    row =
      case Ket.ID.decode(ref, "ads") do
        {:ok, _} -> Repo.get_by(Source, id: ref, env_id: target.env_id)
        :error -> Repo.get_by(Source, name: ref, env_id: target.env_id)
      end

    if row,
      do: {:ok, row},
      else: {:error, Error.new(:not_found, "no spend source #{inspect(ref)}")}
  end

  @doc """
  Creates a source. `attrs` (string keys): `name`, `kind`, and per kind `integration` (install id or name, with
  `accounts`, `level`, `api_version` defaulting to the kind's, `conversions`), `url` and `column_map` (sheet),
  `script` and `job` (script), `column_map` (upload), `file` and `credentials` (object_store), `table` and
  `column_map` (table); `platform` defaults to the install's kind, else the column map's preset, else `other`.
  `template` (a `Ket.AdSpend.Templates` id) makes a script source of the pack: kind, name, platform, script and
  job default to the template's (`name`, if given, must be its id).
  """
  @spec create(target(), map(), String.t()) :: {:ok, Source.t()} | {:error, Error.t()}
  def create(target, %{"template" => id} = attrs, created_by) when is_binary(id) do
    with {:ok, t} <- Templates.get(id),
         :ok <- template_kind(attrs["kind"]),
         :ok <- template_name(attrs["name"], t.id),
         do: insert(target, Templates.source_attrs(t, attrs), created_by)
  end

  def create(target, attrs, created_by),
    do: insert(target, Map.delete(attrs, "template"), created_by)

  defp template_kind(k) when k in [nil, "script"], do: :ok

  defp template_kind(_k),
    do: {:error, Error.new(:invalid_input, "a template source is of kind script")}

  # the template's script writes with `SOURCE = "<template id>"`: another name would never get rows
  defp template_name(n, id) when n in [nil, id], do: :ok

  defp template_name(_n, id),
    do: {:error, Error.new(:invalid_input, "a #{id} template source is named #{id}")}

  defp insert(target, attrs, created_by) do
    kind = attrs["kind"]
    attrs = Map.put_new_lazy(attrs, "platform", fn -> default_platform(attrs["column_map"]) end)
    id = Ket.ID.generate("ads")

    with :ok <- creatable(kind),
         :ok <- check_map(attrs["column_map"], kind),
         {:ok, extra} <- kind_attrs(target, kind, attrs, nil),
         {:ok, sealed} <- credentials_attrs(id, kind, extra[:file], attrs, nil) do
      extra = extra ++ sealed

      %Source{
        id: id,
        org_id: target.org_id,
        project_id: target.project_id,
        env_id: target.env_id,
        kind: kind,
        created_by: created_by
      }
      |> Ecto.Changeset.change(extra)
      |> Source.changeset(Map.merge(attrs, Map.new(extra, fn {k, v} -> {to_string(k), v} end)))
      |> Ecto.Changeset.put_change(
        :next_sync_at,
        if(kind in @scheduled, do: DateTime.utc_now())
      )
      |> Repo.insert()
      |> changeset_error()
    end
  end

  defp default_platform(%{"preset" => p}) when is_binary(p), do: p
  defp default_platform(_), do: "other"

  defp creatable(k) when k in ~w(integration upload sheet script object_store table), do: :ok

  defp creatable(_),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "kind must be integration, upload, sheet, object_store, table or script"
       )}

  defp kind_attrs(target, "integration", attrs, current) do
    ref = attrs["integration"] || (current && current.integration_id)

    with {:ok, ref} <- required(ref, "integration"),
         {:ok, inst} <- Kinds.resolve(target, ref),
         version =
           attrs["api_version"] || (current && current.api_version) || Versions.default(inst.kind),
         :ok <- supported(inst.kind, version),
         :ok <- conversions(inst.kind, attrs["conversions"]) do
      {:ok, [integration_id: inst.id, api_version: version, platform: inst.kind]}
    end
  end

  defp kind_attrs(_target, "sheet", attrs, current) do
    with {:ok, _} <- required(attrs["url"] || (current && current.url), "url"), do: {:ok, []}
  end

  defp kind_attrs(_target, "script", attrs, current) do
    with {:ok, _} <- required(attrs["script"] || (current && current.script), "script"),
         {:ok, _} <- required(attrs["job"] || (current && current.job), "job"),
         do: {:ok, []}
  end

  defp kind_attrs(_target, "object_store", attrs, current) do
    case Bucket.validate(attrs["file"] || (current && current.file)) do
      {:ok, file} -> {:ok, [file: file]}
      {:error, msg} -> {:error, Error.new(:invalid_input, msg)}
    end
  end

  defp kind_attrs(_target, "table", attrs, current) do
    ref = attrs["table"] || (current && current.table_ref)
    map = attrs["column_map"] || (current && current.column_map) || %{}

    with :ok <- invalid(Table.validate_ref(ref)),
         :ok <- invalid(Table.validate_fields(map["fields"] || %{})),
         do: {:ok, [table_ref: ref]}
  end

  defp kind_attrs(_target, _kind, _attrs, _current), do: {:ok, []}

  defp invalid(:ok), do: :ok
  defp invalid({:error, msg}), do: {:error, Error.new(:invalid_input, msg)}

  # an object-store source's credentials, sealed under its id (required on create, replaced when given)
  defp credentials_attrs(id, "object_store", file, attrs, current) do
    case attrs["credentials"] do
      nil when current != nil ->
        {:ok, []}

      creds ->
        with :ok <- invalid(Bucket.validate_credentials(file["provider"], creds)),
             do: seal_credentials(id, creds)
    end
  end

  defp credentials_attrs(_id, _kind, _file, _attrs, _current), do: {:ok, []}

  defp seal_credentials(id, creds) do
    case Ket.Vault.encrypt(Jason.encode!(creds), creds_aad(id)) do
      {:ok, enc, kid} -> {:ok, [credentials_enc: enc, credentials_kid: kid]}
      {:error, _} -> {:error, Error.new(:unavailable, "no vault key to seal the credentials")}
    end
  end

  defp creds_aad(id), do: "ad_spend_sources:credentials:" <> id

  @doc false
  # an object-store source's credentials in clear (for its runs and test_mapping)
  def credentials(%Source{credentials_enc: nil}),
    do: {:error, Error.new(:invalid_input, "the source has no credentials")}

  def credentials(%Source{} = s) do
    case Ket.Vault.decrypt(s.credentials_enc, creds_aad(s.id)) do
      {:ok, json} -> {:ok, Jason.decode!(json)}
      _ -> {:error, Error.new(:unavailable, "the credentials cannot be decrypted (key missing)")}
    end
  end

  defp required(v, _name) when is_binary(v) and v != "", do: {:ok, v}

  defp required(_v, name),
    do: {:error, Error.new(:invalid_input, "#{name} is required for this kind")}

  defp supported(kind, version) do
    if Versions.supported?(kind, version),
      do: :ok,
      else:
        {:error,
         Error.new(:invalid_input, "#{kind} does not support API version #{inspect(version)}", %{
           supported: Versions.get(kind)[:supported]
         })}
  end

  @conversion_keys %{
    "meta_ads" => ~w(action_types action_attribution_windows use_unified_attribution_setting),
    "google_ads" => ~w(metric conversion_actions),
    "linkedin_ads" => ~w(conversion_ids)
  }

  defp conversions(_kind, nil), do: :ok

  defp conversions(kind, c) when is_map(c) do
    case Map.keys(c) -- (@conversion_keys[kind] || []) do
      [] ->
        if kind == "google_ads" and c["metric"] not in [nil, "conversions", "all_conversions"],
          do:
            {:error,
             Error.new(:invalid_input, "conversions.metric: conversions or all_conversions")},
          else: :ok

      extra ->
        {:error,
         Error.new(
           :invalid_input,
           "#{kind} conversions take #{Enum.join(@conversion_keys[kind], ", ")}",
           %{
             unknown: extra
           }
         )}
    end
  end

  defp conversions(_kind, _c),
    do: {:error, Error.new(:invalid_input, "conversions must be an object")}

  defp check_map(nil, _kind), do: :ok

  defp check_map(m, kind) do
    case Files.validate_map(m, kind) do
      :ok -> :ok
      {:error, msg} -> {:error, Error.new(:invalid_input, msg)}
    end
  end

  @doc "Updates a source's settings (the same keys as `create/3` but `kind`); returns `{:ok, {old, new}}`."
  @spec update(target(), String.t(), map()) ::
          {:ok, {Source.t(), Source.t()}} | {:error, Error.t()}
  def update(target, ref, attrs) do
    with {:ok, s} <- get(target, ref),
         :ok <- check_map(attrs["column_map"], s.kind),
         {:ok, extra} <- update_kind(target, s, attrs),
         {:ok, sealed} <-
           credentials_attrs(s.id, s.kind, extra[:file] || s.file, attrs, s),
         {:ok, new} <-
           s
           |> Ecto.Changeset.change(extra ++ sealed)
           |> Source.changeset(
             Map.drop(
               attrs,
               if(s.kind == "integration",
                 do: ["kind", "platform", "template"],
                 else: ["kind", "template"]
               )
             )
           )
           |> Repo.update()
           |> changeset_error(),
         do: {:ok, {s, new}}
  end

  defp update_kind(target, %Source{kind: "integration"} = s, attrs) do
    if Map.has_key?(attrs, "integration") or Map.has_key?(attrs, "api_version") or
         Map.has_key?(attrs, "conversions"),
       do: kind_attrs(target, "integration", attrs, s),
       else: {:ok, []}
  end

  defp update_kind(target, s, attrs), do: kind_attrs(target, s.kind, attrs, s)

  @doc "Deletes a source and its runs; its spend rows stay unless `purge` (all its dates deleted)."
  @spec delete(target(), String.t(), boolean()) :: {:ok, Source.t()} | {:error, Error.t()}
  def delete(target, ref, purge \\ false) do
    with {:ok, s} <- get(target, ref),
         :ok <-
           if(purge,
             do: Store.delete_range(s.env_id, s.id, ~D[1970-01-01], ~D[2999-12-31]),
             else: :ok
           ) do
      Repo.delete_all(from(r in Run, where: r.source_id == ^s.id))
      Repo.delete(s)
    end
  end

  defp changeset_error({:ok, v}), do: {:ok, v}
  defp changeset_error({:error, %Ecto.Changeset{} = cs}), do: {:error, Error.from_changeset(cs)}
  defp changeset_error(other), do: other

  # --- runs ---------------------------------------------------------------------------------------------------------

  @doc """
  Starts a `sync` of a source: an `integration` or `sheet` source gets a run and its job (`conflict` while one
  runs); a `script` source runs its cron job now (`Ket.Scripts.Schedules.run_now/3`).
  """
  @spec sync(target(), String.t(), String.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def sync(target, ref, created_by) do
    with {:ok, s} <- get(target, ref) do
      case s.kind do
        k when k in @scheduled ->
          start_run(s, "sync", %{}, created_by)

        "script" ->
          Sync.run_script(s, created_by)

        k ->
          {:error, Error.new(:invalid_input, "a #{k} source does not sync; upload files to it")}
      end
    end
  end

  @doc """
  Starts a `backfill` of an integration source from `from` to `to` (month windows, at most 37 months back for
  Google and Meta, 24 for LinkedIn), or resumes failed backfill run `resume` from its cursor.
  """
  @spec backfill(target(), String.t(), map(), String.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def backfill(target, ref, params, created_by) do
    with {:ok, s} <- get(target, ref),
         :ok <- backfillable(s) do
      case params["resume"] do
        id when is_binary(id) -> resume(s, id)
        _ -> new_backfill(s, params, created_by)
      end
    end
  end

  defp backfillable(%Source{kind: "integration"}), do: :ok

  defp backfillable(_s),
    do: {:error, Error.new(:invalid_input, "only integration sources backfill")}

  defp new_backfill(s, params, created_by) do
    today = Date.utc_today()
    months = @backfill_months[s.platform] || 24
    earliest = today |> Date.beginning_of_month() |> Date.shift(month: -(months - 1))

    with {:ok, from} <- day(params["from"], "from"),
         {:ok, to} <- day(params["to"] || Date.to_iso8601(today), "to") do
      cond do
        Date.after?(from, to) ->
          {:error, Error.new(:invalid_input, "from must be on or before to")}

        Date.before?(from, earliest) ->
          {:error,
           Error.new(
             :invalid_input,
             "#{s.platform} keeps #{months} months: from must be on or after #{earliest}"
           )}

        true ->
          start_run(
            s,
            "backfill",
            %{"from" => Date.to_iso8601(from), "to" => Date.to_iso8601(to)},
            created_by,
            %{"next" => Date.to_iso8601(from)}
          )
      end
    end
  end

  defp resume(s, id) do
    with %Run{kind: "backfill", status: st} = run when st in ~w(error cancelled partial) <-
           Repo.get_by(Run, id: id, source_id: s.id) || :none,
         :ok <- idle(s) do
      run =
        run
        |> Ecto.Changeset.change(status: "running", error: nil, finished_at: nil)
        |> Repo.update!()

      enqueue(run)
    else
      %Run{} -> {:error, Error.new(:conflict, "only a failed or cancelled backfill resumes")}
      {:error, _} = e -> e
      :none -> {:error, Error.new(:not_found, "no backfill run #{inspect(id)} of this source")}
    end
  end

  defp day(%Date{} = d, _name), do: {:ok, d}

  defp day(s, name) when is_binary(s) do
    case Date.from_iso8601(s) do
      {:ok, d} -> {:ok, d}
      _ -> {:error, Error.new(:invalid_input, "#{name} must be YYYY-MM-DD")}
    end
  end

  defp day(_s, name), do: {:error, Error.new(:invalid_input, "#{name} is required (YYYY-MM-DD)")}

  @doc false
  def start_run(s, kind, params, created_by, cursor \\ %{}) do
    with :ok <- idle(s) do
      %Run{
        source_id: s.id,
        env_id: s.env_id,
        kind: kind,
        status: "running",
        params: params,
        cursor: cursor,
        created_by: created_by,
        started_at: DateTime.utc_now()
      }
      |> Repo.insert!()
      |> enqueue()
    end
  end

  defp enqueue(run) do
    {:ok, job} = Oban.insert(RunJob.new(%{run_id: run.id}))
    {:ok, run |> Ecto.Changeset.change(job_id: job.id) |> Repo.update!()}
  end

  defp idle(s) do
    if Repo.exists?(
         from(r in Run,
           where:
             r.source_id == ^s.id and r.status == "running" and r.kind in ["sync", "backfill"]
         )
       ),
       do: {:error, Error.new(:conflict, "a sync or backfill of this source is running")},
       else: :ok
  end

  @doc "Runs run `run_id` (the job)."
  @spec perform_run(String.t()) :: :ok
  def perform_run(run_id), do: Sync.perform(run_id)

  @doc "A page of a source's runs, newest first."
  @spec runs(target(), String.t(), keyword()) ::
          {:ok, {[Run.t()], String.t() | nil}} | {:error, Error.t()}
  def runs(target, ref, opts) do
    with {:ok, s} <- get(target, ref) do
      Page.query(
        from(r in Run, where: r.source_id == ^s.id),
        [desc: :started_at, desc: :id],
        opts[:limit],
        opts[:after]
      )
    end
  end

  @doc "The newest run of each source id."
  @spec last_runs([String.t()]) :: %{String.t() => Run.t()}
  def last_runs([]), do: %{}

  def last_runs(ids) do
    from(r in Run, where: r.source_id in ^ids, order_by: [desc: r.started_at])
    |> Repo.all()
    |> Enum.reduce(%{}, fn r, acc -> Map.put_new(acc, r.source_id, r) end)
  end

  @doc false
  def record_run(s, kind, status, params, stats, error, created_by) do
    now = DateTime.utc_now()

    Repo.insert!(%Run{
      source_id: s.id,
      env_id: s.env_id,
      kind: kind,
      status: status,
      params: params,
      stats: stats,
      error: error,
      created_by: created_by,
      started_at: now,
      finished_at: now
    })
  end

  # --- rows ---------------------------------------------------------------------------------------------------------

  @doc """
  Writes `rows` (string-keyed maps, 22 §9.4) to source `ref`: validated, converted to the reporting currency,
  replacing same-key rows; with `replace_dates` also the source's other rows of those dates. At most #{@upsert_max}
  rows. `{:ok, %{written, rejected}}`.
  """
  @spec upsert(target(), String.t(), [map()], boolean()) :: {:ok, map()} | {:error, Error.t()}
  def upsert(target, ref, rows, replace_dates \\ false) do
    with {:ok, s} <- get(target, ref),
         :ok <- max_rows(rows),
         {ok, rejected} = Rows.normalize(rows, defaults(s), Rows.fx(s.env_id)),
         {:ok, n} <- Store.write(s.env_id, s.id, ok, if(replace_dates, do: :dates, else: :add)) do
      touch(s, ok)
      {:ok, %{written: n, rejected: rejected}}
    end
  end

  defp max_rows(rows) when is_list(rows) and length(rows) <= @upsert_max, do: :ok

  defp max_rows(_rows),
    do: {:error, Error.new(:payload_too_large, "at most #{@upsert_max} rows per call")}

  @doc false
  def defaults(s), do: %{platform: s.platform, currency: s.currency, level: s.level}

  # a successful write: last success, freshness, the newest day (status ok unless degraded by a sunset)
  @doc false
  def touch(s, rows) do
    now = DateTime.utc_now()
    newest = rows |> Enum.map(& &1.date) |> Enum.max(Date, fn -> nil end)
    last = Enum.max([s.last_synced_day, newest] |> Enum.reject(&is_nil/1), Date, fn -> nil end)

    status =
      if s.status == "degraded" and s.status_reason != nil and sunsetting?(s),
        do: "degraded",
        else: "ok"

    s
    |> Ecto.Changeset.change(
      last_sync_at: now,
      last_success_at: now,
      last_synced_day: last,
      failures: 0,
      last_error: nil,
      status: status,
      status_reason: if(status == "ok", do: nil, else: s.status_reason)
    )
    |> Repo.update!()
  end

  # an integration source's platform is its install's kind
  defp sunsetting?(s),
    do:
      s.kind == "integration" and
        Versions.sunsetting?(s.platform, s.api_version, Date.utc_today())

  @doc """
  Imports an uploaded CSV/XLSX file (`content`, ≤ 50 MiB) into source `ref` with its column map (or `column_map`
  given here): an `upload` run with row results (`written`, `rejected` with the file line and reason).
  `replace_dates` (default true) replaces the source's rows of the file's dates.
  """
  @spec upload(target(), String.t(), binary(), map(), String.t()) ::
          {:ok, Run.t()} | {:error, Error.t()}
  def upload(target, ref, content, opts, created_by) do
    map = opts["column_map"] || %{}

    with {:ok, s} <- get(target, ref),
         :ok <- check_map(opts["column_map"], s.kind),
         map = if(map == %{}, do: s.column_map, else: map),
         {:ok, rows, bad} <- read(content, map),
         {ok, rejected} = Rows.normalize(rows, defaults(s), Rows.fx(s.env_id)),
         replace = if(opts["replace_dates"] == false, do: :add, else: :dates),
         {:ok, n} <- Store.write(s.env_id, s.id, ok, replace) do
      if ok != [], do: touch(s, ok)
      rejected = Enum.map(rejected, &%{line: Enum.at(rows, &1.index)["_line"], reason: &1.reason})
      stats = upload_stats(content, rows, ok, bad, rejected, n)
      status = if bad ++ rejected == [], do: "ok", else: "partial"
      params = %{"format" => to_string(Files.format(content))}
      {:ok, record_run(s, "upload", status, params, stats, nil, created_by)}
    end
  end

  defp upload_stats(content, rows, ok, bad, rejected, written) do
    dates = Enum.map(ok, & &1.date)

    %{
      "rows_read" => length(rows) + length(bad),
      "written" => written,
      "rejected" => length(bad) + length(rejected),
      "errors" => Enum.take(bad ++ rejected, 100),
      "from" => dates |> Enum.min(Date, fn -> nil end) |> iso(),
      "to" => dates |> Enum.max(Date, fn -> nil end) |> iso(),
      "bytes" => byte_size(content)
    }
  end

  defp read(content, map) do
    case Files.read(content, map) do
      {:ok, rows, bad} -> {:ok, rows, bad}
      {:error, msg} -> {:error, Error.new(:invalid_input, msg)}
    end
  end

  defp iso(nil), do: nil
  defp iso(d), do: Date.to_iso8601(d)

  # --- test mapping -------------------------------------------------------------------------------------------------

  @doc """
  The test-mapping preview (22 §9.6, `Ket.AdSpend.MappingPreview.preview/4`) of a column map, writing nothing. `params`
  (string keys): `source` (a saved source, id or name; its settings are the defaults of the rest), `kind`,
  `column_map`, `content` (file bytes; any kind) with `format`, `url` (sheet), `file` and `credentials` (object
  store: the newest matching file), `table` (the last #{@preview_days} days of it), `currency`, `platform`,
  `level`. The result names its `input` (`upload`, `sheet`, `object_store`, `table`) and `file` (the object key).
  """
  @spec test_mapping(target(), map()) :: {:ok, map()} | {:error, Error.t()}
  def test_mapping(target, params) do
    with {:ok, s} <- draft(target, params),
         :ok <- check_map(params["column_map"], s.kind),
         s = if(params["column_map"], do: %{s | column_map: params["column_map"]}, else: s),
         {:ok, read, extra} <- mapping_input(s, params) do
      {:ok, MappingPreview.preview(read, defaults(s), Rows.fx(s.env_id), extra)}
    end
  end

  # the saved source with the given settings over it, or a new one (never stored)
  defp draft(target, %{"source" => ref} = params) when is_binary(ref) do
    with {:ok, s} <- get(target, ref), do: overlay(target, s, params)
  end

  defp draft(target, params) do
    kind = params["kind"] || "upload"

    with :ok <- creatable(kind) do
      overlay(
        target,
        %Source{
          id: Ket.ID.generate("ads"),
          org_id: target.org_id,
          project_id: target.project_id,
          env_id: target.env_id,
          kind: kind,
          platform: params["platform"] || default_platform(params["column_map"]),
          level: "campaign",
          column_map: %{},
          cursor: %{}
        },
        params
      )
    end
  end

  defp overlay(target, s, params) do
    s = %{
      s
      | currency: params["currency"] || s.currency,
        platform: params["platform"] || s.platform,
        level: params["level"] || s.level,
        url: params["url"] || s.url
    }

    case s.kind do
      k when k in ~w(object_store table) and not is_map_key(params, "content") ->
        with {:ok, extra} <- kind_attrs(target, k, params, s), do: {:ok, struct(s, extra)}

      _ ->
        {:ok, s}
    end
  end

  defp mapping_input(s, %{"content" => content} = params) when is_binary(content),
    do:
      {:ok, Files.read(content, s.column_map || %{}, params["format"]),
       %{input: "upload", file: nil}}

  defp mapping_input(%Source{kind: k}, _params) when k not in @mappable,
    do:
      {:error,
       Error.new(
         :invalid_input,
         "test_mapping reads a file (content), a sheet, an object store or a table"
       )}

  defp mapping_input(%Source{kind: "upload"}, _params),
    do:
      {:error,
       Error.new(:invalid_input, "an upload source's test_mapping needs the file (content)")}

  defp mapping_input(%Source{kind: "sheet"} = s, _params) do
    with {:ok, body} <- Sync.fetch_url(s.url),
         do: {:ok, Files.read(body, s.column_map || %{}), %{input: "sheet", file: nil}}
  end

  defp mapping_input(%Source{kind: "object_store"} = s, params) do
    with {:ok, creds} <- mapping_creds(s, params),
         {:ok, listed} <- Bucket.list(s.file, creds) do
      listed |> Enum.reject(&(&1.size > Bucket.max_file())) |> newest_file(s, creds)
    end
  end

  defp mapping_input(%Source{kind: "table"} = s, _params) do
    today = Date.utc_today()
    {:ok, Table.fetch(s, Date.add(today, -@preview_days), today), %{input: "table", file: nil}}
  end

  defp newest_file([], s, _creds),
    do:
      {:ok, {:error, "no file under the prefix matches #{inspect(s.file["glob"])}"},
       %{input: "object_store", file: nil}}

  defp newest_file(files, s, creds) do
    %{key: key} = List.last(files)

    with {:ok, body} <- Bucket.get(s.file, creds, key),
         do:
           {:ok, Files.read(body, s.column_map || %{}, Bucket.format(s.file, key)),
            %{input: "object_store", file: key}}
  end

  defp mapping_creds(s, %{"credentials" => c}) when is_map(c) do
    with :ok <- invalid(Bucket.validate_credentials(s.file["provider"], c)), do: {:ok, c}
  end

  defp mapping_creds(s, _params), do: credentials(s)

  @doc "Spend aggregates (`Ket.AdSpend.Store.query/2`); `sources` are ids or names of the env's sources."
  @spec query(target(), map()) :: {:ok, [map()]} | {:error, Error.t()}
  def query(target, q) do
    with {:ok, from} <- day(q[:from], "from"),
         {:ok, to} <- day(q[:to], "to"),
         :ok <- span(from, to),
         {:ok, ids} <- source_ids(target, q[:sources] || []) do
      Store.query(target.env_id, %{from: from, to: to, group_by: q[:group_by] || [], sources: ids})
    end
  end

  defp span(from, to) do
    cond do
      Date.after?(from, to) ->
        {:error, Error.new(:invalid_input, "from must be on or before to")}

      Date.diff(to, from) > 1100 ->
        {:error, Error.new(:invalid_input, "at most 1100 days per query")}

      true ->
        :ok
    end
  end

  defp source_ids(target, refs) do
    Enum.reduce_while(refs, {:ok, []}, fn r, {:ok, acc} ->
      case get(target, r) do
        {:ok, s} -> {:cont, {:ok, acc ++ [s.id]}}
        e -> {:halt, e}
      end
    end)
  end

  @doc "Deletes source `ref`'s rows from `from` to `to`."
  @spec delete_range(target(), String.t(), String.t(), String.t()) ::
          {:ok, Source.t()} | {:error, Error.t()}
  def delete_range(target, ref, from, to) do
    with {:ok, s} <- get(target, ref),
         {:ok, f} <- day(from, "from"),
         {:ok, t} <- day(to, "to"),
         :ok <- span(f, t),
         :ok <- Store.delete_range(s.env_id, s.id, f, t),
         do: {:ok, s}
  end

  @doc """
  Rewrites the reporting-currency columns of the env's spend (all sources, or `ref`) with today's FX table: one
  `recompute_fx` run per source with rows rewritten and rows skipped (no rate).
  """
  @spec recompute_fx(target(), String.t() | nil, String.t()) ::
          {:ok, [Run.t()]} | {:error, Error.t()}
  def recompute_fx(target, ref, created_by) do
    sources =
      case ref do
        nil ->
          {:ok, Repo.all(from(s in Source, where: s.env_id == ^target.env_id, order_by: s.name))}

        r ->
          with {:ok, s} <- get(target, r), do: {:ok, [s]}
      end

    with {:ok, list} <- sources do
      fx = Rows.fx(target.env_id)
      Enum.reduce_while(list, {:ok, []}, &recompute_next(&1, &2, fx, created_by))
    end
  end

  defp recompute_next(s, {:ok, acc}, fx, created_by) do
    case recompute(s, fx, created_by) do
      {:ok, run} -> {:cont, {:ok, acc ++ [run]}}
      e -> {:halt, e}
    end
  end

  # shortcut: reads a source's rows and writes them back with a new version; an UPDATE per currency when
  # sources reach millions of rows
  defp recompute(s, fx, created_by) do
    with {:ok, rows} <- Store.rows(s.env_id, s.id) do
      {new, skipped} = Enum.reduce(rows, {[], 0}, &reconvert(&1, &2, fx))

      with {:ok, n} <- Store.write(s.env_id, s.id, Enum.reverse(new), :add) do
        stats = %{
          "rows" => length(rows),
          "rewritten" => n,
          "skipped" => skipped,
          "reporting" => fx.reporting
        }

        {:ok, record_run(s, "recompute_fx", "ok", %{}, stats, nil, created_by)}
      end
    end
  end

  defp reconvert(r, {acc, skipped}, fx) do
    with {:ok, spend} <- Rows.convert(r.spend_micros, r.currency, fx),
         {:ok, value} <- Rows.convert(r.platform_conversion_value_micros, r.currency, fx) do
      r = %{r | spend_reporting_micros: spend, platform_conversion_value_reporting_micros: value}
      {[r | acc], skipped}
    else
      :missing -> {acc, skipped + 1}
    end
  end

  # --- script state -------------------------------------------------------------------------------------------------

  @doc "The script source's `script_state` (JSON, nil when unset)."
  @spec get_state(target(), String.t()) :: {:ok, term()} | {:error, Error.t()}
  def get_state(target, ref) do
    with {:ok, s} <- get(target, ref),
         :ok <- script(s),
         do: open_state(s)
  end

  defp open_state(%Source{script_state_enc: nil}), do: {:ok, nil}

  defp open_state(s) do
    case Ket.Vault.decrypt(s.script_state_enc, aad(s)) do
      {:ok, json} -> {:ok, Jason.decode!(json)}
      _ -> {:error, Error.new(:unavailable, "the script state cannot be decrypted (key missing)")}
    end
  end

  @doc "Sets the script source's `script_state` (any JSON, at most #{@state_max} bytes encoded; nil clears it)."
  @spec set_state(target(), String.t(), term()) :: {:ok, Source.t()} | {:error, Error.t()}
  def set_state(target, ref, value) do
    with {:ok, s} <- get(target, ref),
         :ok <- script(s),
         {:ok, enc, kid} <- seal(s, value) do
      s
      |> Ecto.Changeset.change(script_state_enc: enc, kid: kid)
      |> Repo.update()
      |> changeset_error()
    end
  end

  defp seal(_s, nil), do: {:ok, nil, nil}

  defp seal(s, value) do
    json = Jason.encode!(value)

    if byte_size(json) > @state_max,
      do:
        {:error,
         Error.new(:payload_too_large, "script_state is at most #{@state_max} bytes of JSON")},
      else: encrypt_state(s, json)
  end

  defp encrypt_state(s, json) do
    case Ket.Vault.encrypt(json, aad(s)) do
      {:ok, enc, kid} -> {:ok, enc, kid}
      {:error, _} -> {:error, Error.new(:unavailable, "no vault key to encrypt the script state")}
    end
  end

  defp script(%Source{kind: "script"}), do: :ok

  defp script(_s),
    do: {:error, Error.new(:invalid_input, "only script sources keep a script state")}

  defp aad(s), do: "ad_spend_sources:script_state:" <> s.id

  # --- versions -----------------------------------------------------------------------------------------------------

  @doc """
  Repins integration source `ref` to `version`: the kind's `test/2` (the account list) runs on the new version
  first; when it fails the old pin stays. Records a `repin` run either way: `{:ok, %{source, run, repinned}}`.
  """
  @spec repin(target(), String.t(), String.t() | nil, String.t()) ::
          {:ok, map()} | {:error, Error.t()}
  def repin(target, ref, version, created_by) do
    with {:ok, s} <- get(target, ref),
         :ok <- backfillable(s),
         {:ok, inst} <- install(s),
         version = version || Versions.default(inst.kind),
         :ok <- supported(inst.kind, version) do
      repin_to(s, inst, version, created_by)
    end
  end

  @doc false
  def repin_to(s, inst, version, created_by) do
    params = %{"from" => s.api_version, "to" => version}

    case Kinds.accounts(inst, api_version: version) do
      {:ok, accounts} ->
        status =
          if Versions.sunsetting?(inst.kind, version, Date.utc_today()),
            do: s.status,
            else: recover(s.status)

        new =
          s
          |> Ecto.Changeset.change(
            api_version: version,
            cursor: Map.delete(s.cursor || %{}, "sunset_warned"),
            status: status,
            status_reason: if(status == s.status, do: s.status_reason)
          )
          |> Repo.update!()

        run =
          record_run(s, "repin", "ok", params, %{"accounts" => length(accounts)}, nil, created_by)

        {:ok, %{source: new, run: run, repinned: true}}

      {:error, msg} ->
        run = record_run(s, "repin", "error", params, %{}, msg, created_by)
        {:ok, %{source: s, run: run, repinned: false}}
    end
  end

  defp recover("degraded"), do: "ok"
  defp recover(st), do: st

  @doc false
  def install(%Source{integration_id: nil}),
    do: {:error, Error.new(:invalid_input, "the source has no integration")}

  def install(%Source{} = s),
    do:
      Kinds.resolve(
        %{org_id: s.org_id, project_id: s.project_id, env_id: s.env_id},
        s.integration_id
      )

  @doc """
  The daily version check at `today`: an integration source whose pin is no longer supported is repinned to the
  default (a `repin` run by `system`); one whose pin ends within 30 days turns `degraded`, and
  `ad_spend.api_version_sunsetting` and `ad_spend.source_degraded` fire once per source and version.
  """
  @spec check_versions(Date.t()) :: %{repinned: non_neg_integer(), sunsetting: non_neg_integer()}
  def check_versions(today \\ Date.utc_today()) do
    from(s in Source, where: s.kind == "integration" and s.enabled)
    |> Repo.all()
    |> Enum.reduce(%{repinned: 0, sunsetting: 0}, fn s, acc ->
      kind = s.platform

      cond do
        Versions.get(kind) == nil ->
          acc

        not Versions.supported?(kind, s.api_version) ->
          dropped(s, kind)
          Map.update!(acc, :repinned, &(&1 + 1))

        Versions.sunsetting?(kind, s.api_version, today) and
            s.cursor["sunset_warned"] != s.api_version ->
          sunsetting(s, kind)
          Map.update!(acc, :sunsetting, &(&1 + 1))

        true ->
          acc
      end
    end)
  end

  # a release dropped the pinned version: move to the default without a test (the old one no longer works)
  defp dropped(s, kind) do
    to = Versions.default(kind)

    s
    |> Ecto.Changeset.change(
      api_version: to,
      cursor: Map.delete(s.cursor || %{}, "sunset_warned")
    )
    |> Repo.update!()

    record_run(
      s,
      "repin",
      "ok",
      %{"from" => s.api_version, "to" => to, "reason" => "dropped"},
      %{},
      nil,
      "system"
    )
  end

  defp sunsetting(s, kind) do
    sunset = Versions.sunset(kind, s.api_version)
    reason = "API version #{s.api_version} ends on #{Date.to_iso8601(sunset)}"

    s =
      s
      |> Ecto.Changeset.change(
        status: "degraded",
        status_reason: reason,
        cursor: Map.put(s.cursor || %{}, "sunset_warned", s.api_version)
      )
      |> Repo.update!()

    body = %{
      source_id: s.id,
      name: s.name,
      platform: s.platform,
      api_version: s.api_version,
      sunset: Date.to_iso8601(sunset),
      default: Versions.default(kind)
    }

    Webhooks.enqueue("ad_spend.api_version_sunsetting", s.env_id, @system, body)
    degraded_event(s, reason)
  end

  @doc false
  def degraded_event(s, reason),
    do:
      Webhooks.enqueue("ad_spend.source_degraded", s.env_id, @system, %{
        source_id: s.id,
        name: s.name,
        platform: s.platform,
        status: "degraded",
        reason: reason
      })

  @doc false
  def system, do: @system

  @doc "Deletes runs older than #{@run_days} days."
  @spec prune_runs(DateTime.t()) :: non_neg_integer()
  def prune_runs(now \\ DateTime.utc_now()) do
    cut = DateTime.add(now, -@run_days * 86_400, :second)
    {n, _} = Repo.delete_all(from(r in Run, where: r.started_at < ^cut and r.status != "running"))
    n
  end

  @doc """
  The alert metric `ad_spend.freshness_hours` (22 §11): per enabled source of the org, hours since its last
  successful write (since creation when none) with its scope, name and platform.
  """
  @spec freshness(String.t(), DateTime.t()) :: [map()]
  def freshness(org_id, now \\ DateTime.utc_now()) do
    for s <- Repo.all(from(s in Source, where: s.org_id == ^org_id and s.enabled)) do
      %{
        source_id: s.id,
        name: s.name,
        platform: s.platform,
        project_id: s.project_id,
        env_id: s.env_id,
        age_h: DateTime.diff(now, s.last_success_at || s.inserted_at, :second) / 3600
      }
    end
  end

  @doc "Scheduled sources (API, sheet, object store, table) due for a sync at `now` (the 15-minute tick): a run each."
  @spec enqueue_due(DateTime.t()) :: non_neg_integer()
  def enqueue_due(now \\ DateTime.utc_now()) do
    from(s in Source,
      where:
        s.enabled and s.kind in @scheduled and
          (is_nil(s.next_sync_at) or s.next_sync_at <= ^now),
      order_by: s.next_sync_at,
      limit: 500
    )
    |> Repo.all()
    |> Enum.count(fn s ->
      s
      |> Ecto.Changeset.change(next_sync_at: DateTime.add(now, s.schedule_hours * 3600, :second))
      |> Repo.update!()

      match?({:ok, _}, start_run(s, "sync", %{"scheduled" => true}, "system"))
    end)
  end
end
