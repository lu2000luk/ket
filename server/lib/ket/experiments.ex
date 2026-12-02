defmodule Ket.Experiments do
  @moduledoc """
  Experiments (05 §8, §2.2): metrics (project level, `Ket.Experiments.Metric`, definitions checked by
  `Ket.Experiments.Definition`), layers and holdouts (env level, `Ket.Experiments.Layer`), experiments bound to one
  split rule of a flag (`Ket.Experiments.Experiment`), and their analyses (`Ket.Experiments.Result`) computed by
  `Ket.Experiments.Stats` from sufficient statistics that `Ket.Experiments.SQL` aggregates in ClickHouse.

  Lifecycle (§8.5): `draft → running → stopped → concluded`, `archived` from any but running. Starting freezes the
  rule's `expr`, `rollout` and `split` (`Ket.Flags.Store` rejects edits of a frozen rule; `restart/3` re-freezes
  the current rule and resets the analysis window) and binds the rule in the flag payload: exposures through it
  carry the experiment id, and its condition gets the experiment's `gate` prepended (`["layer", salt, start, end]`
  of its layer, `!inLayer(holdout, 0, pct)` for every holdout of the env unless it opts out). One running
  experiment per flag. `conclude/4` records the decision and serves the winner to 100 % of the rule.

  Analyses (`analyze/3`): on demand (at most 1/min per experiment) and from `Ket.Experiments.Jobs.Analyze`
  (hourly for running experiments, daily after 14 days). A concluded experiment is read-only: it takes one final
  analysis when none ran since it stopped, then none. Each result carries `banners` (`Stats.banners/4`). A
  guardrail breach (a metric x variant pair not breached in the previous analysis of this window) or an SRM
  failure (after a passing or no previous analysis) fires `experiment.guardrail_breached` /
  `experiment.srm_mismatch`; a breach stops a running experiment that has `stop_on_guardrail` (`stop_reason`
  "guardrail", audited as the system, `experiment.stopped`, a `stopped_on_guardrail` banner). Lifecycle changes
  fire `experiment.started`, `experiment.stopped` and `experiment.concluded`. `Ket.Experiments.Readout` turns the
  latest result into a verdict and a narrative.

  Behavior policies (05 §8.6.5): `run_policy_experiment/2` creates (or restarts) the experiment of a policy: arms
  `holdout`, `explore` and `policy` by the policy's bucket on its primary flag, no bound rule (the flag payload
  ignores it), the built-in metric `$policy_distance` (`policy_distance_metric/1`) plus the owner's metrics, the
  primary metric also tested as a guardrail. `Ket.Policies` analyzes it (`analyze/3` with `policy:`) and halts the
  policy on harm; the experiment lifecycle Ops refuse it (the policy's lifecycle drives it).

  Guarded rollouts (05 §5.2, OD-54): `Ket.Experiments.Guards` checks rollout plans' guards with the same SQL and
  stats engine and halts a plan on a regression.

  ClickHouse: `opts` `:conn`, `:database`, `:canon_fn`, else `config :ket, Ket.Experiments, ch:, database:,
  canon_fn:` (tests), else `:batch` and the `KET_CH_URL` database.
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Actor,
      Ket.Audit,
      Ket.Error,
      Ket.Flags,
      Ket.Groups,
      Ket.ID,
      Ket.Query,
      Ket.Repo,
      Ket.Tenancy,
      Ket.Types.Icon,
      Ket.Types.JSON,
      Ket.Webhooks
    ],
    exports: [
      Definition,
      Experiment,
      Guards,
      Layer,
      Metric,
      Readout,
      Result,
      SQL,
      Stats,
      Stats.Dist,
      Stats.GB
    ]

  import Ecto.Query, only: [from: 2, lock: 2]

  require Logger

  alias Ket.{Actor, Error, Repo, Tenancy}
  alias Ket.Experiments.{Definition, Experiment, Layer, Metric, Readout, Result, SQL, Stats}
  alias Ket.Experiments.Jobs.Analyze, as: Job
  alias Ket.Experiments.Jobs.Guards, as: GuardsJob
  alias Ket.Flags.Store, as: Flags
  alias Ket.Query.Ctx

  @full 100_000
  @rate_limit_s 60
  @live [:draft, :running, :stopped]
  @system %Actor{kind: :system, id: "system"}

  @doc """
  This context's `Ket.Jobs` contribution: the hourly analysis cron (queue `rollups`, from `Ket.Behavior`) and the
  guarded-rollout checks every 5 minutes (`Ket.Experiments.Guards`, queue `default`).
  """
  def jobs, do: [crontab: Job.cron() ++ [GuardsJob.cron()]]

  # ---- metrics ----

  @doc "Creates a metric of the project."
  @spec create_metric(String.t(), map) :: {:ok, Metric.t()} | {:error, Error.t()}
  def create_metric(project_id, attrs) do
    with {:ok, d} <- Definition.check(attrs[:kind], attrs[:definition]) do
      %Metric{project_id: project_id}
      |> Metric.changeset(Map.put(attrs, :definition, d))
      |> Repo.insert()
      |> result()
    end
  end

  @doc "Updates a metric (the key is fixed; a new kind needs a definition of that kind)."
  @spec update_metric(String.t(), String.t(), map) :: {:ok, Metric.t()} | {:error, Error.t()}
  def update_metric(project_id, ref, attrs) do
    with {:ok, m} <- get_metric(project_id, ref),
         :ok <- check(not builtin?(m), "#{m.key} is a built-in metric and cannot be edited"),
         kind = attrs[:kind] || m.kind,
         {:ok, d} <- Definition.check(kind, attrs[:definition] || m.definition) do
      m
      |> Metric.changeset(attrs |> Map.delete(:key) |> Map.merge(%{kind: kind, definition: d}))
      |> Repo.update()
      |> result()
    end
  end

  @doc "Soft-deletes a metric; `conflict` while a draft, running or stopped experiment uses it."
  @spec delete_metric(String.t(), String.t()) :: {:ok, Metric.t()} | {:error, Error.t()}
  def delete_metric(project_id, ref) do
    with {:ok, m} <- get_metric(project_id, ref),
         :ok <- metric_unused(m) do
      m |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update() |> result()
    end
  end

  defp metric_unused(m) do
    users =
      Repo.all(from e in Experiment, where: e.project_id == ^m.project_id and e.status in ^@live)
      |> Enum.filter(&(m.id in metric_ids(&1)))
      |> Enum.map(& &1.key)

    if users == [],
      do: :ok,
      else: {:error, Error.new(:conflict, "metric is used by experiments", %{experiments: users})}
  end

  @doc "A live metric by `met_` id or key."
  @spec get_metric(String.t(), String.t()) :: {:ok, Metric.t()} | {:error, Error.t()}
  def get_metric(project_id, ref), do: by_ref(live_metrics(project_id), "met", ref, "metric")

  @doc "One page of the project's metrics, oldest first (`Ket.Repo.Page`)."
  @spec page_metrics(String.t(), keyword) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page_metrics(project_id, opts),
    do:
      Repo.Page.query(
        live_metrics(project_id),
        [asc: :inserted_at, asc: :id],
        opts[:limit],
        opts[:after]
      )

  defp live_metrics(project_id),
    do: from(m in Metric, where: m.project_id == ^project_id and is_nil(m.deleted_at))

  # ---- layers ----

  @doc "Creates a layer or holdout in the environment; a holdout re-gates the env's running experiments."
  @spec create_layer(String.t(), map) :: {:ok, Layer.t()} | {:error, Error.t()}
  def create_layer(env_id, attrs) do
    with {:ok, env} <- env(env_id),
         {:ok, l} <-
           %Layer{project_id: env.project_id, env_id: env.id, salt: salt()}
           |> Layer.changeset(attrs)
           |> Repo.insert()
           |> result(),
         :ok <- if(l.kind == :holdout, do: regate(env.id), else: :ok) do
      {:ok, l}
    end
  end

  @doc "Updates a layer's name or a holdout's `holdout_pct` (re-gates the env's running experiments)."
  @spec update_layer(String.t(), String.t(), map) :: {:ok, Layer.t()} | {:error, Error.t()}
  def update_layer(env_id, ref, attrs) do
    with {:ok, l} <- get_layer(env_id, ref),
         {:ok, l2} <-
           l
           |> Layer.changeset(Map.take(attrs, [:name, :holdout_pct]))
           |> Repo.update()
           |> result(),
         :ok <- if(l2 != l, do: regate(env_id), else: :ok) do
      {:ok, l2}
    end
  end

  @doc "Deletes a layer (`conflict` while live experiments claim a range of it) or a holdout."
  @spec delete_layer(String.t(), String.t()) :: {:ok, Layer.t()} | {:error, Error.t()}
  def delete_layer(env_id, ref) do
    with {:ok, l} <- get_layer(env_id, ref),
         :ok <- layer_unused(l),
         {:ok, l} <- l |> Repo.delete() |> result(),
         :ok <- regate(env_id) do
      {:ok, l}
    end
  end

  defp layer_unused(%Layer{kind: :holdout}), do: :ok

  defp layer_unused(l) do
    keys =
      Repo.all(
        from e in Experiment, where: e.layer_id == ^l.id and e.status in ^@live, select: e.key
      )

    if keys == [],
      do: :ok,
      else: {:error, Error.new(:conflict, "layer is used by experiments", %{experiments: keys})}
  end

  @doc "A layer of the environment by `lyr_` id or key."
  @spec get_layer(String.t(), String.t()) :: {:ok, Layer.t()} | {:error, Error.t()}
  def get_layer(env_id, ref),
    do: by_ref(from(l in Layer, where: l.env_id == ^env_id), "lyr", ref, "layer")

  @doc "One page of the environment's layers and holdouts (`Ket.Repo.Page`); `opts[:kind]` filters."
  @spec page_layers(String.t(), keyword) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page_layers(env_id, opts) do
    q = from(l in Layer, where: l.env_id == ^env_id)
    q = if k = opts[:kind], do: from(l in q, where: l.kind == ^k), else: q
    Repo.Page.query(q, [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])
  end

  # ---- experiments ----

  @doc """
  Creates a draft experiment. `attrs`: `key`, `name`, `hypothesis`, `flag` (key), `rule_id` (a split rule of the
  flag in this env), `control_variant` (default: the flag's off variant when the split has it, else the first),
  `primary_metric`, `secondary_metrics`, `guardrail_metrics` (ids or keys), `layer` (id or key) with
  `layer_range` `[start, end)`, `holdout_opt_out`, `analysis`, `stop_on_guardrail`.
  """
  @spec create(String.t(), map) :: {:ok, Experiment.t()} | {:error, Error.t()}
  def create(env_id, attrs) do
    with {:ok, env} <- env(env_id),
         {:ok, flag} <- flag_by_key(env.id, attrs[:flag]),
         {:ok, fields} <- fields(env, flag, attrs, nil) do
      %Experiment{project_id: env.project_id, env_id: env.id, status: :draft}
      |> Experiment.changeset(Map.merge(fields, %{key: attrs[:key], flag_id: flag.id}))
      |> Repo.insert()
      |> result()
    end
  end

  @doc """
  Updates an experiment. Draft and stopped ones take every field but the key and flag; running ones only
  `name`, `hypothesis`, the metrics, `analysis` and `stop_on_guardrail` (the rule and layer are frozen).
  """
  @spec update(String.t(), String.t(), map) :: {:ok, Experiment.t()} | {:error, Error.t()}
  def update(env_id, ref, attrs) do
    with {:ok, env} <- env(env_id),
         {:ok, e} <- get(env.id, ref) do
      if e.policy_id,
        do: update_policy_experiment(env, e, attrs),
        else: update_bound(env, e, attrs)
    end
  end

  defp update_bound(env, e, attrs) do
    with :ok <- editable(e, attrs),
         {:ok, flag} <- flag_by_id(env.id, e.flag_id),
         {:ok, fields} <- fields(env, flag, attrs, e) do
      e |> Experiment.changeset(fields) |> Repo.update() |> result()
    end
  end

  @policy_fields [
    :name,
    :hypothesis,
    :primary_metric,
    :secondary_metrics,
    :guardrail_metrics,
    :analysis
  ]

  # a policy's experiment: its arms follow the policy; the owner edits the name, metrics and analysis settings
  defp update_policy_experiment(env, e, attrs) do
    with :ok <- check(e.status != :archived, "an archived experiment is read-only"),
         :ok <- only_fields(attrs, @policy_fields, "a policy's experiment"),
         {:ok, metrics} <- policy_metrics(env.project_id, attrs, e),
         {:ok, analysis} <- analysis(merge_analysis(e.analysis, attrs[:analysis])) do
      e
      |> Experiment.changeset(
        attrs
        |> Map.take([:name, :hypothesis])
        |> Map.merge(metrics)
        |> Map.put(:analysis, analysis)
      )
      |> Repo.update()
      |> result()
    end
  end

  defp only_fields(attrs, allowed, what) do
    case Map.keys(attrs) -- allowed do
      [] -> :ok
      keys -> conflict("#{what} cannot change #{Enum.join(keys, ", ")}")
    end
  end

  # the owner's metrics over `$policy_distance`: the primary defaults to it, it stays a secondary otherwise, and
  # the primary is also a guardrail (the one-sided harm test the policy halts on, 05 §8.6.5)
  defp policy_metrics(project_id, attrs, e) do
    current =
      e ||
        %{primary_metric_id: nil, secondary_metric_ids: [], guardrail_metric_ids: []}

    with {:ok, dist} <- policy_distance_metric(project_id),
         current = %{current | primary_metric_id: current.primary_metric_id || dist.id},
         {:ok, m} <- metric_fields(project_id, attrs, current) do
      primary = m.primary_metric_id

      # a replaced primary was auto-added as a guardrail: it drops to a secondary unless guardrails are given
      old =
        if primary != current.primary_metric_id and not Map.has_key?(attrs, :guardrail_metrics),
          do: [current.primary_metric_id],
          else: []

      secondary = Enum.uniq(m.secondary_metric_ids ++ [dist.id] ++ old) -- [primary]
      guardrail = Enum.uniq((m.guardrail_metric_ids -- old) ++ [primary])

      {:ok,
       %{
         primary_metric_id: primary,
         secondary_metric_ids: secondary,
         guardrail_metric_ids: guardrail
       }}
    end
  end

  @policy_distance "ket-policy-distance"

  @doc """
  The project's built-in `$policy_distance` metric (05 §8.6.5, key `ket-policy-distance`), created on first use: per
  unit, the weighted squared distance of the user's current behavior vector to the policy's targets (lower is
  better), computed only in a policy's experiment (the targets come from the policy's model).
  """
  @spec policy_distance_metric(String.t()) :: {:ok, Metric.t()} | {:error, Error.t()}
  def policy_distance_metric(project_id) do
    case get_metric(project_id, @policy_distance) do
      {:ok, m} ->
        if builtin?(m),
          do: {:ok, m},
          else:
            conflict("metric key #{@policy_distance} is taken by a metric that is not built in")

      {:error, _} ->
        %Metric{project_id: project_id}
        |> Metric.changeset(%{
          key: @policy_distance,
          name: "Policy target distance",
          description:
            "Built in: the weighted squared distance of a user's behavior vector to the policy's " <>
              "targets, lower is better. Only a behavior policy's experiment computes it.",
          kind: :mean,
          direction: :decrease,
          definition: %{"kind" => "mean", "builtin" => "policy_distance"}
        })
        |> Repo.insert()
        |> case do
          {:ok, m} -> {:ok, m}
          # a concurrent first use inserted it
          {:error, _} -> get_metric(project_id, @policy_distance)
        end
    end
  end

  defp builtin?(%Metric{definition: d}), do: is_map(d) and Map.has_key?(d, "builtin")

  @running_fields [
    :name,
    :hypothesis,
    :primary_metric,
    :secondary_metrics,
    :guardrail_metrics,
    :analysis,
    :stop_on_guardrail
  ]

  defp editable(%Experiment{status: s}, _attrs) when s in [:draft, :stopped], do: :ok

  defp editable(%Experiment{status: :running}, attrs) do
    case Map.keys(attrs) -- @running_fields do
      [] ->
        :ok

      keys ->
        conflict("a running experiment cannot change #{Enum.join(keys, ", ")}; stop it first")
    end
  end

  defp editable(%Experiment{status: s}, _attrs), do: conflict("a #{s} experiment is read-only")

  # the validated columns from `attrs` over the current experiment `e` (nil on create)
  defp fields(env, flag, attrs, e) do
    rule_id = attrs[:rule_id] || (e && e.rule_id)

    with {:ok, rule} <- split_rule(flag, rule_id),
         variants = Enum.map(rule["split"], &hd/1),
         control = attrs[:control_variant] || (e && e.control_variant) || control(flag, variants),
         :ok <-
           check(control in variants, "control_variant must be a variant of the rule's split"),
         {:ok, metrics} <- metric_fields(env.project_id, attrs, e),
         {:ok, layer} <- layer_fields(env, attrs, e),
         {:ok, analysis} <- analysis(merge_analysis(e && e.analysis, attrs[:analysis])) do
      {:ok,
       attrs
       |> Map.take([:name, :hypothesis, :holdout_opt_out, :stop_on_guardrail])
       |> Map.merge(metrics)
       |> Map.merge(layer)
       |> Map.merge(%{rule_id: rule_id, control_variant: control, analysis: analysis})}
    end
  end

  defp control(flag, variants),
    do: if(flag.off_variant in variants, do: flag.off_variant, else: hd(variants))

  defp split_rule(_flag, nil), do: bad("rule_id is required")

  # 05 §8.1: v1 analyzes per user, so the flag must bucket by a user unit (attr:* would be a cluster design)
  defp split_rule(%{bucket_by: "attr:" <> _}, _rule_id),
    do: bad("experiments need a flag bucketed by user, usr or anonymous, not an attr: unit")

  # `details.reason` lets clients offer a fix (the dashboard's "Create splitting rule")
  defp split_rule(flag, rule_id) do
    rules = flag.rules || []
    fix = %{flag: flag.key, rule_id: rule_id}

    case Enum.find_index(rules, &(&1["id"] == rule_id)) do
      nil ->
        bad(
          "Flag #{flag.key} has no rule #{inspect(rule_id)} in this environment",
          Map.put(fix, :reason, "rule_missing")
        )

      i ->
        splitting(Enum.at(rules, i), i + 1, fix)
    end
  end

  defp splitting(%{"split" => [_, _ | _]} = r, _n, _fix), do: {:ok, r}

  defp splitting(_rule, n, fix),
    do:
      bad(
        "Rule #{n} must split traffic between at least two variants",
        Map.merge(fix, %{reason: "rule_not_split", rule_number: n})
      )

  defp metric_fields(project_id, attrs, e) do
    with {:ok, primary} <-
           one_metric(project_id, attrs[:primary_metric], e && e.primary_metric_id),
         {:ok, secondary} <-
           metric_list(project_id, attrs[:secondary_metrics], e && e.secondary_metric_ids),
         {:ok, guardrail} <-
           metric_list(project_id, attrs[:guardrail_metrics], e && e.guardrail_metric_ids) do
      {:ok,
       %{
         primary_metric_id: primary,
         secondary_metric_ids: secondary -- [primary],
         guardrail_metric_ids: guardrail
       }}
    end
  end

  defp one_metric(_project_id, nil, nil), do: bad("primary_metric is required")
  defp one_metric(_project_id, nil, current), do: {:ok, current}

  defp one_metric(project_id, ref, _current) do
    with {:ok, m} <- get_metric(project_id, ref), do: {:ok, m.id}
  end

  defp metric_list(_project_id, nil, current), do: {:ok, current || []}

  defp metric_list(project_id, refs, _current) when is_list(refs) and length(refs) <= 20 do
    Enum.reduce_while(refs, {:ok, []}, fn ref, {:ok, acc} ->
      case get_metric(project_id, ref) do
        {:ok, m} -> {:cont, {:ok, Enum.uniq(acc ++ [m.id])}}
        error -> {:halt, error}
      end
    end)
  end

  defp metric_list(_project_id, _refs, _current), do: bad("metric lists hold at most 20 metrics")

  defp layer_fields(env, attrs, e) do
    ref = Map.get(attrs, :layer, e && e.layer_id)
    range = Map.get(attrs, :layer_range, e && e.layer_range)

    case ref do
      nil ->
        {:ok, %{layer_id: nil, layer_range: nil}}

      ref ->
        with {:ok, l} <- get_layer(env.id, ref),
             :ok <- check(l.kind == :layer, "#{l.key} is a holdout, not a layer"),
             {:ok, range} <- layer_range(range),
             :ok <- disjoint(l, range, e) do
          {:ok, %{layer_id: l.id, layer_range: range}}
        end
    end
  end

  defp layer_range([a, b])
       when is_integer(a) and is_integer(b) and 0 <= a and a < b and b <= @full,
       do: {:ok, [a, b]}

  defp layer_range(_),
    do: bad("layer_range must be [start, end) with 0 <= start < end <= #{@full}")

  defp disjoint(l, [a, b], e) do
    others =
      Repo.all(
        from x in Experiment,
          where: x.layer_id == ^l.id and x.status in ^@live,
          select: {x.id, x.key, x.layer_range}
      )

    case Enum.find(others, fn {id, _, [c, d]} -> (e == nil or id != e.id) and a < d and c < b end) do
      nil -> :ok
      {_, key, _} -> conflict("layer range overlaps experiment #{key} in layer #{l.key}")
    end
  end

  @analysis_extra %{cuped_days: 14, window_hours: nil}

  @doc false
  # the stored `analysis`: every setting filled (string keys), checked
  def analysis(given) do
    s = Map.merge(Stats.settings(given), extra(given))

    checks = [
      {s.engine in ["frequentist", "bayesian"], "engine: frequentist or bayesian"},
      {prob?(s.alpha), "alpha must be in (0, 0.5)"},
      {prob?(s.guardrail_alpha), "guardrail_alpha must be in (0, 0.5)"},
      {prob?(s.srm_alpha), "srm_alpha must be in (0, 0.5)"},
      {is_number(s.n_star) and s.n_star > 0, "n_star must be positive"},
      {is_boolean(s.sequential) and is_boolean(s.cuped), "sequential and cuped are booleans"},
      {s.correction in ["holm", "bh", "none"], "correction: holm, bh or none"},
      {s.difference_type in ["relative", "absolute"], "difference_type: relative or absolute"},
      {s.prior_sd == nil or (is_number(s.prior_sd) and s.prior_sd > 0), "prior_sd: > 0 or null"},
      {is_number(s.prior_mean), "prior_mean must be a number"},
      {is_integer(s.cuped_days) and s.cuped_days in 1..60, "cuped_days: 1..60"},
      {window?(s.window_hours), "window_hours: 1..8784 or null"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      nil -> {:ok, s |> Map.delete(:phase_days) |> Map.new(fn {k, v} -> {to_string(k), v} end)}
      {_, msg} -> bad("analysis." <> msg)
    end
  end

  # a partial `analysis` on update keeps the other stored settings
  defp merge_analysis(nil, given), do: given
  defp merge_analysis(stored, nil), do: stored

  defp merge_analysis(stored, given),
    do: Map.merge(stored, Map.new(given, fn {k, v} -> {to_string(k), v} end))

  defp extra(nil), do: @analysis_extra

  defp extra(given) do
    Map.new(@analysis_extra, fn {k, default} ->
      {k, Map.get(given, k, Map.get(given, to_string(k), default))}
    end)
  end

  defp prob?(x), do: is_number(x) and x > 0 and x < 0.5
  defp window?(w), do: w == nil or (is_integer(w) and w in 1..8784)

  @doc """
  Sets (or clears, nil) an experiment's icon (`Ket.Types.Icon`, owner item 3n): display only, so it is allowed in
  every status, archived and policy experiments included.
  """
  @spec set_icon(String.t(), String.t(), map() | nil) ::
          {:ok, Experiment.t()} | {:error, Error.t()}
  def set_icon(env_id, ref, icon) do
    with {:ok, e} <- get(env_id, ref) do
      e |> Ecto.Changeset.cast(%{icon: icon}, [:icon]) |> Repo.update() |> result()
    end
  end

  @doc "An experiment of the environment by `exp_` id or key."
  @spec get(String.t(), String.t()) :: {:ok, Experiment.t()} | {:error, Error.t()}
  def get(env_id, ref),
    do: by_ref(from(e in Experiment, where: e.env_id == ^env_id), "exp", ref, "experiment")

  @doc """
  One page of the environment's experiments, newest first, and the count of matches (`Ket.Repo.Page.counted/4`);
  `opts[:status]` filters, `archived: false` leaves archived ones out, `q` searches key, name and hypothesis.
  """
  @spec page(String.t(), keyword) ::
          {:ok, {[Experiment.t()], String.t() | nil, non_neg_integer()}} | {:error, Error.t()}
  def page(env_id, opts) do
    q = from(e in Experiment, where: e.env_id == ^env_id)
    q = if s = opts[:status], do: from(e in q, where: e.status == ^s), else: q
    q = if opts[:archived] == false, do: from(e in q, where: e.status != ^:archived), else: q

    q
    |> Repo.Page.search([:key, :name, :hypothesis], opts[:q])
    |> Repo.Page.counted([desc: :inserted_at, desc: :id], opts[:limit], opts[:after])
  end

  @doc "Starts a draft experiment: freezes and binds its rule (05 §8.1); `experiment.started` as `actor`."
  @spec start(String.t(), String.t(), Actor.t()) :: {:ok, Experiment.t()} | {:error, Error.t()}
  def start(env_id, ref, actor \\ @system) do
    with {:ok, e} <- get(env_id, ref),
         :ok <- unmanaged(e),
         :ok <- check_status(e, [:draft], "start"),
         {:ok, e} <- run(e, %{stopped_at: nil, stop_reason: nil}) do
      notify("experiment.started", e, actor, %{started_at: e.started_at, restart: false})
      {:ok, e}
    end
  end

  @doc """
  Restarts a running or stopped experiment: re-freezes the rule as it is now and resets the analysis window to
  now (units exposed before keep their assignment; the carry-over is why the window resets).
  """
  @spec restart(String.t(), String.t(), Actor.t()) :: {:ok, Experiment.t()} | {:error, Error.t()}
  def restart(env_id, ref, actor \\ @system) do
    with {:ok, e} <- get(env_id, ref),
         :ok <- unmanaged(e),
         :ok <- check_status(e, [:running, :stopped], "restart"),
         {:ok, e} <- run(e, %{stopped_at: nil, analyzed_at: nil, stop_reason: nil}) do
      notify("experiment.started", e, actor, %{started_at: e.started_at, restart: true})
      {:ok, e}
    end
  end

  defp run(e, extra) do
    with {:ok, env} <- env(e.env_id),
         {:ok, flag} <- flag_by_id(env.id, e.flag_id),
         {:ok, rule} <- split_rule(flag, e.rule_id),
         :ok <-
           check(
             e.control_variant in Enum.map(rule["split"], &hd/1),
             "control_variant left the split"
           ),
         :ok <- one_per_flag(e),
         {:ok, gate} <- gate(e) do
      frozen = freeze(rule)

      with {:ok, e} <-
             e
             |> Ecto.Changeset.change(
               Map.merge(extra, %{
                 status: :running,
                 started_at: DateTime.utc_now(),
                 gate: gate,
                 frozen: frozen
               })
             )
             |> Ecto.Changeset.unique_constraint(:flag_id,
               name: :experiments_running_flag_index,
               message: "another experiment is already running on this flag"
             )
             |> Repo.update()
             |> running_result() do
        Flags.refresh(env.id)
        {:ok, e}
      end
    end
  end

  # the partial unique index backs one_per_flag/1 against a concurrent start
  defp running_result({:error, %Ecto.Changeset{}}),
    do: conflict("another experiment is already running on this flag")

  defp running_result(ok), do: ok

  defp one_per_flag(e) do
    q =
      from x in Experiment,
        where:
          x.env_id == ^e.env_id and x.flag_id == ^e.flag_id and x.status == :running and
            x.id != ^e.id and is_nil(x.policy_id),
        select: x.key

    case Repo.all(q) do
      [] -> :ok
      [k | _] -> conflict("experiment #{k} is already running on this flag")
    end
  end

  @doc false
  def freeze(rule),
    do: %{
      "expr" => rule["expr"] || "true",
      "rollout" => rule["rollout"] || @full,
      "split" => rule["split"],
      "salt" => rule["salt"]
    }

  # the KIR prepended to the bound rule: its layer range and every holdout of the env it does not opt out of
  defp gate(e) do
    case layer_gate(e) ++ holdout_gates(e) do
      [] -> {:ok, nil}
      [one] -> {:ok, one}
      many -> {:ok, ["and" | many]}
    end
  end

  defp layer_gate(%{layer_id: nil}), do: []

  defp layer_gate(e) do
    case Repo.get(Layer, e.layer_id) do
      %Layer{salt: salt} -> [["layer", salt | e.layer_range]]
      nil -> []
    end
  end

  defp holdout_gates(%{holdout_opt_out: true}), do: []

  defp holdout_gates(e),
    do:
      for(
        h <- Repo.all(from l in Layer, where: l.env_id == ^e.env_id and l.kind == :holdout),
        h.holdout_pct > 0,
        do: ["not", ["layer", h.salt, 0, h.holdout_pct]]
      )

  # layers and holdouts changed: running experiments of the env get their gate rebuilt
  defp regate(env_id) do
    running =
      Repo.all(
        from e in Experiment, where: e.env_id == ^env_id and e.status in ^[:running, :stopped]
      )

    for e <- running do
      {:ok, g} = gate(e)
      if g != e.gate, do: e |> Ecto.Changeset.change(gate: g) |> Repo.update!()
    end

    if running != [], do: Flags.refresh(env_id)
    :ok
  end

  @doc """
  Stops a running experiment (`stop_reason` "manual"; `experiment.stopped` as `actor`): the rule keeps serving its
  split behind the same gate (layer range, holdouts) but exposures no longer count; concluding or archiving drops
  the gate.
  """
  @spec stop(String.t(), String.t(), Actor.t()) :: {:ok, Experiment.t()} | {:error, Error.t()}
  def stop(env_id, ref, actor \\ @system) do
    with {:ok, e} <- get(env_id, ref),
         :ok <- unmanaged(e),
         :ok <- check_status(e, [:running], "stop") do
      case halt(e, "manual", actor, %{}) do
        nil -> conflict("the experiment is no longer running")
        e -> {:ok, e}
      end
    end
  end

  # guarded on status: a concurrent stop or conclude wins and this halt does nothing (nil)
  defp halt(e, reason, actor, extra) do
    at = DateTime.utc_now()

    {n, _} =
      Repo.update_all(from(x in Experiment, where: x.id == ^e.id and x.status == :running),
        set: [status: :stopped, stopped_at: at, stop_reason: reason, updated_at: at]
      )

    if n == 1, do: halted(Repo.get!(Experiment, e.id), reason, actor, extra)
  end

  defp halted(e, reason, actor, extra) do
    Flags.refresh(e.env_id)

    notify(
      "experiment.stopped",
      e,
      actor,
      Map.merge(%{reason: reason, stopped_at: e.stopped_at}, extra)
    )

    e
  end

  @doc """
  Concludes a running or stopped experiment with the variant to ship: records `decision` and, unless
  `apply_flag: false`, makes the bound rule serve that variant to everyone it matches (`flags.update`, audited
  as `actor`). Returns the experiment and the flag state (nil when not applied).
  """
  @spec conclude(String.t(), String.t(), String.t(), Actor.t(), keyword) ::
          {:ok, Experiment.t(), map | nil} | {:error, Error.t()}
  def conclude(env_id, ref, variant, actor, opts \\ []) do
    with {:ok, e} <- get(env_id, ref),
         :ok <- unmanaged(e),
         :ok <- check_status(e, [:running, :stopped], "conclude"),
         {:ok, flag} <- flag_by_id(env_id, e.flag_id),
         variants = Enum.map((e.frozen && e.frozen["split"]) || [], &hd/1),
         :ok <- check(variant in variants, "variant must be one of #{Enum.join(variants, ", ")}") do
      decision = %{
        "ship" => variant,
        "by" => actor.id || to_string(actor.kind),
        "at" => DateTime.to_iso8601(DateTime.utc_now()),
        "comment" => opts[:comment]
      }

      {:ok, e} =
        e
        |> Ecto.Changeset.change(
          status: :concluded,
          decision: decision,
          stopped_at: e.stopped_at || DateTime.utc_now()
        )
        |> Repo.update()

      Flags.refresh(env_id)
      notify("experiment.concluded", e, actor, %{decision: decision})

      if Keyword.get(opts, :apply_flag, true),
        do: ship(e, flag, variant, actor),
        else: {:ok, e, nil}
    end
  end

  defp ship(e, flag, variant, actor) do
    rules =
      Enum.map(flag.rules, fn
        %{"id" => id} = r when id == e.rule_id ->
          r |> Map.drop(["rollout", "split"]) |> Map.put("serve", variant)

        r ->
          r
      end)

    with {:ok, f} <- Flags.update(e.env_id, flag.key, %{rules: rules}, actor), do: {:ok, e, f}
  end

  @doc "Archives an experiment that is not running."
  @spec archive(String.t(), String.t()) :: {:ok, Experiment.t()} | {:error, Error.t()}
  def archive(env_id, ref) do
    with {:ok, e} <- get(env_id, ref),
         :ok <- unmanaged(e),
         :ok <- check_status(e, [:draft, :stopped, :concluded], "archive") do
      e |> Ecto.Changeset.change(status: :archived) |> Repo.update() |> result()
    end
  end

  defp unmanaged(%Experiment{policy_id: nil}), do: :ok

  defp unmanaged(e),
    do:
      {:error,
       Error.new(
         :conflict,
         "this experiment belongs to a behavior policy: policies.start, pause, resume and halt drive it",
         %{policy_id: e.policy_id}
       )}

  @doc """
  Runs the experiment of a behavior policy (05 §8.6.5): creates it on the first start, else re-arms and restarts it
  (the analysis window starts now). `spec`: `policy_id`, `key`, `name`, `flag` (the primary candidate's key),
  `holdout_bp`, `explore_bp`, `experiment_id` (the policy's current one or nil) and optional `primary_metric`,
  `secondary_metrics`, `guardrail_metrics` (ids or keys). Arms with a zero share are left out; the control is
  `holdout`, or `explore` without a holdout. Fires `experiment.started` as the system.
  """
  @spec run_policy_experiment(String.t(), map()) :: {:ok, Experiment.t()} | {:error, Error.t()}
  def run_policy_experiment(env_id, spec) do
    h = spec.holdout_bp * 10
    x = spec.explore_bp * 10

    arms =
      for {a, w} <- [{"holdout", h}, {"explore", x}, {"policy", @full - h - x}], w > 0, do: [a, w]

    attrs =
      spec
      |> Map.take([:primary_metric, :secondary_metrics, :guardrail_metrics])
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    with {:ok, env} <- env(env_id),
         {:ok, flag} <- flag_by_key(env.id, spec.flag),
         {:ok, current} <- policy_experiment(env.id, spec[:experiment_id]),
         {:ok, metrics} <- policy_metrics(env.project_id, attrs, current),
         {:ok, e} <- save_policy_experiment(env, spec, current, flag, arms, metrics) do
      notify("experiment.started", e, @system, %{
        started_at: e.started_at,
        restart: current != nil
      })

      {:ok, e}
    end
  end

  defp save_policy_experiment(env, spec, current, flag, arms, metrics) do
    fields =
      Map.merge(metrics, %{
        flag_id: flag.id,
        control_variant: if(hd(hd(arms)) == "holdout", do: "holdout", else: "explore"),
        frozen: %{"split" => arms, "policy" => true},
        status: :running,
        started_at: DateTime.utc_now(),
        stopped_at: nil,
        stop_reason: nil,
        analyzed_at: nil
      })

    case current do
      nil ->
        {:ok, analysis} = analysis(nil)

        %Experiment{
          project_id: env.project_id,
          env_id: env.id,
          key: "policy-" <> spec.key,
          name: "Policy: " <> spec.name,
          hypothesis:
            "Personalization by policy #{spec.key} does better than the holdout and the explore arm.",
          rule_id: "$policy",
          holdout_opt_out: true,
          policy_id: spec.policy_id,
          analysis: analysis
        }
        |> Ecto.Changeset.change(fields)
        |> Ecto.Changeset.unique_constraint(:key,
          name: :experiments_project_id_env_id_key_index,
          message: "an experiment with key policy-#{spec.key} already exists"
        )
        |> Repo.insert()
        |> result()

      e ->
        e |> Ecto.Changeset.change(fields) |> Repo.update() |> result()
    end
  end

  defp policy_experiment(_env_id, nil), do: {:ok, nil}

  defp policy_experiment(env_id, id) do
    case get(env_id, id) do
      {:ok, e} -> {:ok, e}
      {:error, _} -> {:ok, nil}
    end
  end

  @doc """
  Stops a policy's running experiment (`stop_reason` = `reason`: the policy was deleted) and frees its key
  `policy-<key>` (renamed `policy-<key>-deleted-<id suffix>`), so a new policy with the same key can start.
  """
  @spec stop_policy_experiment(String.t(), String.t(), String.t()) :: :ok
  def stop_policy_experiment(env_id, id, reason) do
    with {:ok, e} <- get(env_id, id) do
      if e.status == :running, do: halt(e, reason, @system, %{})

      Repo.update_all(from(x in Experiment, where: x.id == ^e.id),
        set: [key: e.key <> "-deleted-" <> String.slice(e.id, -8, 8)]
      )
    end

    :ok
  end

  defp check_status(e, allowed, verb) do
    if e.status in allowed,
      do: :ok,
      else: conflict("cannot #{verb} a #{e.status} experiment")
  end

  @doc "The metric ids of an experiment: primary, secondary, guardrail."
  @spec metric_ids(Experiment.t()) :: [String.t()]
  def metric_ids(e),
    do: Enum.uniq([e.primary_metric_id | e.secondary_metric_ids ++ e.guardrail_metric_ids])

  # ---- results ----

  @doc "The latest analysis of an experiment, or nil."
  @spec latest_result(String.t()) :: Result.t() | nil
  def latest_result(experiment_id),
    do:
      Repo.one(
        from r in Result,
          where: r.experiment_id == ^experiment_id,
          order_by: [desc: r.computed_at],
          limit: 1
      )

  @doc "One page of an experiment's analyses, newest first (`Ket.Repo.Page`)."
  @spec results(String.t(), keyword) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def results(experiment_id, opts),
    do:
      Repo.Page.query(
        from(r in Result, where: r.experiment_id == ^experiment_id),
        [desc: :computed_at],
        opts[:limit],
        opts[:after]
      )

  @doc "The readout (`Ket.Experiments.Readout`) of an experiment's latest analysis."
  @spec readout(String.t(), String.t()) :: {:ok, map} | {:error, Error.t()}
  def readout(env_id, ref) do
    with {:ok, e} <- get(env_id, ref),
         do: {:ok, Readout.build(e, current(e, latest_result(e.id)))}
  end

  # a result from before a restart describes another window: no data yet
  defp current(%{started_at: %DateTime{} = st}, %{computed_at: %DateTime{} = at} = r),
    do: if(DateTime.compare(at, st) == :lt, do: nil, else: r)

  defp current(_e, r), do: r

  @doc """
  Analyzes an experiment now (05 §8.3): exposure counts and one sufficient-statistics query per metric in
  ClickHouse, `Ket.Experiments.Stats.analyze/2`, a new `experiment_results` row. `opts`: `force` (skips the 1/min
  rate limit; the job), `now`, the ClickHouse options. Draft experiments have nothing to analyze.
  """
  @spec analyze(String.t(), String.t(), keyword) :: {:ok, Result.t()} | {:error, Error.t()}
  def analyze(env_id, ref, opts \\ []) do
    with {:ok, computed} <- compute(env_id, ref, opts),
         do: Repo.transact_write(fn -> save(computed) end)
  end

  @doc """
  The ClickHouse and stats half of `analyze/3` (no app DB write; the Op runs it before its transaction):
  `{:ok, computed}` for `save/1`.
  """
  @spec compute(String.t(), String.t(), keyword) :: {:ok, map} | {:error, Error.t()}
  def compute(env_id, ref, opts \\ []) do
    now = opts[:now] || DateTime.utc_now()

    with {:ok, e} <- get(env_id, ref),
         :ok <-
           check(
             e.status not in [:draft, :archived] and e.started_at != nil,
             "the experiment has not started"
           ),
         :ok <- final_only(e),
         :ok <- rate_limit(e, now, opts[:force] == true),
         :ok <- policy_window(e, opts[:policy]),
         {:ok, ctx} <- ctx(e.env_id, opts),
         {:ok, input} <- gather(ctx, e, now, opts[:policy]) do
      {:ok,
       %{
         experiment: e,
         result: stats(e, input),
         window_end: window_end(e, now),
         now: now
       }}
    end
  end

  @doc """
  Stores a `compute/3` result (and fires its alerts; a breach stops an opted-in running experiment), in the
  caller's transaction.
  """
  @spec save(map) :: {:ok, Result.t()} | {:error, Error.t()}
  def save(%{experiment: e0, result: res, window_end: window_end, now: now}) do
    # compute/3 read the experiment before ClickHouse ran: a stop, conclude or restart since then voids this result
    with {:ok, e} <- fresh(e0), do: store(e, res, window_end, now)
  end

  # the row lock (SQLite: the IMMEDIATE write transaction) also serializes concurrent analyses, so alerts dedupe
  defp fresh(e0) do
    q = from x in Experiment, where: x.id == ^e0.id
    q = if Repo.dialect() == :postgres, do: lock(q, "FOR UPDATE"), else: q

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "experiment not found")}
      %{status: s, started_at: st} = e when s == e0.status and st == e0.started_at -> {:ok, e}
      _ -> conflict("the experiment changed during the analysis; analyze it again")
    end
  end

  defp store(e, res, window_end, now) do
    prev = previous(e)
    stop? = res.guardrails.breached != [] and e.stop_on_guardrail and e.status == :running

    # errors lead the banners (most severe first)
    res =
      if stop?,
        do:
          Map.update(res, :banners, [stopped_banner()], fn bs ->
            {errs, rest} = Enum.split_while(bs, &(field(&1, :level) == "error"))
            errs ++ [stopped_banner() | rest]
          end),
        else: res

    row = %Result{experiment_id: e.id, computed_at: now, window_end: window_end, result: res}

    with {:ok, r} <- row |> Ecto.Changeset.change() |> Repo.insert() |> result() do
      e = e |> Ecto.Changeset.change(analyzed_at: now) |> Repo.update!()
      alerts(e, res, prev, stop?)
      {:ok, r}
    end
  end

  defp stopped_banner,
    do: %{
      level: "error",
      code: "stopped_on_guardrail",
      message: "The experiment was stopped because a guardrail was breached (stop_on_guardrail)."
    }

  # the latest analysis of the current window (a restart starts a new one)
  defp previous(e),
    do:
      Repo.one(
        from r in Result,
          where: r.experiment_id == ^e.id and r.computed_at >= ^e.started_at,
          order_by: [desc: r.computed_at],
          limit: 1
      )

  # concluded results are read-only: one final analysis when none ran since the experiment stopped
  defp final_only(%{
         status: :concluded,
         analyzed_at: %DateTime{} = at,
         stopped_at: %DateTime{} = st
       }) do
    if DateTime.compare(at, st) == :lt,
      do: :ok,
      else: conflict("a concluded experiment's results are read-only")
  end

  defp final_only(_e), do: :ok

  defp rate_limit(_e, _now, true), do: :ok
  defp rate_limit(%{analyzed_at: nil}, _now, _), do: :ok

  defp rate_limit(e, now, _) do
    if DateTime.diff(now, e.analyzed_at) >= @rate_limit_s,
      do: :ok,
      else: {:error, Error.new(:rate_limited, "an experiment is analyzed at most once a minute")}
  end

  # a policy's experiment needs the policy's window (its rules and targets): only Ket.Policies analyzes it
  defp policy_window(%Experiment{policy_id: nil}, _policy), do: :ok
  defp policy_window(_e, %{rules: rules}) when is_list(rules), do: :ok

  defp policy_window(_e, _policy),
    do: conflict("a behavior policy's experiment is analyzed by its policy: run policies.check")

  # a policy's experiment also compares the policy arm with the explore arm (05 §8.6.5: policy vs explore vs
  # holdout); the main result's control is the holdout, or explore without one
  defp stats(%Experiment{policy_id: nil} = e, input), do: Stats.analyze(input, e.analysis)

  defp stats(e, input) do
    res = Stats.analyze(input, e.analysis)
    arms = Enum.map(input.variants, & &1.variant)

    if input.control == "holdout" and "explore" in arms and "policy" in arms do
      two = Enum.filter(input.variants, &(&1.variant in ["explore", "policy"]))
      total = input.weights["explore"] + input.weights["policy"]

      vs =
        %{
          input
          | control: "explore",
            variants: two,
            weights: Map.new(["explore", "policy"], &{&1, input.weights[&1] / total})
        }
        |> Stats.analyze(e.analysis)
        |> Map.take([:control, :srm, :guardrails, :metrics])

      Map.put(res, :vs_explore, vs)
    else
      Map.put(res, :vs_explore, nil)
    end
  end

  defp window_end(%{status: :running}, now), do: now
  defp window_end(e, now), do: e.stopped_at || now

  defp gather(ctx, e, now, policy) do
    w = %{
      flag_key: flag_key(e),
      experiment: uuid(e.id, "exp"),
      policy: if(e.policy_id, do: policy),
      start: e.started_at,
      end: window_end(e, now),
      cuped_days: e.analysis["cuped_days"] || 14,
      window_hours: e.analysis["window_hours"]
    }

    with {:ok, metrics} <- load_metrics(e),
         {:ok, {units, multi}} <- SQL.exposures(ctx, w),
         {:ok, rows} <- metric_rows(ctx, w, metrics, units, e.analysis["cuped"] != false) do
      split = (e.frozen && e.frozen["split"]) || []

      {:ok,
       %{
         control: e.control_variant,
         variants: for([v, _] <- split, do: %{variant: v, n: Map.get(units, v, 0)}),
         weights: Map.new(split, fn [v, wt] -> {v, wt / @full} end),
         multi_exposed: multi,
         metrics: rows
       }}
    end
  end

  defp load_metrics(e) do
    roles =
      [{e.primary_metric_id, "primary"}] ++
        Enum.map(e.secondary_metric_ids, &{&1, "secondary"}) ++
        Enum.map(e.guardrail_metric_ids, &{&1, "guardrail"})

    ms = Repo.all(from m in Metric, where: m.id in ^Enum.map(roles, &elem(&1, 0)))

    case Enum.find(roles, fn {id, _} -> not Enum.any?(ms, &(&1.id == id)) end) do
      nil -> {:ok, for({id, role} <- roles, m = Enum.find(ms, &(&1.id == id)), do: {m, role})}
      {id, _} -> {:error, Error.new(:not_found, "metric #{id} not found")}
    end
  end

  defp metric_rows(ctx, w, metrics, units, cuped?) do
    Enum.reduce_while(metrics, {:ok, []}, fn {m, role}, {:ok, acc} ->
      case SQL.metric(ctx, w, m, units, cuped?) do
        {:ok, variants} ->
          row = %{
            metric: m.id,
            key: m.key,
            role: role,
            type: Definition.stats_type(m.definition),
            direction: to_string(m.direction),
            numerator: "count",
            denominator: "count",
            quantile: m.definition["quantile"],
            variants: variants
          }

          {:cont, {:ok, acc ++ [row]}}

        error ->
          {:halt, error}
      end
    end)
  end

  # new guardrail breaches and SRM failures notify (webhooks); a breach stops the experiment when it opted in
  defp alerts(e, res, prev, stop?) do
    object = %{
      experiment_id: e.id,
      key: e.key,
      flag_key: flag_key(e),
      srm: Map.take(res.srm, [:p, :ok])
    }

    breached = res.guardrails.breached
    seen = prev_breaches(prev)
    new = Enum.reject(breached, &MapSet.member?(seen, {field(&1, :metric), field(&1, :variant)}))

    if new != [] do
      Logger.warning("experiment #{e.id}: guardrail breached")

      Ket.Webhooks.enqueue(
        "experiment.guardrail_breached",
        e.env_id,
        @system,
        Map.merge(object, %{breached: breached, new: new, stopped: stop?})
      )
    end

    if stop? do
      halt(e, "guardrail", @system, %{breached: breached})

      audit(e, "experiments.stop", %{
        status: ["running", "stopped"],
        stop_reason: [nil, "guardrail"],
        breached: breached
      })
    end

    if res.srm.ok == false and prev_srm_ok?(prev),
      do: Ket.Webhooks.enqueue("experiment.srm_mismatch", e.env_id, @system, object)

    :ok
  end

  defp prev_breaches(nil), do: MapSet.new()

  defp prev_breaches(%Result{result: r}),
    do:
      r
      |> field(:guardrails)
      |> field(:breached)
      |> List.wrap()
      |> MapSet.new(&{field(&1, :metric), field(&1, :variant)})

  defp prev_srm_ok?(nil), do: true
  defp prev_srm_ok?(%Result{result: r}), do: r |> field(:srm) |> field(:ok) != false

  # stored results have string keys, fresh ones atom keys
  defp field(m, k) when is_map(m), do: Map.get(m, k, Map.get(m, to_string(k)))
  defp field(_m, _k), do: nil

  defp notify(type, e, actor, extra) do
    object =
      Map.merge(
        %{experiment_id: e.id, key: e.key, flag_key: flag_key(e), status: to_string(e.status)},
        extra
      )

    Ket.Webhooks.enqueue(type, e.env_id, actor, object)
  end

  defp audit(e, op, changes) do
    prj = Tenancy.get_project(e.project_id)

    {:ok, _} =
      Ket.Audit.record(%{
        org_id: prj.org_id,
        project_id: prj.id,
        env_id: e.env_id,
        actor_kind: "system",
        actor_id: "system",
        op: op,
        resource_type: "experiments",
        resource_id: e.id,
        changes: changes
      })

    :ok
  end

  @doc """
  Baseline statistics of a metric over the last `days` (1..90, default 30) for power: every unit with any event
  in the window is a unit; returns `%{n, mean, sd}` (`sd` of the per-unit value; for ratio metrics the delta-method
  equivalent).
  """
  @spec baseline(String.t(), Metric.t(), keyword) :: {:ok, map} | {:error, Error.t()}
  def baseline(env_id, %Metric{} = m, opts \\ []) do
    days = opts[:days] || 30
    now = opts[:now] || DateTime.utc_now()

    with {:ok, ctx} <- ctx(env_id, opts),
         {:ok, v} <- SQL.baseline(ctx, m, DateTime.add(now, -days * 86_400), now) do
      type = with "quantile_unit" <- Definition.stats_type(m.definition), do: "mean"
      stat = Stats.GB.statistic(%{type: type}, v)
      mean = Stats.GB.unadjusted_mean(stat)
      sd = baseline_sd(stat)
      {:ok, %{n: v.n, mean: mean, sd: sd, days: days}}
    end
  end

  defp baseline_sd(%{kind: :ratio, n: n} = s) when n > 0,
    do: :math.sqrt(max(Stats.GB.variance(s) * n, 0.0))

  defp baseline_sd(s), do: Stats.GB.stddev(s)

  # ---- the analysis job ----

  @doc "Queues an analysis of every running experiment that is due (hourly; daily after 14 days)."
  @spec enqueue_due(DateTime.t()) :: :ok
  def enqueue_due(now \\ DateTime.utc_now()) do
    # a policy's experiment is analyzed by its policy's guard checks (Ket.Policies)
    for e <- Repo.all(from e in Experiment, where: e.status == :running and is_nil(e.policy_id)),
        due?(e, now) do
      {:ok, _} = Oban.insert(Job.new(%{experiment_id: e.id}))
    end

    :ok
  end

  defp due?(%{analyzed_at: nil}, _now), do: true

  defp due?(e, now) do
    age_days = DateTime.diff(now, e.started_at, :day)
    every = if age_days >= 14, do: 86_400, else: 3_600
    DateTime.diff(now, e.analyzed_at) >= every - 300
  end

  @doc false
  # the job: an experiment by id, any env
  def analyze_job(experiment_id) do
    case Repo.get(Experiment, experiment_id) do
      nil -> {:ok, :gone}
      e -> analyze(e.env_id, e.id, force: true)
    end
  end

  # ---- helpers ----

  defp flag_key(e) do
    case Repo.get(Ket.Flags.Flag, e.flag_id) do
      nil -> ""
      f -> f.key
    end
  end

  defp flag_by_key(_env_id, nil), do: bad("flag is required")
  defp flag_by_key(env_id, key), do: Flags.get(env_id, key)

  defp flag_by_id(env_id, flag_id) do
    case Repo.get(Ket.Flags.Flag, flag_id) do
      %{deleted_at: nil, key: key} -> Flags.get(env_id, key)
      _ -> {:error, Error.new(:not_found, "the experiment's flag was deleted")}
    end
  end

  defp by_ref(q, prefix, ref, what) when is_binary(ref) do
    id? = String.starts_with?(ref, prefix <> "_")

    found =
      if id?,
        do:
          match?({:ok, _}, Ket.ID.decode(ref, prefix)) &&
            Repo.one(from x in q, where: x.id == ^ref),
        else: Repo.one(from x in q, where: x.key == ^ref)

    case found do
      x when is_struct(x) -> {:ok, x}
      _ -> {:error, Error.new(:not_found, "#{what} not found")}
    end
  end

  defp by_ref(_q, _prefix, _ref, what), do: {:error, Error.new(:not_found, "#{what} not found")}

  defp env(env_id) do
    case Tenancy.get_environment(env_id) do
      nil -> {:error, Error.new(:not_found, "environment not found")}
      env -> {:ok, env}
    end
  end

  @doc false
  # the ClickHouse context of an environment (see the moduledoc's opts); `Ket.Experiments.Guards` uses it too
  def ctx(env_id, opts) do
    cfg = Application.get_env(:ket, __MODULE__, [])

    with {:ok, env} <- env(env_id),
         {:ok, q} <-
           Ctx.new(
             env_id: env_id,
             database: opts[:database] || cfg[:database] || database(),
             canon_fn: opts[:canon_fn] || cfg[:canon_fn],
             group_types: Ket.Groups.type_indexes(env.project_id)
           ) do
      {:ok, %{q: q, conn: opts[:conn] || cfg[:ch] || :batch}}
    end
  end

  # the database `Ket.Analytics.CH.Migrator` created for the `KET_CH_URL` path; `ket` when the URL names none
  defp database do
    case Application.get_env(:ket, :boot, [])[:ch_url] |> then(&(&1 && URI.parse(&1).path)) do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end

  defp uuid(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    Ecto.UUID.load!(bin)
  end

  @alphabet ~c"abcdefghijklmnopqrstuvwxyz0123456789"
  defp salt, do: for(_ <- 1..8, into: "", do: <<Enum.random(@alphabet)>>)

  defp check(true, _msg), do: :ok
  defp check(false, msg), do: bad(msg)

  defp bad(msg, details \\ %{}), do: {:error, Error.new(:invalid_input, msg, details)}
  defp conflict(msg), do: {:error, Error.new(:conflict, msg)}

  defp result({:ok, _} = ok), do: ok
  defp result({:error, %Ecto.Changeset{} = cs}), do: {:error, Error.from_changeset(cs)}
  defp result({:error, _} = e), do: e
end
