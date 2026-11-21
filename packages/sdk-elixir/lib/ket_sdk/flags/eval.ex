defmodule KetSdk.Flags.Eval do
  @moduledoc """
  Flag evaluation (05 §4.4, normative; `packages/flags-core` is the same algorithm for SDKs and
  `packages/flag-vectors/flags.json` proves they agree). A copy of the server's `Ket.Flags.Eval`
  (`server/lib/ket/flags/eval.ex`, same licence); keep the two in step.

  `load/1` prepares a §4.3 payload (what `GET /f/v1/rules` serves) once (KIR to tuples, target sets to `MapSet`s);
  `evaluate/4` and `evaluate_all/3` accept that or the payload map itself. The context is the string-keyed map KIR
  reads (`%{"user" => %{"appId" => ..., "props" => ...}}`); for server-form payloads the remote evaluator also fills
  `user.kv` (per-user overrides `"$flags.<key>" => %{"variant" => v, "expiresAt" => ms | nil}`), `user.id`, `geo`…

  Steps 1–8 run here. Step 9 (`flags.evaluate` hook) and step 10 (exposure) belong to the caller: the result
  carries what an exposure needs (`flag_id`, `variant`, `reason`, `rule_id`, `flag_version`, `experiment_id`,
  `unit`, `track`). A `server`-locality stub (SDK payload) gives the caller default with `ERROR`/`NEEDS_REMOTE`.

  Opts: `:default` (caller default, served on any error), `:type` (typed accessor: `"boolean" | "string" |
  "number" | "integer" | "enum" | "json"`; a value of another type, or for `enum` a value or default outside the
  members, gives the default with `ERROR`/`TYPE_MISMATCH`), `:now` (epoch ms for `now()`, default the clock),
  `:unverified` (01 §4.7: a pk caller without a valid user token; every `server`-locality flag, which includes
  every flag honouring per-user overrides, serves its env default (the off variant when disabled, else the fixed
  default serve, else the off variant) with reason `UNVERIFIED` and `track: false`). `evaluate_all/3` also takes
  `:keys` (evaluate only these, prerequisites included, and return only these).
  """

  alias KetSdk.Flags.{Hash, KIR}
  alias KetSdk.Flags.KIR.Eval, as: KEval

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
            members: [String.t()] | nil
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
      track: false
    ]

    @doc """
    The wire form of `/f/v1/evaluate` and the `flags.evaluate` Op: `value` always, `variant`, `reason`, `reasonDetail`,
    `ruleId`, `fv`, `id` (flag id), `experimentId`, `errorCode` and `enum` (enum flags: the declared member list, the
    05 §4.3 name, R-14) when set.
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
        {"enum", r.members}
      ]
      |> Enum.reject(&is_nil(elem(&1, 1)))
      |> Map.new()
      |> Map.put("value", r.value)
    end
  end

  defmodule Loaded do
    @moduledoc "A payload prepared by `KetSdk.Flags.Eval.load/1`; holds no closures, so it can live in ETS."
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
      default: Map.put(serve(f["default"]), :salt, nil),
      bucket_by: bucket_by(f["bucketBy"] || "user"),
      track: f["track"] != false,
      exp: f["exp"],
      archived: f["archived"] == true,
      overrides: f["overrides"] == true,
      server: f["locality"] == "server",
      client_visible: f["clientVisible"] != false
    }
  end

  defp flag(f, _), do: %{key: f["key"], fv: f["fv"], enum: f["enum"], stub: true}

  # a rule whose KIR does not load never matches (OD-47), like one that errors at runtime
  defp rule(r, refs) do
    cond =
      case KIR.load(r["if"], refs) do
        {:ok, node} -> node
        {:error, _} -> :invalid
      end

    Map.merge(serve(r), %{id: r["id"], cond: cond, salt: r["salt"]})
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
      unverified: opts[:unverified] == true
    }

  defp run(env, key), do: memo(env, key, %{}, 0) |> elem(0)

  # prerequisites are evaluated once per evaluation
  defp memo(env, key, memo, depth) do
    case memo do
      %{^key => r} ->
        {r, memo}

      _ ->
        {r, memo} = step(env, env.flags[key], key, memo, depth)
        {r, Map.put(memo, key, r)}
    end
  end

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
    case unit && Enum.find(f.targets, fn {_, set} -> MapSet.member?(set, unit) end) do
      {v, _} -> hit(f, v, "TARGETING_MATCH", "TARGET", nil, unit)
      _ -> rules(env, f, unit, f.rules, false)
    end
  end

  # 7 rules in order; 8 the default. `missed`: a matching rule needed the unit (rollout/split) but it is missing
  defp rules(env, f, unit, [r | rest], missed) do
    with node when node != :invalid <- r.cond,
         {:ok, true} <- KEval.eval_condition(node, env.ctx, now: env.now, unit: unit),
         {:ok, v, reason} <- pick(f, r, unit) do
      hit(f, v, reason, nil, r.id, unit)
    else
      :missing_unit -> rules(env, f, unit, rest, true)
      _ -> rules(env, f, unit, rest, missed)
    end
  end

  defp rules(_env, f, unit, [], missed) do
    case pick(f, f.default, unit) do
      {:ok, v, "TARGETING_MATCH"} -> hit(f, v, "DEFAULT", detail(missed), nil, unit)
      {:ok, v, "SPLIT"} -> hit(f, v, "SPLIT", nil, "$default", unit)
      :missing_unit -> hit(f, f.off, "DEFAULT", "MISSING_UNIT", nil, unit)
      :skip -> hit(f, f.off, "DEFAULT", detail(missed), nil, unit)
    end
  end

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

  @doc "The typed check of `evaluate/4` (`opts[:type]`, `opts[:default]`) for a result from elsewhere (remote)."
  @spec check_type(Result.t(), [String.t()] | nil, keyword()) :: Result.t()
  def check_type(%Result{} = r, members, opts), do: typed(r, %{enum: members}, opts)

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
