defmodule Ket.Integrations do
  @moduledoc """
  Integrations with other tools (12 §2, R-30): a configured binding to another tool, installed at org, project or
  environment level, with credentials in the vault, an inbound endpoint when the kind receives, a health check and
  import runs. Kinds (`Ket.Integrations.Kind`) are compiled in and listed in `Ket.Integrations.Kinds`.

  Scope (`target` = `%{org_id, project_id, env_id}` as `Ket.Ops` resolves it): an org target sees and creates org
  installs; a project target its project's installs (project-level and env-only) plus the org's; an env target the
  org's, the project-level and that env's own. Resolution of a name in an env (`resolve/2`): the env-only install ??
  the project install with its env override ?? the org install, unless the project disabled the org install in that
  env (an `EnvOverride` with `disabled`, R-8). `update/3` of a project install under an env target writes that env's
  override (config keys, credentials, disabled); of an org install under a project target only `disabled`.

  Credentials (writeOnly properties of the kind's schema) are one `Ket.Vault` envelope per install (and per
  override), never returned: reads show which keys are set. A string credential may be a secret ref
  (`https://ket-secret.invalid/<NAME>`): resolved when the install is used, from the env's project secret (an org
  install: the org secret). Errors a kind returns have every credential value masked.

  Inbound (12 §2.1): a kind with `meta.inbound` gets a `Ket.Webhooks.Incoming` endpoint named after the install
  (`whk_id`; `env_id` nil for org and project installs). The edge verifies requests with `Ket.Webhooks.Verify` and
  queues `Ket.Integrations.Jobs.Receive`, which hands them to the kind's `receive/3`. `rotate_inbound_secret/3`
  keeps the previous secret valid for 24 h.

  Health (12 §2.4): `Ket.Integrations.Jobs.Health` checks every enabled install every 5 min with the kind's
  `health/2` (`:skip` = no cheap check). Three failures in a row make it `failing` (org webhook event
  `integration.failing`), the next success `ok` (`integration.recovered`). Runs (`Ket.Integrations.Run`): health,
  test, and the `sync`/`backfill` import runs of kinds with `sync/3` (`Ket.Integrations.Jobs.Run`, queue
  `integrations`), cancellable; their cursor is kept on the install. Runs are pruned after 30 days (health after 2).
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Alerts,
      Ket.Annotations,
      Ket.Compliance,
      Ket.Connectors,
      Ket.Analytics,
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Ingest,
      Ket.Keys,
      Ket.ObjectStore,
      Ket.Obs.Query,
      Ket.Repo,
      Ket.Secrets,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Vault,
      Ket.Webhooks
    ],
    exports: [
      AdSpend,
      AdSpend.Versions,
      Annotations,
      ComplianceSource,
      EnvOverride,
      ESign,
      Forms,
      Imports,
      Imports.Aggregates,
      Imports.Dedupe,
      Integration,
      Kind,
      Kinds,
      Kinds.BackupTargets,
      Kinds.Cap,
      Kinds.Grafana,
      Kinds.Otlp,
      Obs,
      Obs.Common,
      Obs.Otlp,
      Obs.Wire,
      Run,
      Schema,
      ScriptSource,
      Vendors,
      Jobs.Annotate,
      Jobs.Health,
      Jobs.Heartbeat,
      Jobs.Pull,
      Jobs.Receive,
      Jobs.Run
    ]

  import Cachex.Spec, only: [hook: 1]
  import Ecto.Query, only: [from: 2, lock: 2]

  require Logger

  alias Ket.{Actor, Error, Keys, Repo, Vault, Webhooks}
  alias Ket.Integrations.{Annotations, EnvOverride, Imports, Integration, Kinds, Obs, Run, Schema}
  alias Ket.Integrations.Jobs.{Health, Heartbeat}
  alias Ket.Integrations.Jobs.Pull
  alias Ket.Integrations.Jobs.Receive
  alias Ket.Integrations.Jobs.Run, as: RunJob

  @capabilities ~w(notification_channel alert_sink alert_source script_source data_source event_source annotation_sink
    annotation_source telemetry_sink status_target backup_target benchmark_source release_source artifact_source git_source
    survey_source ad_spend platform_metrics platform_edge platform_scale platform_events otel_pull otel_backfill
    otel_federated otel_push_setup dashboard_sink ket_peer token_verification
    esign)
  @script_sources Ket.Integrations.ScriptSource.kinds()
  @failing_after 3
  @secret_ref ~r"\Ahttps://ket-secret\.invalid/([A-Za-z_][A-Za-z0-9_-]{0,63})\z"
  @min_mask 6

  @type target :: %{
          required(:org_id) => String.t(),
          optional(:project_id) => String.t() | nil,
          optional(:env_id) => String.t() | nil
        }

  @doc "Every capability a kind may declare (12 §2.3)."
  @spec capabilities() :: [String.t()]
  def capabilities, do: @capabilities

  @doc "Oban queue `integrations` (import runs, inbound requests), the health check, poll and heartbeat ticks."
  def jobs,
    do: [queues: [integrations: 5], crontab: [Health.cron(), Pull.cron(), Heartbeat.cron()]]

  @doc "Children of every node: the listener that pushes changed annotations (22 §21), the vendor lookup cache."
  def child_specs,
    do: [
      %{id: Annotations, start: {Annotations, :attach, []}, restart: :temporary},
      Supervisor.child_spec(
        {Cachex,
         [Obs.cache(), [hooks: [hook(module: Cachex.Limit.Scheduled, args: {1000, [], []})]]]},
        id: Obs.cache()
      )
    ]

  @doc """
  Queues a one-off annotation of `kind` without a `Ket.Annotations` row (an incident outside an environment) for the
  `annotation_sink` installs visible from `scope` (`Ket.Integrations.Annotations.annotate/3`). Never fails.
  """
  @spec annotate(map(), String.t(), map()) :: :ok
  defdelegate annotate(scope, kind, ann), to: Annotations

  @doc "The kinds catalog (`Ket.Integrations.Kinds.catalog/0`)."
  @spec kinds() :: [map()]
  def kinds, do: Kinds.catalog()

  # --- reading ------------------------------------------------------------------------------------------------------

  @doc """
  The installs visible from `target`, each `%{row, overridden_by, overrides}`: `overridden_by` is the id of a
  narrower install of the same name that wins in the target's scope; `overrides` the env overrides of the target's
  project (all of them for a project target, the env's for an env target, none for an org target).
  """
  @spec list(target()) :: [map()]
  def list(target) do
    rows = Repo.all(from i in visible(target), order_by: [i.name, i.inserted_at])
    winners = rows |> Enum.group_by(& &1.name) |> Map.new(fn {n, is} -> {n, top(is).id} end)
    overrides = overrides(rows, target)

    for i <- rows do
      winner = winners[i.name]

      %{
        row: i,
        overridden_by: if(winner != i.id, do: winner),
        overrides: Map.get(overrides, i.id, [])
      }
    end
  end

  @doc "One page of `list/1`: `opts` `limit`, `after`, `q` (name or kind), `kind`, `capability`."
  @spec page(target(), keyword()) :: {:ok, {[map()], String.t() | nil}} | {:error, Error.t()}
  def page(target, opts) do
    entries =
      for %{row: r} = e <- list(target),
          Repo.Page.matches?(opts[:q], [r.name, r.kind]),
          opts[:kind] in [nil, r.kind],
          opts[:capability] in [nil | r.provides],
          do: e

    Repo.Page.list(entries, &[&1.row.name, rank(&1.row), &1.row.id], opts[:limit], opts[:after])
  end

  @doc "The install `ref` (`int_` id or name) visible from `target`; a name resolves to the narrowest install."
  @spec get(target(), String.t()) :: {:ok, Integration.t()} | {:error, Error.t()}
  def get(target, ref) when is_binary(ref) do
    q = visible(target)

    q =
      case Ecto.Type.cast(Integration.__schema__(:type, :id), ref) do
        {:ok, id} when is_binary(id) -> from i in q, where: i.id == ^id
        _ -> from i in q, where: i.name == ^ref
      end

    case Repo.all(q) do
      [] -> {:error, Error.new(:not_found, "integration not found")}
      rows -> {:ok, top(rows)}
    end
  end

  @doc "`get/2` with the row's env overrides seen from `target` (`list/1` entry shape)."
  @spec entry(target(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def entry(target, ref) do
    with {:ok, i} <- get(target, ref) do
      winner = top(Repo.all(from x in visible(target), where: x.name == ^i.name))

      {:ok,
       %{
         row: i,
         overridden_by: if(winner.id != i.id, do: winner.id),
         overrides: Map.get(overrides([i], target), i.id, [])
       }}
    end
  end

  @doc "The install `name` resolves to in `target` (its env when set, 12 §2.2), as `resolved/2` gives it."
  @spec resolve(target(), String.t()) ::
          {:ok, Ket.Integrations.Kind.install()} | {:error, Error.t()}
  def resolve(target, name) do
    with {:ok, i} <- get(target, name), do: resolved(i, Map.get(target, :env_id))
  end

  @doc """
  The install map a kind callback gets (`Ket.Integrations.Kind.install/0`) for `i` in `env_id` (nil: the install's
  own settings): the env override merged in, credentials opened and secret refs resolved. `unavailable` when the
  install or its env override is disabled.
  """
  @spec resolved(Integration.t(), String.t() | nil) ::
          {:ok, Ket.Integrations.Kind.install()} | {:error, Error.t()}
  def resolved(%Integration{} = i, env_id) do
    ov = env_id && Repo.get_by(EnvOverride, integration_id: i.id, env_id: env_id)

    with :ok <- usable(i, ov),
         {:ok, creds} <- open(i.credentials_enc, aad(i.id)),
         {:ok, ov_creds} <- open(ov && ov.credentials_enc, aad(i.id, env_id)),
         {:ok, creds} <- refs(Map.merge(creds, ov_creds), i, env_id) do
      {:ok,
       %{
         id: i.id,
         name: i.name,
         kind: i.kind,
         org_id: i.org_id,
         project_id: i.project_id,
         env_id: env_id || i.env_id,
         provides: i.provides,
         config: Map.merge(i.config, override_config(ov)),
         credentials: creds,
         cursor: i.cursor
       }}
    end
  end

  defp usable(%Integration{enabled: false}, _ov),
    do: {:error, Error.new(:unavailable, "the integration is disabled", %{reason: "disabled"})}

  defp usable(_i, %EnvOverride{disabled: true}),
    do:
      {:error,
       Error.new(:unavailable, "the integration is disabled in this environment", %{
         reason: "disabled"
       })}

  defp usable(_i, _ov), do: :ok

  defp override_config(%EnvOverride{config: config}) when is_map(config), do: config
  defp override_config(_ov), do: %{}

  @doc "The credential keys set on `i` (and its override `ov`), never the values."
  @spec credential_keys(Integration.t() | EnvOverride.t()) :: [String.t()]
  def credential_keys(%Integration{credentials_enc: enc, id: id}), do: keys(enc, aad(id))

  def credential_keys(%EnvOverride{credentials_enc: enc} = o),
    do: keys(enc, aad(o.integration_id, o.env_id))

  defp keys(enc, aad) do
    case open(enc, aad) do
      {:ok, m} -> m |> Map.keys() |> Enum.sort()
      {:error, _} -> []
    end
  end

  # --- writing ------------------------------------------------------------------------------------------------------

  @doc """
  Creates an install at `target`'s level: `kind`, `name`, `provides` (default: every capability of the kind),
  `config`, `credentials`, `enabled`. A kind that receives gets its inbound endpoint; `{:ok, install, secret}` with
  the endpoint's signing secret (nil without one), shown once.
  """
  @spec create(target(), map(), String.t()) ::
          {:ok, Integration.t(), String.t() | nil} | {:error, Error.t() | Ecto.Changeset.t()}
  def create(target, attrs, created_by) do
    config = compact(attrs[:config] || %{})
    creds = compact(attrs[:credentials] || %{})
    id = Ket.ID.generate("int")

    with {:ok, mod} <- Kinds.fetch(attrs[:kind]),
         {:ok, provides} <- provides(mod, attrs[:provides]),
         :ok <- validate(mod, config, creds),
         :ok <- Imports.placed(attrs[:kind], Map.get(target, :env_id), config),
         :ok <- pull_scope(Map.get(target, :project_id), config),
         {:ok, enc, kid} <- seal(creds, aad(id)) do
      base = %Integration{
        id: id,
        org_id: target.org_id,
        project_id: Map.get(target, :project_id),
        env_id: Map.get(target, :env_id),
        credentials_enc: enc,
        kid: kid,
        created_by: created_by
      }

      cs =
        Integration.changeset(base, %{
          kind: attrs[:kind],
          name: attrs[:name],
          provides: provides,
          config: config,
          enabled: Map.get(attrs, :enabled, true) != false
        })

      cs |> insert(mod) |> changed()
    end
  end

  @doc "The PubSub topic of change messages `{:integrations_changed, kind}` (create, update, delete)."
  @spec topic() :: String.t()
  def topic, do: "integrations"

  # caches of resolved installs (the OTLP exporter) reload on every node
  defp changed({:ok, %Integration{kind: kind}} = r), do: broadcast(kind, r)
  defp changed({:ok, %Integration{kind: kind}, _} = r), do: broadcast(kind, r)
  defp changed(r), do: r

  defp broadcast(kind, r) do
    Repo.after_commit(fn ->
      Phoenix.PubSub.broadcast(Ket.PubSub, topic(), {:integrations_changed, kind})
    end)

    r
  end

  defp insert(cs, mod) do
    Repo.transact_write(fn ->
      with {:ok, i} <- Repo.insert(cs),
           {:ok, i, secret} <- attach_inbound(i, mod),
           do: {:ok, {i, secret}}
    end)
    |> case do
      {:ok, {i, secret}} -> {:ok, i, secret}
      error -> error
    end
  end

  @doc """
  Changes install `ref` seen from `target` (see the moduledoc for override and org-disable writes): `name`,
  `provides`, `enabled`, `config` and `credentials` (merged into the stored ones; a nil value removes a key;
  `credentials` absent or nil keeps them), `disabled` (overrides), `reset_override` (drops the env's override).
  `{:ok, install, changes}` with the audit changes.
  """
  @spec update(target(), String.t(), map()) ::
          {:ok, Integration.t(), map()} | {:error, Error.t() | Ecto.Changeset.t()}
  def update(target, ref, attrs) do
    with {:ok, i} <- get(target, ref),
         {:ok, mod} <- Kinds.fetch(i.kind) do
      changed(locked_update(target, i, mod, attrs))
    end
  end

  defp locked_update(target, i, mod, attrs) do
    result =
      with_lock(i, fn i ->
        with {:ok, i, changes} <- apply_update(target, i, mod, attrs), do: {:ok, {i, changes}}
      end)

    with {:ok, {i, changes}} <- result, do: {:ok, i, changes}
  end

  @doc """
  Runs `fun` with install `i` read again under a row lock, in one write transaction (`fun` answers `{:ok, _}` or
  `{:error, _}`), so a change computed from its `config` or `cursor` loses no concurrent one.
  """
  @spec with_lock(Integration.t(), (Integration.t() -> {:ok, r} | {:error, term()})) ::
          {:ok, r} | {:error, term()}
        when r: term()
  def with_lock(%Integration{id: id}, fun) do
    Repo.transact_write(fn ->
      q = from i in Integration, where: i.id == ^id
      # SQLite: the immediate transaction is the lock
      q = if Repo.dialect() == :postgres, do: lock(q, "FOR UPDATE"), else: q
      q |> Repo.one!() |> fun.()
    end)
  end

  defp apply_update(target, i, mod, attrs) do
    case {Integration.level(i), level(target)} do
      {:org, scope} when scope != :org -> org_disable(target, i, attrs)
      {:project, :environment} -> override(target, i, mod, attrs)
      _ -> update_install(i, mod, attrs)
    end
  end

  defp update_install(i, mod, attrs) do
    with :ok <- only(attrs, [:name, :provides, :enabled, :config, :credentials], "this install"),
         {:ok, provides} <- provides(mod, attrs[:provides] || i.provides),
         {:ok, old_creds} <- open(i.credentials_enc, aad(i.id)),
         config = merge(i.config, attrs[:config]),
         creds = merge(old_creds, attrs[:credentials]),
         :ok <- validate(mod, config, creds),
         :ok <- if(attrs[:config], do: Imports.placed(i.kind, i.env_id, config), else: :ok),
         :ok <- pull_scope(i.project_id, config),
         {:ok, enc, kid} <- reseal(creds, old_creds, i) do
      enabled = Map.get(attrs, :enabled, i.enabled) != false

      cs =
        i
        |> Integration.changeset(%{
          name: attrs[:name] || i.name,
          provides: provides,
          config: config,
          enabled: enabled
        })
        |> Ecto.Changeset.change(credentials_enc: enc, kid: kid)
        |> status_on_toggle(i.enabled, enabled)
        |> drop_grafana_keys(i, provides)

      changes =
        %{
          name: [i.name, attrs[:name] || i.name],
          provides: [i.provides, provides],
          enabled: [i.enabled, enabled],
          config: [i.config, config],
          credentials: [Enum.sort(Map.keys(old_creds)), Enum.sort(Map.keys(creds))]
        }
        |> Map.reject(fn {_k, [a, b]} -> a == b end)

      cs |> save(i.config, mod, changes) |> after_save(i, cs)
    end
  end

  defp after_save({:ok, _new, _changes} = ok, i, cs) do
    if Ecto.Changeset.changed?(cs, :cursor), do: revoke_grafana_keys(i)
    ok
  end

  defp after_save(error, _i, _cs), do: error

  # the Grafana data source read keys (`Ket.Grafana`, cursor `grafana_keys`) end with the install's dashboard_sink
  defp drop_grafana_keys(cs, i, provides) do
    if "dashboard_sink" in (i.provides || []) and "dashboard_sink" not in provides and
         is_map((i.cursor || %{})["grafana_keys"]),
       do: Ecto.Changeset.put_change(cs, :cursor, Map.delete(i.cursor, "grafana_keys")),
       else: cs
  end

  defp revoke_grafana_keys(i) do
    for {_env, id} <- (i.cursor || %{})["grafana_keys"] || %{}, do: Keys.revoke(id)
    :ok
  end

  # the row and its inbound endpoint's header settings change together
  defp save(cs, old_config, mod, changes) do
    Repo.transact_write(fn ->
      with {:ok, new} <- Repo.update(cs),
           :ok <- sync_inbound(new, old_config, mod),
           :ok <- sync_secret(new, mod),
           do: late_inbound(new, mod)
    end)
    |> case do
      {:ok, new} -> {:ok, new, changes}
      error -> error
    end
  end

  # an install made before its kind received requests (`prometheus` before #247) gets its endpoint when it is saved
  defp late_inbound(%Integration{whk_id: nil} = i, mod) do
    with {:ok, i, _secret} <- attach_inbound(i, mod), do: {:ok, i}
  end

  defp late_inbound(i, _mod), do: {:ok, i}

  defp status_on_toggle(cs, true, false), do: Ecto.Changeset.put_change(cs, :status, :disabled)

  defp status_on_toggle(cs, false, true),
    do: Ecto.Changeset.change(cs, status: :unknown, failures: 0)

  defp status_on_toggle(cs, _old, _new), do: cs

  # an org install under a project or env target: the project turns it off (or on again) in its environments
  defp org_disable(target, i, attrs) do
    with :ok <- only(attrs, [:disabled], "an org integration from a project"),
         {:ok, disabled} <- fetch_bool(attrs, :disabled) do
      env_ids =
        case Map.get(target, :env_id) do
          nil -> target.project_id |> Ket.Tenancy.list_environments() |> Enum.map(& &1.id)
          env_id -> [env_id]
        end

      for env_id <- env_ids do
        ov = Repo.get_by(EnvOverride, integration_id: i.id, env_id: env_id)
        put_override(ov, i.id, env_id, %{disabled: disabled})
      end

      {:ok, i, %{disabled_in: [nil, if(disabled, do: env_ids, else: [])]}}
    end
  end

  defp override(target, i, mod, attrs) do
    env_id = target.env_id
    ov = Repo.get_by(EnvOverride, integration_id: i.id, env_id: env_id)
    allowed = [:config, :credentials, :disabled, :reset_override]

    with :ok <- only(attrs, allowed, "an environment override"),
         do: write_override(i, mod, ov, env_id, attrs)
  end

  defp write_override(i, _mod, ov, env_id, %{reset_override: true}) do
    if ov, do: Repo.delete!(ov)
    {:ok, i, %{override: [env_id, nil]}}
  end

  defp write_override(i, mod, ov, env_id, attrs) do
    with {:ok, base_creds} <- open(i.credentials_enc, aad(i.id)),
         {:ok, ov_creds} <- open(ov && ov.credentials_enc, aad(i.id, env_id)),
         ov_config = merge((ov && ov.config) || %{}, attrs[:config]),
         ov_creds2 = merge(ov_creds, attrs[:credentials]),
         :ok <-
           validate(mod, Map.merge(i.config, ov_config), Map.merge(base_creds, ov_creds2)),
         {:ok, enc, kid} <- seal(ov_creds2, aad(i.id, env_id)) do
      disabled = Map.get(attrs, :disabled, ov != nil and ov.disabled) == true

      put_override(ov, i.id, env_id, %{
        config: ov_config,
        credentials_enc: enc,
        kid: kid,
        disabled: disabled
      })

      {:ok, i,
       %{
         override: [env_id, env_id],
         config: [(ov && ov.config) || %{}, ov_config],
         disabled: [ov != nil and ov.disabled, disabled]
       }}
    end
  end

  defp put_override(nil, id, env_id, fields),
    do: Repo.insert!(struct(%EnvOverride{integration_id: id, env_id: env_id}, fields))

  defp put_override(%EnvOverride{} = ov, _id, _env_id, fields),
    do: ov |> Ecto.Changeset.change(fields) |> Repo.update!()

  @doc """
  Soft-deletes install `ref`: its overrides go, its inbound endpoint answers 401 from then on, running import runs
  are cancelled. An org install cannot be deleted from a project (`forbidden`; disable it there instead).
  """
  @spec delete(target(), String.t()) :: {:ok, Integration.t()} | {:error, Error.t()}
  def delete(target, ref) do
    with {:ok, i} <- get(target, ref),
         :ok <- deletable(i, target) do
      now = DateTime.utc_now()
      Repo.delete_all(from o in EnvOverride, where: o.integration_id == ^i.id)

      for r <- Repo.all(from r in Run, where: r.integration_id == ^i.id and r.status == :running),
          do: finish_cancelled(r)

      if i.whk_id, do: Webhooks.delete_incoming(endpoint_target(i), i.whk_id)
      revoke_grafana_keys(i)
      i |> Ecto.Changeset.change(deleted_at: now) |> Repo.update() |> changed()
    end
  end

  defp deletable(i, target) do
    if Integration.level(i) == :org and level(target) != :org,
      do:
        {:error,
         Error.new(
           :forbidden,
           "an org integration is deleted at org scope; disable it here instead"
         )},
      else: :ok
  end

  # --- test, health ------------------------------------------------------------------------------------------------

  @doc """
  Runs the kind's `test/2`. `input`: `id` (a saved install, optionally with unsaved `config` / `credentials` merged
  over it, in `target.env_id` when set; writes an `isr_` row of kind `test`) or `kind` + `config` + `credentials`
  (+ `name`) for an unsaved install. `%{ok, latency_ms, details, error, run_id}`; a failed test is still `{:ok, _}`.
  """
  @spec test(target(), map(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def test(target, %{id: ref} = input, created_by) when is_binary(ref) do
    with {:ok, i} <- get(target, ref),
         {:ok, mod} <- Kinds.fetch(i.kind),
         {:ok, inst} <- resolved(i, Map.get(target, :env_id)),
         config = merge(inst.config, input[:config]),
         creds = merge(inst.credentials, input[:credentials]),
         :ok <- validate(mod, config, creds) do
      started = DateTime.utc_now()
      result = timed(fn -> mod.test(%{inst | config: config, credentials: creds}, []) end, creds)

      run =
        Repo.insert!(%Run{
          integration_id: i.id,
          env_id: Map.get(target, :env_id),
          kind: :test,
          status: if(result.ok, do: :ok, else: :error),
          stats: Map.merge(result.details, %{"latency_ms" => result.latency_ms}),
          error: result.error,
          created_by: created_by,
          started_at: started,
          finished_at: DateTime.utc_now()
        })

      {:ok, Map.put(result, :run_id, run.id)}
    end
  end

  def test(target, input, _created_by) do
    config = compact(input[:config] || %{})
    creds = compact(input[:credentials] || %{})

    with {:ok, mod} <- Kinds.fetch(input[:kind]),
         :ok <- validate(mod, config, creds),
         {:ok, creds} <-
           refs(creds, %{org_id: target.org_id, project_id: target[:project_id]}, target[:env_id]) do
      inst = %{
        id: nil,
        name: input[:name] || input[:kind],
        kind: input[:kind],
        org_id: target.org_id,
        project_id: Map.get(target, :project_id),
        env_id: Map.get(target, :env_id),
        provides: mod.capabilities(),
        config: config,
        credentials: creds,
        cursor: %{}
      }

      {:ok, Map.put(timed(fn -> mod.test(inst, []) end, creds), :run_id, nil)}
    end
  end

  defp timed(fun, creds) do
    t0 = System.monotonic_time(:millisecond)
    result = safe(fun)
    latency = System.monotonic_time(:millisecond) - t0

    case result do
      {:ok, details} when is_map(details) ->
        %{ok: true, latency_ms: latency, details: stringify(details), error: nil}

      {:ok, _} ->
        %{ok: true, latency_ms: latency, details: %{}, error: nil}

      {:error, msg} ->
        %{ok: false, latency_ms: latency, details: %{}, error: mask(msg, creds)}
    end
  end

  @doc """
  One health check of `i` (the job and Op `integrations.check_now`): records `last_check_at`, the run row and the
  status transition (3 failures in a row → `failing` + `integration.failing`; the first check after `failing` that does not fail →
  `integration.recovered`). Returns the updated install; `:skip` checks change nothing but `last_check_at`.
  """
  @spec check(Integration.t()) :: Integration.t()
  def check(%Integration{} = i) do
    started = DateTime.utc_now()

    result =
      with {:ok, mod} <- Kinds.fetch(i.kind),
           {:ok, inst} <- resolved(i, i.env_id) do
        mask_result(safe(fn -> mod.health(inst, []) end), inst.credentials)
      else
        # a project-level install with project secret refs is only checkable per env: not a failure
        {:error, %Error{details: %{reason: "secret"}}}
        when is_nil(i.env_id) and is_binary(i.project_id) ->
          :skip

        {:error, %Error{message: m}} ->
          {:error, m}
      end

    record_health(i, result, started)
  end

  defp mask_result({tag, msg}, creds) when tag in [:error, :degraded], do: {tag, mask(msg, creds)}
  defp mask_result(other, _creds), do: other

  # nothing is left to check (the failing part was taken out of the settings): `failing` would stay for good. A script
  # source is never checked, its `failing` comes from deliveries (`report/3`) and ends with one that works
  defp record_health(%{status: :failing, kind: kind} = i, :skip, started)
       when kind not in @script_sources do
    Repo.transact_write(fn ->
      {:ok, updated} =
        i
        |> Ecto.Changeset.change(
          status: :unknown,
          failures: 0,
          last_error: nil,
          last_check_at: started
        )
        |> Repo.update()

      transition(:failing, :unknown, updated)
      {:ok, updated}
    end)
    |> elem(1)
  end

  defp record_health(i, :skip, started) do
    {:ok, i} = i |> Ecto.Changeset.change(last_check_at: started) |> Repo.update()
    i
  end

  # a kind that answers but reports a drift (the Railway schema fingerprint, 27 §25): `degraded`, not a failure
  defp record_health(i, {:degraded, msg}, started) do
    Repo.transact_write(fn ->
      Repo.insert!(%Run{
        integration_id: i.id,
        env_id: i.env_id,
        kind: :health,
        status: :ok,
        error: msg,
        created_by: "system",
        started_at: started,
        finished_at: DateTime.utc_now()
      })

      {:ok, updated} =
        i
        |> Ecto.Changeset.change(
          status: :degraded,
          failures: 0,
          last_error: msg,
          last_check_at: started
        )
        |> Repo.update()

      transition(i.status, :degraded, updated)
      {:ok, updated}
    end)
    |> elem(1)
  end

  defp record_health(i, result, started) do
    ok? = result == :ok
    error = if ok?, do: nil, else: elem(result, 1)
    failures = if ok?, do: 0, else: i.failures + 1

    # a pulling observability install whose data is stale is `degraded` (21 §4.2)
    {status, error} =
      cond do
        ok? -> fresh(i, started)
        failures >= @failing_after -> {:failing, error}
        true -> {i.status, error}
      end

    Repo.transact_write(fn ->
      Repo.insert!(%Run{
        integration_id: i.id,
        env_id: i.env_id,
        kind: :health,
        status: if(ok?, do: :ok, else: :error),
        error: error,
        created_by: "system",
        started_at: started,
        finished_at: DateTime.utc_now()
      })

      {:ok, updated} =
        i
        |> Ecto.Changeset.change(
          status: status,
          failures: failures,
          last_error: error,
          last_check_at: started
        )
        |> Repo.update()

      transition(i.status, status, updated)
      {:ok, updated}
    end)
    |> elem(1)
  end

  # re-read: the install may have been marked while its health request ran
  defp fresh(i, now) do
    marked =
      from(x in Integration,
        where: x.id == ^i.id and x.degraded_until > ^DateTime.utc_now(),
        select: x.degraded_reason
      )

    case Repo.one(marked) do
      nil -> freshness(i, now)
      reason -> {:degraded, reason}
    end
  end

  defp freshness(i, now) do
    with {:ok, mod} <- Kinds.fetch(i.kind),
         :ok <- not_degraded(Obs.freshness(mod, i)),
         :ok <- late(i, DateTime.to_unix(now, :millisecond)),
         :ok <- not_degraded(Imports.freshness(mod, i)) do
      {:ok, nil}
    else
      {:degraded, msg} -> {:degraded, msg}
      _ -> {:ok, nil}
    end
  end

  defp not_degraded({:degraded, _} = d), do: d
  defp not_degraded(_), do: :ok

  # a polled import whose last good run is three intervals old
  defp late(i, now) do
    pulled = (i.cursor || %{})["pulled_at"]
    every = poll_ms(i)

    # never under three minutes: the poll itself starts from a one-minute tick
    limit = if every, do: max(3 * every, 180_000)

    if limit != nil and is_integer(pulled) and now - pulled > limit,
      do:
        {:degraded,
         "the last import is #{div(now - pulled, 1000)} s old (limit #{div(limit, 1000)} s)"},
      else: :ok
  end

  # `degraded` too: an alert on `integration.failing` ends only with this event
  defp transition(:failing, new, i) when new != :failing, do: event("integration.recovered", i)
  defp transition(old, :failing, i) when old != :failing, do: event("integration.failing", i)
  defp transition(_old, _new, _i), do: :ok

  defp event(type, i) do
    Logger.warning("integration #{i.id} is #{i.status}")

    Webhooks.enqueue_org(type, i.org_id, %Actor{kind: :system, id: "system"}, %{
      integration_id: i.id,
      name: i.name,
      kind: i.kind,
      project_id: i.project_id,
      env_id: i.env_id,
      status: to_string(i.status),
      failures: i.failures,
      error: i.last_error
    })
  end

  @doc """
  Marks install `id` `degraded` with `reason` until `until`: its deliveries lose data although its health check may
  pass (the forwarders' `max_lag` skip, 21 §5.2). A `failing` or `disabled` install keeps its status.
  """
  @spec degrade(String.t(), String.t(), DateTime.t()) :: :ok
  def degrade(id, reason, until) do
    Repo.update_all(from(i in Integration, where: i.id == ^id),
      set: [degraded_until: until, degraded_reason: reason]
    )

    Repo.update_all(
      from(i in Integration, where: i.id == ^id and i.status in [:unknown, :ok, :degraded]),
      set: [status: :degraded, last_error: reason]
    )

    :ok
  end

  @doc "Checks every enabled install (the 5-minute job); returns how many were checked."
  @spec check_all() :: non_neg_integer()
  def check_all do
    from(i in Integration, where: i.enabled and is_nil(i.deleted_at), order_by: i.id)
    |> Repo.all()
    |> Enum.map(&check/1)
    |> length()
  end

  @doc """
  Deletes health runs and scheduled `sync` runs (a polling import makes one a minute) older than 2 days, other
  finished runs older than 30 days.
  """
  @spec prune_runs() :: non_neg_integer()
  def prune_runs do
    now = DateTime.utc_now()

    {a, _} =
      Repo.delete_all(
        from r in Run,
          where:
            (r.kind == :health or
               (r.kind == :sync and r.created_by == "system" and r.status != :running)) and
              r.started_at < ^DateTime.add(now, -2, :day)
      )

    {b, _} =
      Repo.delete_all(
        from r in Run,
          where: r.status != :running and r.started_at < ^DateTime.add(now, -30, :day)
      )

    a + b
  end

  @doc """
  Starts the due live pulls (the 1-minute `Ket.Integrations.Jobs.Pull`, 21 §4.2): a `sync` run of every enabled,
  not failing install with `otel_pull` whose `pull_signals` is set (or a `ket` install with a continuous `sync`) and
  whose last pull is `interval_s` old, with `event_source` or `annotation_source` whose kind polls
  (`c:Ket.Integrations.Kind.poll_interval_s/2`) and is due (an organization's `annotation_source` has no project to
  pull into and never is), or of a polling analytics import (`c:Ket.Integrations.Kind.poll_ms/1`, 12 §9.2) whose last
  poll is that old. Returns how many started (an install with a running import run is skipped). Runs a stopped node
  left `running` are ended first.
  """
  @spec start_due_pulls(non_neg_integer()) :: non_neg_integer()
  def start_due_pulls(now \\ System.system_time(:millisecond)) do
    end_lost_runs()

    now
    |> due_pulls()
    |> Enum.count(fn i ->
      target = %{org_id: i.org_id, project_id: i.project_id, env_id: i.env_id}
      match?({:ok, _}, start_run(target, i.id, :sync, %{"pull" => true}, "system"))
    end)
  end

  @doc """
  Whether an install polls more often than once a minute: the tick (`Ket.Integrations.Jobs.Pull`) then runs again
  within the minute.
  """
  @spec fast_pulls?() :: boolean()
  def fast_pulls?, do: Enum.any?(pulling(), &((poll_ms(&1) || 60_000) < 60_000))

  defp due_pulls(now), do: Enum.filter(pulling(), &pull_due?(&1, now))

  defp pulling do
    from(i in Integration,
      where: i.enabled and is_nil(i.deleted_at) and i.status != :failing,
      order_by: i.id
    )
    |> Repo.all()
  end

  defp pull_due?(i, now) do
    pulled = (i.cursor || %{})["pulled_at"]

    every = if live?(i), do: Obs.interval_ms(i), else: poll_ms(i)

    poll_due?(i, now) or
      (every != nil and (not is_integer(pulled) or now - pulled >= every - 5_000))
  end

  # another Ket instance (21 §9.2) maps its environments itself, the rest pull signals
  defp live?(%{kind: "ket"} = i),
    do: Enum.any?(i.config["sync"] || [], &(&1["continuous"] != false))

  defp live?(i), do: "otel_pull" in (i.provides || []) and (i.config["pull_signals"] || []) != []

  defp poll_due?(i, now) do
    with {:ok, mod} <- Kinds.fetch(i.kind),
         ms when is_integer(ms) <- Imports.poll_ms(mod, i) do
      polled = (i.cursor || %{})["polled_at"]
      not is_integer(polled) or now - polled >= ms - 5_000
    else
      _ -> false
    end
  end

  defp poll_ms(i) do
    with true <- Enum.any?(i.provides || [], &(&1 in ["event_source", "annotation_source"])),
         {:ok, mod} <- Kinds.fetch(i.kind),
         true <- Code.ensure_loaded?(mod) and function_exported?(mod, :poll_interval_s, 2),
         s when is_integer(s) <- mod.poll_interval_s(i.config, credential_keys(i)) do
      s * 1000
    else
      _ -> nil
    end
  end

  # --- Ket's health out ---------------------------------------------------------------------------------------------

  @doc """
  Reports Ket's health to every enabled `status_target` install that is due (the 1-minute
  `Ket.Integrations.Jobs.Heartbeat`, 12 §10.1). `beat` is `%{up?, text, ping_ms}` (default: `cluster_health/0`, read
  only when an install is due). The outcome is kept in the cursor (`pushed_at`, `push_error`), not as a run. Returns
  how many reported.
  """
  @spec push_heartbeats(map() | nil) :: non_neg_integer()
  def push_heartbeats(beat \\ nil) do
    now = System.system_time(:millisecond)

    due =
      from(i in Integration, where: i.enabled and is_nil(i.deleted_at), order_by: i.id)
      |> Repo.all()
      |> Enum.filter(&heartbeat_due?(&1, now))

    if due != [] do
      beat = beat || cluster_health()

      due
      |> Task.async_stream(&push_heartbeat(&1, beat, now),
        max_concurrency: 16,
        timeout: 40_000,
        on_timeout: :kill_task
      )
      |> Stream.run()
    end

    length(due)
  end

  defp heartbeat_due?(i, now) do
    pushed = (i.cursor || %{})["pushed_at"]

    with true <- "status_target" in (i.provides || []),
         {:ok, mod} <- Kinds.fetch(i.kind),
         true <- Code.ensure_loaded?(mod) and function_exported?(mod, :heartbeat, 2),
         true <- "push_url" in credential_keys(i) do
      every = (i.config["push_interval_s"] || 60) * 1000
      not is_integer(pushed) or now - pushed >= every - 5_000
    else
      _ -> false
    end
  end

  defp push_heartbeat(i, beat, now) do
    result =
      with {:ok, mod} <- Kinds.fetch(i.kind),
           {:ok, inst} <- resolved(i, i.env_id) do
        guarded(inst, fn -> mod.heartbeat(inst, beat) end)
      else
        {:error, %Error{message: m}} -> {:error, m}
      end

    error = if result != :ok, do: elem(result, 1)
    merge_cursor(i.id, %{"pushed_at" => now, "push_error" => error})
  end

  @doc """
  The health of the whole cluster as a heartbeat: down when a node's readiness checks (`Ket.Health`) fail or it does
  not answer, `text` naming node and checks (a node shutting down counts only when no other is ready); `ping_ms` is one round trip to the app database and the analytics
  database.
  """
  @spec cluster_health() :: %{up?: boolean(), text: String.t(), ping_ms: non_neg_integer()}
  def cluster_health do
    nodes = [node() | Node.list()]
    # Ket.Health depends on contexts that depend on this one: named at run time
    health = Module.concat(["Ket", "Health"])

    down =
      nodes
      |> Enum.zip(:erpc.multicall(nodes, health, :report, [], 8_000))
      |> unready()

    t0 = System.monotonic_time(:millisecond)
    _ = Repo.query("SELECT 1")
    ping_analytics()
    ping = System.monotonic_time(:millisecond) - t0

    %{up?: down == [], text: if(down == [], do: "OK", else: Enum.join(down, "; ")), ping_ms: ping}
  end

  @doc false
  # what is wrong with the nodes, from `[{node, erpc result of Ket.Health.report/0}]`
  def unready(answers) do
    ready? = Enum.any?(answers, &match?({_, {:ok, {true, _, _}}}, &1))

    Enum.flat_map(answers, fn
      {_node, {:ok, {true, _, _}}} -> []
      # a rolling deploy: the other nodes serve
      {_node, {:ok, {false, %{draining: :down}, _}}} when ready? -> []
      {node, {:ok, {false, checks, _}}} -> ["#{node}: #{failing(checks)}"]
      {node, _} -> ["#{node}: no answer"]
    end)
  end

  # the readiness checks judge the store; here only its time counts
  defp ping_analytics do
    Ket.Analytics.ping(:read, 2_000)
  catch
    :exit, _ -> :error
  end

  defp failing(checks), do: Enum.map_join(for({k, :down} <- checks, do: k), ", ", &to_string/1)

  # --- lost runs ----------------------------------------------------------------------------------------------------

  @lost "the node stopped during the run; start it again: it continues where it stopped"

  # a run whose job is over (or was executing when this node last stopped) would block the install's next run
  defp end_lost_runs do
    boot =
      DateTime.from_unix!(
        System.convert_time_unit(
          :erlang.system_info(:start_time) + :erlang.time_offset(),
          :native,
          :microsecond
        ),
        :microsecond
      )

    me = to_string(Oban.config().node)

    for {run, job} <-
          Repo.all(
            from r in Run,
              left_join: j in Oban.Job,
              on: j.id == r.job_id,
              where: r.status == :running and r.kind in [:sync, :backfill],
              select: {r, j}
          ),
        lost?(run, job, me, boot) do
      finish(run, :error, run.stats || %{}, @lost)
      if job, do: Oban.cancel_job(job.id)
    end

    :ok
  end

  # a run row exists a moment before its job does
  defp lost?(run, nil, _me, _boot), do: DateTime.diff(DateTime.utc_now(), run.started_at) > 60

  defp lost?(_run, %{state: "executing"} = job, me, boot),
    do: hd(job.attempted_by || [nil]) == me and DateTime.before?(job.attempted_at, boot)

  defp lost?(_run, job, _me, _boot), do: job.state in ~w(completed discarded cancelled)

  # --- runs ---------------------------------------------------------------------------------------------------------

  @doc """
  Starts a `sync` or `backfill` run of install `ref` (kinds with `sync/3`) in `target.env_id` (nil: the install's
  own settings): a `running` row plus its job. `conflict` while another import run of the install is running (of
  the same kind for a polling import: live polls go on during a backfill).
  """
  @spec start_run(target(), String.t(), :sync | :backfill, map(), String.t()) ::
          {:ok, Run.t()} | {:error, Error.t()}
  def start_run(target, ref, kind, params, created_by) when kind in [:sync, :backfill] do
    with {:ok, i} <- get(target, ref),
         {:ok, mod} <- Kinds.fetch(i.kind),
         :ok <- supports(mod, :sync, i.kind),
         :ok <- idle(i, mod, kind) do
      run =
        Repo.insert!(%Run{
          integration_id: i.id,
          env_id: Map.get(target, :env_id),
          kind: kind,
          status: :running,
          params: params,
          created_by: created_by,
          started_at: DateTime.utc_now()
        })

      {:ok, job} = Oban.insert(RunJob.new(%{run_id: run.id}))
      {:ok, run |> Ecto.Changeset.change(job_id: job.id) |> Repo.update!()}
    end
  end

  defp idle(i, mod, kind) do
    kinds = if Imports.polls?(mod), do: [kind], else: [:sync, :backfill]

    if Repo.exists?(
         from r in Run,
           where: r.integration_id == ^i.id and r.status == :running and r.kind in ^kinds
       ),
       do: {:error, Error.new(:conflict, "an import run of this integration is running")},
       else: :ok
  end

  @doc """
  Runs import run `run_id` (the job): the kind's `sync/3`, then the run's stats and the install's cursor.
  `{:more, seconds}` when the kind stopped at a slice (`{:more, stats, cursor, seconds}`): the run stays `running`
  and its job continues after that long.
  """
  @spec perform_run(String.t()) :: :ok | {:more, non_neg_integer()}
  def perform_run(run_id) do
    with %Run{status: :running} = run <- Repo.get(Run, run_id),
         %Integration{deleted_at: nil} = i <- Repo.get(Integration, run.integration_id),
         {:ok, mod} <- Kinds.fetch(i.kind),
         {:ok, inst} <- resolved(i, run.env_id) do
      args = %{kind: run.kind, params: run.params || %{}, cursor: i.cursor}

      fn -> mod.sync(inst, args, run_id: run.id) end |> safe() |> record_sync(run, i, inst)
    else
      {:error, %Error{message: m}} ->
        if run = Repo.get(Run, run_id), do: finish(run, :error, %{}, m)
        :ok

      _ ->
        :ok
    end
  end

  defp record_sync({:ok, stats, cursor}, run, i, _inst) when is_map(cursor) do
    if run.kind == :sync and polls?(i),
      do: store_cursor(i, Map.put(cursor, "error", nil)),
      else: store_cursor(i, cursor)

    finish(run, :ok, add_stats(run.stats, stats), nil)
    :ok
  end

  defp record_sync({:more, stats, cursor, seconds}, run, i, _inst) when is_map(cursor) do
    store_cursor(i, cursor)

    Repo.update_all(from(r in Run, where: r.id == ^run.id and r.status == :running),
      set: [stats: run.stats |> add_stats(stats) |> stringify()]
    )

    {:more, seconds}
  end

  defp record_sync(other, run, i, inst) do
    msg = kind_error(other, inst, "the import")
    finish(run, :error, run.stats || %{}, msg)

    # a poll that failed is no fresh import, whatever the health check says (`Imports.freshness/3`)
    if run.kind == :sync and polls?(i), do: store_cursor(i, %{"error" => msg})
    :ok
  end

  defp polls?(i) do
    case Kinds.fetch(i.kind) do
      {:ok, mod} -> Imports.polls?(mod)
      _ -> false
    end
  end

  # a polling import's live and backfill runs write their own cursor keys side by side; an observability run keeps the
  # keys that are not its own (a Cloudflare install's metrics state)
  defp store_cursor(i, cursor) do
    {:ok, mod} = Kinds.fetch(i.kind)

    cond do
      Imports.polls?(mod) ->
        merge_cursor(i.id, cursor)
        polled(mod, i.id)

      Obs.kind?(mod) ->
        merge_cursor(i.id, Obs.own_cursor(cursor))

      true ->
        from(x in Integration, where: x.id == ^i.id) |> Repo.update_all(set: [cursor: cursor])
    end
  end

  # what a poll found out shows at once (Matomo's Visits Log is off), not at the next health check
  defp polled(mod, id) do
    i = Repo.get!(Integration, id)

    case {Imports.freshness(mod, i), i.status} do
      {{:degraded, msg}, s} when s not in [:failing, :disabled] -> set_status(i, :degraded, msg)
      {:ok, :degraded} -> set_status(i, :ok, nil)
      _ -> :ok
    end
  end

  defp set_status(i, status, error),
    do: i |> Ecto.Changeset.change(status: status, last_error: error) |> Repo.update!()

  defp add_stats(old, new) do
    Map.merge(stringify(old || %{}), stringify(new), fn
      _k, a, b when is_number(a) and is_number(b) -> a + b
      _k, _a, b -> b
    end)
  end

  # a kind callback's error, masked, or what it returned instead of a valid result
  defp kind_error({:error, msg}, inst, _what), do: mask(msg, inst.credentials)
  defp kind_error(_other, _inst, what), do: "#{what} returned an unexpected result"

  # a run cancelled meanwhile keeps `cancelled`
  defp finish(run, status, stats, error) do
    Repo.update_all(from(r in Run, where: r.id == ^run.id and r.status == :running),
      set: [
        status: status,
        stats: stringify(stats),
        error: error,
        finished_at: DateTime.utc_now()
      ]
    )
  end

  @doc "Cancels running run `run_id` of an install visible from `target` (its job too)."
  @spec cancel_run(target(), String.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def cancel_run(target, run_id) do
    with {:ok, run} <- get_run(target, run_id) do
      if run.status == :running do
        finish_cancelled(run)
        {:ok, Repo.get!(Run, run.id)}
      else
        {:error, Error.new(:conflict, "the run is not running", %{status: to_string(run.status)})}
      end
    end
  end

  defp finish_cancelled(run) do
    finish(run, :cancelled, run.stats || %{}, nil)
    if run.job_id, do: Oban.cancel_job(run.job_id)
  end

  @doc "The run `run_id` of an install visible from `target`."
  @spec get_run(target(), String.t()) :: {:ok, Run.t()} | {:error, Error.t()}
  def get_run(target, run_id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Run.__schema__(:type, :id), run_id),
         %Run{} = run <- Repo.get(Run, id),
         {:ok, _i} <- get(target, run.integration_id) do
      {:ok, run}
    else
      _ -> {:error, Error.new(:not_found, "run not found")}
    end
  end

  @doc "Runs of install `ref`, newest first (`Ket.Repo.Page`), optionally of one `kind`."
  @spec runs(target(), String.t(), keyword()) ::
          {:ok, {[Run.t()], String.t() | nil}} | {:error, Error.t()}
  def runs(target, ref, opts) do
    with {:ok, i} <- get(target, ref) do
      q = from r in Run, where: r.integration_id == ^i.id

      q =
        case opts[:kind] do
          nil -> q
          k -> from r in q, where: r.kind == ^k
        end

      Repo.Page.query(q, [desc: :started_at, desc: :id], opts[:limit], opts[:after])
    end
  end

  @doc "The newest run of each of `ids` (of any kind but health), by integration id."
  @spec last_runs([String.t()]) :: %{String.t() => Run.t()}
  def last_runs([]), do: %{}

  def last_runs(ids) do
    from(r in Run,
      where: r.integration_id in ^ids and r.kind != :health,
      order_by: [desc: r.started_at]
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn r, acc -> Map.put_new(acc, r.integration_id, r) end)
  end

  # --- query, inbound -----------------------------------------------------------------------------------------------

  @doc "A `data_source` query through the kind's `query/3` (12 §7.2) in `target.env_id`."
  @spec query(target(), String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def query(target, ref, query) do
    with {:ok, i} <- get(target, ref),
         {:ok, mod} <- Kinds.fetch(i.kind),
         :ok <- supports(mod, :query, i.kind),
         {:ok, query} <- normalized(query),
         {:ok, inst} <- resolved(i, Map.get(target, :env_id)) do
      fn -> mod.query(inst, query, []) end |> safe() |> queried(inst)
    end
  end

  # `{shape: "trace_search", ...}` is a normalized query (`Ket.Obs.Query`, 21 §4.3); anything else the kind's own
  defp normalized(%{"shape" => shape} = q), do: Ket.Obs.Query.new(shape, Map.delete(q, "shape"))
  defp normalized(%{shape: shape} = q), do: Ket.Obs.Query.new(shape, Map.delete(q, :shape))
  defp normalized(q), do: {:ok, q}

  defp queried({:ok, result}, _inst) when is_map(result), do: {:ok, result}

  defp queried(other, inst),
    do: {:error, Error.new(:connector_error, kind_error(other, inst, "the query"))}

  @doc "Delivers `msg` through the `notification_channel` install `name` resolved in `target`'s env (12 §2.5)."
  @spec deliver(target(), String.t(), map()) :: :ok | {:error, Error.t()}
  def deliver(target, name, msg) do
    with {:ok, inst} <- resolve(target, name),
         {:ok, mod} <- Kinds.fetch(inst.kind),
         :ok <- supports(mod, :deliver, inst.kind) do
      fn -> mod.deliver(inst, msg, []) end |> safe() |> delivered(inst)
    end
  end

  defp delivered(:ok, _inst), do: :ok

  defp delivered(other, inst),
    do: {:error, Error.new(:connector_error, kind_error(other, inst, "the delivery"))}

  @doc "The inbound endpoint of `i` (`Ket.Webhooks.Incoming`) or nil."
  @spec inbound(Integration.t()) :: Webhooks.Incoming.t() | nil
  def inbound(%Integration{whk_id: nil}), do: nil

  def inbound(%Integration{} = i) do
    case Webhooks.get_incoming(endpoint_target(i), i.whk_id) do
      {:ok, e} -> e
      _ -> nil
    end
  end

  @doc """
  `i`'s live inbound endpoint, created first when its kind receives but it has none (an install made before its kind
  gained `meta.inbound`, e.g. a railway connection before #573). `{:ok, install, endpoint}`.
  """
  @spec ensure_inbound(Integration.t()) ::
          {:ok, Integration.t(), Webhooks.Incoming.t()} | {:error, Error.t()}
  def ensure_inbound(%Integration{} = i) do
    with {:ok, mod} <- Kinds.fetch(i.kind), do: ensure_inbound(i, mod, inbound(i))
  end

  defp ensure_inbound(i, mod, nil) do
    if mod.meta()[:inbound],
      do: fn -> attach_endpoint(i, mod) end |> Repo.transact_write() |> attached(),
      else:
        {:error,
         Error.new(:invalid_input, "#{i.kind} installs receive nothing", %{reason: "no_inbound"})}
  end

  defp ensure_inbound(i, _mod, e), do: {:ok, i, e}

  defp attach_endpoint(i, mod) do
    with {:ok, i, _secret} <- attach_inbound(i, mod), do: {:ok, {i, inbound(i)}}
  end

  defp attached({:ok, {i, e}}), do: {:ok, i, e}
  defp attached(error), do: error

  @doc "The last `limit` requests to `i`'s inbound endpoint (`Ket.Webhooks.IncomingDelivery`)."
  @spec inbound_deliveries(Integration.t(), pos_integer()) :: list()
  def inbound_deliveries(%Integration{whk_id: nil}, _limit), do: []

  def inbound_deliveries(%Integration{} = i, limit) do
    case Webhooks.list_incoming_deliveries(endpoint_target(i), i.whk_id, limit: limit) do
      {:ok, ds} -> ds
      _ -> []
    end
  end

  @doc """
  A new signing secret for `ref`'s inbound endpoint (`secret` or a generated one); the previous one stays valid
  for 24 h. `{:ok, endpoint}`: the new secret is in `endpoint.secret` (shown once).
  """
  @spec rotate_inbound_secret(target(), String.t(), String.t() | nil) ::
          {:ok, Webhooks.Incoming.t()} | {:error, Error.t()}
  def rotate_inbound_secret(target, ref, secret) do
    with {:ok, i} <- get(target, ref),
         :ok <- same_scope(i, target),
         :ok <- own_secret(i, secret) do
      case i.whk_id do
        nil ->
          {:error,
           Error.new(:invalid_input, "#{i.kind} integrations receive nothing", %{
             reason: "no_inbound"
           })}

        whk ->
          Webhooks.update_incoming(endpoint_target(i), whk, %{
            secret: secret || Webhooks.generate_secret()
          })
      end
    end
  end

  # a made up secret would never match what the vendor signs with
  defp own_secret(i, nil) do
    with {:ok, mod} <- Kinds.fetch(i.kind),
         key when is_binary(key) <- (mod.meta()[:inbound] || [])[:secret_key] do
      {:error,
       Error.new(
         :invalid_input,
         "#{mod.meta().title} signs its webhooks with a key of its own: change it there, then set the credential " <>
           "#{key} with integrations.update"
       )}
    else
      _ -> :ok
    end
  end

  defp own_secret(_i, _given), do: :ok

  defp same_scope(i, target) do
    if Integration.level(i) == :org and level(target) != :org,
      do: {:error, Error.new(:forbidden, "an org integration is changed at org scope")},
      else: :ok
  end

  @doc "The live install that owns inbound endpoint `whk_id`, or nil (the edge asks for every incoming request)."
  @spec for_webhook(String.t()) :: Integration.t() | nil
  def for_webhook(whk_id),
    do: Repo.one(from i in Integration, where: i.whk_id == ^whk_id and is_nil(i.deleted_at))

  @doc "Options of `Ket.Webhooks.receive_incoming/4` for `i`'s kind: `oversize: :trigger` when its meta asks."
  @spec inbound_opts(Integration.t()) :: keyword()
  def inbound_opts(%Integration{kind: kind}) do
    with {:ok, mod} <- Kinds.fetch(kind),
         :trigger <- mod.meta()[:inbound][:oversize] do
      [oversize: :trigger]
    else
      _ -> []
    end
  end

  @doc "Queues a verified inbound request for `i` (`Ket.Webhooks.receive_incoming/4` args; dedupe `period`)."
  @spec enqueue_receive(Integration.t(), map(), pos_integer() | nil) ::
          {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue_receive(%Integration{} = i, args, period),
    do: Receive.enqueue(Map.put(args, :int, i.id), period)

  @doc "Hands a queued inbound request to the kind's `receive/3` (the job); kinds without it drop it."
  @spec perform_receive(map()) :: :ok | {:error, String.t()}
  def perform_receive(%{"int" => id} = a) do
    with %Integration{deleted_at: nil, enabled: true} = i <- Repo.get(Integration, id),
         {:ok, mod} <- Kinds.fetch(i.kind),
         true <- function_exported?(mod, :receive, 3),
         {:ok, inst} <- resolved(i, a["env"]) do
      request = %{
        headers: a["headers"],
        body: Base.decode64!(a["body_b64"]),
        received_at: a["received_at"],
        verified: a["verified"]
      }

      fn -> mod.receive(inst, request, []) end |> safe() |> received(inst)
    else
      _ -> :ok
    end
  end

  defp received({:ok, _}, _inst), do: :ok
  defp received(other, inst), do: {:error, kind_error(other, inst, "the kind")}

  @doc "Whether one of the installs `ids` still exists (disabled ones do)."
  @spec any_installed?([String.t()]) :: boolean()
  def any_installed?(ids),
    do:
      ids != [] and
        Repo.exists?(from i in Integration, where: i.id in ^ids and is_nil(i.deleted_at))

  @doc """
  Runs a kind callback of `inst` the way the framework does: a raise or exit is that call's failure, and an
  `{:error, message}` has every credential value masked. Other results pass unchanged (`Ket.Integrations.AdSpend`).
  """
  @spec guarded(Ket.Integrations.Kind.install(), (-> term())) :: term()
  def guarded(inst, fun), do: fun |> safe() |> mask_result(inst.credentials)

  @doc "`text` with every credential value of `credentials` replaced (what a vendor's answer may echo)."
  @spec mask_credentials(String.t(), map()) :: String.t()
  def mask_credentials(text, credentials) do
    credentials
    |> Map.values()
    |> Enum.filter(&(is_binary(&1) and String.length(&1) >= @min_mask))
    |> Enum.reduce(text, &String.replace(&2, &1, "***"))
  end

  @doc """
  The outcome of a real use of install `id` (an external script delivery, 12 §5.3): `:ok` clears its failure count,
  `{:error, message}` adds one (3 in a row → `failing` + `integration.failing`, as a health check), and with
  `fatal: true` (the target answered 410) the install is `failing` at once. A success after `failing` sends
  `integration.recovered`.
  """
  @spec report(String.t(), :ok | {:error, String.t()}, keyword()) :: :ok
  def report(id, result, opts \\ []) do
    case Repo.get(Integration, id) do
      # the usual case: nothing to write
      %Integration{status: :ok, failures: 0} when result == :ok -> :ok
      %Integration{deleted_at: nil, enabled: true} = i -> reported(i, result, opts)
      _ -> :ok
    end
  end

  defp reported(i, result, opts) do
    failures = if result == :ok, do: 0, else: i.failures + 1

    {status, error} =
      case result do
        :ok -> {:ok, nil}
        {:error, m} when failures >= @failing_after -> {:failing, m}
        {:error, m} -> {if(opts[:fatal], do: :failing, else: i.status), m}
      end

    {:ok, _} =
      Repo.transact_write(fn ->
        {:ok, updated} =
          i
          |> Ecto.Changeset.change(status: status, failures: failures, last_error: error)
          |> Repo.update()

        transition(i.status, status, updated)
        {:ok, updated}
      end)

    :ok
  end

  @doc """
  Stores `cursor` on install `i` with `status` and `last_error` (the ad spend token job: `degraded` with the
  reason, `ok` after a new token). `{:ok, install}`.
  """
  @spec put_cursor(Integration.t(), map(), atom(), String.t() | nil) :: {:ok, Integration.t()}
  def put_cursor(%Integration{} = i, cursor, status, error) do
    i
    |> Ecto.Changeset.change(cursor: cursor, status: status, last_error: error)
    |> Repo.update()
  end

  @doc """
  Stores `cursor` on install `id` in the middle of an import run (12 §9.6), so a run that dies or is cancelled
  resumes from the last durable page; the run's final cursor is stored when it ends (`perform_run/1`).
  """
  @spec save_cursor(String.t(), map()) :: :ok
  def save_cursor(id, cursor) when is_map(cursor) do
    from(x in Integration, where: x.id == ^id)
    |> Repo.update_all(set: [cursor: stringify(cursor)])

    :ok
  end

  @doc """
  Merges the top-level keys of `part` into install `id`'s cursor, atomically: a polling import's live and backfill
  runs each keep their own keys. `part` may be a function of the stored cursor. Returns the new cursor.
  """
  @spec merge_cursor(String.t(), map() | (map() -> map())) :: map()
  def merge_cursor(id, part) do
    {:ok, cursor} =
      Repo.transact_write(fn ->
        q = from(x in Integration, where: x.id == ^id, select: x.cursor)
        q = if Repo.dialect() == :sqlite, do: q, else: from(x in q, lock: "FOR UPDATE")
        old = Repo.one(q) || %{}
        part = if is_function(part), do: part.(old), else: part
        new = Map.merge(old, stringify(part))
        Repo.update_all(from(x in Integration, where: x.id == ^id), set: [cursor: new])
        {:ok, new}
      end)

    cursor
  end

  @doc "The cursors of every live install of `kind` in the instance (imports that share one vendor quota)."
  @spec cursors(String.t()) :: [map()]
  def cursors(kind),
    do:
      Repo.all(
        from i in Integration, where: i.kind == ^kind and is_nil(i.deleted_at), select: i.cursor
      )

  @doc """
  The installs of `kinds` that apply in `target` by name, disabled and deleted ones too: what they imported stays
  readable (`Ket.Integrations.Imports.query_opts/2`).
  """
  @spec installed(target(), [String.t()]) :: [Integration.t()]
  def installed(target, kinds),
    do: Repo.all(from i in scoped(target), where: i.kind in ^kinds, order_by: [i.name, i.id])

  @doc "Every enabled install of `kinds` in org `org_id` (alert metrics)."
  @spec org_installs(String.t(), [String.t()]) :: [Integration.t()]
  def org_installs(org_id, kinds),
    do:
      Repo.all(
        from i in Integration,
          where:
            i.org_id == ^org_id and i.kind in ^kinds and i.enabled == true and
              is_nil(i.deleted_at)
      )

  @doc "Whether an enabled install of one of `kinds` is visible from `target` (an env target: what applies there)."
  @spec any_enabled?(target(), [String.t()]) :: boolean()
  def any_enabled?(target, kinds),
    do: Repo.exists?(from i in visible(target), where: i.kind in ^kinds and i.enabled == true)

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp visible(target), do: from(i in scoped(target), where: is_nil(i.deleted_at))

  defp scoped(target) do
    base = from i in Integration, where: i.org_id == ^target.org_id

    case {Map.get(target, :project_id), Map.get(target, :env_id)} do
      {nil, _} ->
        from i in base, where: is_nil(i.project_id)

      {p, nil} ->
        from i in base, where: is_nil(i.project_id) or i.project_id == ^p

      {p, e} ->
        from i in base,
          where:
            is_nil(i.project_id) or
              (i.project_id == ^p and (is_nil(i.env_id) or i.env_id == ^e))
    end
  end

  defp level(target) do
    case {Map.get(target, :project_id), Map.get(target, :env_id)} do
      {nil, _} -> :org
      {_, nil} -> :project
      _ -> :environment
    end
  end

  defp rank(i) do
    case Integration.level(i) do
      :org -> 0
      :project -> 1
      :environment -> 2
    end
  end

  defp top(rows), do: Enum.max_by(rows, &rank/1)

  defp overrides(rows, target) do
    ids = Enum.map(rows, & &1.id)

    env_ids =
      case {Map.get(target, :project_id), Map.get(target, :env_id)} do
        {nil, _} -> []
        {p, nil} -> p |> Ket.Tenancy.list_environments() |> Enum.map(& &1.id)
        {_, e} -> [e]
      end

    if ids == [] or env_ids == [],
      do: %{},
      else:
        from(o in EnvOverride,
          where: o.integration_id in ^ids and o.env_id in ^env_ids,
          order_by: [o.env_id]
        )
        |> Repo.all()
        |> Enum.group_by(& &1.integration_id)
  end

  defp endpoint_target(i), do: %{org_id: i.org_id, env_id: i.env_id}

  defp attach_inbound(i, mod) do
    case mod.meta()[:inbound] do
      nil ->
        {:ok, i, nil}

      inbound ->
        attrs =
          Map.merge(
            %{
              name: i.id,
              scheme: inbound_scheme(i, inbound),
              signature_header: inbound[:signature_header],
              timestamp_header: inbound[:timestamp_header],
              description: "Integration #{i.name}",
              secret: inbound_secret(i, inbound)
            },
            inbound_headers(i.config)
          )

        with {:ok, e} <- Webhooks.create_incoming(endpoint_target(i), attrs),
             {:ok, i} <- i |> Ecto.Changeset.change(whk_id: e.id) |> Repo.update(),
             # a credential the caller gave is not shown again
             do: {:ok, i, if(attrs.secret, do: nil, else: e.secret)}
    end
  end

  # an install may name its own signature and timestamp headers (Grafana's contact point settings)
  defp inbound_headers(config) do
    for k <- ["signature_header", "timestamp_header"],
        is_binary(config[k]),
        into: %{},
        do: {String.to_existing_atom(k), config[k]}
  end

  # some vendors sign with a credential of the install (`secret_key`, e.g. Dropbox Sign's API key) and not with a secret
  # Ket makes: the endpoint's secret is that credential's value; nil while it is not set or its secret ref has no value
  defp inbound_secret(i, inbound) do
    with key when is_binary(key) <- inbound[:secret_key],
         {:ok, %{^key => value}} <- open(i.credentials_enc, aad(i.id)),
         {:ok, %{^key => secret}} when is_binary(secret) <- refs(%{key => value}, i, i.env_id) do
      secret
    else
      _ -> nil
    end
  end

  defp sync_secret(%Integration{whk_id: nil}, _mod), do: :ok

  defp sync_secret(i, mod) do
    secret = inbound_secret(i, mod.meta()[:inbound] || [])

    with true <- is_binary(secret),
         %{secret: old} when old != secret <- inbound(i),
         {:ok, _} <- Webhooks.update_incoming(endpoint_target(i), i.whk_id, %{secret: secret}) do
      :ok
    else
      {:error, _} = error -> error
      _ -> :ok
    end
  end

  # a changed header setting moves to the inbound endpoint; a removed one goes back to the kind's default
  defp sync_inbound(%Integration{whk_id: nil}, _old, _mod), do: :ok

  defp sync_inbound(i, old, mod) do
    keys = ["signature_header", "timestamp_header"]

    if Map.take(old, keys) == Map.take(i.config, keys) do
      :ok
    else
      inbound = mod.meta()[:inbound] || []

      attrs =
        Map.merge(
          %{
            signature_header: inbound[:signature_header],
            timestamp_header: inbound[:timestamp_header]
          },
          inbound_headers(i.config)
        )

      with {:ok, _} <- Webhooks.update_incoming(endpoint_target(i), i.whk_id, attrs), do: :ok
    end
  end

  # a kind may let its config pick the scheme (`config_scheme: {config key, allowed schemes}`, `form_webhook`)
  defp inbound_scheme(i, inbound) do
    with {key, allowed} <- inbound[:config_scheme],
         name when is_binary(name) <- (i.config || %{})[key],
         scheme when not is_nil(scheme) <- Enum.find(allowed, &(Atom.to_string(&1) == name)) do
      scheme
    else
      _ -> inbound[:scheme]
    end
  end

  defp provides(mod, nil), do: {:ok, mod.capabilities()}

  defp provides(mod, list) when is_list(list) do
    case list -- mod.capabilities() do
      [] when list != [] ->
        {:ok, Enum.uniq(list)}

      [] ->
        {:error, Error.new(:invalid_input, "provides needs at least one capability")}

      extra ->
        {:error,
         Error.new(:invalid_input, "the kind does not provide #{Enum.join(extra, ", ")}", %{
           reason: "unsupported_capability"
         })}
    end
  end

  defp supports(mod, fun, kind) do
    arity = 3

    if function_exported?(mod, fun, arity),
      do: :ok,
      else:
        {:error,
         Error.new(:invalid_input, "#{kind} integrations do not support #{fun}", %{
           reason: "unsupported"
         })}
  end

  defp validate(mod, config, creds, opts \\ []) do
    case Schema.validate(mod.config_schema(), config, creds, opts) do
      :ok ->
        kind_validate(mod, config, creds)

      {:error, errors} ->
        {:error, Error.new(:invalid_input, "invalid integration settings", %{errors: errors})}
    end
  end

  defp kind_validate(mod, config, creds) do
    with :ok <- if(Obs.kind?(mod), do: Obs.check_filter(config), else: :ok),
         :ok <-
           if(function_exported?(mod, :validate, 2), do: mod.validate(config, creds), else: :ok) do
      :ok
    else
      {:error, msg} ->
        {:error, Error.new(:invalid_input, msg, %{reason: "invalid_settings"})}

      _ ->
        :ok
    end
  end

  # pulled annotations need a project to go to
  defp pull_scope(nil, %{"annotations" => d}) when d in ["pull", "both"],
    do:
      {:error,
       Error.new(
         :invalid_input,
         "an organization integration cannot pull annotations (annotations: #{d}): it has no project to put them " <>
           "in. Use annotations: push here, or add the integration in the project's or environment's settings",
         %{reason: "scope"}
       )}

  defp pull_scope(_project_id, _config), do: :ok

  defp only(attrs, allowed, what) do
    case attrs |> Map.keys() |> Enum.reject(&(&1 in allowed)) do
      [] ->
        :ok

      extra ->
        {:error,
         Error.new(
           :invalid_input,
           "#{Enum.join(extra, ", ")} cannot be changed on #{what}",
           %{reason: "scope"}
         )}
    end
  end

  defp fetch_bool(attrs, key) do
    case Map.fetch(attrs, key) do
      {:ok, v} when is_boolean(v) -> {:ok, v}
      _ -> {:error, Error.new(:invalid_input, "#{key} is required")}
    end
  end

  # partial maps: nil removes a key, an absent map keeps everything
  defp merge(old, nil), do: old

  defp merge(old, new) when is_map(new),
    do:
      Enum.reduce(new, old, fn
        {k, nil}, acc -> Map.delete(acc, k)
        {k, v}, acc -> Map.put(acc, k, v)
      end)

  defp compact(map), do: map |> Enum.reject(fn {_k, v} -> v in [nil, ""] end) |> Map.new()

  defp reseal(creds, creds, i), do: {:ok, i.credentials_enc, i.kid}
  defp reseal(creds, _old, i), do: seal(creds, aad(i.id))

  defp seal(creds, _aad) when creds == %{}, do: {:ok, nil, nil}

  defp seal(creds, aad) do
    case Vault.encrypt(Jason.encode!(creds), aad) do
      {:ok, ct, kid} ->
        {:ok, ct, kid}

      {:error, :no_keys} ->
        {:error, Error.new(:unavailable, "no encryption keyring: set KET_ENCRYPTION_KEYS")}

      {:error, _} ->
        {:error, Error.new(:unavailable, "the KMS (KET_KMS_URI) could not wrap the data key")}
    end
  end

  defp open(nil, _aad), do: {:ok, %{}}

  defp open(ct, aad) do
    with {:ok, json} <- Vault.decrypt(ct, aad),
         {:ok, %{} = m} <- Jason.decode(json) do
      {:ok, m}
    else
      _ -> {:error, Error.new(:unavailable, "the stored integration credentials do not decrypt")}
    end
  end

  defp aad(id), do: "int:#{id}"
  defp aad(id, env_id), do: "int:#{id}:#{env_id}"

  # secret refs: the env's project secret, an org install's org secret
  defp refs(creds, i, env_id) do
    Enum.reduce_while(creds, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case ref(v, i, env_id) do
        {:ok, plain} -> {:cont, {:ok, Map.put(acc, k, plain)}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp ref(v, i, env_id) when is_binary(v) do
    case Regex.run(@secret_ref, v) do
      [_, name] -> secret(name, i, env_id)
      nil -> {:ok, v}
    end
  end

  defp ref(v, _i, _env_id), do: {:ok, v}

  defp secret(name, %{project_id: nil} = i, _env_id), do: Ket.Secrets.org_value(i.org_id, name)

  defp secret(name, i, env_id) when is_binary(env_id),
    do: Ket.Secrets.value(i.project_id, env_id, name)

  defp secret(name, _i, nil),
    do:
      {:error,
       Error.new(:unavailable, "secret ref #{name} needs an environment", %{reason: "secret"})}

  # kinds are compiled in, but they call other tools: a crash is that call's failure, not the caller's
  defp safe(fun) do
    fun.()
  rescue
    e ->
      Logger.warning("integration callback raised #{inspect(e.__struct__)}")
      {:error, "the integration failed (#{inspect(e.__struct__)})"}
  catch
    :exit, _ -> {:error, "the integration timed out"}
  end

  defp mask(msg, creds), do: msg |> to_string() |> mask_credentials(creds) |> String.slice(0, 500)

  defp stringify(map), do: map |> Jason.encode!() |> Jason.decode!()
end
