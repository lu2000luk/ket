defmodule Ket.Behavior.Definition do
  @moduledoc """
  A behavior space definition (02 §9.6): checked and normalized to string keys with defaults filled.

      {"window_days": 28,                                  1..365
       "features": [                                       total dims D ≤ 256
         {"kind": "event_rate", "event": "purchase"},                    1 dim  evt:purchase (count per day)
         {"kind": "event_hash", "buckets": 64, "exclude": ["$pageview"]}, buckets dims hash:0..; other events
         {"kind": "property_sum", "event": "purchase", "property": "revenue_micros"},  sum:purchase.revenue_micros
         {"kind": "session", "metric": "sessions_per_day"},  ses:<metric>; avg_duration_s | active_days | bounce_rate
         {"kind": "kv", "key": "planTier", "encode": "onehot", "values": ["free", "pro"]},  kv:planTier=free, ...
         {"kind": "kv", "key": "discount", "encode": "number"}],                           kv:discount
       "transform": "log1p_zscore",                        | "log1p" | "tfidf_l2"
       "reduce": {"kind": "none"},                         | {"kind": "pca", "dims": 1..64 (≤ D)}
       "clusters": 0,                                      0..64; k-means++ then Lloyd
       "sample": 100000,                                   PCA/k-means fit sample, 1000..100000
       "min_events": 1,                                    users with fewer events in the window get no vector
       "seed": 0}

  Rates (`event_rate`, `event_hash`, `property_sum`, `sessions_per_day`) are per day of the window. A `computed`
  feature (02 §9.4 `user_behavior` column) is refused until `ket.user_behavior` exists.
  """
  alias Ket.Error
  alias Ket.Query.Prop

  @max_dims 256
  @max_pca 64
  @max_clusters 64
  @max_values 64
  @session ~w(sessions_per_day avg_duration_s active_days bounce_rate)
  @transforms ~w(log1p_zscore log1p tfidf_l2)
  @name ~r/\A[^\x00-\x1f]{1,200}\z/u

  @type t :: map()

  @doc "Checks and normalizes a definition; errors are `invalid_input` with the offending path in `details.path`."
  @spec check(term()) :: {:ok, t()} | {:error, Error.t()}
  def check(d) when is_map(d) do
    d = stringify(d)

    with :ok <-
           known(d, ~w(window_days features transform reduce clusters sample min_events seed), ""),
         {:ok, days} <- int(d, "window_days", 28, 1..365),
         {:ok, features} <- features(d["features"]),
         dims = length(names(features)),
         :ok <- dims_ok(dims),
         {:ok, transform} <- enum(d, "transform", "log1p_zscore", @transforms),
         {:ok, reduce} <- reduce(d["reduce"], dims),
         {:ok, clusters} <- int(d, "clusters", 0, 0..@max_clusters),
         {:ok, sample} <- int(d, "sample", 100_000, 1000..100_000),
         {:ok, min_events} <- int(d, "min_events", 1, 1..1_000_000),
         {:ok, seed} <- int(d, "seed", 0, 0..4_294_967_295) do
      {:ok,
       %{
         "window_days" => days,
         "features" => features,
         "transform" => transform,
         "reduce" => reduce,
         "clusters" => clusters,
         "sample" => sample,
         "min_events" => min_events,
         "seed" => seed
       }}
    end
  end

  def check(_), do: bad("definition must be an object", "")

  @doc "The feature names of a normalized definition, one per input dim, in order."
  @spec names(t() | [map()]) :: [String.t()]
  def names(%{"features" => f}), do: names(f)
  def names(features) when is_list(features), do: Enum.flat_map(features, &feature_names/1)

  @doc "The output dims of a normalized definition: D, or the PCA dims."
  @spec out_dims(t()) :: pos_integer()
  def out_dims(%{"reduce" => %{"kind" => "pca", "dims" => k}}), do: k
  def out_dims(d), do: length(names(d))

  @doc "A stable hash of everything that shapes the feature map and its normalization."
  @spec hash(t()) :: String.t()
  def hash(d),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(canonical(d))) |> Base.encode16(case: :lower)

  defp canonical(m) when is_map(m),
    do: m |> Enum.sort() |> Enum.map(fn {k, v} -> {k, canonical(v)} end)

  defp canonical(l) when is_list(l), do: Enum.map(l, &canonical/1)
  defp canonical(v), do: v

  defp feature_names(%{"kind" => "event_rate", "event" => e}), do: ["evt:" <> e]

  defp feature_names(%{"kind" => "event_hash", "buckets" => n}),
    do: for(i <- 0..(n - 1), do: "hash:#{i}")

  defp feature_names(%{"kind" => "property_sum", "event" => e, "property" => p}),
    do: ["sum:#{e}.#{p}"]

  defp feature_names(%{"kind" => "session", "metric" => m}), do: ["ses:" <> m]
  defp feature_names(%{"kind" => "kv", "key" => k, "encode" => "number"}), do: ["kv:" <> k]

  defp feature_names(%{"kind" => "kv", "key" => k, "values" => vs}),
    do: for(v <- vs, do: "kv:#{k}=#{value_label(v)}")

  @doc false
  def value_label(v) when is_binary(v), do: v
  def value_label(v), do: Jason.encode!(v)

  # ---- features ----

  defp features(list) when is_list(list) and list != [] and length(list) <= @max_dims do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {f, i}, {:ok, acc} ->
      case feature(stringify(f), "features/#{i}") do
        {:ok, f} -> {:cont, {:ok, [f | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> unique(Enum.reverse(acc))
      error -> error
    end
  end

  defp features(_), do: bad("features must be a list of 1..#{@max_dims} features", "features")

  defp unique(features) do
    names = names(features)
    hashes = Enum.count(features, &(&1["kind"] == "event_hash"))
    kv_keys = for %{"kind" => "kv", "key" => k} <- features, do: k

    cond do
      length(Enum.uniq(names)) != length(names) ->
        bad("features repeat a dimension", "features")

      hashes > 1 ->
        bad("at most one event_hash feature", "features")

      length(Enum.uniq(kv_keys)) != length(kv_keys) ->
        bad("at most one kv feature per key", "features")

      true ->
        {:ok, features}
    end
  end

  defp feature(%{"kind" => "event_rate"} = f, path) do
    with :ok <- known(f, ~w(kind event), path),
         {:ok, e} <- name(f, "event", path),
         do: {:ok, %{"kind" => "event_rate", "event" => e}}
  end

  defp feature(%{"kind" => "event_hash"} = f, path) do
    with :ok <- known(f, ~w(kind buckets exclude), path),
         {:ok, n} <- int(f, "buckets", 64, 1..@max_dims, path),
         {:ok, ex} <- names_list(Map.get(f, "exclude", []), path <> "/exclude"),
         do: {:ok, %{"kind" => "event_hash", "buckets" => n, "exclude" => ex}}
  end

  defp feature(%{"kind" => "property_sum"} = f, path) do
    with :ok <- known(f, ~w(kind event property), path),
         {:ok, e} <- name(f, "event", path),
         {:ok, p} <- name(f, "property", path),
         {:ok, _} <- prop(p, path),
         do: {:ok, %{"kind" => "property_sum", "event" => e, "property" => p}}
  end

  defp feature(%{"kind" => "session"} = f, path) do
    with :ok <- known(f, ~w(kind metric), path),
         {:ok, m} <- enum(f, "metric", nil, @session, path),
         do: {:ok, %{"kind" => "session", "metric" => m}}
  end

  defp feature(%{"kind" => "kv"} = f, path) do
    with :ok <- known(f, ~w(kind key encode values), path),
         {:ok, k} <- name(f, "key", path),
         :ok <- not_reserved(k, path <> "/key"),
         {:ok, enc} <- enum(f, "encode", "onehot", ~w(onehot number), path),
         {:ok, vs} <- kv_values(enc, f["values"], path <> "/values") do
      base = %{"kind" => "kv", "key" => k, "encode" => enc}
      {:ok, if(vs, do: Map.put(base, "values", vs), else: base)}
    end
  end

  defp feature(%{"kind" => "computed"}, path),
    do: bad("computed features need ket.user_behavior (02 §9.4), not built yet", path <> "/kind")

  defp feature(%{"kind" => k}, path) when is_binary(k),
    do: bad("unknown feature kind #{inspect(String.slice(k, 0, 40))}", path <> "/kind")

  defp feature(_, path), do: bad("a feature needs a kind", path)

  defp not_reserved("$" <> _, path), do: bad("reserved $ keys are not exported", path)
  defp not_reserved(_key, _path), do: :ok

  defp kv_values("number", _vs, _path), do: {:ok, nil}

  defp kv_values("onehot", vs, path)
       when is_list(vs) and vs != [] and length(vs) <= @max_values do
    cond do
      not Enum.all?(vs, &scalar?/1) -> bad("values must be strings, numbers or booleans", path)
      length(Enum.uniq(vs)) != length(vs) -> bad("values repeat", path)
      true -> {:ok, vs}
    end
  end

  defp kv_values(_enc, _vs, path), do: bad("onehot needs 1..#{@max_values} values", path)

  defp scalar?(v) when is_binary(v), do: Regex.match?(@name, v)
  defp scalar?(v), do: is_number(v) or is_boolean(v)

  defp prop(p, path) do
    case Prop.resolve("event", p) do
      {:ok, ref} -> {:ok, ref}
      {:error, _} -> bad("invalid property name", path <> "/property")
    end
  end

  defp reduce(nil, _dims), do: {:ok, %{"kind" => "none"}}

  defp reduce(r, dims) when is_map(r) do
    case stringify(r) do
      %{"kind" => "none"} = r ->
        with :ok <- known(r, ~w(kind), "reduce"), do: {:ok, %{"kind" => "none"}}

      %{"kind" => "pca"} = r ->
        with :ok <- known(r, ~w(kind dims), "reduce"),
             {:ok, k} <- int(r, "dims", min(32, dims), 1..min(@max_pca, dims), "reduce"),
             do: {:ok, %{"kind" => "pca", "dims" => k}}

      _ ->
        bad("reduce.kind must be none or pca", "reduce/kind")
    end
  end

  defp reduce(_, _dims), do: bad("reduce must be an object", "reduce")

  defp dims_ok(d) when d in 1..@max_dims, do: :ok

  defp dims_ok(d),
    do: bad("a space has at most #{@max_dims} dims (this one has #{d})", "features")

  # ---- helpers ----

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(v), do: v

  defp known(m, keys, path) do
    case Map.keys(m) -- keys do
      [] -> :ok
      [k | _] -> bad("unknown field #{inspect(String.slice(k, 0, 40))}", join(path, k))
    end
  end

  defp name(m, field, path) do
    case m[field] do
      v when is_binary(v) ->
        if Regex.match?(@name, v),
          do: {:ok, v},
          else: bad("must be 1..200 printable characters", join(path, field))

      _ ->
        bad("#{field} is required", join(path, field))
    end
  end

  defp names_list(l, path) when is_list(l) and length(l) <= 200 do
    if Enum.all?(l, &(is_binary(&1) and Regex.match?(@name, &1))),
      do: {:ok, Enum.uniq(l)},
      else: bad("must be event names", path)
  end

  defp names_list(_, path), do: bad("must be a list of at most 200 event names", path)

  defp int(m, field, default, range, path \\ "") do
    case Map.get(m, field, default) do
      v when is_integer(v) -> if v in range, do: {:ok, v}, else: out_of(field, range, path)
      _ -> out_of(field, range, path)
    end
  end

  defp out_of(field, a..b//_, path),
    do: bad("#{field} must be an integer in #{a}..#{b}", join(path, field))

  defp enum(m, field, default, allowed, path \\ "") do
    v = Map.get(m, field, default)

    if v in allowed,
      do: {:ok, v},
      else: bad("#{field} must be one of #{Enum.join(allowed, ", ")}", join(path, field))
  end

  defp join("", f), do: f
  defp join(p, f), do: p <> "/" <> f

  defp bad(msg, path), do: {:error, Error.new(:invalid_input, msg, %{path: path})}
end
