defmodule Ket.Krm.Config do
  @moduledoc """
  The KRM server configuration (26 §5.2): the bundled JSON Schema `priv/krm/config.schema.json` (generated from the
  crate's config types, `krm config schema`), validation, and effective config resolution.

  **Resolution**, lowest to highest: (1) the schema's defaults, (2) the env's `krm_settings` defaults, (3) the
  monitor's profiles in order, (4) the monitor's own overrides. Each level is a partial config deep-merged over the
  one below: objects merge key by key, anything else (scalars, lists, `lock`) replaces, and an explicit `null` drops
  the key so the level below shows through. (5) `krm.toml` `[overrides]` (dotted key paths the agent reported) apply
  only where levels 1–4 leave the built-in default and the key is not locked (`lock`: `"none"`, `"all"` or key
  paths; a path locks itself and every key under it), the same rule the agent applies (`overrides.rs` of #545);
  the report names each override `applied` or ignored with `server_set`, `locked` or `invalid`.

  **Validation**: the schema (as `Ket.Flags.Schema` checks it, with `$ref`s inlined and objects closed to unknown
  keys) plus the agent's semantic rules that need no metric catalog: flush 1 s..10 m, intervals 100 ms..1 h, a
  sub-second interval only with an aggregation window of at least 1 s, window between the interval and the flush,
  deadline at most the interval, batch and series limits, ≤ 32 static labels with values ≤ 256 bytes, retention
  minimums, buffer, transport, worker threads, lock paths, filter regexes, process watches, container sockets, the
  custom collectors (`Ket.Krm.Config.Custom`) and the runtime targets (`Ket.Krm.Config.Runtimes`). Metric names are the
  agent's to check (a rejected push comes back as the ack's `config_error`).

  **Secrets** are written as `vault:<secret name>` and resolved into what the agent receives, never into what is
  stored (`resolve_secrets/2`).

  Paths are dotted (`collectors.disk.interval`); a key that holds dots (a metric name under `metrics`, a label key)
  is one step, as in the agent.
  """
  alias Ket.Flags.Schema, as: JsonSchema
  alias Ket.Krm.Config.{Custom, Runtimes}
  alias Ket.Krm.Metrics

  @file_path Path.expand("../../../priv/krm/config.schema.json", __DIR__)
  @external_resource @file_path
  @raw @file_path |> File.read!() |> Jason.decode!()

  @min_interval 100
  @max_interval 3_600_000
  @second 1000

  # keys whose children are names (metric names, label keys), not schema properties
  @name_maps ~w(metrics labels rename_labels headers filters json_paths env)
  @metric_leaves ~w(aggregate drop_labels enabled interval stats window raw 1m 1h 1d)

  @doc "The bundled JSON Schema, as the crate generated it."
  @spec schema() :: map()
  def schema, do: @raw

  @doc "The built-in defaults (level 1): the schema's root `default`s."
  @spec defaults() :: map()
  def defaults do
    cached(:defaults, fn ->
      for {k, %{"default" => d}} <- @raw["properties"], into: %{}, do: {k, d}
    end)
  end

  # the schema with `$ref`s inlined and every object with `properties` closed (`additionalProperties: false`)
  defp validator, do: cached(:validator, fn -> inline(Map.delete(@raw, "$defs")) end)

  defp cached(key, fun) do
    case :persistent_term.get({__MODULE__, key}, nil) do
      nil ->
        v = fun.()
        :persistent_term.put({__MODULE__, key}, v)
        v

      v ->
        v
    end
  end

  defp inline(%{"$ref" => "#/$defs/" <> name} = node),
    do: inline(Map.merge(Map.fetch!(@raw["$defs"], name), Map.delete(node, "$ref")))

  defp inline(node) when is_map(node) do
    node =
      Map.new(node, fn
        {k, subs} when k in ["anyOf", "oneOf", "allOf"] ->
          {k, Enum.map(subs, &inline/1)}

        {"properties", props} ->
          {"properties", Map.new(props, fn {p, s} -> {p, inline(s)} end)}

        {k, sub} when k in ["additionalProperties", "items", "not"] and is_map(sub) ->
          {k, inline(sub)}

        other ->
          other
      end)

    if Map.has_key?(node, "properties") and not Map.has_key?(node, "additionalProperties"),
      do: Map.put(node, "additionalProperties", false),
      else: node
  end

  defp inline(node), do: node

  # --- validation -------------------------------------------------------------------------------------------------

  @typedoc "A validation problem: the dotted key path and why."
  @type problem :: %{path: String.t(), message: String.t()}

  @doc "Checks a partial config (a profile, overrides, env defaults) against the schema: `[]` when valid."
  @spec check_partial(term()) :: [problem()]
  def check_partial(partial) when is_map(partial) do
    case schema_problems(partial) do
      [] -> partial |> Runtimes.literal_secrets() |> problems()
      problems -> problems
    end
  end

  def check_partial(_), do: [%{path: "", message: "must be an object"}]

  @doc "Checks an effective (full) config: the schema plus the semantic rules. `[]` when valid."
  @spec check(map()) :: [problem()]
  def check(config) do
    case schema_problems(config) do
      [] -> semantic(config)
      problems -> problems
    end
  end

  defp schema_problems(config) do
    case JsonSchema.validate(validator(), config) do
      :ok -> []
      {:error, {pointer, msg}} -> [%{path: pointer_to_path(pointer), message: msg}]
    end
  end

  defp pointer_to_path(""), do: ""

  defp pointer_to_path("/" <> p),
    do:
      p
      |> String.split("/")
      |> Enum.map_join(".", &(&1 |> String.replace("~1", "/") |> String.replace("~0", "~")))

  @doc ~s(A duration in milliseconds (`"100ms"`, `"10s"`, `"5m"`, `"1h"`, `"30d"`, or an integer of ms\); nil if malformed.)
  @spec ms(term()) :: non_neg_integer() | nil
  def ms(n) when is_integer(n) and n >= 0, do: n

  def ms(s) when is_binary(s) do
    case Regex.run(~r/\A\s*([0-9]+)(ms|s|m|h|d)?\s*\z/, s) do
      [_, n] ->
        String.to_integer(n)

      [_, n, unit] ->
        String.to_integer(n) *
          Map.fetch!(
            %{"ms" => 1, "s" => 1000, "m" => 60_000, "h" => 3_600_000, "d" => 86_400_000},
            unit
          )

      _ ->
        nil
    end
  end

  def ms(_), do: nil

  defp semantic(c) do
    flush = ms(c["flush_interval"])

    List.flatten([
      range(flush, @second, 600_000, "flush_interval", "must be between 1s and 10m"),
      range(c["max_batch_series"], 1, 50_000, "max_batch_series", "must be between 1 and 50000"),
      range(
        c["max_batch_bytes"],
        1024,
        8 * 1_048_576,
        "max_batch_bytes",
        "must be between 1 KiB and 8 MiB"
      ),
      range(c["max_series"], 1, nil, "max_series", "must be at least 1"),
      labels(c),
      retention("retention", c["retention"] || %{}),
      for(
        {name, mr} <- get_in(c, ["retention", "metrics"]) || %{},
        do: retention("retention.metrics.#{name}", mr)
      ),
      buffer(c["buffer"] || %{}),
      transport(c["transport"] || %{}),
      range(
        get_in(c, ["agent", "worker_threads"]),
        1,
        8,
        "agent.worker_threads",
        "must be between 1 and 8"
      ),
      lock_problems(c["lock"]),
      collectors(c["collectors"] || %{}, flush),
      Custom.problems(c),
      problems(Runtimes.problems(c))
    ])
  end

  defp range(nil, _lo, _hi, _path, _msg), do: []

  defp range(v, lo, hi, path, msg) when is_number(v) do
    if v < lo or (hi != nil and v > hi), do: [problem(path, msg)], else: []
  end

  defp range(_v, _lo, _hi, path, _msg), do: [problem(path, "is not a valid value")]

  defp problem(path, msg), do: %{path: path, message: msg}
  defp problems(list), do: Enum.map(list, fn {path, msg} -> problem(path, msg) end)

  @reserved ["monitor", "host.name"]

  defp labels(c) do
    labels = c["labels"] || %{}

    count =
      if map_size(labels) > 32, do: [problem("labels", "at most 32 static labels")], else: []

    per = Enum.flat_map(labels, &label_problems/1)

    renames =
      for {from, to} <- c["rename_labels"] || %{},
          not label_key?(to) or to in @reserved,
          do: problem("rename_labels.#{from}", "cannot rename to #{inspect(to)}")

    count ++ per ++ renames
  end

  defp label_problems({k, v}) do
    v = to_string(v)

    Enum.reject(
      [
        if(not label_key?(k),
          do: problem("labels.#{k}", "keys are [A-Za-z_][A-Za-z0-9_.]*, at most 64 bytes")
        ),
        if(k in @reserved, do: problem("labels.#{k}", "is set by KRM")),
        if(byte_size(v) > 256 or String.contains?(v, <<0>>),
          do: problem("labels.#{k}", "values are at most 256 bytes, no NUL")
        )
      ],
      &is_nil/1
    )
  end

  defp label_key?(k) when is_binary(k),
    do: byte_size(k) <= 64 and Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_.]*\z/, k)

  defp label_key?(_), do: false

  defp retention(base, r) when is_map(r) do
    raw = ms(r["raw"])

    raw_p =
      if raw != nil and raw != 0 and raw < 3_600_000,
        do: [problem("#{base}.raw", "must be 0 or at least 1h")],
        else: []

    mins =
      for {key, min, label} <- [
            {"1m", 86_400_000, "1d"},
            {"1h", 7 * 86_400_000, "7d"},
            {"1d", 30 * 86_400_000, "30d"}
          ],
          v = ms(r[key]),
          v != nil and v < min,
          do: problem("#{base}.#{key}", "must be at least #{label}")

    raw_p ++ mins
  end

  defp retention(_base, _r), do: []

  defp buffer(b) do
    seg = b["segment_bytes"]
    max = b["max_bytes"]
    rate = b["resend_rate"]

    [
      if(is_integer(seg) and is_integer(max) and (seg == 0 or seg > max),
        do: problem("buffer.segment_bytes", "must be between 1 byte and buffer.max_bytes")
      ),
      if(is_number(rate) and rate <= 0,
        do: problem("buffer.resend_rate", "must be a positive number")
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp transport(t) do
    timeout = ms(t["timeout"])
    endpoint = get_in(t, ["otlp", "endpoint"])

    [
      if(timeout != nil and timeout < @second,
        do: problem("transport.timeout", "must be at least 1s")
      ),
      if(is_binary(endpoint) and not String.starts_with?(endpoint, ["https://", "http://"]),
        do: problem("transport.otlp.endpoint", "must be an http(s) URL")
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp lock_problems(keys) when is_list(keys),
    do: for(k <- keys, k == "", do: problem("lock", "empty key path"))

  defp lock_problems(_), do: []

  defp collector(name, cc, flush) do
    base = "collectors.#{name}"
    interval = ms(cc["interval"])
    deadline = ms(cc["deadline"])

    own =
      [
        interval_problem(interval, "#{base}.interval"),
        if(deadline != nil and interval != nil and (deadline == 0 or deadline > interval),
          do: problem("#{base}.deadline", "must be above 0 and at most the interval")
        ),
        max_items_problem(name, cc["max_items"], base)
      ] ++ filters(base, cc["filters"] || %{})

    metrics =
      for {m, mc} <- cc["metrics"] || %{}, is_map(mc) do
        metric("#{base}.metrics.#{m}", mc, ms(mc["interval"]) || interval, flush)
      end

    Enum.reject(own ++ List.flatten(metrics), &is_nil/1)
  end

  # the catalog says which collectors have the limit (0: none); the schema checks its bounds
  defp max_items_problem(_name, nil, _base), do: nil

  defp max_items_problem(name, _n, base) do
    if Enum.any?(Metrics.catalog()["collectors"], &(&1["name"] == name and &1["max_items"] == 0)) do
      instead = if name == "processes", do: ": use top_n", else: ""
      problem("#{base}.max_items", "the #{name} collector has no such limit#{instead}")
    end
  end

  defp collectors(cs, flush) do
    [
      for({name, cc} <- cs, is_map(cc), do: collector(name, cc, flush)),
      watches(cs),
      containers(cs["containers"] || %{})
    ]
  end

  @matchers ~w(exe name cmdline user systemd_unit container)

  defp watches(collectors) do
    watches = get_in(collectors, ["process_watch", "watches"]) || []
    containers_off? = get_in(collectors, ["containers", "enabled"]) == false
    names = Enum.map(watches, & &1["name"])

    for {w, i} <- Enum.with_index(watches) do
      path = "collectors.process_watch.watches.#{i}"

      if(w["name"] in Enum.take(names, i),
        do: [problem("#{path}.name", "another watch is named #{inspect(w["name"])}")],
        else: []
      ) ++ watch_match("#{path}.match", w["match"] || %{}, containers_off?)
    end
  end

  defp watch_match(path, match, containers_off?) do
    [
      {Enum.all?(["pidfile" | @matchers], &is_nil(match[&1])), path,
       "set at least one of exe, name, cmdline, user, pidfile, systemd_unit or container"},
      {match["pidfile"] == "", "#{path}.pidfile", "must be a file path"},
      {match["container"] != nil and containers_off?, "#{path}.container",
       "needs the containers collector, which is off"}
      | for(
          key <- @matchers,
          p = match[key],
          msg = pattern_problem(p),
          do: {true, "#{path}.#{key}", msg}
        )
    ]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(fn {_, path, msg} -> problem(path, msg) end)
  end

  # the same forms the agent parses (`Endpoint::parse`)
  @socket ~r{\A(unix:///.*|npipe://(//\./pipe/)?[^/]+|https?://.+)\z}s

  defp containers(cc) do
    sockets =
      for {s, i} <- Enum.with_index(cc["sockets"] || []),
          not Regex.match?(@socket, s),
          do:
            problem(
              "collectors.containers.sockets.#{i}",
              "#{inspect(s)} must be unix:///path, npipe://name or http://host:port"
            )

    labels =
      for {p, i} <- Enum.with_index(cc["labels"] || []),
          msg = pattern_problem(p),
          do: problem("collectors.containers.labels.#{i}", msg)

    sockets ++ labels
  end

  defp interval_problem(nil, _path), do: nil

  defp interval_problem(iv, path) do
    if iv < @min_interval or iv > @max_interval,
      do: problem(path, "must be between 100ms and 1h")
  end

  defp metric(path, mc, interval, flush) do
    window? = mc["aggregate"] == "window"
    window = if window?, do: ms(mc["window"]) || flush

    [
      interval_problem(ms(mc["interval"]), "#{path}.interval"),
      if(mc["stats"] == [], do: problem("#{path}.stats", "name at least one stat")),
      window_problem(path, interval, window, flush)
    ]
  end

  defp window_problem(_path, nil, _window, _flush), do: nil

  defp window_problem(path, interval, nil, _flush) when interval < @second,
    do:
      problem(
        path,
        "a sub-second interval needs aggregate = \"window\" with a window of at least 1s"
      )

  defp window_problem(_path, _interval, nil, _flush), do: nil

  defp window_problem(path, interval, window, _flush)
       when window < @second and interval < @second,
       do: problem("#{path}.window", "must be at least 1s for a sub-second interval")

  defp window_problem(path, interval, window, flush) do
    if window < interval or (flush != nil and window > flush),
      do: problem("#{path}.window", "must be ≥ the interval and ≤ the flush interval")
  end

  defp filters(base, filters) do
    for {dim, spec} <- filters,
        is_map(spec),
        p <- List.wrap(spec["include"]) ++ List.wrap(spec["exclude"]),
        msg = pattern_problem(p),
        msg != nil,
        do: problem("#{base}.filters.#{dim}", msg)
  end

  @doc false
  # a `/…/` entry is a regex (anchored by the agent); anything else, a path too, is a glob
  # sobelow_skip ["DOS.Regex"]
  def pattern_problem(p) when is_binary(p) and p != "" do
    with true <- byte_size(p) > 1 and String.starts_with?(p, "/") and String.ends_with?(p, "/"),
         {:error, {msg, _}} <- Regex.compile(String.slice(p, 1..-2//1)) do
      "#{inspect(p)}: #{msg}"
    else
      _ -> nil
    end
  end

  def pattern_problem(p), do: "#{inspect(p)}: empty pattern"

  # --- resolution -------------------------------------------------------------------------------------------------

  @typedoc "A resolution level: its source label (`env`, `profile:<krp_>`, `monitor`) and partial config."
  @type layer :: {String.t(), map()}

  @doc """
  Resolves levels 1–4 (`layers` lowest first, over the defaults) and then the agent's local `overrides` (level 5).
  Returns `config` (levels 1–4: what the agent receives), `effective` (with the applicable local overrides),
  `sources` (every leaf path → `default`, a layer's label or `local`) and `local` (`applied` keys and `ignored`
  `%{key, reason, error?}`).
  """
  @spec resolve([layer()], map()) :: %{
          config: map(),
          effective: map(),
          sources: %{String.t() => String.t()},
          local: map()
        }
  def resolve(layers, local \\ %{}) do
    defaults = defaults()

    {config, marks} =
      Enum.reduce(layers, {defaults, %{}}, fn {label, partial}, {cfg, marks} ->
        # a null in a stored level means "not set here": the level below shows through
        partial = compact(partial || %{})
        {merge(cfg, partial), mark(marks, partial, label)}
      end)

    {effective, report} = apply_local(config, defaults, local || %{})
    marks = Enum.reduce(report.applied, marks, &Map.put(&2, &1, "local"))

    sources =
      for {path, _v} <- leaves(effective), into: %{}, do: {path, source(marks, path)}

    %{config: config, effective: effective, sources: sources, local: report}
  end

  defp compact(m) when is_map(m),
    do: for({k, v} <- m, v != nil, into: %{}, do: {k, compact(v)})

  defp compact(v), do: v

  @doc "Deep-merges a partial config over `base` (objects merge, the rest replaces, `nil` drops the key)."
  @spec merge(map(), map()) :: map()
  def merge(base, partial) when is_map(base) and is_map(partial) do
    Enum.reduce(partial, base, fn
      {k, nil}, acc -> Map.delete(acc, k)
      {k, v}, acc when is_map(v) -> Map.put(acc, k, merge(sub_map(acc[k]), v))
      {k, v}, acc -> Map.put(acc, k, v)
    end)
  end

  defp sub_map(m) when is_map(m), do: m
  defp sub_map(_), do: %{}

  defp mark(marks, partial, label) do
    Enum.reduce(leaves(partial, true), marks, fn
      # an empty object changes nothing in a deep merge
      {_path, v}, acc when is_map(v) and map_size(v) == 0 -> acc
      {path, nil}, acc -> acc |> drop_under(path) |> Map.delete(path)
      {path, _}, acc -> acc |> drop_under(path) |> Map.put(path, label)
    end)
  end

  defp drop_under(marks, path),
    do: Map.reject(marks, fn {p, _} -> String.starts_with?(p, path <> ".") end)

  # the label of the path, else of its nearest marked parent, else the default
  defp source(marks, path) do
    case marks do
      %{^path => label} -> label
      _ -> parent_source(marks, path)
    end
  end

  defp parent_source(marks, path) do
    case String.split(path, ".") do
      [_] -> "default"
      parts -> source(marks, parts |> Enum.drop(-1) |> Enum.join("."))
    end
  end

  @doc """
  Every leaf of a config as `{dotted_path, value}` (an empty object is a leaf). With `keep_nil`, `nil` values (drops
  in a partial config) are leaves too.
  """
  @spec leaves(map(), boolean()) :: [{String.t(), term()}]
  def leaves(map, keep_nil \\ false), do: leaves(map, "", keep_nil)

  defp leaves(map, prefix, keep_nil) when is_map(map) and map_size(map) > 0 do
    Enum.flat_map(map, fn
      {_k, nil} when not keep_nil -> []
      {k, v} -> leaves(v, join(prefix, k), keep_nil)
    end)
  end

  defp leaves(v, prefix, _keep_nil), do: [{prefix, v}]

  defp join("", k), do: to_string(k)
  defp join(p, k), do: p <> "." <> to_string(k)

  @doc ~s(Whether `lock` (`"none"`, `"all"` or a list of key paths\) locks `path` (a listed path and every key under it\).)
  @spec locked?(term(), String.t()) :: boolean()
  def locked?("all", _path), do: true

  def locked?(keys, path) when is_list(keys),
    do: Enum.any?(keys, &(is_binary(&1) and (&1 == path or String.starts_with?(path, &1 <> "."))))

  def locked?(_lock, _path), do: false

  @doc "Level 5: the agent's `[overrides]` (dotted path → value) over the resolved `config`, as the agent applies them."
  @spec apply_local(map(), map(), map()) :: {map(), %{applied: [String.t()], ignored: [map()]}}
  def apply_local(config, defaults, overrides) do
    overrides
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce({config, %{applied: [], ignored: []}}, fn {key, value}, {cfg, rep} ->
      current = get_path(cfg, key)

      cond do
        locked?(cfg["lock"], key) ->
          {cfg, ignore(rep, key, "locked")}

        current != nil and current != get_path(defaults, key) ->
          {cfg, ignore(rep, key, "server_set")}

        not known_path?(key) ->
          {cfg, ignore(rep, key, "invalid", "unknown key")}

        true ->
          try_local(cfg, rep, key, value)
      end
    end)
  end

  defp try_local(cfg, rep, key, value) do
    candidate = set_path(cfg, key, value)

    case check(candidate) do
      [] ->
        {candidate, %{rep | applied: rep.applied ++ [key]}}

      problems ->
        {cfg,
         ignore(rep, key, "invalid", Enum.map_join(problems, "; ", &"#{&1.path}: #{&1.message}"))}
    end
  end

  defp ignore(rep, key, reason, error \\ nil) do
    entry =
      if error, do: %{key: key, reason: reason, error: error}, else: %{key: key, reason: reason}

    %{rep | ignored: rep.ignored ++ [entry]}
  end

  @doc "The value at a dotted path; each step takes the longest key present (keys may hold dots)."
  @spec get_path(term(), String.t()) :: term()
  def get_path(v, path) do
    case fetch_path(v, path) do
      {:ok, found} -> found
      :error -> nil
    end
  end

  defp fetch_path(v, ""), do: {:ok, v}

  defp fetch_path(v, path) when is_map(v) do
    parts = String.split(path, ".")

    Enum.find_value(length(parts)..1//-1, :error, fn n ->
      key = parts |> Enum.take(n) |> Enum.join(".")

      with %{^key => child} <- v,
           {:ok, _} = found <- fetch_path(child, parts |> Enum.drop(n) |> Enum.join(".")) do
        found
      else
        _ -> nil
      end
    end)
  end

  defp fetch_path(_v, _path), do: :error

  @doc "Sets a dotted path, creating objects; under a name map (`metrics`, `labels`, …) the name is one step."
  @spec set_path(map(), String.t(), term()) :: map()
  def set_path(map, path, value), do: set(map, String.split(path, "."), value, nil)

  defp set(map, parts, value, parent) do
    map = sub_map(map)
    n = step(map, parts, parent)
    key = parts |> Enum.take(n) |> Enum.join(".")
    rest = Enum.drop(parts, n)

    if rest == [],
      do: Map.put(map, key, value),
      else: Map.put(map, key, set(map[key], rest, value, key))
  end

  # an existing key wins (longest first); a new name under `metrics` takes every part but a trailing leaf setting,
  # under the other name maps the whole rest
  defp step(map, parts, parent) do
    len = length(parts)

    Enum.find(len..1//-1, fn n -> Map.has_key?(map, parts |> Enum.take(n) |> Enum.join(".")) end) ||
      case parent do
        "metrics" -> if List.last(parts) in @metric_leaves and len > 1, do: len - 1, else: len
        p when p in @name_maps -> len
        _ -> 1
      end
  end

  @doc "Whether a dotted path names a key the schema knows (a local override must land somewhere)."
  @spec known_path?(String.t()) :: boolean()
  def known_path?(path), do: known?(validator(), String.split(path, "."))

  defp known?(_schema, []), do: true

  defp known?(schema, parts) when is_map(schema) do
    props = schema["properties"] || %{}
    len = length(parts)

    Enum.any?(len..1//-1, fn n ->
      key = parts |> Enum.take(n) |> Enum.join(".")
      rest = Enum.drop(parts, n)

      (Map.has_key?(props, key) and known?(props[key], rest)) or
        (is_map(schema["additionalProperties"]) and known?(schema["additionalProperties"], rest))
    end) or Enum.any?(List.wrap(schema["anyOf"]), &known?(&1, parts))
  end

  defp known?(_schema, _parts), do: false

  # --- secrets ----------------------------------------------------------------------------------------------------

  # labels are stored with every point, so nothing in them is ever replaced by a secret
  @no_secrets ~w(labels rename_labels)

  @doc """
  Replaces the vault references of a config (any string that is only `vault:<name>`, except in labels) by what `fetch`
  returns for the name; one it returns `nil` for stays, and the agent reports it as not set. Also returns the values
  used, by name.
  """
  @spec resolve_secrets(map(), (String.t() -> String.t() | nil)) ::
          {map(), %{String.t() => String.t() | nil}}
  def resolve_secrets(config, fetch), do: secrets(config, %{}, fetch)

  defp secrets(m, acc, fetch) when is_map(m) do
    {pairs, acc} =
      Enum.map_reduce(m, acc, fn
        {k, v}, acc when k in @no_secrets ->
          {{k, v}, acc}

        {k, v}, acc ->
          {v, acc} = secrets(v, acc, fetch)
          {{k, v}, acc}
      end)

    {Map.new(pairs), acc}
  end

  defp secrets(l, acc, fetch) when is_list(l),
    do: Enum.map_reduce(l, acc, &secrets(&1, &2, fetch))

  defp secrets("vault:" <> name = ref, acc, fetch) do
    acc = Map.put_new_lazy(acc, name, fn -> fetch.(name) end)
    {acc[name] || ref, acc}
  end

  defp secrets(v, acc, _fetch), do: {v, acc}

  # settings of a target that do not change where its secrets go
  @no_destination ~w(name labels interval timeout fail_after max_series honor_labels)

  @doc """
  Where a config sends secrets: every list entry that holds a vault reference (a scrape target, a command, a check)
  without the settings that do not matter for it, and `{endpoint, reference}` for the ones outside lists (the OTLP
  headers). A change that adds one hands a secret to a new place.
  """
  @spec secret_uses(map()) :: [term()]
  def secret_uses(config), do: uses(config, nil)

  defp uses(m, endpoint) when is_map(m) do
    endpoint = Map.get(m, "endpoint", endpoint)
    for {k, v} <- m, k not in @no_secrets, use <- uses(v, endpoint), do: use
  end

  defp uses(l, _endpoint) when is_list(l) do
    for item <- l, uses(item, nil) != [] do
      if is_map(item), do: Map.drop(item, @no_destination), else: item
    end
  end

  defp uses("vault:" <> _ = ref, endpoint), do: [{endpoint, ref}]
  defp uses(_v, _endpoint), do: []

  # --- versions ---------------------------------------------------------------------------------------------------

  @doc "The canonical JSON of a config (keys sorted at every level): what `sha256/1` hashes."
  @spec canonical(term()) :: String.t()
  def canonical(term), do: Jason.encode!(sorted(term))

  defp sorted(m) when is_map(m),
    do:
      Jason.OrderedObject.new(
        m
        |> Enum.map(fn {k, v} -> {to_string(k), sorted(v)} end)
        |> Enum.sort()
      )

  defp sorted(l) when is_list(l), do: Enum.map(l, &sorted/1)
  defp sorted(x), do: x

  @doc "The lowercase hex SHA-256 of `canonical/1`."
  @spec sha256(term()) :: String.t()
  def sha256(config), do: :crypto.hash(:sha256, canonical(config)) |> Base.encode16(case: :lower)

  @doc "The changed leaves between two configs: `%{path, op: added | removed | changed, from, to}`, by path."
  @spec diff(map(), map()) :: [map()]
  def diff(from, to) do
    a = Map.new(leaves(from))
    b = Map.new(leaves(to))

    for path <- Enum.sort(Enum.uniq(Map.keys(a) ++ Map.keys(b))),
        change = change(Map.fetch(a, path), Map.fetch(b, path)),
        change != nil,
        do: Map.merge(%{path: path}, change)
  end

  defp change(:error, {:ok, v}), do: %{op: "added", from: nil, to: v}
  defp change({:ok, v}, :error), do: %{op: "removed", from: v, to: nil}
  defp change({:ok, v}, {:ok, v}), do: nil
  defp change({:ok, a}, {:ok, b}), do: %{op: "changed", from: a, to: b}
end
