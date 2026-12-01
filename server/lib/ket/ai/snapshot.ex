defmodule Ket.AI.Snapshot do
  @moduledoc """
  The env AI snapshot of 04 §4.3 for the hot path: ETS `:ket_ai_snapshot`, one entry per environment holding its
  effective providers compiled with that environment's key (`Ket.AI.Providers.effective/1`), its direct-access
  models (OD-57: the explicit per-model choices plus the project/env default for catalog models, `direct_state/3`), the project's aliases with this environment's mappings (`Ket.AI.Aliases.compiled/2`, 04 §6.2), its
  catalog overrides, the default `ket.decider` target (§7.5) when that alias has no mapping, its AI settings
  (`Ket.AI.Settings`, custom redaction patterns compiled), its compiled guardrails (`Ket.AI.Guardrails.load/1`, §14), its
  labelled prompt versions (`Ket.AI.Prompts.load/1`, §15.1), its compiled routing rules
  (`Ket.AI.RoutingRules.compiled/1`, §7.2), its budgets, rate limits and virtual key settings
  (`Ket.AI.Budgets.compile/1`, §10) and the env facts the request row and the spend windows need
  (`org_id`, `project_id`, `retention_days`, the project timezone `tz`), its project id and media settings
  (`Ket.AI.Media.settings/1`, #141), its video job TTL (`Ket.AI.Videos.ttl_min/1`, #142), the project's request
  presets with this environment's labels (`Ket.AI.RequestPresets.compiled/2`, §25.1), the project's compiled search
  providers of the `web` plugin (`Ket.AI.Search.compiled/2`, §25.2, #163) and its enabled online evals
  (`Ket.AI.Evals.load_online/1`, §15.3). A request reads it with one ETS lookup; no app-DB call while the entry is
  fresh.

  The request process that misses loads the entry (one effective-set read plus the 60 s secrets cache). An entry
  lives `@ttl_ms` (the secrets cache TTL, so a rotated key reaches the proxy within about two minutes) and is dropped
  on `{:ai_providers_changed, org_id}` or `{:secrets_changed, _}` (every entry) or `{:ai_direct_models_changed, env_id}` (that env: direct models, alias mappings, guardrails, prompt labels or online evals), `:ai_catalog_changed` (every entry, after
  reloading `Ket.AI.Catalog`'s base on this node), flushed
  locally by the writer and on other nodes by this process's PubSub subscription.

  Without the `ai` role running (no table) `get/1` loads uncached.
  """
  use GenServer

  import Ecto.Query

  alias Ket.AI.{
    AbortPolicy,
    AgentModels,
    Aliases,
    Budgets,
    Catalog,
    DirectModel,
    Evals,
    Guardrails,
    LogLevel,
    Media,
    Prompts,
    Provider,
    Providers,
    RequestPresets,
    RoutingRules,
    Search,
    Settings,
    Videos,
    Window
  }

  alias Ket.Compliance.Retention
  alias Ket.{Error, Repo, Tenancy}

  @table :ket_ai_snapshot
  @ttl_ms 60_000

  @type t :: %{
          providers: %{String.t() => Provider.t()},
          direct: %{{String.t(), String.t()} => AbortPolicy.compiled()},
          direct_off: MapSet.t({String.t(), String.t()}),
          direct_default: boolean(),
          templating: String.t(),
          store_conversations: boolean(),
          drain_max_ms: pos_integer() | nil,
          aliases: %{String.t() => map()},
          overrides: map(),
          decider: {Provider.t(), String.t()} | nil,
          env: %{
            org_id: String.t() | nil,
            project_id: String.t() | nil,
            retention_days: pos_integer(),
            tz: String.t()
          },
          settings: %{
            log_level: :none | :metadata | :full,
            body_retention_days: pos_integer(),
            redact: [{String.t(), term()}]
          },
          limits: map(),
          guardrails: [Guardrails.compiled()],
          prompts: %{{String.t(), String.t()} => Ket.AI.PromptVersion.t()},
          rules: [map()],
          project_id: String.t() | nil,
          media: map(),
          video_ttl_min: pos_integer(),
          presets: %{String.t() => map()},
          search: [Search.compiled()],
          online_evals: [map()],
          at: integer()
        }

  @typedoc """
  A resolved target. `alias`/`alias_id` are nil for a direct name; `route_reason` is `:alias` or `:direct`;
  `default_params` (alias) and `params_override` (target) are merged around the client body by the proxy;
  `mapping` holds the alias's env settings (`retry`, `total_timeout_ms`, ...) or nil.
  """
  @type target :: %{
          required(:provider) => Provider.t(),
          required(:upstream_model) => String.t(),
          required(:on_client_abort) => AbortPolicy.compiled(),
          optional(:kind) => atom() | nil,
          optional(:alias) => String.t() | nil,
          optional(:alias_id) => String.t() | nil,
          optional(:route_reason) => :alias | :direct,
          optional(:default_params) => map(),
          optional(:params_override) => map(),
          optional(:forward_provider_prefs) => boolean(),
          optional(:weight) => non_neg_integer(),
          optional(:priority) => non_neg_integer(),
          optional(:max_rpm) => pos_integer() | nil,
          optional(:mapping) => map() | nil
        }

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    :ets.insert(@table, {:gen, 0})
    Phoenix.PubSub.subscribe(Ket.PubSub, Providers.topic())
    Phoenix.PubSub.subscribe(Ket.PubSub, Ket.Secrets.topic())
    {:ok, nil}
  end

  @impl true
  def handle_info({:ai_providers_changed, _org_id}, s), do: {:noreply, flush_local(:all, s)}
  # a rotated provider key is a secret change (Ket.Secrets drops its cache before broadcasting)
  def handle_info({:secrets_changed, _owner_id}, s), do: {:noreply, flush_local(:all, s)}
  def handle_info({:ai_direct_models_changed, env_id}, s), do: {:noreply, flush_local(env_id, s)}

  def handle_info(:ai_catalog_changed, s) do
    Catalog.reload()
    {:noreply, flush_local(:all, s)}
  end

  def handle_info(_, s), do: {:noreply, s}

  @doc "The snapshot of `env_id` (loaded on a miss or when older than the TTL)."
  @spec get(String.t()) :: t()
  def get(env_id) do
    now = System.monotonic_time(:millisecond)

    case lookup(env_id) do
      [{_, %{at: at} = snap}] when now - at < @ttl_ms -> snap
      _ -> load_and_cache(env_id, now)
    end
  end

  defp lookup(env_id) do
    :ets.lookup(@table, env_id)
  rescue
    ArgumentError -> []
  end

  # an invalidation that lands while we load bumps the generation: that load is used once but not cached
  defp load_and_cache(env_id, now) do
    gen = generation()
    snap = load(env_id, now)
    if gen != nil and generation() == gen, do: :ets.insert(@table, {env_id, snap})
    snap
  end

  defp generation do
    :ets.lookup_element(@table, :gen, 2)
  rescue
    ArgumentError -> nil
  end

  defp load(env_id, now) do
    providers = Map.new(Providers.effective(env_id), &{&1.slug, &1})
    env = Tenancy.get_environment(env_id)
    env_settings = env && env.settings
    project_id = env && env.project_id
    prj = project_id && Tenancy.get_project(project_id)
    aliases = per_project(project_id, &Aliases.compiled(&1, env_id), %{})
    overrides = Catalog.overrides(project_id)
    {direct_on, direct_off} = direct_models(env_id)

    %{
      providers: providers,
      direct: direct_on,
      direct_off: direct_off,
      direct_default: Settings.direct_default(prj && prj.settings, env_settings),
      templating: Settings.templating(prj && prj.settings, env_settings),
      store_conversations: Settings.store_conversations(prj && prj.settings, env_settings),
      aliases: aliases,
      overrides: overrides,
      decider: decider(aliases, providers, overrides),
      env: env_facts(env, prj),
      settings: ai_settings(Settings.effective(env_settings)),
      limits: Budgets.compile(env_id),
      drain_max_ms: drain_max_ms(env),
      guardrails: Guardrails.load(env_id),
      prompts: Prompts.load(env_id),
      rules: RoutingRules.compiled(env_id),
      project_id: project_id,
      media: Media.settings(env_settings),
      video_ttl_min: Videos.ttl_min(env_settings),
      presets: per_project(project_id, &RequestPresets.compiled(&1, env_id), %{}),
      search: per_project(project_id, &Search.compiled(&1, env_id), []),
      online_evals: Evals.load_online(env_id),
      at: now
    }
  end

  # {explicitly on => compiled abort policy, explicitly off}
  defp direct_models(env_id) do
    rows =
      from(d in DirectModel,
        where: d.env_id == ^env_id,
        select: {{d.provider_id, d.upstream_model}, d.enabled, d.on_client_abort}
      )
      |> Repo.all()

    {for({k, true, policy} <- rows, into: %{}, do: {k, AbortPolicy.compile(policy)}),
     for({k, false, _} <- rows, into: MapSet.new(), do: k)}
  end

  @doc """
  Direct access to `{provider_id, upstream_model}` in `snap` (OD-57, 04 §2.2): `{source, abort}`. `source` is
  `:explicit` (a per-model choice, on or off) or `:default` (the project/env "new catalog models allow direct
  access" default, which covers only models in the catalog: `in_catalog?`, a boolean or a 0-arity fun called only when
  the default applies); `abort` is the compiled client-abort policy, nil when access is off.
  """
  @spec direct_state(t(), {String.t(), String.t()}, boolean() | (-> boolean())) ::
          {:explicit | :default, AbortPolicy.compiled() | nil}
  def direct_state(snap, key, in_catalog?) do
    case Map.fetch(snap.direct, key) do
      {:ok, abort} ->
        {:explicit, abort}

      :error ->
        cond do
          MapSet.member?(Map.get(snap, :direct_off, MapSet.new()), key) ->
            {:explicit, nil}

          Map.get(snap, :direct_default, false) and in_catalog?(in_catalog?) ->
            {:default, :cancel}

          true ->
            {:default, nil}
        end
    end
  end

  defp in_catalog?(f) when is_function(f, 0), do: f.()
  defp in_catalog?(b), do: b

  # `fun.(project_id)`, or `empty` for an env without a project
  defp per_project(nil, _fun, empty), do: empty
  defp per_project(project_id, fun, _empty), do: fun.(project_id)

  defp decider(aliases, providers, overrides) do
    case aliases["ket.decider"] do
      %{mapping: nil} -> Catalog.cheapest_decider(Map.values(providers), overrides)
      _ -> nil
    end
  end

  defp env_facts(env, prj) do
    %{
      org_id: prj && prj.org_id,
      project_id: env && env.project_id,
      # the ai_requests policy (06 §5.5.1): the TTL of the request rows
      retention_days: (env && Retention.days(env, "ai_requests")) || 90,
      tz: if(prj && Window.valid_tz?(prj.timezone), do: prj.timezone, else: "UTC")
    }
  end

  defp ai_settings(ai) do
    %{
      log_level: LogLevel.parse(ai["log_level"]),
      body_retention_days: ai["body_retention_days"],
      redact: Settings.compile(ai["redact_patterns"])
    }
  end

  # env setting `settings.ai.drain_max_ms` (04 §3.6 `ai_drain_max_ms`); nil = the node default. A settings change
  # reaches the proxy within the entry TTL.
  defp drain_max_ms(env) do
    case env do
      %{settings: %{"ai" => %{"drain_max_ms" => ms}}} when is_integer(ms) and ms > 0 ->
        min(ms, 3_600_000)

      _ ->
        nil
    end
  end

  @doc """
  Drops `env_id`'s entry (or every entry with `:all`) on this node and tells the other nodes. Called by
  `Ket.AI.Providers` after a change commits.
  """
  @spec flush(String.t() | :all, String.t() | nil) :: :ok
  def flush(:all, org_id) do
    flush_local(:all, :ok)
    Phoenix.PubSub.broadcast(Ket.PubSub, Providers.topic(), {:ai_providers_changed, org_id})
  end

  def flush(env_id, _org_id) do
    flush_local(env_id, :ok)
    Phoenix.PubSub.broadcast(Ket.PubSub, Providers.topic(), {:ai_direct_models_changed, env_id})
  end

  defp flush_local(which, ret) do
    :ets.update_counter(@table, :gen, 1)

    if which == :all,
      do: :ets.match_delete(@table, {:_, %{at: :_}}),
      else: :ets.delete(@table, which)

    ret
  rescue
    ArgumentError -> ret
  end

  @doc """
  Resolves a model name against `snap` (04 §2.2, §6.2): an empty name is alias `default`; an alias slug (exact,
  case-sensitive) yields its env mapping's targets, priority tier first (lower `priority`), then by weight (higher
  first), then listed order, skipping providers that cannot serve the environment (`no_healthy_target` when none
  can). An unmapped `ket.decider` uses the catalog's default decider. Otherwise `<provider_slug>/<upstream_model>`
  is direct access, allowed only when the model's toggle is on in this environment. What a `vk` caller may name
  (`allowed_aliases`, `allow_raw_models`, §10.4) is checked by the proxy first (`Ket.AI.Budgets.model_allowed?/2`).

  This is the configured order; `Ket.AI.Router` filters it and picks within each tier (04 §7.6). `ket.auto` is the
  router's (smartDecide), not an alias.
  """
  @spec resolve(t(), String.t() | nil, atom()) :: {:ok, [target()]} | {:error, Error.t()}
  def resolve(snap, model, key_kind) when model in [nil, ""] do
    case resolve(snap, "default", key_kind) do
      {:error, %Error{code: :unknown_model}} ->
        {:error,
         Error.new(:unknown_model, "no model given and alias default is not configured here")}

      other ->
        other
    end
  end

  def resolve(_snap, "ket.auto", _key_kind),
    do:
      {:error,
       Error.new(
         :unsupported_feature,
         "ket.auto is chosen per request by smartDecide; it has no fixed targets"
       )}

  def resolve(snap, model, key_kind) do
    case Map.fetch(Map.get(snap, :aliases, %{}), model) do
      {:ok, a} -> alias_targets(snap, a)
      :error -> direct(snap, model, key_kind)
    end
  end

  defp alias_targets(%{decider: {p, m}}, %{slug: "ket.decider", mapping: nil} = a),
    do: usable([alias_target(a, nil, p, %{"upstream_model" => m})], a)

  # an unmapped ket.judge (evals, 04 §15.3) judges with ket.decider's targets
  defp alias_targets(%{aliases: %{"ket.decider" => d}} = snap, %{slug: "ket.judge", mapping: nil}),
       do: alias_targets(snap, d)

  # the agent's unmapped modes use the first connected provider's default model (07 §5.2, OD-66)
  defp alias_targets(snap, %{slug: "ket.agent." <> _ = slug, mapping: nil} = a) do
    case AgentModels.default(snap.providers, slug) do
      {p, m} ->
        usable([alias_target(a, nil, p, %{"upstream_model" => m})], a)

      nil ->
        {:error,
         Error.new(
           :unknown_model,
           "#{slug} has no target: connect an AI provider (Settings → AI)"
         )}
    end
  end

  defp alias_targets(_snap, %{mapping: nil, slug: slug}),
    do:
      {:error,
       Error.new(
         :unknown_model,
         "alias #{slug} has no targets in this environment (ai_aliases.set_targets)"
       )}

  defp alias_targets(snap, %{mapping: m} = a) do
    by_id = Map.new(snap.providers, fn {_slug, p} -> {p.id, p} end)

    m.targets
    |> Enum.with_index()
    |> Enum.sort_by(fn {t, i} -> {t["priority"] || 0, -(t["weight"] || 100), i} end)
    |> Enum.map(fn {t, _} ->
      p = by_id[t["provider_id"]]
      if p, do: alias_target(a, m, p, t)
    end)
    |> usable(a)
  end

  defp usable(targets, a) do
    case Enum.filter(targets, &(&1 != nil and &1.provider.usable)) do
      [] ->
        {:error,
         Error.new(:no_healthy_target, "no target of alias #{a.slug} can serve this environment")}

      ts ->
        {:ok, ts}
    end
  end

  defp alias_target(a, m, p, t) do
    %{
      provider: p,
      upstream_model: t["upstream_model"],
      on_client_abort: alias_abort(m),
      kind: a.kind,
      alias: a.slug,
      alias_id: a.id,
      route_reason: :alias,
      default_params: a.default_params,
      params_override: t["params_override"] || %{},
      forward_provider_prefs: t["forward_provider_prefs"] == true,
      weight: t["weight"] || 100,
      priority: t["priority"] || 0,
      max_rpm: t["max_rpm"],
      mapping: m && mapping(m)
    }
  end

  # shortcut: a `when` policy is compiled per resolve; move it into `Aliases.compiled/2` if it shows in profiles
  defp alias_abort(%{on_client_abort_when: w}) when is_binary(w) and w != "",
    do: AbortPolicy.compile(%{when: w})

  defp alias_abort(m), do: (m && m.on_client_abort) || :cancel

  defp mapping(m),
    do: %{
      strategy: m.strategy,
      retry: m.retry || %{},
      total_timeout_ms: m.total_timeout_ms,
      sticky: m.sticky,
      response_cache: m.response_cache || %{},
      on_client_abort_when: m.on_client_abort_when
    }

  defp direct(snap, model, _key_kind) do
    with [slug, upstream] when upstream != "" <- String.split(model, "/", parts: 2),
         %Provider{} = p <- Map.get(snap.providers, slug) do
      # the catalog lookup is needed only when the default decides
      in_catalog? = fn -> Catalog.entry(p, upstream, Map.get(snap, :overrides, %{})) != nil end

      case direct_state(snap, {p.id, upstream}, in_catalog?) do
        {_, nil} ->
          {:error,
           Error.new(
             :model_not_allowed,
             "direct access to #{model} is off in this environment (ai_direct_models.set)"
           )}

        {_, _} when not p.usable ->
          {:error,
           Error.new(
             :no_healthy_target,
             "provider #{slug} cannot serve this environment: #{p.unusable_reason}"
           )}

        {_, abort} ->
          {:ok, [direct_target(snap, p, upstream, abort)]}
      end
    else
      _ -> {:error, Error.new(:unknown_model, "unknown model #{inspect(model)}")}
    end
  end

  defp direct_target(snap, p, upstream, abort) do
    entry = Catalog.entry(p, upstream, Map.get(snap, :overrides, %{}))

    %{
      provider: p,
      upstream_model: upstream,
      on_client_abort: abort,
      # nil: not in the catalog, so the kind is unchecked (04 §24.1)
      kind: entry && Catalog.kind(entry.data),
      alias: nil,
      alias_id: nil,
      route_reason: :direct,
      default_params: %{},
      params_override: %{},
      forward_provider_prefs: false,
      mapping: nil
    }
  end
end
