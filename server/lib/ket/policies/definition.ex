defmodule Ket.Policies.Definition do
  @moduledoc """
  A behavior policy definition (05 §8.6.1), checked and normalized to string keys with defaults filled. Shape
  only: `Ket.Policies` resolves `space` and checks the candidate flags against the env.

      {"space": "bsp_.." | key,
       "candidates": [{"flag", "variants": [2..16], "control"?, "cost"?: {variant: ≥ 0}}],     1..8 flags
       "targets": [{"key", "weight" > 0, "kind": "conditioned", "event", "lookback_days" (7)}
                   | {..., "kind": "cohort", "cohort"} | {..., "kind": "manual", "dims": {dim: z}}
                   | {..., "kind": "script"}],                                                   1..32
       "dim_weights": {dim: > 0}, "distance": "sq_euclidean" | "cosine", "exclude": KEX | null,
       "caps": {"flag.variant": 0..1}, "delta_source": "randomized" | "observational",
       "explore_bp", "holdout_bp": 0..5000 (sum ≤ 5000, one > 0), "min_margin_z" (1.0), "min_dwell_days" (7),
       "hysteresis" (0.1), "use_clusters" (true), "max_model_age_days" (14), "refit": "daily" | "manual"}

  `preset` (`conservative` | `balanced` | `aggressive`, input only) fills `explore_bp`, `holdout_bp` and
  `min_margin_z` where they are not given. Errors are `invalid_input` with the path in `details.path`; shares
  without a comparison arm also carry `details.reason = "no_comparison_arm"`.
  """
  alias Ket.Error
  alias Ket.Flags.Expr

  @presets %{
    "conservative" => %{"explore_bp" => 500, "holdout_bp" => 1000, "min_margin_z" => 2.0},
    "balanced" => %{"explore_bp" => 1000, "holdout_bp" => 500, "min_margin_z" => 1.0},
    "aggressive" => %{"explore_bp" => 2000, "holdout_bp" => 200, "min_margin_z" => 0.5}
  }
  @fields ~w(space candidates targets dim_weights distance exclude caps delta_source explore_bp holdout_bp
    min_margin_z min_dwell_days hysteresis use_clusters max_model_age_days refit preset)
  @kinds ~w(conditioned cohort manual script)
  @key ~r/\A[a-z0-9][a-z0-9_\-]{0,63}\z/
  @name ~r/\A[^\x00-\x1f]{1,200}\z/u
  @max_flags 8
  @max_variants 16
  @max_targets 32
  @max_dims 256

  @type t :: map()

  @doc "The presets (05 §8.6.1): `explore_bp`, `holdout_bp` and `min_margin_z` by name."
  @spec presets() :: %{String.t() => map()}
  def presets, do: @presets

  @doc "The preset whose numbers the definition has, or nil (custom)."
  @spec preset(t()) :: String.t() | nil
  def preset(d) do
    case Enum.find(@presets, fn {_name, p} -> Enum.all?(p, &same?(d, &1)) end) do
      {name, _} -> name
      nil -> nil
    end
  end

  defp same?(d, {k, v}), do: d[k] == v

  @doc "Checks and normalizes a definition."
  @spec check(term()) :: {:ok, t()} | {:error, Error.t()}
  def check(d) when is_map(d) do
    d = stringify(d)

    with :ok <- known(d, @fields, ""),
         {:ok, d} <- preset_defaults(d),
         {:ok, space} <- text(d, "space", ""),
         {:ok, candidates} <- candidates(d["candidates"]),
         {:ok, targets} <- targets(d["targets"]),
         {:ok, weights} <-
           dim_map(d, "dim_weights", &(&1 > 0 and &1 <= 1000), "a number in (0, 1000]"),
         {:ok, distance} <- enum(d, "distance", "sq_euclidean", ~w(sq_euclidean cosine)),
         {:ok, exclude} <- exclude(d["exclude"]),
         {:ok, caps} <- caps(d["caps"], candidates),
         {:ok, source} <- enum(d, "delta_source", "randomized", ~w(randomized observational)),
         {:ok, explore} <- int(d, "explore_bp", 1000, 0..5000),
         {:ok, holdout} <- int(d, "holdout_bp", 500, 0..5000),
         :ok <- shares(explore, holdout),
         {:ok, z} <- num(d, "min_margin_z", 1.0, 0, 10),
         {:ok, dwell} <- int(d, "min_dwell_days", 7, 0..365),
         {:ok, hyst} <- num(d, "hysteresis", 0.1, 0, 10),
         {:ok, clusters} <- bool(d, "use_clusters", true),
         {:ok, age} <- int(d, "max_model_age_days", 14, 1..365),
         {:ok, refit} <- enum(d, "refit", "daily", ~w(daily manual)) do
      {:ok,
       %{
         "space" => space,
         "candidates" => candidates,
         "targets" => targets,
         "dim_weights" => weights,
         "distance" => distance,
         "exclude" => exclude,
         "caps" => caps,
         "delta_source" => source,
         "explore_bp" => explore,
         "holdout_bp" => holdout,
         "min_margin_z" => z,
         "min_dwell_days" => dwell,
         "hysteresis" => hyst,
         "use_clusters" => clusters,
         "max_model_age_days" => age,
         "refit" => refit
       }}
    end
  end

  def check(_), do: bad("definition must be an object", "")

  defp preset_defaults(%{"preset" => nil} = d), do: {:ok, Map.delete(d, "preset")}

  defp preset_defaults(%{"preset" => name} = d) do
    case @presets[name] do
      nil -> bad("preset must be one of conservative, balanced, aggressive", "preset")
      p -> {:ok, d |> Map.delete("preset") |> then(&Map.merge(p, &1))}
    end
  end

  defp preset_defaults(d), do: {:ok, d}

  defp shares(explore, holdout) do
    cond do
      explore + holdout > 5000 ->
        bad("explore_bp + holdout_bp must be at most 5000", "explore_bp")

      explore == 0 and holdout == 0 ->
        {:error,
         Error.new(
           :invalid_input,
           "explore_bp or holdout_bp must be > 0: the guardrails need a comparison arm",
           %{path: "explore_bp", reason: "no_comparison_arm"}
         )}

      true ->
        :ok
    end
  end

  # ---- candidates ----

  defp candidates(l) when is_list(l) and l != [] and length(l) <= @max_flags do
    with {:ok, cs} <- each(l, "candidates", &candidate/2),
         :ok <- unique(Enum.map(cs, & &1["flag"]), "candidates", "flag") do
      {:ok, cs}
    end
  end

  defp candidates(_), do: bad("candidates must list 1..#{@max_flags} flags", "candidates")

  defp candidate(c, path) when is_map(c) do
    with :ok <- known(c, ~w(flag variants control cost), path),
         {:ok, flag} <- slug(c, "flag", path),
         {:ok, variants} <- variants(c["variants"], join(path, "variants")),
         {:ok, control} <- control(c["control"], variants, path),
         {:ok, cost} <- cost(c["cost"], variants, join(path, "cost")) do
      base = %{"flag" => flag, "variants" => variants, "cost" => cost}
      {:ok, if(control, do: Map.put(base, "control", control), else: base)}
    end
  end

  defp candidate(_c, path), do: bad("a candidate must be an object", path)

  defp variants(l, path) when is_list(l) and length(l) in 2..@max_variants do
    if Enum.all?(l, &(is_binary(&1) and Regex.match?(@name, &1))) and Enum.uniq(l) == l,
      do: {:ok, l},
      else: bad("variants must be distinct variant keys", path)
  end

  defp variants(_l, path), do: bad("variants must list 2..#{@max_variants} variant keys", path)

  defp control(nil, _variants, _path), do: {:ok, nil}

  defp control(c, variants, path) do
    if c in variants,
      do: {:ok, c},
      else: bad("control must be one of the candidate's variants", join(path, "control"))
  end

  defp cost(nil, _variants, _path), do: {:ok, %{}}

  defp cost(m, variants, path) when is_map(m) do
    Enum.reduce_while(m, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      cond do
        k not in variants -> {:halt, bad("#{inspect(k)} is not a variant of the candidate", path)}
        not is_number(v) or v < 0 -> {:halt, bad("a cost must be a number >= 0", join(path, k))}
        true -> {:cont, {:ok, Map.put(acc, k, v * 1.0)}}
      end
    end)
  end

  defp cost(_m, _variants, path), do: bad("cost must map variants to numbers", path)

  # ---- targets ----

  defp targets(l) when is_list(l) and l != [] and length(l) <= @max_targets do
    with {:ok, ts} <- each(l, "targets", &target/2),
         :ok <- unique(Enum.map(ts, & &1["key"]), "targets", "key") do
      {:ok, ts}
    end
  end

  defp targets(_), do: bad("targets must list 1..#{@max_targets} targets", "targets")

  defp target(t, path) when is_map(t) do
    with {:ok, key} <- slug(t, "key", path),
         {:ok, weight} <- num(t, "weight", 1.0, 0, 1000, path),
         :ok <- if(weight > 0, do: :ok, else: bad("weight must be > 0", join(path, "weight"))),
         {:ok, kind} <- enum(t, "kind", nil, @kinds, path) do
      base = %{"key" => key, "weight" => weight, "kind" => kind}
      target_kind(kind, t, base, path)
    end
  end

  defp target(_t, path), do: bad("a target must be an object", path)

  defp target_kind("conditioned", t, base, path) do
    with :ok <- known(t, ~w(key weight kind event lookback_days), path),
         {:ok, event} <- text(t, "event", path),
         {:ok, days} <- int(t, "lookback_days", 7, 1..90, path) do
      {:ok, Map.merge(base, %{"event" => event, "lookback_days" => days})}
    end
  end

  defp target_kind("cohort", t, base, path) do
    with :ok <- known(t, ~w(key weight kind cohort), path),
         {:ok, cohort} <- text(t, "cohort", path),
         do: {:ok, Map.put(base, "cohort", cohort)}
  end

  defp target_kind("manual", t, base, path) do
    with :ok <- known(t, ~w(key weight kind dims), path),
         {:ok, dims} <- dim_map(t, "dims", &(abs(&1) <= 1000), "a number in [-1000, 1000]", path),
         :ok <-
           if(dims == %{},
             do: bad("dims must name at least one dim", join(path, "dims")),
             else: :ok
           ),
         do: {:ok, Map.put(base, "dims", dims)}
  end

  defp target_kind("script", t, base, path) do
    with :ok <- known(t, ~w(key weight kind), path), do: {:ok, base}
  end

  # ---- the rest ----

  defp exclude(nil), do: {:ok, nil}

  defp exclude(src) when is_binary(src) do
    case Expr.compile(src) do
      {:ok, _} -> {:ok, src}
      {:error, e} -> bad("exclude: #{e.message} (line #{e.line}, col #{e.col})", "exclude")
    end
  end

  defp exclude(_), do: bad("exclude must be a KEX expression", "exclude")

  defp caps(nil, _candidates), do: {:ok, %{}}

  defp caps(m, candidates) when is_map(m) do
    known = for c <- candidates, v <- c["variants"], into: MapSet.new(), do: "#{c["flag"]}.#{v}"

    Enum.reduce_while(m, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      cond do
        not MapSet.member?(known, k) ->
          {:halt,
           bad("#{inspect(String.slice(k, 0, 80))} is not a candidate flag.variant", "caps")}

        not is_number(v) or v < 0 or v > 1 ->
          {:halt, bad("a cap must be a share in [0, 1]", "caps/" <> k)}

        true ->
          {:cont, {:ok, Map.put(acc, k, v * 1.0)}}
      end
    end)
  end

  defp caps(_m, _candidates), do: bad("caps must map flag.variant to a share", "caps")

  defp dim_map(m, field, ok?, what, path \\ "") do
    case Map.get(m, field) do
      nil ->
        {:ok, %{}}

      dims when is_map(dims) and map_size(dims) <= @max_dims ->
        if Enum.all?(dims, &dim_ok?(&1, ok?)),
          do: {:ok, Map.new(dims, &float_value/1)},
          else: bad("#{field} values must be #{what}", join(path, field))

      _ ->
        bad("#{field} must map at most #{@max_dims} dim names to numbers", join(path, field))
    end
  end

  defp dim_ok?({k, v}, ok?),
    do: is_binary(k) and Regex.match?(@name, k) and is_number(v) and ok?.(v)

  defp float_value({k, v}), do: {k, v * 1.0}

  # ---- helpers ----

  defp each(l, path, fun) do
    l
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {x, i}, {:ok, acc} ->
      case fun.(x, "#{path}/#{i}") do
        {:ok, v} -> {:cont, {:ok, acc ++ [v]}}
        error -> {:halt, error}
      end
    end)
  end

  defp unique(l, path, field) do
    if Enum.uniq(l) == l, do: :ok, else: bad("#{field} values must be distinct", path)
  end

  defp known(m, fields, path) do
    case Map.keys(m) -- fields do
      [] -> :ok
      [k | _] -> bad("unknown field #{inspect(String.slice(to_string(k), 0, 40))}", join(path, k))
    end
  end

  defp slug(m, field, path) do
    case m[field] do
      v when is_binary(v) ->
        if Regex.match?(@key, v),
          do: {:ok, v},
          else: bad("#{field} must be 1..64 of a-z, 0-9, _ and -", join(path, field))

      _ ->
        bad("#{field} is required", join(path, field))
    end
  end

  defp text(m, field, path) do
    case m[field] do
      v when is_binary(v) ->
        if Regex.match?(@name, v),
          do: {:ok, v},
          else: bad("#{field} must be 1..200 printable characters", join(path, field))

      _ ->
        bad("#{field} is required", join(path, field))
    end
  end

  defp int(m, field, default, range, path \\ "") do
    case Map.get(m, field, default) do
      v when is_integer(v) -> if v in range, do: {:ok, v}, else: out_of(field, range, path)
      _ -> out_of(field, range, path)
    end
  end

  defp out_of(field, a..b//_, path),
    do: bad("#{field} must be an integer in #{a}..#{b}", join(path, field))

  defp num(m, field, default, lo, hi, path \\ "") do
    case Map.get(m, field, default) do
      v when is_number(v) and v >= lo and v <= hi -> {:ok, v * 1.0}
      _ -> bad("#{field} must be a number in [#{lo}, #{hi}]", join(path, field))
    end
  end

  defp bool(m, field, default) do
    case Map.get(m, field, default) do
      v when is_boolean(v) -> {:ok, v}
      _ -> bad("#{field} must be a boolean", field)
    end
  end

  defp enum(m, field, default, allowed, path \\ "") do
    v = Map.get(m, field, default)

    if v in allowed,
      do: {:ok, v},
      else: bad("#{field} must be one of #{Enum.join(allowed, ", ")}", join(path, field))
  end

  defp stringify(m) when is_map(m) and not is_struct(m),
    do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(l) when is_list(l), do: Enum.map(l, &stringify/1)
  defp stringify(v), do: v

  defp join("", f), do: f
  defp join(p, f), do: p <> "/" <> f

  defp bad(msg, path), do: {:error, Error.new(:invalid_input, msg, %{path: path})}
end
