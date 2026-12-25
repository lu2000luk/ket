defmodule Ket.Krm do
  @moduledoc """
  KetResourceMonitor, server side (26 Part B, R-45, #551): monitors, profiles, live configuration, tokens,
  enrollment and the agent API.

    * **Monitors** (`Ket.Krm.Monitor`, `krm_`, env level): `pending` until the first contact, then `online`,
      `degraded` (collector errors, buffer drops, a rejected config, clock skew over 30 s), `offline` (no contact
      for `offline_after`, `Ket.Krm.Presence`) or `disabled`; platform monitors (Railway, 27 §6.2) take their
      state from the platform and may be `retired`. State changes broadcast `{:krm_status, change}` on
      `krm:env:<env_id>`, emit `[:ket, :krm, :status_changed]` and fire the hook family `krm.statusChanged`
      (`Ket.Krm.Hooks`, 26 §15.3, #554, with `krm.configApplied` on acks and `krm.checkChanged` on status
      reports); a changed `machine_id_hash` marks `machine_changed_at` (nothing is blocked, R-1).
    * **Configuration** (`Ket.Krm.Config`): every change that alters a monitor's resolved config (its overrides,
      profiles, a profile it uses, the env defaults) writes a `krm_config_versions` row (`krv_`) and wakes the
      agent's long poll on `krm:monitor:<id>` on every node (Phoenix PubSub). History, diff and rollback; at most
      200 versions per monitor. Vault references (`vault:<name>`) in it are resolved only into the answer to an
      agent whose token has the `config` scope (#548); a changed secret sends the version again.
    * **Tokens** (`api_keys` kind `krm`, `ket_krm_`): one or more per monitor, scopes ⊂ `ingest`, `logs`,
      `config`, `otlp`, `ip_allow`, expiry, rotation with grace (`Ket.Keys.rotate/3`) and instant revoke; valid
      on the agent API only. **Enrollment keys** (same kind, scope `enroll`, `krm_enroll` = name pattern,
      profiles, labels, max uses): a hello with one creates (or adopts a `pending`) monitor and returns that
      monitor's own new token once.
    * **Agent API** (`KetWeb.Krm`, `/krm/v1/*`): `hello/2`, `config_poll/3` (long poll), `config_ack/2`,
      `status_report/2`, `krm.ingest` (`Ket.Krm.Ingest`), on the listener and on the self-monitor's local socket.
    * **Self-monitor** (#553, 26 §10): `Ket.Krm.Self` (instance settings, `ket@<hostname>` monitors),
      `Ket.Krm.Local` (the local socket and the supervised KRM per `api` node) and `Ket.Krm.SelfReport` (Ket's
      internals under the same monitor).
    * **Storage** (#552): `krm_samples`, `krm_rollups` and `krm_series` on every analytics backend through the edge
      WAL (`Ket.Krm.Ingest`, also for OTLP-mode agents: `Ket.Krm.Otlp`), rolled up each minute
      (`Ket.Krm.Rollup`, `Ket.Krm.Sketch`) and read by step (`Ket.Krm.Read`); `Ket.Krm.Metrics` is what queries,
      insights, scripts and the query builder read (#554).

  Env settings live in `environments.settings["krm"]`: `defaults` (a partial config, level 2), `offline_after_s`,
  `max_monitors` (5000), `max_profiles` (50) and `max_series_per_env` (2,000,000; enforced by ingest).
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Analytics,
      Ket.Cluster,
      Ket.Error,
      Ket.Flags,
      Ket.ID,
      Ket.Ingest,
      Ket.Keys,
      Ket.Krm.Sketch,
      Ket.Live,
      Ket.Otel,
      Ket.Repo,
      Ket.Telemetry,
      Ket.Scripts,
      Ket.Secrets,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Wire
    ],
    exports: [
      Config,
      ConfigVersion,
      Downloads,
      Hooks,
      Ingest,
      IngestState,
      Install,
      Local,
      Metrics,
      Monitor,
      Otlp,
      Presence,
      Profile,
      Read,
      Retention,
      Rollup,
      Self,
      SelfReport
    ]

  import Ecto.Query

  alias Ket.Error
  alias Ket.Keys
  alias Ket.Keys.{Grants, Key}
  alias Ket.Krm.{Config, ConfigVersion, Hooks, IngestState, Monitor, Presence, Profile, Rollup}
  alias Ket.Repo
  alias Ket.Repo.Page

  # the native protocol versions this server speaks (26 §9.3: the current and the previous one)
  @protocol 1
  @min_protocol 1
  @max_versions 200
  @max_inventory 262_144
  @skew_ms 30_000
  @setting_defaults %{
    "defaults" => %{},
    "offline_after_s" => nil,
    "max_monitors" => 5000,
    "max_profiles" => 50,
    "max_series_per_env" => 2_000_000
  }

  @doc false
  # `load: false` (no app DB): contacts are recorded but never flushed
  def child_specs(opts), do: [{Presence, opts}, {IngestState, opts}]

  @doc "This context's `Ket.Jobs` contribution: the rollup each minute (queue `rollups`)."
  def jobs, do: [crontab: [Rollup.cron()]]

  @doc "The agent protocol range this server accepts: `{min, max}`."
  @spec protocols() :: {pos_integer(), pos_integer()}
  def protocols, do: {@min_protocol, @protocol}

  @doc "The KRM version this Ket ships (KRM follows Ket's version, 26 §11.4)."
  @spec bundled_version() :: String.t()
  def bundled_version, do: to_string(Application.spec(:ket, :vsn) || "0.0.0")

  # --- settings ---------------------------------------------------------------------------------------------------

  @doc "The env's KRM settings (`environments.settings[\"krm\"]` over the defaults)."
  @spec settings(map()) :: map()
  def settings(env), do: Map.merge(@setting_defaults, (env.settings || %{})["krm"] || %{})

  @doc """
  Changes the env's KRM settings (omitted keys kept; `defaults` replaces the env's partial config) and pushes a new
  config version to every monitor of the env whose resolved config changes. Refused when a monitor's config would
  turn invalid.
  """
  @spec update_settings(map(), map(), String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def update_settings(env, attrs, author) do
    env = Ket.Tenancy.lock_environment(env)
    old = settings(env)
    new = Map.merge(old, Map.take(attrs, Map.keys(@setting_defaults)))

    with :ok <- partial_ok(new["defaults"], "defaults"),
         {:ok, env} <-
           Ket.Tenancy.update_environment(env, %{
             settings: Map.put(env.settings || %{}, "krm", new)
           }),
         {:ok, _} <- repush(env_monitors(env.id), author, "env defaults changed") do
      {:ok, settings(env)}
    end
  end

  defp env_monitors(env_id), do: Repo.all(from(m in Monitor, where: m.env_id == ^env_id))

  # --- monitors ---------------------------------------------------------------------------------------------------

  @doc """
  Monitors of `env_ids`, by name, paged. Opts: `state`, `label` (`key` or `key=value`), `profile_id`, `os`,
  `platform`, `group_key`, `hide_retired` (no `retired` rows unless `state` asks), `q` (name, description,
  hostname), `limit`, `after`.
  """
  @spec list_monitors([String.t()], keyword()) :: {:ok, Page.page()} | {:error, Error.t()}
  def list_monitors(env_ids, opts) do
    q = from(m in Monitor, where: m.env_id in ^env_ids)
    q = if opts[:state], do: from(m in q, where: m.state == ^opts[:state]), else: q

    q =
      if opts[:hide_retired] == true and is_nil(opts[:state]),
        do: from(m in q, where: m.state != "retired"),
        else: q

    q = if opts[:os], do: from(m in q, where: m.os == ^opts[:os]), else: q
    q = if opts[:platform], do: from(m in q, where: m.platform == ^opts[:platform]), else: q
    q = if opts[:group_key], do: from(m in q, where: m.group_key == ^opts[:group_key]), else: q

    q
    |> Page.search([:name, :description, :hostname], opts[:q])
    |> Repo.all()
    |> Enum.filter(&(label_match?(&1, opts[:label]) and profile_match?(&1, opts[:profile_id])))
    |> Page.list(&[&1.name, &1.id], opts[:limit], opts[:after])
  end

  @doc """
  The names of an env's monitors by monitor UUID (the analytics tables' `monitor_id`): the PromQL `monitor` and
  `instance` labels (26 §15.4).
  """
  @spec monitor_names(String.t()) :: %{String.t() => String.t()}
  def monitor_names(env_id) do
    from(m in Monitor, where: m.env_id == ^env_id, select: {m.id, m.name})
    |> Repo.all()
    |> Map.new(fn {id, name} ->
      {:ok, bin} = Ket.ID.decode(id, "krm")
      {Ecto.UUID.load!(bin), name}
    end)
  end

  defp label_match?(_m, nil), do: true

  defp label_match?(m, label) do
    case String.split(label, "=", parts: 2) do
      [k, v] -> Map.get(m.labels, k) == v
      [k] -> Map.has_key?(m.labels, k)
    end
  end

  defp profile_match?(_m, nil), do: true
  defp profile_match?(m, pid), do: pid in m.profile_ids

  @doc "A monitor of the target env by `krm_` id or name."
  @spec get_monitor(map(), String.t()) :: {:ok, Monitor.t()} | {:error, Error.t()}
  def get_monitor(%{env_id: env_id}, ref) do
    q =
      case Ket.ID.decode(ref, "krm") do
        {:ok, _} -> from(m in Monitor, where: m.env_id == ^env_id and m.id == ^ref)
        :error -> from(m in Monitor, where: m.env_id == ^env_id and m.name == ^ref)
      end

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "no KRM monitor #{ref}")}
      m -> {:ok, m}
    end
  end

  @doc """
  Creates a monitor (`pending`) with its first config version. `attrs`: `name`, `description`, `profile_ids`,
  `labels`, `overrides`, `lock`, `offline_after_s`, `transport_hint`; a platform's poller also sets `platform`,
  `platform_ref` and `group_key` (27 §6.2). Retired monitors do not count toward `max_monitors`. `enrolled?`: an agent
  makes it, which must get in even when its profiles name a secret without a value (its monitor then says so).
  """
  @spec create_monitor(map(), map(), String.t() | nil, boolean()) ::
          {:ok, Monitor.t()} | {:error, term()}
  def create_monitor(target, attrs, author, enrolled? \\ false) do
    settings = settings(target.env)

    count =
      Repo.aggregate(
        from(m in Monitor, where: m.env_id == ^target.env_id and m.state != "retired"),
        :count
      )

    with :ok <- cap(count, settings["max_monitors"], "monitors"),
         attrs = fold_monitor_attrs(attrs, %{}),
         :ok <- partial_ok(attrs["overrides"], "overrides"),
         :ok <- profiles_ok(target.env_id, attrs["profile_ids"] || []),
         {:ok, m} <-
           %Monitor{
             org_id: target.org_id,
             project_id: target.project_id,
             env_id: target.env_id,
             self: attrs["self"] == true,
             platform: attrs["platform"],
             platform_ref: attrs["platform_ref"] || %{},
             group_key: attrs["group_key"],
             created_by: author
           }
           |> Monitor.changeset(attrs)
           |> Repo.insert(),
         do: push(m, author, "created", not enrolled?)
  end

  # labels and lock are config keys: they live in the monitor's overrides (level 4)
  defp fold_monitor_attrs(attrs, overrides) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    base = Map.get(attrs, "overrides") || overrides

    o =
      Enum.reduce(["labels", "lock"], base, fn k, acc ->
        if Map.has_key?(attrs, k), do: Map.put(acc, k, attrs[k]), else: acc
      end)

    Map.put(attrs, "overrides", o)
  end

  defp cap(count, max, what) when is_integer(max) and count >= max,
    do: {:error, Error.new(:conflict, "this environment already has #{max} KRM #{what}")}

  defp cap(_count, _max, _what), do: :ok

  defp profiles_ok(env_id, ids) do
    known =
      Repo.all(from(p in Profile, where: p.env_id == ^env_id, select: p.id))
      |> MapSet.new()

    case Enum.reject(ids, &MapSet.member?(known, &1)) do
      [] -> :ok
      bad -> {:error, Error.new(:invalid_input, "unknown profiles", %{profile_ids: bad})}
    end
  end

  defp partial_ok(nil, _what), do: :ok

  defp partial_ok(partial, what) do
    case Config.check_partial(partial) do
      [] -> :ok
      problems -> {:error, invalid(what, problems)}
    end
  end

  defp invalid(what, problems),
    do: Error.new(:invalid_input, "invalid KRM config (#{what})", %{errors: problems})

  @doc """
  Changes a monitor: `name`, `description`, `profile_ids` (ordered, later wins), `labels`, `lock`,
  `offline_after_s`, `transport_hint`; pushes a new config version when the resolved config changes.
  """
  @spec update_monitor(Monitor.t(), map(), String.t() | nil) ::
          {:ok, Monitor.t()} | {:error, term()}
  def update_monitor(m, attrs, author) do
    attrs = fold_monitor_attrs(attrs, m.overrides)

    with :ok <- partial_ok(attrs["overrides"], "overrides"),
         :ok <- profiles_ok(m.env_id, attrs["profile_ids"] || []),
         {:ok, m} <- m |> Monitor.changeset(attrs) |> Repo.update(),
         do: push(m, author, summary(attrs))
  end

  defp summary(attrs) do
    keys = attrs |> Map.keys() |> Enum.reject(&(&1 == "overrides")) |> Enum.sort()
    if keys == [], do: "overrides changed", else: "changed " <> Enum.join(keys, ", ")
  end

  @doc "Deletes a monitor, its versions and revokes its tokens (stored metrics stay until their retention ends)."
  @spec delete_monitor(Monitor.t()) :: {:ok, Monitor.t()} | {:error, term()}
  def delete_monitor(m) do
    revoke_tokens(m, nil)
    Repo.delete(m)
  end

  @doc "Enables or disables a monitor: a disabled monitor's agent is refused (`403`) until re-enabled."
  @spec set_enabled(Monitor.t(), boolean()) :: {:ok, Monitor.t()} | {:error, term()}
  def set_enabled(%Monitor{} = m, enabled) do
    with {:ok, m} <- m |> Ecto.Changeset.change(enabled: enabled) |> Repo.update(),
         do: toggled(m, enabled)
  end

  defp toggled(m, false), do: set_state(m, "disabled", "disabled by an admin")

  defp toggled(%Monitor{state: "disabled"} = m, true),
    do: set_state(m, if(m.last_seen_at, do: "offline", else: "pending"), "enabled")

  defp toggled(m, true), do: {:ok, m}

  @doc """
  Changes a monitor's state (`from` must still be current: one node wins a race) and broadcasts the change on
  `krm:env:<env_id>` plus `[:ket, :krm, :status_changed]`.
  """
  @spec set_state(Monitor.t(), String.t(), String.t() | nil) :: {:ok, Monitor.t()}
  def set_state(%Monitor{state: state} = m, state, _reason), do: {:ok, m}

  def set_state(%Monitor{} = m, state, reason) do
    now = DateTime.utc_now()

    {n, _} =
      Repo.update_all(from(x in Monitor, where: x.id == ^m.id and x.state == ^m.state),
        set: [state: state, state_reason: reason, state_changed_at: now, updated_at: now]
      )

    if n == 1 do
      change = %{
        monitor_id: m.id,
        name: m.name,
        env_id: m.env_id,
        from: m.state,
        to: state,
        reason: reason
      }

      Repo.after_commit(fn ->
        Phoenix.PubSub.broadcast(Ket.PubSub, "krm:env:#{m.env_id}", {:krm_status, change})
        :telemetry.execute([:ket, :krm, :status_changed], %{count: 1}, change)
        Hooks.status_changed(m, change)
      end)

      {:ok, %{m | state: state, state_reason: reason, state_changed_at: now}}
    else
      {:ok, m}
    end
  end

  @doc "The live status of a monitor (26 §9.4): the row plus this node's newest contact."
  @spec status(Monitor.t()) :: map()
  def status(%Monitor{} = m) do
    local = Presence.last_seen(m.id)

    last =
      case {m.last_seen_at, local} do
        {nil, l} -> l
        {s, nil} -> s
        {s, l} -> if DateTime.compare(l, s) == :gt, do: l, else: s
      end

    %{monitor: %{m | last_seen_at: last}, update_available: update_available?(m.agent_version)}
  end

  @doc "Whether an agent version is older than the KRM version bundled with this Ket."
  @spec update_available?(String.t() | nil) :: boolean()
  def update_available?(nil), do: false

  def update_available?(v) do
    with {:ok, have} <- Version.parse(v),
         {:ok, bundled} <- Version.parse(bundled_version()) do
      Version.compare(have, bundled) == :lt
    else
      _ -> false
    end
  end

  # --- presence ---------------------------------------------------------------------------------------------------

  @doc false
  # `Ket.Krm.Presence.flush/0`: the newest contact times of this node
  def flush_seen(seen) do
    for {id, us} <- seen do
      at = DateTime.from_unix!(us, :microsecond)

      Repo.update_all(
        from(m in Monitor,
          where: m.id == ^id and (is_nil(m.last_seen_at) or m.last_seen_at < ^at)
        ),
        set: [last_seen_at: at]
      )
    end

    :ok
  end

  @doc false
  # `Ket.Krm.Presence.flush/0`: online and degraded monitors past their offline_after (plus `margin_s`) go offline
  def sweep_offline(now, margin_s) do
    floor = DateTime.add(now, -(60 + margin_s), :second)

    candidates =
      Repo.all(
        from(m in Monitor,
          where: m.state in ["online", "degraded"] and m.last_seen_at < ^floor
        )
      )

    settings = candidates |> Enum.map(& &1.env_id) |> Enum.uniq() |> env_settings()
    flush = flush_intervals(candidates)

    for m <- candidates,
        cutoff =
          DateTime.add(
            now,
            -(offline_after(m, settings[m.env_id], flush[m.id]) + margin_s),
            :second
          ),
        DateTime.compare(m.last_seen_at, cutoff) == :lt do
      set_state(m, "offline", "no contact")
    end

    :ok
  end

  defp env_settings(env_ids) do
    for id <- env_ids, env = Ket.Tenancy.get_environment(id), into: %{}, do: {id, settings(env)}
  end

  defp flush_intervals(monitors) do
    ids = Enum.map(monitors, & &1.config_version_id) |> Enum.reject(&is_nil/1)

    from(v in ConfigVersion, where: v.id in ^ids, select: {v.monitor_id, v.config})
    |> Repo.all()
    |> Map.new(fn {mid, c} -> {mid, Config.ms(c["flush_interval"])} end)
  end

  @doc "The seconds without contact after which a monitor is offline: its own, the env's, else 3 × flush (≥ 60 s)."
  @spec offline_after(Monitor.t(), map() | nil, non_neg_integer() | nil) :: pos_integer()
  def offline_after(m, settings, flush_ms) do
    m.offline_after_s || (settings || %{})["offline_after_s"] ||
      max(div(3 * (flush_ms || 10_000), 1000), 60)
  end

  # --- configuration ----------------------------------------------------------------------------------------------

  @doc "Resolves a monitor's config: levels 1–4 plus its reported local overrides (`Ket.Krm.Config.resolve/2`)."
  @spec resolve(Monitor.t(), map() | nil) :: map()
  def resolve(%Monitor{} = m, settings \\ nil) do
    settings = settings || settings(Ket.Tenancy.get_environment(m.env_id))
    Config.resolve(layers(m, settings), m.local_overrides || %{})
  end

  defp layers(m, settings) do
    profiles =
      if m.profile_ids == [],
        do: %{},
        else: Map.new(Repo.all(from(p in Profile, where: p.id in ^m.profile_ids)), &{&1.id, &1})

    [{"env", settings["defaults"] || %{}}] ++
      for(pid <- m.profile_ids, p = profiles[pid], do: {"profile:" <> pid, p.config}) ++
      [{"monitor", m.overrides || %{}}]
  end

  # a new version when the resolved config changed; the agent's long poll wakes on every node after commit
  defp push(m, author, summary, secrets? \\ true) do
    res = resolve(m)

    case Config.check(res.config) ++ if(secrets?, do: unset_headers(m, res.config), else: []) do
      [] -> write_version(m, res.config, author, summary)
      problems -> {:error, invalid(m.name, problems)}
    end
  end

  # the agent refuses a whole config whose OTLP headers name a secret without a value: say so when it is saved. A
  # scrape target or a check without its secret fails alone, on the agent.
  defp unset_headers(m, config) do
    for {header, "vault:" <> name} <- get_in(config, ["transport", "otlp", "headers"]) || %{},
        secret(m, name) == nil,
        do: %{
          path: "transport.otlp.headers.#{header}",
          message:
            "the secret #{name} has no value in this environment: set it under Settings, Secrets, then save again"
        }
  end

  defp write_version(m, config, author, summary) do
    sha = Config.sha256(config)
    current = m.config_version_id && Repo.get(ConfigVersion, m.config_version_id)

    if current && current.sha256 == sha do
      {:ok, m}
    else
      version = m.config_version + 1

      v =
        Repo.insert!(%ConfigVersion{
          monitor_id: m.id,
          env_id: m.env_id,
          version: version,
          config: config,
          sha256: sha,
          inputs: %{"overrides" => m.overrides, "profile_ids" => m.profile_ids},
          summary: summary,
          author: author
        })

      {:ok, m} =
        m
        |> Ecto.Changeset.change(
          config_version_id: v.id,
          config_version: version,
          labels: config["labels"] || %{}
        )
        |> Repo.update()

      prune(m.id, version)

      Repo.after_commit(fn ->
        Phoenix.PubSub.broadcast(Ket.PubSub, "krm:monitor:#{m.id}", {:krm_config, v.id})
      end)

      {:ok, m}
    end
  end

  defp prune(monitor_id, version) when version > @max_versions do
    Repo.delete_all(
      from(v in ConfigVersion,
        where: v.monitor_id == ^monitor_id and v.version <= ^(version - @max_versions)
      )
    )
  end

  defp prune(_monitor_id, _version), do: :ok

  defp repush(monitors, author, summary) do
    Enum.reduce_while(monitors, {:ok, []}, fn m, {:ok, acc} ->
      case push(m, author, summary) do
        {:ok, m} -> {:cont, {:ok, [m | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  @doc """
  What `config` lets KRM do inside other processes (BEAM attach, py-spy, rbspy, inspector signal, 26 §24), for the
  audit diff of a change: `%{}` when `old` lets it do the same.
  """
  @spec opt_ins_changed(map() | nil, map() | nil) :: map()
  def opt_ins_changed(old, new) do
    case {Config.Runtimes.opt_ins(old), Config.Runtimes.opt_ins(new)} do
      {same, same} -> %{}
      {old, new} -> %{runtime_opt_ins: [old, new]}
    end
  end

  @doc """
  What the env's configs do with secrets (`Ket.Krm.Config.secret_uses/1`): its defaults, its profiles and the current
  configs of `monitors` (ids, or `:all`). An Op that changes a config compares this before and after its change.
  """
  @spec secret_uses(String.t(), [String.t()] | :all) :: MapSet.t()
  def secret_uses(env_id, monitors) do
    settings = settings(Ket.Tenancy.get_environment(env_id))
    profiles = Repo.all(from(p in Profile, where: p.env_id == ^env_id, select: p.config))

    current =
      from(m in Monitor,
        join: v in ConfigVersion,
        on: v.id == m.config_version_id,
        where: m.env_id == ^env_id,
        select: v.config
      )

    current =
      if monitors == :all, do: current, else: from([m, _v] in current, where: m.id in ^monitors)

    [settings["defaults"] || %{} | profiles ++ Repo.all(current)]
    |> Enum.flat_map(&Config.secret_uses/1)
    |> MapSet.new()
  end

  @doc """
  A monitor's config view: the current version, `config` (levels 1–4, what the agent gets), `effective` (with the
  local overrides the agent reported), `sources` per leaf path, `local` (applied and ignored overrides) and `lock`.
  """
  @spec config_view(Monitor.t()) :: map()
  def config_view(%Monitor{} = m) do
    res = resolve(m)
    v = m.config_version_id && Repo.get(ConfigVersion, m.config_version_id)

    Map.merge(res, %{
      monitor: m,
      version: v,
      lock: res.config["lock"] || "none",
      agent_report: m.overrides_report
    })
  end

  @doc """
  Changes a monitor's own overrides: `overrides` replaces them, `patch` deep-merges into them (`null` drops a key);
  a new version when the resolved config changes. `summary` describes the change in the history.
  """
  @spec update_config(Monitor.t(), map(), String.t() | nil, String.t() | nil) ::
          {:ok, Monitor.t()} | {:error, term()}
  def update_config(m, attrs, author, summary) do
    overrides =
      case attrs do
        %{overrides: o} when is_map(o) -> o
        %{patch: p} when is_map(p) -> Config.merge(m.overrides || %{}, p)
        _ -> m.overrides
      end

    with :ok <- partial_ok(overrides, "overrides"),
         {:ok, m} <- m |> Monitor.changeset(%{overrides: overrides}) |> Repo.update(),
         do: push(m, author, summary || "config changed")
  end

  @doc """
  Validates a config: `partial` (a profile, overrides or env defaults) against the schema, and with a monitor the
  resolved config it would give as that monitor's overrides. `{problems, effective | nil}`.
  """
  @spec validate(map() | nil, term(), Monitor.t() | nil) :: {[map()], map() | nil}
  def validate(_settings, partial, nil), do: {Config.check_partial(partial), nil}

  def validate(settings, partial, %Monitor{} = m) do
    case Config.check_partial(partial) do
      [] ->
        res = Config.resolve(layers(%{m | overrides: partial}, settings), %{})
        {Config.check(res.config) ++ unset_headers(m, res.config), res.config}

      problems ->
        {problems, nil}
    end
  end

  @doc "A monitor's config versions, newest first, paged."
  @spec versions(Monitor.t(), keyword()) :: {:ok, Page.page()} | {:error, Error.t()}
  def versions(m, opts) do
    from(v in ConfigVersion, where: v.monitor_id == ^m.id)
    |> Page.query([desc: :version, desc: :id], opts[:limit], opts[:after])
  end

  @doc "One version of a monitor by `krv_` id or number."
  @spec get_version(Monitor.t(), String.t() | integer()) ::
          {:ok, ConfigVersion.t()} | {:error, Error.t()}
  def get_version(m, ref) do
    base = from(v in ConfigVersion, where: v.monitor_id == ^m.id)

    q =
      cond do
        is_integer(ref) ->
          from(v in base, where: v.version == ^ref)

        not is_binary(ref) ->
          nil

        match?({:ok, _}, Ket.ID.decode(ref, "krv")) ->
          from(v in base, where: v.id == ^ref)

        Regex.match?(~r/\A[0-9]{1,9}\z/, ref) ->
          from(v in base, where: v.version == ^String.to_integer(ref))

        true ->
          nil
      end

    case q && Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "no config version #{ref}")}
      v -> {:ok, v}
    end
  end

  @doc "The changed leaves between two versions (default: the applied one, else the previous, to the current)."
  @spec diff(Monitor.t(), term(), term()) :: {:ok, map()} | {:error, Error.t()}
  def diff(m, from_ref, to_ref) do
    with {:ok, to} <- get_version(m, to_ref || m.config_version),
         {:ok, from} <- from_version(m, from_ref, to) do
      {:ok, %{from: from, to: to, changes: Config.diff(from_config(from), to.config)}}
    end
  end

  defp from_version(m, nil, to) do
    ref =
      if m.applied_version && m.applied_version != to.version,
        do: m.applied_version,
        else: to.version - 1

    if ref >= 1, do: get_version(m, ref), else: {:ok, nil}
  end

  defp from_version(m, ref, _to), do: get_version(m, ref)

  defp from_config(nil), do: %{}
  defp from_config(v), do: v.config

  @doc """
  Restores the monitor's own settings (overrides and profiles) of an earlier version and pushes the result as a new
  version (profiles and env defaults are read as they are now).
  """
  @spec rollback(Monitor.t(), term(), String.t() | nil) :: {:ok, Monitor.t()} | {:error, term()}
  def rollback(m, ref, author) do
    with {:ok, v} <- get_version(m, ref),
         ids = Enum.filter(v.inputs["profile_ids"] || [], &(&1 in existing_profiles(m.env_id))),
         {:ok, m} <-
           m
           |> Monitor.changeset(%{overrides: v.inputs["overrides"] || %{}, profile_ids: ids})
           |> Repo.update() do
      push(m, author, "rollback to version #{v.version}")
    end
  end

  defp existing_profiles(env_id),
    do: Repo.all(from(p in Profile, where: p.env_id == ^env_id, select: p.id))

  # --- profiles ---------------------------------------------------------------------------------------------------

  @doc "The env's profiles in list order, paged; each with the ids of the monitors using it."
  @spec list_profiles(map(), keyword()) :: {:ok, Page.page()} | {:error, Error.t()}
  def list_profiles(%{env_id: env_id}, opts) do
    from(p in Profile, where: p.env_id == ^env_id)
    |> Page.search([:name, :description], opts[:q])
    |> Page.query([asc: :position, asc: :name, asc: :id], opts[:limit], opts[:after])
  end

  @doc "The monitors of the env using each of `profile_ids`: `%{krp_ => [krm_]}`."
  @spec profile_users(String.t(), [String.t()]) :: %{String.t() => [String.t()]}
  def profile_users(env_id, profile_ids) do
    monitors =
      Repo.all(from(m in Monitor, where: m.env_id == ^env_id, select: {m.id, m.profile_ids}))

    Map.new(profile_ids, fn pid -> {pid, for({mid, ids} <- monitors, pid in ids, do: mid)} end)
  end

  @doc "A profile of the env by `krp_` id or name."
  @spec get_profile(map(), String.t()) :: {:ok, Profile.t()} | {:error, Error.t()}
  def get_profile(%{env_id: env_id}, ref) do
    q =
      case Ket.ID.decode(ref, "krp") do
        {:ok, _} -> from(p in Profile, where: p.env_id == ^env_id and p.id == ^ref)
        :error -> from(p in Profile, where: p.env_id == ^env_id and p.name == ^ref)
      end

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "no KRM profile #{ref}")}
      p -> {:ok, p}
    end
  end

  @doc "Creates a profile (`name`, `description`, `config`), last in the list."
  @spec create_profile(map(), map(), String.t() | nil) :: {:ok, Profile.t()} | {:error, term()}
  def create_profile(target, attrs, author) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    existing = Repo.all(from(p in Profile, where: p.env_id == ^target.env_id, select: p.position))

    with :ok <- cap(length(existing), settings(target.env)["max_profiles"], "profiles"),
         :ok <- partial_ok(attrs["config"], "profile config") do
      %Profile{
        org_id: target.org_id,
        project_id: target.project_id,
        env_id: target.env_id,
        position: Enum.max(existing, fn -> -1 end) + 1,
        created_by: author
      }
      |> Profile.changeset(attrs)
      |> Repo.insert()
    end
  end

  @doc "Changes a profile and pushes a new version to every monitor using it whose resolved config changes."
  @spec update_profile(Profile.t(), map(), String.t() | nil) ::
          {:ok, Profile.t()} | {:error, term()}
  def update_profile(p, attrs, author) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    with :ok <- partial_ok(attrs["config"], "profile config"),
         {:ok, p} <- p |> Profile.changeset(attrs) |> Repo.update(),
         {:ok, _} <- repush(users(p), author, "profile #{p.name} changed") do
      {:ok, p}
    end
  end

  defp users(p) do
    p.env_id |> env_monitors() |> Enum.filter(&(p.id in &1.profile_ids))
  end

  @doc "Deletes a profile: monitors using it drop it and get a new version."
  @spec delete_profile(Profile.t(), String.t() | nil) :: {:ok, Profile.t()} | {:error, term()}
  def delete_profile(p, author) do
    with {:ok, _} <-
           p
           |> users()
           |> Enum.map(fn m ->
             {:ok, m} =
               m
               |> Ecto.Changeset.change(profile_ids: List.delete(m.profile_ids, p.id))
               |> Repo.update()

             m
           end)
           |> repush(author, "profile #{p.name} deleted") do
      Repo.delete(p)
    end
  end

  @doc """
  Reorders profiles: with a monitor, its assigned profiles (`ids` must be the same set; later ones win, so a new
  version follows); without, the env's list order.
  """
  @spec reorder_profiles(map(), [String.t()], Monitor.t() | nil, String.t() | nil) ::
          {:ok, term()} | {:error, term()}
  def reorder_profiles(_target, ids, %Monitor{} = m, author) do
    if Enum.sort(ids) == Enum.sort(m.profile_ids) and length(Enum.uniq(ids)) == length(ids) do
      update_monitor(m, %{profile_ids: ids}, author)
    else
      {:error,
       Error.new(:invalid_input, "profile_ids must list the monitor's profiles, each once")}
    end
  end

  def reorder_profiles(%{env_id: env_id} = target, ids, nil, _author) do
    with :ok <- profiles_ok(env_id, ids) do
      ids
      |> Enum.with_index()
      |> Enum.each(fn {id, i} ->
        Repo.update_all(from(p in Profile, where: p.env_id == ^env_id and p.id == ^id),
          set: [position: i]
        )
      end)

      list_profiles(target, limit: 200)
    end
  end

  # --- tokens and enrollment --------------------------------------------------------------------------------------

  @doc "The vault references a token of `m` with `attrs[:scopes]` (default all) receives the values of."
  @spec token_secrets(Monitor.t(), map()) :: [term()]
  def token_secrets(m, attrs) do
    if "config" in (attrs[:scopes] || Key.krm_scopes()),
      do: Config.secret_uses(resolve(m).config),
      else: []
  end

  @doc """
  The vault references an agent enrolled with a key of `attrs` receives the values of: the env's defaults and the
  key's profiles, and the configs of the pending monitors the key may adopt.
  """
  @spec enrollment_secrets(map(), map()) :: [term()]
  def enrollment_secrets(%{env_id: env_id}, attrs) do
    pattern = String.split(attrs[:name_pattern] || "*", "*")
    new = %Monitor{env_id: env_id, profile_ids: attrs[:profile_ids] || []}

    pending =
      Repo.all(
        from(m in Monitor,
          where: m.env_id == ^env_id and m.state == "pending" and is_nil(m.last_seen_at)
        )
      )

    [new | Enum.filter(pending, &Grants.glob?(pattern, &1.name))]
    |> Enum.flat_map(&Config.secret_uses(resolve(&1).config))
  end

  @doc "The live tokens of a monitor, newest first."
  @spec tokens(Monitor.t()) :: [Key.t()]
  def tokens(m) do
    Repo.all(
      from(k in Key,
        where: k.kind == :krm and k.monitor_id == ^m.id and is_nil(k.revoked_at),
        order_by: [desc: k.inserted_at]
      )
    )
  end

  @doc """
  Mints a monitor token (`ket_krm_`, returned once). `attrs`: `name`, `scopes` (default all four), `ip_allow`,
  `expires_at`, `description`.
  """
  @spec mint_token(Monitor.t(), map(), String.t() | nil) ::
          {:ok, String.t(), Key.t()} | {:error, term()}
  def mint_token(m, attrs, author) do
    Keys.issue(%{
      kind: :krm,
      org_id: m.org_id,
      env_id: m.env_id,
      monitor_id: m.id,
      name: attrs[:name] || "krm #{m.name}",
      description: attrs[:description],
      scopes: attrs[:scopes] || Key.krm_scopes(),
      ip_allow: attrs[:ip_allow] || [],
      expires_at: attrs[:expires_at],
      created_by: member(author)
    })
  end

  defp member("mem_" <> _ = id), do: id
  defp member(_), do: nil

  @doc """
  Rotates a monitor's token: a new one (returned once) with the newest token's settings; every older live token
  keeps working for `grace_s` (default 24 h). Without a token, mints the first one.
  """
  @spec rotate_token(Monitor.t(), non_neg_integer(), map(), String.t() | nil) ::
          {:ok, String.t(), Key.t()} | {:error, term()}
  def rotate_token(m, grace_s, attrs, author) do
    case tokens(m) do
      [] ->
        mint_token(m, attrs, author)

      [newest | older] ->
        with {:ok, token, key} <- Keys.rotate(newest, grace_s, member(author)) do
          expire(older, DateTime.add(DateTime.utc_now(), grace_s, :second))
          {:ok, token, key}
        end
    end
  end

  # older live tokens end with the grace too
  defp expire(keys, until) do
    for k <- keys,
        k.expires_at == nil or DateTime.compare(k.expires_at, until) == :gt,
        do: Keys.update(k, %{name: k.name, expires_at: until})
  end

  @doc "Revokes one token of a monitor (`key_id`) or all of them (nil), on every node at once."
  @spec revoke_tokens(Monitor.t(), String.t() | nil) :: {:ok, [String.t()]} | {:error, Error.t()}
  def revoke_tokens(m, key_id) do
    keys = tokens(m)
    keys = if key_id, do: Enum.filter(keys, &(&1.id == key_id)), else: keys

    if key_id && keys == [] do
      {:error, Error.new(:not_found, "no live token #{key_id} of this monitor")}
    else
      Enum.each(keys, &Keys.revoke(&1.id))
      {:ok, Enum.map(keys, & &1.id)}
    end
  end

  @doc "The env's live enrollment keys, newest first, paged."
  @spec list_enrollment(map(), keyword()) :: {:ok, Page.page()} | {:error, Error.t()}
  def list_enrollment(%{env_id: env_id}, opts) do
    from(k in Key,
      where:
        k.kind == :krm and k.env_id == ^env_id and is_nil(k.monitor_id) and is_nil(k.revoked_at)
    )
    |> Page.query([desc: :inserted_at, desc: :id], opts[:limit], opts[:after])
  end

  @doc """
  Creates an enrollment key (returned once): `name`, `name_pattern` (a glob monitor names must match, default
  `*`), `profile_ids`, `labels`, `max_uses` (nil = unlimited), `expires_at`, `ip_allow`.
  """
  @spec create_enrollment(map(), map(), String.t() | nil) ::
          {:ok, String.t(), Key.t()} | {:error, term()}
  def create_enrollment(target, attrs, author) do
    with :ok <- profiles_ok(target.env_id, attrs[:profile_ids] || []),
         :ok <- partial_ok(%{"labels" => attrs[:labels] || %{}}, "labels") do
      Keys.issue(%{
        kind: :krm,
        org_id: target.org_id,
        env_id: target.env_id,
        name: attrs[:name],
        description: attrs[:description],
        scopes: ["enroll"],
        ip_allow: attrs[:ip_allow] || [],
        expires_at: attrs[:expires_at],
        created_by: member(author),
        krm_enroll: %{
          "name_pattern" => attrs[:name_pattern] || "*",
          "profile_ids" => attrs[:profile_ids] || [],
          "labels" => attrs[:labels] || %{},
          "max_uses" => attrs[:max_uses]
        }
      })
    end
  end

  @doc "Revokes an enrollment key of the env (monitors it enrolled keep their own tokens)."
  @spec revoke_enrollment(map(), String.t()) :: {:ok, Key.t()} | {:error, Error.t()}
  def revoke_enrollment(%{env_id: env_id}, key_id) do
    key =
      case Ket.ID.decode(key_id, "key") do
        {:ok, _} ->
          Repo.one(
            from(k in Key,
              where:
                k.id == ^key_id and k.env_id == ^env_id and k.kind == :krm and
                  is_nil(k.monitor_id)
            )
          )

        :error ->
          nil
      end

    case key do
      nil ->
        {:error, Error.new(:not_found, "no enrollment key #{key_id}")}

      key ->
        Keys.revoke(key.id)
        {:ok, %{key | revoked_at: DateTime.utc_now()}}
    end
  end

  # --- agent API --------------------------------------------------------------------------------------------------

  @doc """
  Authenticates an agent request (ETS only, `Ket.Keys.authenticate/3` on surface `krm` with the client `ip`):
  `{:ok, auth}` with the actor, `key_id`, `env_id`, `org_id`, `scopes` and `monitor_id` (nil for an enrollment
  key, which carries `enroll` instead).
  """
  @spec authenticate(term(), String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  # shortcut: one indexed key read per agent request for its monitor and scopes; cache them per key id if the agent
  # API gets hot
  def authenticate(token, _ip) when not is_binary(token),
    do: {:error, Error.new(:unauthenticated, "a ket_krm_ token is required")}

  def authenticate(token, ip) do
    with {:ok, %{kind: :krm, env_ids: [env_id]} = actor} <- Keys.authenticate(token, "krm", ip),
         %Key{} = key <- Repo.get(Key, actor.key_id) do
      {:ok,
       %{
         actor: actor,
         key_id: key.id,
         org_id: key.org_id,
         env_id: env_id,
         scopes: key.scopes,
         monitor_id: key.monitor_id,
         enroll: key.krm_enroll && Map.put(key.krm_enroll, "key_name", key.name),
         enroll_ip_allow: key.ip_allow
       }}
    else
      _ -> {:error, Error.new(:unauthenticated, "a valid ket_krm_ token is required")}
    end
  end

  @doc "Whether `auth` carries `scope` (an enrollment key may only say hello)."
  @spec scope?(map(), String.t()) :: boolean()
  def scope?(%{enroll: e}, "enroll") when is_map(e), do: true
  def scope?(%{enroll: e}, _scope) when is_map(e), do: false
  def scope?(%{scopes: scopes}, scope), do: scope in List.wrap(scopes)

  @doc false
  # the monitor of an agent request (`Ket.Krm.Ingest`, `Ket.Krm.Otlp`)
  def agent_monitor(%{monitor_id: nil}),
    do: {:error, Error.new(:forbidden, "an enrollment key may only say hello")}

  def agent_monitor(%{monitor_id: id}) do
    case Repo.get(Monitor, id) do
      nil -> {:error, Error.new(:unauthenticated, "the token's monitor no longer exists")}
      %Monitor{enabled: false} -> {:error, Error.new(:forbidden, "this monitor is disabled")}
      m -> {:ok, m}
    end
  end

  @doc """
  `krm.hello` (26 §9.3): checks the protocol range, enrolls with an enrollment key, records what the agent
  reported and answers with the monitor, its current config, the server time and the protocol. `payload` keys
  (strings): `name`, `agent_version`, `protocol_min`, `protocol_max`, `os`, `arch`, `hostname`, `machine_id_hash`,
  `boot_id`, `available` (collectors it can run), `overrides` (its `krm.toml` `[overrides]`), `runtimes` (detected),
  `sent_at_ms`.
  """
  @spec hello(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def hello(auth, payload) do
    with {:ok, protocol} <- negotiate(payload),
         {:ok, m, token} <- hello_monitor(auth, payload) do
      now = DateTime.utc_now()

      skew =
        if is_integer(payload["sent_at_ms"]),
          do: DateTime.to_unix(now, :millisecond) - payload["sent_at_ms"]

      changed? =
        m.machine_id_hash != nil and payload["machine_id_hash"] not in [nil, m.machine_id_hash]

      {:ok, m} =
        m
        |> Ecto.Changeset.change(
          agent_version: payload["agent_version"],
          protocol: protocol,
          os: payload["os"],
          arch: payload["arch"],
          hostname: payload["hostname"],
          machine_id_hash: payload["machine_id_hash"] || m.machine_id_hash,
          boot_id: payload["boot_id"],
          machine_changed_at: if(changed?, do: now, else: m.machine_changed_at),
          available: List.wrap(payload["available"]),
          local_overrides: payload["overrides"] || %{},
          inventory: hello_inventory(m.inventory, payload),
          clock_skew_ms: skew,
          last_seen_at: now
        )
        |> Repo.update()

      with {:ok, m} <- contact(m),
           {:ok, v} <- current_version(m) do
        # an enrolled monitor's own token has every agent scope
        config? = is_map(auth[:enroll]) or scope?(auth, "config")

        {:ok,
         %{
           monitor: m,
           version: if(config?, do: delivered(m, v), else: v),
           token: token,
           protocol: protocol,
           server_time_ms: DateTime.to_unix(now, :millisecond),
           clock_skew_ms: skew,
           latest_agent_version: bundled_version()
         }}
      end
    end
  end

  defp hello_inventory(inventory, %{"runtimes" => runtimes} = payload) when is_list(runtimes),
    do:
      Map.merge(inventory || %{}, %{
        "runtimes" => runtimes,
        "runtimes_total" => payload["runtimes_total"]
      })

  defp hello_inventory(inventory, _payload), do: inventory

  defp negotiate(payload) do
    lo = payload["protocol_min"] || payload["protocol_max"] || @protocol
    hi = payload["protocol_max"] || lo

    cond do
      not (is_integer(lo) and is_integer(hi)) ->
        {:error, Error.new(:invalid_input, "protocol_min and protocol_max must be integers")}

      hi < @min_protocol or lo > @protocol ->
        {:error,
         Error.new(
           :protocol_unsupported,
           "this Ket speaks KRM protocol #{@min_protocol}..#{@protocol}",
           %{
             min_protocol: @min_protocol,
             max_protocol: @protocol
           }
         )}

      true ->
        {:ok, min(hi, @protocol)}
    end
  end

  defp hello_monitor(%{enroll: e} = auth, payload) when is_map(e), do: enroll(auth, payload)

  defp hello_monitor(auth, _payload) do
    with {:ok, m} <- agent_monitor(auth), do: {:ok, m, nil}
  end

  # 26 §9.2: the enrollment exchange; the name must match the key's pattern; a `pending` monitor of that name is
  # adopted, any other is a conflict
  defp enroll(auth, payload) do
    name = payload["name"]
    pattern = auth.enroll["name_pattern"] || "*"

    with true <- (is_binary(name) and Regex.match?(Monitor.name_format(), name)) || :bad_name,
         true <- Grants.glob?(String.split(pattern, "*"), name) || :pattern,
         {:ok, m} <- enroll_monitor(auth, name),
         :ok <- use_enrollment(auth),
         {:ok, token, _key} <-
           mint_token(
             m,
             %{name: "enrolled by #{auth.enroll["key_name"]}", ip_allow: auth.enroll_ip_allow},
             nil
           ) do
      {:ok, m, token}
    else
      :bad_name ->
        {:error, Error.new(:invalid_input, "hello needs a valid monitor name")}

      :pattern ->
        {:error,
         Error.new(:forbidden, "#{inspect(name)} does not match this enrollment key's names")}

      {:error, %Error{}} = e ->
        e

      {:error, %Ecto.Changeset{} = cs} ->
        {:error, Error.from_changeset(cs)}
    end
  end

  defp enroll_monitor(auth, name) do
    target = %{env_id: auth.env_id}

    case get_monitor(target, name) do
      {:ok, %Monitor{state: "pending", last_seen_at: nil} = m} ->
        {:ok, m}

      {:ok, _} ->
        {:error, Error.new(:conflict, "a monitor named #{name} is already enrolled")}

      {:error, _} ->
        env = Ket.Tenancy.get_environment(auth.env_id)

        create_monitor(
          %{org_id: auth.org_id, project_id: env.project_id, env_id: env.id, env: env},
          %{
            name: name,
            profile_ids: auth.enroll["profile_ids"] || [],
            labels: auth.enroll["labels"] || %{}
          },
          auth.key_id,
          true
        )
    end
  end

  defp use_enrollment(%{key_id: key_id, enroll: e}) do
    q = from(k in Key, where: k.id == ^key_id)

    q =
      if is_integer(e["max_uses"]),
        do: from(k in q, where: k.enroll_uses < ^e["max_uses"]),
        else: q

    case Repo.update_all(q, inc: [enroll_uses: 1]) do
      {1, _} -> :ok
      _ -> {:error, Error.new(:forbidden, "this enrollment key has no uses left")}
    end
  end

  @doc false
  # first contact or back from offline: online (or degraded); the contact time goes to this node's ETS
  def contact(%Monitor{} = m) do
    Presence.seen(m.id)

    if m.state in ["pending", "offline"],
      do: set_state(m, desired_state(m), "contact"),
      else: {:ok, m}
  end

  defp desired_state(m), do: if(degraded_reason(m), do: "degraded", else: "online")

  # 26 §9.1: why a reachable monitor is degraded, nil when it is not
  defp degraded_reason(m) do
    cond do
      m.config_error not in [nil, ""] ->
        "config rejected"

      is_integer(m.clock_skew_ms) and abs(m.clock_skew_ms) > @skew_ms ->
        "clock skew"

      (m.buffer || %{})["dropping"] == true ->
        "buffer dropping"

      Enum.any?(m.collectors || %{}, &match?({_, %{"state" => "error"}}, &1)) ->
        "collector errors"

      true ->
        nil
    end
  end

  defp settle(m) do
    if m.state in ["online", "degraded"],
      do: set_state(m, desired_state(m), degraded_reason(m) || "contact"),
      else: {:ok, m}
  end

  defp current_version(%Monitor{config_version_id: nil} = m) do
    with {:ok, m} <- push(m, nil, "first contact", false), do: current_version(m)
  end

  defp current_version(m), do: {:ok, Repo.get!(ConfigVersion, m.config_version_id)}

  # the version as its agent gets it: vault references replaced by their values. The id then carries a MAC of those
  # values, so the agent's `have` tells a rotated secret from the one it runs.
  defp delivered(m, v) do
    case Config.resolve_secrets(v.config, &secret(m, &1)) do
      {_config, values} when values == %{} ->
        v

      {config, values} ->
        mac = :crypto.mac(:hmac, :sha256, key_base(), :erlang.term_to_binary(Enum.sort(values)))
        tag = mac |> binary_part(0, 12) |> Base.url_encode64()
        %{v | id: "#{v.id}~#{tag}", config: config}
    end
  end

  defp secret(m, name) do
    case Ket.Secrets.value(m.project_id, m.env_id, name) do
      {:ok, value} -> value
      {:error, _} -> nil
    end
  end

  defp key_base,
    do:
      Application.get_env(:ket, :boot, [])[:secret_key_base] ||
        "ket-dev-krm-config-key-base-not-for-production"

  @doc """
  `krm.config_poll`: the monitor's current version when it differs from `have` (the id of the last answer), else waits
  up to `wait_ms` for a change pushed on any node (`krm:monitor:<id>`, or a secret the config refers to) and answers
  `:unchanged` when none came.
  """
  @spec config_poll(map(), String.t() | nil, non_neg_integer()) ::
          {:ok, ConfigVersion.t() | :unchanged} | {:error, Error.t()}
  def config_poll(auth, have, wait_ms) do
    with {:ok, m} <- agent_monitor(auth), {:ok, _} <- contact(m) do
      topic = "krm:monitor:#{m.id}"
      Phoenix.PubSub.subscribe(Ket.PubSub, topic)
      Phoenix.PubSub.subscribe(Ket.PubSub, Ket.Secrets.topic())

      try do
        await(m.id, have, System.monotonic_time(:millisecond) + wait_ms)
      after
        Phoenix.PubSub.unsubscribe(Ket.PubSub, topic)
        Phoenix.PubSub.unsubscribe(Ket.PubSub, Ket.Secrets.topic())
        flush_wakeups()
      end
    end
  end

  defp await(monitor_id, have, deadline) do
    m = %{project_id: project_id} = Repo.get!(Monitor, monitor_id)

    with {:ok, v} <- current_version(m) do
      case delivered(m, v) do
        %{id: ^have} ->
          left = deadline - System.monotonic_time(:millisecond)

          receive do
            {:krm_config, _} -> await(monitor_id, have, deadline)
            {:secrets_changed, ^project_id} -> await(monitor_id, have, deadline)
          after
            max(left, 0) -> {:ok, :unchanged}
          end

        v ->
          {:ok, v}
      end
    end
  end

  defp flush_wakeups do
    receive do
      {:krm_config, _} -> flush_wakeups()
      {:secrets_changed, _} -> flush_wakeups()
    after
      0 -> :ok
    end
  end

  @doc """
  `krm.config_ack`: the agent applied `version` (`ok: true`) or rejected it (`ok: false`, `error`; it keeps the last
  good one), with its `overrides` report (`applied`, `ignored`).
  """
  @spec config_ack(map(), map()) :: {:ok, Monitor.t()} | {:error, Error.t()}
  def config_ack(auth, payload) do
    with {:ok, m} <- agent_monitor(auth),
         {:ok, v} <- get_version(m, version_ref(payload["version"])) do
      ok = payload["ok"] != false

      error =
        if ok, do: nil, else: String.slice(to_string(payload["error"] || "rejected"), 0, 2000)

      now = DateTime.utc_now()

      v |> Ecto.Changeset.change(acked_at: now, ack_ok: ok, ack_error: error) |> Repo.update!()

      changes =
        [
          config_error: error,
          overrides_report: payload["overrides"] || m.overrides_report,
          last_seen_at: now
        ] ++
          if(ok, do: [applied_version_id: v.id, applied_version: v.version], else: [])

      {:ok, m} = m |> Ecto.Changeset.change(changes) |> Repo.update()

      Repo.after_commit(fn ->
        Phoenix.PubSub.broadcast(
          Ket.PubSub,
          "krm:env:#{m.env_id}",
          {:krm_config_applied, %{monitor_id: m.id, version: v.version, ok: ok, error: error}}
        )

        Hooks.config_applied(m, v.version, ok, error)
      end)

      with {:ok, m} <- contact(m), do: settle(m)
    end
  end

  # the id as delivered (`delivered/2`) without the tag of its secrets
  defp version_ref(ref) when is_binary(ref), do: ref |> String.split("~") |> hd()
  defp version_ref(ref), do: ref

  @doc """
  `krm.status_report` (every 60 s and on change): `collectors` (name → `%{state, reason?, message?, grant?}`),
  `buffer` (`bytes`, `oldest_age_s`, `dropped_batches`, `dropped_points`), `inventory` (≤ 256 KiB of JSON),
  `runtimes` (detected, 26 §6.1; `runtimes_total` when the agent cut the list), `clock_skew_ms`, `last_seq`, `transport` (mode, state, last error, last success;
  kept in the inventory as `transport`).
  """
  @spec status_report(map(), map()) :: {:ok, Monitor.t()} | {:error, Error.t()}
  def status_report(auth, payload) do
    inventory =
      (payload["inventory"] || %{})
      |> Map.put("runtimes", payload["runtimes"] || [])
      |> Map.put("runtimes_total", payload["runtimes_total"])
      |> then(
        &if(is_map(payload["transport"]),
          do: Map.put(&1, "transport", payload["transport"]),
          else: &1
        )
      )

    with {:ok, old} <- agent_monitor(auth),
         :ok <- report_ok(payload),
         :ok <- inventory_size(inventory),
         {:ok, m} <-
           old |> Ecto.Changeset.change(status_changes(old, payload, inventory)) |> Repo.update(),
         {:ok, m} <- contact(m) do
      Repo.after_commit(fn -> Hooks.checks_changed(m, old.inventory, inventory) end)
      settle(m)
    end
  end

  defp status_changes(m, payload, inventory) do
    buffer = payload["buffer"] || %{}

    # the agent's drop counters are totals since its start: drops grew since the last report means dropping now
    dropped = (buffer["dropped_batches"] || 0) + (buffer["dropped_points"] || 0)

    [
      collectors: payload["collectors"] || %{},
      buffer: Map.put(buffer, "dropping", dropped > m.dropped_total),
      buffer_bytes: buffer["bytes"] || 0,
      dropped_total: dropped,
      inventory: inventory,
      clock_skew_ms: payload["clock_skew_ms"] || m.clock_skew_ms,
      last_seq: max(payload["last_seq"] || 0, m.last_seq),
      last_seen_at: DateTime.utc_now()
    ]
  end

  # buffer/collectors are free-form JSON in the Op schema: a bad agent must get invalid_input, not a 500
  defp report_ok(payload) do
    buffer = payload["buffer"] || %{}
    collectors = payload["collectors"] || %{}

    cond do
      not Enum.all?(~w(bytes oldest_age_s dropped_batches dropped_points), &count?(buffer[&1])) ->
        {:error,
         Error.new(
           :invalid_input,
           "buffer bytes, oldest_age_s and dropped_* must be non-negative integers"
         )}

      not Enum.all?(collectors, fn {_, v} -> is_map(v) end) ->
        {:error, Error.new(:invalid_input, "collectors must map each name to an object")}

      true ->
        :ok
    end
  end

  defp count?(v), do: v == nil or (is_integer(v) and v >= 0)

  defp inventory_size(inventory) do
    if byte_size(Jason.encode!(inventory)) > @max_inventory,
      do: {:error, Error.new(:payload_too_large, "the inventory is over 256 KiB")},
      else: :ok
  end

  @doc """
  The runtimes the agents of `env_ids` detected (26 §6.1), optionally of one monitor: the list, and how many there are
  (more than listed when an agent found too many for its report).
  """
  @spec runtimes_detected([String.t()], String.t() | nil) :: {[map()], non_neg_integer()}
  def runtimes_detected(env_ids, monitor_id) do
    q = from(m in Monitor, where: m.env_id in ^env_ids, order_by: [asc: m.name])
    q = if monitor_id, do: from(m in q, where: m.id == ^monitor_id), else: q

    {lists, totals} =
      for m <- Repo.all(q) do
        inventory = m.inventory || %{}
        list = inventory["runtimes"] |> List.wrap() |> Enum.filter(&is_map/1)
        total = inventory["runtimes_total"]

        {for(r <- list, do: %{monitor_id: m.id, monitor: m.name, runtime: r}),
         if(is_integer(total), do: max(total, length(list)), else: length(list))}
      end
      |> Enum.unzip()

    {Enum.concat(lists), Enum.sum(totals)}
  end
end
