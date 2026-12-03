defmodule Ket.Traces.Settings do
  @moduledoc """
  Request trace settings (13 §16.1): one set per environment (`environments.settings["request_traces"]`) and one
  instance set for requests that name no environment (`instance_settings` row `request_traces`, JSON). Only the
  keys set at a scope are stored; the rest are defaults: `enabled` true, `percent` 5 on production envs, 100 on
  the others and 0 for the instance set, `expression` "" (keep every request), `ttl_days` 7, `always_keep_errors`
  true, `slow_ms` none, `record_ratio` 1.0, `max_per_s` 20, `max_spans` 512, `capture` both on.

  `compiled/1` is the hot-path form, cached per node for 10 s and cleared on every node after a change: the
  effective values, the expression's loaded KIR (compiled once with `Ket.Traces.Vars.schema/0`), the head
  pre-filter (13 §16.3: the conjuncts over `request.type`, `request.method`, `request.route` and `request.op`,
  checked as soon as the env is known) and whether it reads `geo.*` (GeoIP is looked up only then).
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Error
  alias Ket.Flags.{Expr, KIR}
  alias Ket.Flags.KIR.Eval
  alias Ket.Traces.{Decide, Vars}

  @fields ~w(enabled percent expression ttl_days always_keep_errors slow_ms record_ratio max_per_s max_spans capture)
  @capture ~w(db_statements script_logs)
  @head_vars ["request.type", "request.method", "request.route", "request.op"]
  @table :ket_trace_settings
  @ttl_ms 10_000
  @fail_ttl_ms 2_000
  @topic "traces:settings"
  @instance_key "request_traces"

  @type scope :: :instance | map()

  @doc "The setting names, in the 13 §16.1 order."
  def fields, do: @fields

  @doc false
  def topic, do: @topic

  @doc false
  def table, do: @table

  @doc "The defaults of a scope: an env kind (`:production`, ...) or `:instance`."
  @spec defaults(atom()) :: map()
  def defaults(kind) do
    %{
      "enabled" => true,
      "percent" =>
        case kind do
          :production -> 5.0
          :instance -> 0.0
          _ -> 100.0
        end,
      "expression" => "",
      "ttl_days" => 7,
      "always_keep_errors" => true,
      "slow_ms" => nil,
      "record_ratio" => 1.0,
      "max_per_s" => 20,
      "max_spans" => 512,
      "capture" => %{"db_statements" => true, "script_logs" => true}
    }
  end

  ## reading

  @doc """
  The view of a scope (`:instance` or an environment struct/map with `id`, `kind`, `settings`): `scope`, `env_id`,
  effective `settings`, `overrides` (the keys stored at this scope), `expression_error` (a stored expression that
  no longer compiles, `{line, col, message, hint}`) and `expression_disabled_until` (the error breaker, 13 §16.3).
  """
  @spec view(scope()) :: map()
  def view(scope) do
    stored = stored(scope)
    eff = effective(stored, kind(scope))

    expression_error =
      case compile_expression(eff["expression"]) do
        {:error, e} -> e
        _ -> nil
      end

    %{
      scope: if(scope == :instance, do: "instance", else: "env"),
      env_id: if(scope == :instance, do: nil, else: scope.id),
      settings: eff,
      overrides: @fields |> Enum.filter(&Map.has_key?(stored, &1)),
      expression_error: expression_error,
      expression_disabled_until: Decide.disabled_until(key(scope)),
      node: %{
        traces: Ket.Traces.enabled?(),
        max_per_s: Ket.Traces.node_max_per_s()
      }
    }
  end

  @doc "The effective values of a stored map (string keys) for scope kind `kind`."
  @spec effective(map(), atom()) :: map()
  def effective(stored, kind) do
    defaults = defaults(kind)

    Enum.reduce(@fields, defaults, fn f, acc ->
      case stored_value(f, Map.get(stored, f)) do
        {:ok, nil} when f != "slow_ms" -> acc
        {:ok, v} when is_map_key(stored, f) -> Map.put(acc, f, merge_capture(f, acc[f], v))
        _ -> acc
      end
    end)
  end

  # a stored expression is taken as it is: one that no longer compiles must fail closed (`compiled/1`), not
  # silently become "keep everything"
  defp stored_value("expression", v) when is_binary(v), do: {:ok, v}
  defp stored_value(f, v), do: normalize(f, v)

  defp merge_capture("capture", old, new), do: Map.merge(old, new)
  defp merge_capture(_, _, v), do: v

  @doc """
  The hot-path settings of `env_id` (nil: the instance set), cached per node: the effective values (atom keys),
  `expr` (loaded KIR or nil), `head` (`[{loaded KIR, vars}]` pre-filter conjuncts), `uses_geo`, `key` (the env id
  or `"instance"`), `env_kind` and `project_id`.
  """
  @spec compiled(String.t() | nil) :: map()
  def compiled(env_id) do
    key = env_id || "instance"
    now = System.monotonic_time(:millisecond)

    case lookup(key) do
      {c, expires} when expires > now -> c
      _ -> load(env_id, key, now)
    end
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [{_, c, expires}] -> {c, expires}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp load(env_id, key, now) do
    {scope, kind, project_id} =
      case env_id && Ket.Tenancy.get_environment(env_id) do
        %{kind: kind, project_id: prj} = env -> {env, kind, prj}
        _ -> {:instance, :instance, nil}
      end

    c = build(effective(stored(scope), kind), key, kind, project_id)
    put(key, c, now + @ttl_ms)
  rescue
    e ->
      Logger.warning("request trace settings of #{key} unavailable: #{Exception.message(e)}")
      put(key, build(defaults(:instance), key, :instance, nil), now + @fail_ttl_ms)
  end

  defp build(eff, key, kind, project_id) do
    {expr, head} =
      case load_expression(eff["expression"]) do
        {:ok, nil} ->
          {nil, []}

        {:ok, {kir, head}} ->
          {kir, head}

        {:error, e} ->
          Logger.warning("request trace expression of #{key} no longer compiles: #{e.message}")

          # fail closed: nothing matches until it is fixed (errors and forced requests are still kept)
          {false, []}
      end

    %{
      key: key,
      env_kind: if(kind == :instance, do: nil, else: Atom.to_string(kind)),
      project_id: project_id,
      enabled: eff["enabled"],
      percent: eff["percent"],
      expression: eff["expression"],
      expr: expr,
      head: head,
      uses_geo: String.contains?(eff["expression"], "geo."),
      ttl_days: eff["ttl_days"],
      always_keep_errors: eff["always_keep_errors"],
      slow_ms: eff["slow_ms"],
      record_ratio: eff["record_ratio"],
      max_per_s: eff["max_per_s"],
      max_spans: eff["max_spans"],
      capture: eff["capture"]
    }
  end

  defp put(key, c, expires) do
    :ets.insert(@table, {key, c, expires})
    c
  rescue
    ArgumentError -> c
  end

  @doc "Drops the cached settings of `key` (an env id or `\"instance\"`) on this node."
  @spec invalidate(String.t()) :: :ok
  def invalidate(key) do
    :ets.delete(@table, key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "After the outermost commit: clears the cached settings of `key` on every node."
  @spec changed(String.t()) :: :ok
  def changed(key) do
    Ket.Repo.after_commit(fn ->
      invalidate(key)
      Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:trace_settings, key})
    end)
  end

  ## the expression

  @doc """
  Compiles an expression against the 13 §16.2 variables: `{:ok, nil}` for an empty one, `{:ok, compiled}` or
  `{:error, %{line, col, message, hint}}`.
  """
  @spec compile_expression(String.t() | nil) :: {:ok, map() | nil} | {:error, map()}
  def compile_expression(src) when src in [nil, ""], do: {:ok, nil}

  def compile_expression(src) when is_binary(src) do
    if String.trim(src) == "", do: {:ok, nil}, else: Expr.compile(src, vars: Vars.schema())
  end

  @doc "The compiled expression loaded for the evaluator, with its head pre-filter: `{:ok, nil | {kir, head}}`."
  @spec load_expression(String.t() | nil) :: {:ok, nil | {term(), list()}} | {:error, map()}
  def load_expression(src) do
    with {:ok, %{kir: kir, regex: regex}} <- compile_expression(src),
         {:ok, loaded} <- load_kir(kir, regex) do
      {:ok, {loaded, head(kir, regex)}}
    end
  end

  @doc "The variable names `src` reads (`[]` for an empty or invalid expression)."
  @spec refs(String.t() | nil) :: [String.t()]
  def refs(src) do
    case compile_expression(src || "") do
      {:ok, %{kir: kir}} ->
        kir |> var_refs([]) |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.sort()

      _ ->
        []
    end
  end

  defp load_kir(kir, regex) do
    case KIR.load(kir, %{"regex" => regex}) do
      {:ok, loaded} -> {:ok, loaded}
      {:error, msg} -> {:error, %{line: 1, col: 1, message: msg, hint: nil}}
    end
  end

  # the top-level conjuncts that read only what is known when the env is (13 §16.3): if one of them is false the
  # whole expression is, so such a request need not be recorded
  defp head(["and" | items], regex), do: Enum.flat_map(items, &head_conjunct(&1, regex))
  defp head(kir, regex), do: head_conjunct(kir, regex)

  defp head_conjunct(kir, regex) do
    vars = kir |> var_refs([]) |> Enum.uniq()

    with true <- vars != [] and Enum.all?(vars, &(&1 in @head_vars)),
         {:ok, loaded} <- load_kir(kir, regex) do
      [{loaded, vars}]
    else
      _ -> []
    end
  end

  defp var_refs(["v", path], acc) when is_binary(path), do: [path | acc]
  defp var_refs(["v", _], acc), do: [:other | acc]
  defp var_refs(["srv" | _] = node, acc), do: srv_refs(node, acc)
  defp var_refs([op | args], acc) when is_binary(op), do: Enum.reduce(args, acc, &var_refs/2)
  defp var_refs(_, acc), do: acc

  # `request.route.inCidr(…)` style: the operand is a plain var node inside; anything else counts as unknown
  defp srv_refs(["srv", "cidr", a, _], acc), do: var_refs(a, acc)
  defp srv_refs(_, acc), do: [:other | acc]

  @doc """
  Evaluates `src` against sample variable maps (`request_trace_settings.test`): `expression`, `error` (a compile
  error, nothing evaluated), `matches` and per sample `{index, match, error}` (a runtime error is no match).
  """
  @spec test(String.t() | nil, [map()]) :: map()
  def test(src, samples) do
    src = src || ""

    case load_expression(src) do
      {:error, e} ->
        %{expression: src, error: e, matches: 0, results: []}

      {:ok, loaded} ->
        results =
          samples
          |> Enum.with_index()
          |> Enum.map(fn {vars, i} -> sample(loaded, vars, i) end)

        %{expression: src, error: nil, matches: Enum.count(results, & &1.match), results: results}
    end
  end

  defp sample(nil, _vars, i), do: %{index: i, match: true, error: nil}

  defp sample({kir, _head}, vars, i) do
    vars = Map.new(vars, fn {k, v} -> {to_string(k), v} end)

    case Eval.eval_condition(kir, Vars.context(vars)) do
      {:ok, b} -> %{index: i, match: b, error: nil}
      {:error, msg} -> %{index: i, match: false, error: msg}
    end
  end

  ## writing

  @doc """
  Applies `patch` (string or atom keys; a nil value clears the key back to its default) to the settings of
  `scope` and returns `{:ok, view, diff}`, `diff` being `%{field => [old, new]}` of the stored values. The
  expression is compiled first and refused with its position.
  """
  @spec update(scope(), map()) :: {:ok, map(), map()} | {:error, Error.t()}
  def update(scope, patch) do
    patch = Map.new(patch, fn {k, v} -> {to_string(k), v} end)

    with {:ok, parsed} <- parse(Map.take(patch, @fields)),
         scope = lock(scope),
         old = stored(scope),
         new = Enum.reduce(parsed, old, &patch_one/2),
         {:ok, scope} <- store(scope, new) do
      changed(key(scope))
      diff = for {k, _} <- parsed, old[k] != new[k], into: %{}, do: {k, [old[k], new[k]]}
      {:ok, view(scope), diff}
    end
  end

  defp patch_one({k, nil}, acc), do: Map.delete(acc, k)

  defp patch_one({"capture", v}, acc),
    do: Map.put(acc, "capture", Map.merge(acc["capture"] || %{}, v))

  defp patch_one({k, v}, acc), do: Map.put(acc, k, v)

  defp parse(patch) do
    Enum.reduce_while(patch, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case normalize(k, v) do
        {:ok, v} -> {:cont, {:ok, Map.put(acc, k, v)}}
        {:error, e} -> {:halt, {:error, e}}
      end
    end)
  end

  @doc false
  # one field's value: {:ok, normalized} (nil kept: clear) or {:error, %Ket.Error{}}
  def normalize(_, nil), do: {:ok, nil}
  def normalize(f, v) when f in ~w(enabled always_keep_errors) and is_boolean(v), do: {:ok, v}

  def normalize("percent", v) when is_number(v) and v >= 0 and v <= 100,
    do: {:ok, Float.round(v * 1.0, 2)}

  def normalize("record_ratio", v) when is_number(v) and v >= 0 and v <= 1,
    do: {:ok, Float.round(v * 1.0, 4)}

  def normalize("ttl_days", v) when is_integer(v) and v in 1..90, do: {:ok, v}
  def normalize("slow_ms", v) when is_integer(v) and v >= 1, do: {:ok, v}
  def normalize("max_per_s", v) when is_integer(v) and v in 1..10_000, do: {:ok, v}
  def normalize("max_spans", v) when is_integer(v) and v in 64..2048, do: {:ok, v}

  def normalize("capture", v) when is_map(v) do
    v = Map.new(v, fn {k, x} -> {to_string(k), x} end)

    if Enum.all?(v, fn {k, x} -> k in @capture and is_boolean(x) end),
      do: {:ok, v},
      else: invalid("capture", "capture takes db_statements and script_logs, true or false")
  end

  def normalize("expression", v) when is_binary(v) do
    case compile_expression(v) do
      {:ok, _} ->
        {:ok, v}

      {:error, e} ->
        {:error,
         Error.new(:invalid_input, "expression: #{e.message}", %{
           errors: [
             %{path: "expression", message: e.message, line: e.line, col: e.col, hint: e[:hint]}
           ]
         })}
    end
  end

  def normalize(f, _), do: invalid(f, "#{f}: #{range(f)}")

  defp range(f) do
    case f do
      "percent" -> "a number from 0 to 100"
      "record_ratio" -> "a number from 0 to 1"
      "ttl_days" -> "an integer from 1 to 90"
      "slow_ms" -> "an integer of at least 1, or null"
      "max_per_s" -> "an integer from 1 to 10000"
      "max_spans" -> "an integer from 64 to 2048"
      "expression" -> "a KEX boolean expression"
      _ -> "true or false"
    end
  end

  defp invalid(path, msg),
    do: {:error, Error.new(:invalid_input, msg, %{errors: [%{path: path, message: msg}]})}

  ## storage

  defp kind(:instance), do: :instance
  defp kind(%{kind: kind}), do: kind

  defp key(:instance), do: "instance"
  defp key(%{id: id}), do: id

  defp stored(:instance) do
    case Ket.Repo.one(
           from(s in "instance_settings", where: s.key == ^@instance_key, select: s.value)
         ) do
      nil -> %{}
      raw -> decode(raw)
    end
  end

  defp stored(%{settings: settings}) do
    case settings do
      %{"request_traces" => %{} = m} -> m
      _ -> %{}
    end
  end

  defp decode(raw) do
    case Jason.decode(raw) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  # re-read under lock: `settings` is rewritten whole, a stale copy would revert a concurrent change
  defp lock(:instance), do: :instance
  defp lock(env), do: Ket.Tenancy.lock_environment(env)

  defp store(:instance, new) do
    if new == %{},
      do: Ket.Repo.delete_all(from(s in "instance_settings", where: s.key == ^@instance_key)),
      else:
        Ket.Repo.insert_all(
          "instance_settings",
          [%{key: @instance_key, value: Jason.encode!(new)}],
          on_conflict: {:replace, [:value]},
          conflict_target: :key
        )

    {:ok, :instance}
  end

  defp store(env, new) do
    settings = env.settings || %{}

    settings =
      if new == %{},
        do: Map.delete(settings, "request_traces"),
        else: Map.put(settings, "request_traces", new)

    Ket.Tenancy.update_environment(env, %{settings: settings})
  end
end
