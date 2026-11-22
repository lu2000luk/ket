defmodule Ket.Flags.Eval do
  @moduledoc """
  Flag evaluation (05 §4.4, normative; `packages/flags-core` is the same algorithm for SDKs and
  `packages/flag-vectors/flags.json` proves they agree).

  `load/1` prepares a payload from `Ket.Flags.Payload.build/2` once (KIR to tuples, target sets to `MapSet`s);
  `evaluate/4` and `evaluate_all/3` accept that or the payload map itself. The context is the string-keyed map KIR
  reads (`%{"user" => %{"appId" => ..., "props" => ...}}`); for server-form payloads the remote evaluator also fills
  `user.kv` (per-user overrides `"$flags.<key>" => %{"variant" => v, "expiresAt" => ms | nil}`), `user.id`, `geo`…

  Guarded rollouts (05 §5.2): a rule or default carrying `"guard": true` (server form, while a guarded rollout
  plan runs on it) marks the units it matched but left out of its rollout: their DEFAULT result carries rule id
  `$fallthrough:<rule id>` (`$fallthrough:$default` for the default), the guard's control group.

  Steps 1–8 run here, with 7p (a `policy` rule, 05 §8.6.4: holdout and off serve the rule's fallback, the
  explore arm a uniform variant with reason `SPLIT` and rule id `<rule>#explore`, the rest the user's
  `$policy.<key>` assignment with detail `POLICY` while the policy is active and its assignment model fresh, else
  the fallback with `POLICY_LEARNING`; results carry `policy_model`). Step 9 (`flags.evaluate:<key>` hook) runs
  through the caller's `:hook` function, step 10 (exposure) belongs to the caller: the result carries what an exposure needs (`flag_id`, `variant`, `reason`, `rule_id`, `flag_version`, `experiment_id`,
  `unit`, `track`). A `server`-locality stub (SDK payload) gives the caller default with `ERROR`/`NEEDS_REMOTE`.

  Opts: `:default` (caller default, served on any error), `:type` (typed accessor: `"boolean" | "string" |
  "number" | "integer" | "enum" | "json"`; a value of another type, or for `enum` a value or default outside the
  members, gives the default with `ERROR`/`TYPE_MISMATCH`), `:now` (epoch ms for `now()`, default the clock),
  `:unverified` (01 §4.7: a pk caller without a valid user token; every `server`-locality flag, which includes
  every flag honouring per-user overrides, serves its env default (the off variant when disabled, else the fixed
  default serve, else the off variant) with reason `UNVERIFIED` and `track: false`). `evaluate_all/3` also takes
  `:keys` (evaluate only these, prerequisites included, and return only these).

  Step 9: opt `:hook` is `(compiled_flag, result, ctx -> result)` (`Ket.Scripts.FlagHook.fun/2`), called for a
  flag with `hook` set (`flag_env_states.hook_enabled`, server form only) whose result `hookable?/1` admits, inside
  the per-evaluation memo, so a prerequisite sees its hooked result too. `hooked/3` applies a returned variant.
  """

  alias Ket.Flags.{Hash, KIR}
  alias Ket.Flags.KIR.Eval, as: KEval

  @max_safe 9_007_199_254_740_991
  @max_prereq_depth 5

  defmodule Result do
    @moduledoc "One evaluation (05 §4.4 result type, plus the exposure fields of §7.1)."
    @type t :: %__MODULE__{
            key: String.t(),
            value: term(),
            variant: String.t() | nil,
            reason: String.t(),
            reason_detail: String.t() | nil,
            rule_id: String.t() | nil,
            flag_version: integer() | nil,
            error_code: String.t() | nil,
            flag_id: String.t() | nil,
            experiment_id: String.t() | nil,
            unit: String.t() | nil,
            track: boolean(),
            members: [String.t()] | nil,
            policy_model: non_neg_integer() | nil
          }
    defstruct [
      :key,
      :value,
      :variant,
      :reason,
      :reason_detail,
      :rule_id,
      :flag_version,
      :error_code,
      :flag_id,
      :experiment_id,
      :unit,
      :members,
      :policy_model,
      track: false
    ]

    @doc """
    The wire form of `/f/v1/evaluate` and the `flags.evaluate` Op: `value` always, `variant`, `reason`, `reasonDetail`,
    `ruleId`, `fv`, `id` (flag id), `experimentId`, `policyModel` (a policy rule's deciding model), `errorCode` and
    `enum` (enum flags: the declared member list, the 05 §4.3 name, R-14) when set, and `track: false` for a served flag with exposure tracking off (the SDKs then log no
    `$flag_exposure`; `ERROR` and `UNVERIFIED` results are never exposed, so they leave it out).
    """
    @spec json(t()) :: map()
    def json(%__MODULE__{} = r) do
      [
        {"variant", r.variant},
        {"reason", r.reason},
        {"reasonDetail", r.reason_detail},
        {"ruleId", r.rule_id},
        {"fv", r.flag_version},
        {"id", r.flag_id},
        {"experimentId", r.experiment_id},
        {"errorCode", r.error_code},
        {"enum", r.members},
        {"policyModel", r.policy_model},
        {"track", if(r.track == false and r.reason not in ~w(ERROR UNVERIFIED), do: false)}
      ]
      |> Enum.reject(&is_nil(elem(&1, 1)))
      |> Map.new()
      |> Map.put("value", r.value)
    end
  end

  defmodule Loaded do
    @moduledoc "A payload prepared by `Ket.Flags.Eval.load/1`; holds no closures, so it can live in ETS."
    @type t :: %__MODULE__{flags: %{String.t() => map()}, version: integer() | nil}
    defstruct flags: %{}, version: nil
  end

  @spec load(map()) :: Loaded.t()
  def load(%{"flags" => flags} = payload) do
    refs = Map.take(payload, ~w(sets regex segments))
    %Loaded{flags: Map.new(flags, &{&1["key"], flag(&1, refs)}), version: payload["version"]}
  end

  @spec evaluate(Loaded.t() | map(), String.t(), map(), keyword()) :: Result.t()
  def evaluate(loaded, key, ctx, opts \\ [])

  def evaluate(%Loaded{} = l, key, ctx, opts),
    do: typed(run(env(l, ctx, opts), key), l.flags[key], opts)

  def evaluate(payload, key, ctx, opts), do: evaluate(load(payload), key, ctx, opts)

  @doc "Every flag of the payload for one context (no typed check), prerequisites evaluated once."
  @spec evaluate_all(Loaded.t() | map(), map(), keyword()) :: %{String.t() => Result.t()}
  def evaluate_all(loaded, ctx, opts \\ [])

  def evaluate_all(%Loaded{} = l, ctx, opts) do
    env = env(l, ctx, opts)
    keys = opts[:keys] || Map.keys(l.flags)
    memo = Enum.reduce(keys, %{}, fn k, memo -> memo(env, k, memo, 0) |> elem(1) end)
    if opts[:keys], do: Map.take(memo, keys), else: memo
  end

  def evaluate_all(payload, ctx, opts), do: evaluate_all(load(payload), ctx, opts)

  @doc """
  `evaluate/4` plus the step-by-step trace of 05 §4.4 (`flags.explain`): `{result, steps}`, each step a map with
  `step` (`flag`, `identity`, `enabled`, `prerequisite`, `override`, `target`, `rule`, `default`, `archived`, `hook`) and
  `outcome`, plus what the step looked at: `prerequisite` has `flag`, `variant`, `allowed`; `override` the stored
  `variant` and `expires_at`; `target` the `variant`; `rule` its `id`, the bucketing `unit`, `bucket` and `rollout`
  (rollouts), `variant` and `error` (a runtime error); a policy rule adds `policy` (key), `arm` (`off`, `holdout`,
  `explore`, `exploit`), `bucket`, `detail` and `policy_model`. The trace ends at the deciding step; the result is
  exactly what `evaluate/4` returns. Outcomes: `pass`, `fail`, `match`, `no_match`, `skip` (the step does not
  apply), `missing_unit`, `not_in_rollout`, `invalid`, `error`, `expired`, `disabled`, `not_found`,
  `needs_remote`, `unverified`, `static`, `keep` (step 9: the hook kept the rules' result).
  """
  @spec explain(Loaded.t() | map(), String.t(), map(), keyword()) :: {Result.t(), [map()]}
  def explain(loaded, key, ctx, opts \\ [])

  def explain(%Loaded{} = l, key, ctx, opts) do
    env = env(l, ctx, opts)
    {r, memo} = memo(env, key, %{}, 0)
    r = typed(r, l.flags[key], opts)

    # the trace reads prerequisites from the evaluation's memo, so hooks run once and the trace matches the result
    env = %{env | memo: memo}
    {r, trace(env, l.flags[key]) ++ hook_trace(env, l.flags[key], r)}
  end

  def explain(payload, key, ctx, opts), do: explain(load(payload), key, ctx, opts)

  # step 9 in the trace: `match` (the hook chose `variant`), `keep` (it ran and kept the result: undefined, the
  # same variant, an invalid one, a timeout or an error), `skip` (not run for this result or caller)
  defp hook_trace(env, %{hook: true}, r) do
    cond do
      r.reason_detail == "HOOK" -> [%{step: "hook", outcome: "match", variant: r.variant}]
      env.hook != nil and hookable?(r) -> [%{step: "hook", outcome: "keep"}]
      true -> [%{step: "hook", outcome: "skip"}]
    end
  end

  defp hook_trace(_env, _f, _r), do: []

  defp trace(_env, nil), do: [%{step: "flag", outcome: "not_found"}]
  defp trace(_env, %{stub: true}), do: [%{step: "flag", outcome: "needs_remote"}]

  defp trace(%{unverified: true}, %{server: true}),
    do: [%{step: "identity", outcome: "unverified"}]

  defp trace(env, f) do
    unit = unit(f.bucket_by, env.ctx)

    steps =
      if f.enabled,
        do: [%{step: "enabled", outcome: "pass"} | trace_prereqs(env, f, unit, f.prereq)],
        else: [%{step: "enabled", outcome: "disabled"}]

    if f.archived, do: steps ++ [%{step: "archived", outcome: "static"}], else: steps
  end

  defp trace_prereqs(env, f, unit, [{k, allowed} | rest]) do
    {r, _} = memo(env, k, env.memo, 1)
    ok = r.variant in allowed
    step = %{step: "prerequisite", flag: k, variant: r.variant, allowed: allowed}

    if ok,
      do: [Map.put(step, :outcome, "pass") | trace_prereqs(env, f, unit, rest)],
      else: [Map.put(step, :outcome, "fail")]
  end

  defp trace_prereqs(env, f, unit, []), do: trace_override(env, f, unit)

  defp trace_override(env, f, unit) do
    o = f.overrides && get(env.ctx, ["user", "kv", "$flags." <> f.key])

    step =
      case o do
        %{"variant" => v} = o when is_map_key(f.variants, v) ->
          expired = is_integer(o["expiresAt"]) and o["expiresAt"] <= env.now

          %{
            variant: v,
            expires_at: o["expiresAt"],
            outcome: if(expired, do: "expired", else: "match")
          }

        %{} ->
          %{outcome: "invalid"}

        _ ->
          %{outcome: if(f.overrides, do: "no_match", else: "skip")}
      end

    step = Map.put(step, :step, "override")
    if step.outcome == "match", do: [step], else: [step | trace_targets(env, f, unit)]
  end

  defp trace_targets(env, f, unit) do
    {steps, hit} =
      Enum.reduce_while(f.targets, {[], false}, fn {v, set}, {acc, _} ->
        cond do
          unit == nil ->
            {:halt, {[%{step: "target", variant: v, outcome: "missing_unit"} | acc], false}}

          member?(set, unit) ->
            {:halt, {[%{step: "target", variant: v, outcome: "match"} | acc], true}}

          true ->
            {:cont, {[%{step: "target", variant: v, outcome: "no_match"} | acc], false}}
        end
      end)

    steps = Enum.reverse(steps)
    if hit, do: steps, else: steps ++ trace_rules(env, f, unit, f.rules)
  end

  defp trace_rules(env, f, unit, [r | rest]) do
    step = Map.merge(%{step: "rule", id: r.id}, trace_rule(env, f, r, unit))
    if step.outcome == "match", do: [step], else: [step | trace_rules(env, f, unit, rest)]
  end

  defp trace_rules(_env, f, unit, []) do
    [Map.merge(%{step: "default"}, trace_serve(f, f.default, unit))]
  end

  defp trace_rule(_env, _f, %{cond: :invalid}, _unit), do: %{outcome: "invalid"}

  defp trace_rule(env, f, %{policy: p} = r, unit) do
    case KEval.eval_condition(r.cond, env.ctx, now: env.now, unit: unit) do
      {:ok, true} when unit == nil ->
        %{outcome: "missing_unit", policy: p.key}

      {:ok, true} ->
        {arm, b} = policy_arm(env, p, unit)
        res = policy_hit(env, f, r, p, unit, {arm, b})

        %{
          outcome: "match",
          variant: res.variant,
          policy: p.key,
          arm: Atom.to_string(arm),
          bucket: b,
          unit: unit,
          detail: res.reason_detail,
          policy_model: res.policy_model
        }

      {:ok, false} ->
        %{outcome: "no_match"}

      {:error, reason} ->
        %{outcome: "error", error: reason}
    end
  end

  defp trace_rule(env, f, r, unit) do
    case KEval.eval_condition(r.cond, env.ctx, now: env.now, unit: unit) do
      {:ok, true} -> trace_serve(f, r, unit)
      {:ok, false} -> %{outcome: "no_match"}
      {:error, reason} -> %{outcome: "error", error: reason}
    end
  end

  defp trace_serve(_f, %{serve: v}, _unit) when is_binary(v), do: %{outcome: "match", variant: v}
  defp trace_serve(_f, _r, nil), do: %{outcome: "missing_unit"}

  defp trace_serve(f, r, unit) do
    b = Hash.bucket(r.salt || f.salt, "r", unit)
    base = %{unit: unit, bucket: b, rollout: r.rollout}

    if b < r.rollout,
      do:
        Map.merge(base, %{
          outcome: "match",
          variant: split(r.split, Hash.bucket(f.salt, "v", unit), 0)
        }),
      else: Map.put(base, :outcome, "not_in_rollout")
  end

  # --- load ---

  defp flag(%{"variants" => variants} = f, refs) do
    %{
      key: f["key"],
      id: f["id"],
      fv: f["fv"],
      enum: f["enum"],
      stub: false,
      salt: f["salt"],
      enabled: f["enabled"] == true,
      variants: Map.new(variants, fn [k, v] -> {k, v} end),
      off: f["off"],
      prereq: for([k, allowed] <- f["prereq"] || [], do: {k, allowed}),
      targets: for([v, ["set", id]] <- f["targets"] || [], do: {v, MapSet.new(refs["sets"][id])}),
      rules: Enum.map(f["rules"] || [], &rule(&1, refs)),
      default: Map.merge(serve(f["default"]), %{salt: nil, guard: f["default"]["guard"] == true}),
      bucket_by: bucket_by(f["bucketBy"] || "user"),
      track: f["track"] != false,
      exp: f["exp"],
      archived: f["archived"] == true,
      overrides: f["overrides"] == true,
      hook: f["hook"] == true,
      server: f["locality"] == "server",
      client_visible: f["clientVisible"] != false
    }
  end

  defp flag(f, _), do: %{key: f["key"], fv: f["fv"], enum: f["enum"], stub: true}

  # a rule whose KIR does not load never matches (OD-47), like one that errors at runtime
  defp rule(%{"policy" => pol} = r, refs),
    do: %{
      id: r["id"],
      cond: node(r["if"], refs),
      salt: nil,
      serve: nil,
      guard: false,
      policy: policy(pol, refs)
    }

  defp rule(r, refs),
    do:
      Map.merge(serve(r), %{
        id: r["id"],
        cond: node(r["if"], refs),
        salt: r["salt"],
        guard: r["guard"] == true
      })

  defp node(kir, refs) do
    case KIR.load(kir, refs) do
      {:ok, node} -> node
      {:error, _} -> :invalid
    end
  end

  # the server form of a `policy` rule (05 §8.6.4, `Ket.Flags.Payload`); a missing policy has status "missing"
  defp policy(p, refs) do
    %{
      id: p["id"],
      key: p["key"] || "",
      fallback: p["fallback"],
      salt: p["salt"] || "",
      status: p["status"],
      holdout: p["holdoutBp"] || 0,
      explore: p["exploreBp"] || 0,
      variants: p["variants"] || [],
      exclude: if(p["exclude"] == nil, do: nil, else: node(p["exclude"], refs)),
      model: p["model"],
      model_at: p["modelAt"],
      max_age: p["maxAgeMs"]
    }
  end

  defp serve(%{"split" => split} = s),
    do: %{
      serve: nil,
      rollout: s["rollout"] || 100_000,
      split: Enum.map(split, fn [k, w] -> {k, w} end)
    }

  defp serve(%{"serve" => v}), do: %{serve: v}

  defp bucket_by("attr:" <> path), do: {:attr, String.split(path, ".")}
  defp bucket_by("anonymous"), do: :anonymous
  defp bucket_by("usr"), do: :usr
  defp bucket_by(_), do: :user

  # --- evaluate ---

  defp env(l, ctx, opts),
    do: %{
      flags: l.flags,
      ctx: ctx,
      now: opts[:now] || System.os_time(:millisecond),
      default: opts[:default],
      unverified: opts[:unverified] == true,
      hook: opts[:hook],
      memo: %{}
    }

  defp run(env, key), do: memo(env, key, %{}, 0) |> elem(0)

  # prerequisites are evaluated once per evaluation
  defp memo(env, key, memo, depth) do
    case memo do
      %{^key => r} ->
        {r, memo}

      _ ->
        {r, memo} = step(env, env.flags[key], key, memo, depth)
        r = hook(env, env.flags[key], r)
        {r, Map.put(memo, key, r)}
    end
  end

  # 9 the flags.evaluate:<key> hook (caller-supplied; fail-open is the caller's: it returns `r` on any failure)
  defp hook(%{hook: fun} = env, %{hook: true} = f, r) when is_function(fun, 3) do
    if hookable?(r), do: fun.(f, r, env.ctx), else: r
  end

  defp hook(_env, _f, r), do: r

  @doc """
  Whether step 9 runs on `result`: the rules served it (`TARGETING_MATCH`, `SPLIT`, `DEFAULT`), not the kill switch, a
  failed prerequisite, a per-user override (explicit operator intent wins over the script), an archived flag's
  static value, an `UNVERIFIED` caller or an error.
  """
  @spec hookable?(Result.t()) :: boolean()
  def hookable?(%Result{reason: reason, reason_detail: detail}),
    do:
      reason in ~w(TARGETING_MATCH SPLIT DEFAULT) and
        detail not in ~w(OVERRIDE PREREQUISITE_FAILED)

  @doc """
  `result` with the hook's `variant` applied (05 §4.4 step 9): a variant of the compiled flag `f` other than the
  served one is served with reason `TARGETING_MATCH`, detail `HOOK`, no rule and no experiment (a script's choice is
  not a randomized assignment); anything else (nil, the same variant, an unknown key) keeps `result`.
  """
  @spec hooked(map(), Result.t(), term()) :: Result.t()
  def hooked(%{variants: variants} = f, %Result{} = r, v)
      when is_binary(v) and v != r.variant and is_map_key(variants, v),
      do: hit(f, v, "TARGETING_MATCH", "HOOK", nil, r.unit)

  def hooked(_f, r, _v), do: r

  # 1 missing, 2 server-locality stub
  defp step(env, nil, key, memo, _), do: {error(key, nil, env.default, "FLAG_NOT_FOUND"), memo}

  defp step(env, %{stub: true} = f, key, memo, _),
    do: {error(key, f.fv, env.default, "NEEDS_REMOTE"), memo}

  # 01 §4.7: no per-user state for an unverified pk caller
  defp step(%{unverified: true} = env, %{server: true} = f, _key, memo, _) do
    v = if f.enabled and is_binary(f.default.serve), do: f.default.serve, else: f.off
    {%{hit(f, v, "UNVERIFIED", nil, nil, unit(f.bucket_by, env.ctx)) | track: false}, memo}
  end

  defp step(env, f, _key, memo, depth) do
    unit = unit(f.bucket_by, env.ctx)

    # 3 kill switch
    {r, memo} =
      if f.enabled,
        do: prereqs(env, f, unit, memo, depth),
        else: {hit(f, f.off, "DISABLED", nil, nil, unit), memo}

    {if(f.archived, do: %{r | reason: "STATIC"}, else: r), memo}
  end

  # 4 prerequisites (DAG ≤ 5 deep, checked at compile; deeper here fails closed)
  defp prereqs(env, f, unit, memo, depth) do
    case Enum.reduce_while(f.prereq, {:ok, memo}, &prereq(env, &1, &2, depth)) do
      {:fail, memo} -> {hit(f, f.off, "DEFAULT", "PREREQUISITE_FAILED", nil, unit), memo}
      {:ok, memo} -> {override(env, f, unit), memo}
    end
  end

  defp prereq(_env, _p, {:ok, memo}, depth) when depth >= @max_prereq_depth,
    do: {:halt, {:fail, memo}}

  defp prereq(env, {k, allowed}, {:ok, memo}, depth) do
    {r, memo} = memo(env, k, memo, depth + 1)
    if r.variant in allowed, do: {:cont, {:ok, memo}}, else: {:halt, {:fail, memo}}
  end

  # 5 per-user override (server form only)
  defp override(env, f, unit) do
    case f.overrides && get(env.ctx, ["user", "kv", "$flags." <> f.key]) do
      %{"variant" => v} = o when is_map_key(f.variants, v) ->
        if is_integer(o["expiresAt"]) and o["expiresAt"] <= env.now,
          do: targets(env, f, unit),
          else: hit(f, v, "TARGETING_MATCH", "OVERRIDE", nil, unit)

      _ ->
        targets(env, f, unit)
    end
  end

  # 6 individual targets
  defp targets(env, f, unit) do
    case unit && Enum.find(f.targets, fn {_, set} -> member?(set, unit) end) do
      {v, _} -> hit(f, v, "TARGETING_MATCH", "TARGET", nil, unit)
      _ -> rules(env, f, unit, f.rules, false, nil)
    end
  end

  # a target set: a MapSet, or the snapshot's ETS copy (`Ket.Flags.Snapshot`)
  defp member?(%MapSet{} = set, unit), do: MapSet.member?(set, unit)
  defp member?({:ets, table, ref}, unit), do: :ets.member(table, {ref, unit})

  # 7 rules in order; 8 the default. `missed`: a matching rule needed the unit (rollout/split) but it is missing
  # `fell`: the first guarded rule (05 §5.2) that matched but left the unit out of its rollout; a DEFAULT result
  # after it carries rule id `$fallthrough:<rule>` (the guard's control group, server form only)
  defp rules(env, f, unit, [%{policy: p} = r | rest], missed, fell) do
    with node when node != :invalid <- r.cond,
         {:ok, true} <- KEval.eval_condition(node, env.ctx, now: env.now, unit: unit),
         u when is_binary(u) <- unit || :missing_unit do
      policy_hit(env, f, r, p, u, policy_arm(env, p, u))
    else
      :missing_unit -> rules(env, f, unit, rest, true, fell)
      _ -> rules(env, f, unit, rest, missed, fell)
    end
  end

  defp rules(env, f, unit, [r | rest], missed, fell) do
    with node when node != :invalid <- r.cond,
         {:ok, true} <- KEval.eval_condition(node, env.ctx, now: env.now, unit: unit),
         {:ok, v, reason} <- pick(f, r, unit) do
      hit(f, v, reason, nil, r.id, unit)
    else
      :missing_unit -> rules(env, f, unit, rest, true, fell)
      :skip when r.guard and fell == nil -> rules(env, f, unit, rest, missed, r.id)
      _ -> rules(env, f, unit, rest, missed, fell)
    end
  end

  defp rules(_env, f, unit, [], missed, fell) do
    case pick(f, f.default, unit) do
      {:ok, v, "TARGETING_MATCH"} ->
        hit(f, v, "DEFAULT", detail(missed), fallthrough(fell, nil), unit)

      {:ok, v, "SPLIT"} ->
        hit(f, v, "SPLIT", nil, "$default", unit)

      :missing_unit ->
        hit(f, f.off, "DEFAULT", "MISSING_UNIT", nil, unit)

      :skip ->
        hit(f, f.off, "DEFAULT", detail(missed), fallthrough(fell, f.default), unit)
    end
  end

  defp fallthrough(nil, %{guard: true}), do: "$fallthrough:$default"
  defp fallthrough(nil, _default), do: nil
  defp fallthrough(rule_id, _default), do: "$fallthrough:" <> rule_id

  # 7p (05 §4.4, §8.6.4): off (status, exclude) and holdout serve the fallback, explore a uniform variant, the
  # rest the user's stored assignment while the policy is active and its model fresh, else the fallback (learning)
  defp policy_arm(env, p, unit) do
    if p.status not in ~w(learning active) or p.variants == [] or excluded?(env, p.exclude, unit) do
      {:off, nil}
    else
      b = Hash.bucket(p.salt, "x", unit)

      cond do
        b < p.holdout * 10 -> {:holdout, b}
        b < (p.holdout + p.explore) * 10 -> {:explore, b}
        true -> {:exploit, b}
      end
    end
  end

  # an exclude that fails to load or errors excludes: never personalize past a broken guard
  defp excluded?(_env, nil, _unit), do: false
  defp excluded?(_env, :invalid, _unit), do: true

  defp excluded?(env, node, unit),
    do: KEval.eval_condition(node, env.ctx, now: env.now, unit: unit) != {:ok, false}

  defp policy_hit(env, f, r, p, unit, {arm, _bucket}) do
    case arm do
      :off ->
        policy_result(f, p.fallback, "POLICY_OFF", r.id, unit, p.model)

      :holdout ->
        policy_result(f, p.fallback, "POLICY_HOLDOUT", r.id, unit, p.model)

      :explore ->
        # a candidate variant the flag has since lost is never served
        case Enum.filter(p.variants, &is_map_key(f.variants, &1)) do
          [] ->
            policy_result(f, p.fallback, "POLICY_OFF", r.id, unit, p.model)

          vs ->
            v = Enum.at(vs, div(Hash.bucket(p.salt, "v:" <> f.key, unit) * length(vs), 100_000))
            %{hit(f, v, "SPLIT", nil, r.id <> "#explore", unit) | policy_model: p.model}
        end

      :exploit ->
        case assignment(env, f, p) do
          {:ok, v, m} -> policy_result(f, v, "POLICY", r.id, unit, m)
          :none -> policy_result(f, p.fallback, "POLICY_LEARNING", r.id, unit, p.model)
        end
    end
  end

  # POLICY maps to OpenFeature TARGETING_MATCH; the Ket detail says which arm
  defp policy_result(f, v, detail, rule_id, unit, model),
    do: %{hit(f, v, "TARGETING_MATCH", detail, rule_id, unit) | policy_model: model}

  # `$policy.<key>` = {"m": model version, "a": {flag: variant}, "at": ms}, already in the eval profile
  defp assignment(env, f, p) do
    with "active" <- p.status,
         true <- fresh?(p, env.now),
         %{"m" => m, "a" => %{} = a} when is_integer(m) <-
           get(env.ctx, ["user", "kv", "$policy." <> p.key]),
         v when is_map_key(f.variants, v) <- a[f.key] do
      {:ok, v, m}
    else
      _ -> :none
    end
  end

  defp fresh?(%{model_at: at, max_age: age}, now) when is_integer(at) and is_integer(age),
    do: now - at <= age

  defp fresh?(_p, _now), do: false

  defp detail(true), do: "MISSING_UNIT"
  defp detail(false), do: nil

  defp pick(_f, %{serve: v}, _unit) when is_binary(v), do: {:ok, v, "TARGETING_MATCH"}
  defp pick(_f, _r, nil), do: :missing_unit

  defp pick(f, r, unit) do
    with true <- Hash.bucket(r.salt || f.salt, "r", unit) < r.rollout,
         v when is_binary(v) <- split(r.split, Hash.bucket(f.salt, "v", unit), 0) do
      {:ok, v, "SPLIT"}
    else
      _ -> :skip
    end
  end

  # cumulative ranges in list order: variant i owns [Σw<i, Σw≤i)
  defp split([{v, w} | rest], b, acc), do: if(b < acc + w, do: v, else: split(rest, b, acc + w))
  defp split([], _, _), do: nil

  defp hit(f, variant, reason, detail, rule_id, unit) do
    %Result{
      key: f.key,
      value: Map.get(f.variants, variant),
      variant: variant,
      reason: reason,
      reason_detail: detail,
      rule_id: rule_id,
      flag_version: f.fv,
      flag_id: f.id,
      experiment_id: experiment(f.exp, rule_id),
      unit: unit,
      track: f.track,
      members: f.enum
    }
  end

  defp experiment(%{"id" => id, "rule" => rule}, rule) when rule != nil, do: id
  defp experiment(_, _), do: nil

  defp error(key, fv, default, code),
    do: %Result{key: key, value: default, reason: "ERROR", error_code: code, flag_version: fv}

  # --- bucketing unit (05 §4.1–4.2): strings, or integers formatted in base 10; empty = missing ---

  defp unit(:user, ctx),
    do: unit_str(get(ctx, ["user", "appId"])) || unit_str(get(ctx, ["user", "anonymousId"]))

  defp unit(:anonymous, ctx), do: unit_str(get(ctx, ["user", "anonymousId"]))
  defp unit(:usr, ctx), do: unit_str(get(ctx, ["user", "id"]))
  defp unit({:attr, path}, ctx), do: unit_str(get(ctx, path))

  defp unit_str(s) when is_binary(s) and s != "", do: s
  defp unit_str(n) when is_integer(n) and abs(n) <= @max_safe, do: Integer.to_string(n)

  defp unit_str(f) when is_float(f) and f == trunc(f) and abs(f) <= @max_safe,
    do: Integer.to_string(trunc(f))

  defp unit_str(_), do: nil

  defp get(v, []), do: v
  defp get(m, [k | t]) when is_map(m), do: get(Map.get(m, k), t)
  defp get(_, _), do: nil

  # --- typed accessors (R-14) ---

  defp typed(%Result{reason: "ERROR"} = r, _, _), do: r

  defp typed(r, f, opts) do
    case check(opts[:type], r.value, f, opts[:default]) do
      {:ok, v} ->
        %{r | value: v}

      :error ->
        %{error(r.key, r.flag_version, opts[:default], "TYPE_MISMATCH") | flag_id: r.flag_id}
    end
  end

  defp check(t, v, _, _) when t in [nil, "json"], do: {:ok, v}
  defp check("boolean", v, _, _) when is_boolean(v), do: {:ok, v}
  defp check("string", v, _, _) when is_binary(v), do: {:ok, v}
  defp check("number", v, _, _) when is_number(v), do: {:ok, v}
  defp check("integer", v, _, _) when is_integer(v) and abs(v) <= @max_safe, do: {:ok, v}

  defp check("integer", v, _, _) when is_float(v) and v == trunc(v) and abs(v) <= @max_safe,
    do: {:ok, trunc(v)}

  defp check("enum", v, %{enum: [_ | _] = members}, default) when is_binary(v) do
    if v in members and default in members, do: {:ok, v}, else: :error
  end

  defp check(_, _, _, _), do: :error
end
