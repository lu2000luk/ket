defmodule Ket.Scripts.Manifest do
  @moduledoc """
  Validates the manifest a version's module scope registered (03 §9.2 step 7): the shim's
  `{apiVersion, hooks: [{id, options}], capabilities, schedules: [{name, cron, tz}]}`.

  Every hook id (sync or `.background`) must parse in `Ket.Scripts.HookCatalog`; options must be in range for the
  family and variant (`timeoutMs` up to the variant's max, `durable` only on `.background` ids, `onError: "closed"`
  only where the family allows it, route/compute options only on their families, `deps` (at most 16 ctx paths the
  family's ctx has, `HookCatalog` `dep_roots`) and `cacheTtlMs` (1 s..7 d, with `deps`) only on the sync variant of a
  cacheable family, 03 §6.4), `provider` (the script email provider's definition: `label`, optional `configSchema`
  and `channel: "email"`, required on `messaging.provider.send:<slug>` and only there, 05 §11.4.1), `node` (the
  `journeys.node(slug, def)` definition, required there and stored normalized, `Ket.Scripts.JourneyNode`); capabilities per
  `Ket.Scripts.Capabilities`; schedules need a unique name and a valid cron. Unknown options and options that are
  stored but not enforced yet are warnings.

  `check/1` returns `{:ok, manifest, hook_rows, warnings}` (the stored manifest, the `script_hooks` rows) or
  `{:error, diagnostics}`. A diagnostic is `%{"source" => "manifest", "severity", "message", "hook"?}`.
  """
  alias Ket.Scripts.{Capabilities, HookCatalog, JourneyNode, Schedules}

  @known ~w(timeoutMs durable maxAttempts priority when sample prefetch onError catchUp needs auth cors rateLimit ttlMs
            deps cacheTtlMs provider node)
  @name ~r/^[A-Za-z0-9_.\-]{1,64}$/
  @max_hooks 500
  # 03 §6.4 (R-27): hook output cache
  @max_deps 16
  @min_cache_ttl_ms 1_000
  @max_cache_ttl_ms 604_800_000
  @segment ~r/\A[^.\s]{1,128}\z/u

  @spec check(term()) :: {:ok, map(), [map()], [map()]} | {:error, [map()]}
  def check(%{} = raw) do
    hooks = Map.get(raw, "hooks") || []

    with {:ok, caps} <- Capabilities.validate(raw["capabilities"]),
         :ok <- count(hooks),
         {:ok, scheds} <- schedules(Map.get(raw, "schedules") || []) do
      hooks |> Enum.map(&hook(&1, caps)) |> result(caps, scheds)
    else
      {:error, msg} when is_binary(msg) -> {:error, [error(msg)]}
    end
  end

  def check(_), do: {:error, [error("the manifest is not an object")]}

  defp result(results, caps, scheds) do
    rows = for {:ok, row, _} <- results, do: row
    ids = Enum.map(rows, & &1.hook_id)

    dup? = length(ids) != length(Enum.uniq(ids))

    case for({:error, d} <- results, do: d) do
      [_ | _] = errors ->
        {:error, errors}

      [] when dup? ->
        {:error, [error("a hook id is registered twice")]}

      [] ->
        manifest = %{
          "hooks" => Enum.map(rows, &%{"id" => &1.hook_id, "options" => &1.options}),
          "capabilities" => caps,
          "schedules" => scheds
        }

        warnings = Enum.flat_map(results, fn {:ok, _, w} -> w end) ++ orphans(ids, scheds)
        {:ok, manifest, rows, warnings}
    end
  end

  defp orphans(ids, scheds) do
    cron_ids = for "schedules.cron:" <> n <- ids, do: n
    names = Enum.map(scheds, & &1["name"])

    for(n <- names -- cron_ids, do: warn("schedule #{n} has no schedules.cron:#{n} handler")) ++
      for(n <- cron_ids -- names, do: warn("schedules.cron:#{n} has no schedule; it never runs")) ++
      provider_orphans(ids)
  end

  # 05 §11.4.1: a callback without the provider's send handler is never reached
  defp provider_orphans(ids) do
    sends = for "messaging.provider.send:" <> slug <- ids, do: slug

    for "messaging.provider.callback:" <> slug <- ids,
        slug not in sends,
        do:
          warn(
            "messaging.provider.callback:#{slug} has no send handler; the provider is not available"
          )
  end

  defp count(hooks) when is_list(hooks) and length(hooks) <= @max_hooks, do: :ok
  defp count(hooks) when is_list(hooks), do: {:error, "more than #{@max_hooks} hooks"}
  defp count(_), do: {:error, "hooks is not a list"}

  defp schedules(list) when is_list(list) do
    with {:ok, scheds} <- collect(list, &schedule/1) do
      case scheds -- Enum.uniq_by(scheds, & &1["name"]) do
        [] -> {:ok, scheds}
        [dup | _] -> {:error, "schedule #{dup["name"]} is declared twice"}
      end
    end
  end

  defp schedules(_), do: {:error, "schedules is not a list"}

  defp collect(list, fun) do
    Enum.reduce_while(list, {:ok, []}, fn x, {:ok, acc} ->
      case fun.(x) do
        {:ok, y} -> {:cont, {:ok, acc ++ [y]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp schedule(%{"name" => n, "cron" => c} = s) when is_binary(n) and is_binary(c) do
    tz = s["tz"] || "UTC"

    cond do
      not (n =~ @name) ->
        {:error, "schedule name #{inspect(n)}: letters, digits, _ . -, at most 64"}

      not is_binary(tz) ->
        {:error, "schedule #{n}: timezone must be a string"}

      true ->
        # the rules `Ket.Scripts.Dispatch.install/2` applies: a bad one would block the env's whole registry
        case Schedules.check(c, tz) do
          {:ok, _expr, _tz} -> {:ok, %{"name" => n, "cron" => c, "tz" => tz}}
          {:error, e} -> {:error, "schedule #{n}: #{e.message}"}
        end
    end
  end

  defp schedule(_), do: {:error, "a schedule needs a name and a cron expression"}

  defp hook(%{"id" => id} = h, caps) when is_binary(id) do
    opts = Map.get(h, "options") || %{}

    with true <- is_map(opts) || {:error, error("options must be an object", id)},
         {:ok, %{family: fam, variant: variant}} <- parse(id),
         {:ok, f} <- HookCatalog.family(fam),
         %{} = v <-
           HookCatalog.variant(f, variant) || {:error, error("no .background variant", id)} do
      options(id, %{fam: fam, v: v, caps: caps}, opts)
    end
  end

  defp hook(_, _), do: {:error, error("a hook needs a string id")}

  defp parse(id) do
    case HookCatalog.parse_id(id) do
      {:ok, _} = ok -> ok
      {:error, e} -> {:error, error(e.message, id)}
    end
  end

  defp options(id, %{fam: "journeys.node"} = ctx, opts) do
    case JourneyNode.normalize(opts["node"]) do
      {:ok, def} ->
        # the definition's timeout bounds the invocation (05 §11.1.1)
        opts = Map.merge(opts, %{"node" => def, "timeoutMs" => def["timeoutMs"]})
        options_checked(id, ctx, opts)

      {:error, _} when not is_map_key(opts, "node") ->
        {:error, error("journeys.node(slug, def) needs a node definition", id)}

      {:error, msg} ->
        {:error, error("node: " <> msg, id)}
    end
  end

  defp options(id, ctx, opts), do: options_checked(id, ctx, opts)

  defp options_checked(id, ctx, opts) do
    ctx =
      Map.merge(ctx, %{durable: ctx.v.durable? or opts["durable"] == true, opts: opts})

    {default, max} = timeouts(ctx)
    ctx = Map.put(ctx, :max, max)

    provider = provider_hook_problem(id, ctx.fam, opts)

    case Enum.find(opts, fn {k, val} -> k in @known and not valid?(k, val, ctx) end) do
      nil when is_binary(provider) ->
        {:error, error(provider, id)}

      nil ->
        {:ok,
         %{
           hook_id: id,
           durable: ctx.durable,
           timeout_ms: opts["timeoutMs"] || default,
           priority: opts["priority"] || 100,
           options: opts
         }, option_warnings(id, opts, ctx)}

      {k, _} ->
        {:error, error(message(k, ctx), id)}
    end
  end

  defp timeouts(%{v: v} = ctx) do
    decide = String.starts_with?(ctx.fam, "ai.") and Capabilities.decide?(ctx.caps)

    cond do
      ctx.durable and v.durable != nil ->
        {v.durable.default_timeout_ms, v.durable.max_timeout_ms}

      decide and v.decide_default_timeout_ms != nil ->
        {v.decide_default_timeout_ms, v.decide_max_timeout_ms}

      true ->
        {v.default_timeout_ms, v.max_timeout_ms}
    end
  end

  defp option_warnings(id, opts, ctx) do
    unknown = for k <- Map.keys(opts) -- @known, do: warn("unknown hook option #{k}", id)

    prefilter =
      if Map.has_key?(opts, "when"),
        do: [
          warn(
            "the `when` prefilter is stored but not evaluated yet: the handler runs for every call",
            id
          )
        ],
        else: []

    attempts =
      if Map.has_key?(opts, "maxAttempts") and not ctx.durable,
        do: [warn("maxAttempts only applies to durable handlers", id)],
        else: []

    unknown ++ prefilter ++ attempts
  end

  defp valid?("durable", d, ctx),
    do: is_boolean(d) and (d == false or ctx.v.variant == :background)

  defp valid?("timeoutMs", t, ctx), do: is_integer(t) and t >= 1 and t <= ctx.max
  defp valid?("maxAttempts", n, _), do: is_integer(n) and n in 1..20
  defp valid?("priority", p, _), do: is_integer(p) and p in -1_000_000..1_000_000
  defp valid?("when", w, _), do: is_binary(w) and byte_size(w) <= 4096
  defp valid?("sample", s, _), do: is_number(s) and s >= 0 and s <= 1
  defp valid?("prefetch", p, _), do: prefetch?(p)
  defp valid?("onError", "open", _), do: true
  defp valid?("onError", "closed", %{v: v}), do: v.allow_fail_closed? or v.fail_mode == :closed
  defp valid?("catchUp", c, ctx), do: is_boolean(c) and ctx.fam == "schedules.cron"
  defp valid?("needs", n, ctx), do: needs?(n) and String.starts_with?(ctx.fam, "ai.")
  defp valid?("auth", a, ctx), do: a in ~w(sk pk pk_verified) and ctx.fam == "http.route"
  defp valid?("cors", c, ctx), do: ctx.fam == "http.route" and cors?(c)
  defp valid?("rateLimit", r, ctx), do: ctx.fam == "http.route" and rate?(r)
  defp valid?("ttlMs", t, ctx), do: is_integer(t) and t >= 1 and ctx.fam == "computed.compute"
  defp valid?("deps", d, ctx), do: deps_problem(d, ctx) == nil
  defp valid?("node", _d, ctx), do: ctx.fam == "journeys.node"

  defp valid?("provider", p, ctx),
    do: ctx.fam == "messaging.provider.send" and provider_problem(p) == nil

  defp valid?("cacheTtlMs", t, ctx),
    do:
      is_integer(t) and t in @min_cache_ttl_ms..@max_cache_ttl_ms and
        Map.has_key?(ctx.opts, "deps")

  defp valid?(_, _, _), do: false

  # nil when `deps` is a valid list for this family and variant, else what is wrong with it
  defp deps_problem(d, ctx) do
    {:ok, f} = HookCatalog.family(ctx.fam)

    cond do
      not f.cacheable? ->
        "deps: #{ctx.fam} has no cacheable result (http.route and ai.provider.* hooks never cache)"

      ctx.v.variant != :sync ->
        "deps is only for sync registrations: a .background result is ignored"

      not is_list(d) ->
        "deps must be a list of ctx paths"

      length(d) > @max_deps ->
        "deps takes at most #{@max_deps} paths"

      true ->
        Enum.find_value(d, &path_problem(&1, f.dep_roots, ctx.fam))
    end
  end

  @max_label 100
  # `script:<slug>` in channels.connect
  @provider_slug ~r/\A[A-Za-z0-9_.\-]{1,64}\z/

  # 05 §11.4.1: a provider hook needs a slug channels.connect can name, and the send hook the definition
  defp provider_hook_problem(id, "messaging.provider." <> _ = fam, opts) do
    [_, slug] = String.split(id, ":", parts: 2)

    cond do
      not Regex.match?(@provider_slug, slug) ->
        "a provider slug is 1..64 letters, digits, _ . or -"

      fam == "messaging.provider.send" and not Map.has_key?(opts, "provider") ->
        "a script email provider needs its definition: messaging.provider(slug, {label, configSchema})"

      true ->
        nil
    end
  end

  defp provider_hook_problem(_id, _fam, _opts), do: nil

  # nil when `p` is a valid script email provider definition (05 §11.4.1), else what is wrong with it
  defp provider_problem(%{"label" => l} = p)
       when is_binary(l) and byte_size(l) in 1..@max_label do
    cond do
      Map.keys(p) -- ~w(label configSchema channel) != [] ->
        "provider takes label, configSchema and channel"

      p["channel"] not in [nil, "email"] ->
        "provider channel must be email"

      not config_schema?(p["configSchema"]) ->
        "provider configSchema must be an object schema whose properties are objects"

      true ->
        nil
    end
  end

  defp provider_problem(_p), do: "provider needs a label of 1..#{@max_label} bytes"

  defp config_schema?(nil), do: true

  defp config_schema?(%{} = s) do
    props = Map.get(s, "properties", %{})

    s["type"] in [nil, "object"] and is_map(props) and map_size(props) <= 64 and
      Enum.all?(props, fn {k, v} -> is_binary(k) and is_map(v) end) and
      is_list(Map.get(s, "required", [])) and byte_size(Jason.encode!(s)) <= 32_768
  end

  defp config_schema?(_s), do: false

  @doc """
  Whether `path` is a `deps` path (03 §6.4 `HookDep`) of a ctx with the roots `roots` (`HookCatalog` `dep_roots`):
  nil when it is, else the reason.
  """
  @spec path_problem(term(), [String.t()], String.t()) :: String.t() | nil
  def path_problem(path, roots, fam) when is_binary(path) and byte_size(path) <= 256 do
    [root | rest] = String.split(path, ".", parts: 2)

    cond do
      root not in roots ->
        "deps: #{inspect(path)} is not a ctx path of #{fam} (roots: #{Enum.join(roots, ", ")})"

      shape?(root, rest) ->
        nil

      true ->
        "deps: #{inspect(path)} is not a valid path (see HookDep)"
    end
  end

  def path_problem(path, _roots, _fam),
    do: "deps: #{inspect(path)} must be a string of at most 256 bytes"

  @user ~w(props flags kv)
  @user_whole ~w(props flags kv cohorts counts)

  # `user`, `user.props[.k]`, `user.flags[.key]`, `user.kv[.k]`, `user.cohorts`, `user.counts`
  defp shape?("user", []), do: true

  defp shape?("user", [sub]) do
    case String.split(sub, ".", parts: 2) do
      [w] -> w in @user_whole
      [w, key] -> w in @user and key != ""
    end
  end

  defp shape?(root, []) when root in ~w(config env conversation), do: true
  defp shape?("config", [key]), do: key != ""
  defp shape?(root, [rest]) when root in ~w(conversation request input), do: segments?(rest)
  defp shape?(_, _), do: false

  defp segments?(rest), do: rest |> String.split(".") |> Enum.all?(&Regex.match?(@segment, &1))

  defp needs?(n), do: is_list(n) and Enum.all?(n, &(&1 == "messages"))

  defp message("durable", _), do: "durable is only for .background registrations"
  defp message("timeoutMs", ctx), do: "timeoutMs must be 1..#{ctx.max}"
  defp message("maxAttempts", _), do: "maxAttempts must be 1..20"
  defp message("priority", _), do: "priority must be an integer"
  defp message("when", _), do: "when must be a KEX expression string"
  defp message("sample", _), do: "sample must be 0..1"

  defp message("prefetch", _),
    do: "prefetch must be {kv?: [key], eventCounts?: [name], props?: boolean}"

  defp message("onError", ctx), do: "onError: \"closed\" is not allowed on #{ctx.fam}"
  defp message("catchUp", _), do: "catchUp is only for schedules.cron"
  defp message("needs", _), do: "needs is [\"messages\"] on ai.* hooks"
  defp message("auth", _), do: "auth is sk, pk or pk_verified on http.route"
  defp message("cors", _), do: "cors is {origins: [origin], credentials?, expose?} on http.route"

  defp message("rateLimit", _),
    do: "rateLimit is {perSecond > 0, burst?, by?: ip|key|user} on http.route"

  defp message("ttlMs", _), do: "ttlMs is a positive integer on computed.compute"
  defp message("deps", ctx), do: deps_problem(ctx.opts["deps"], ctx)
  defp message("node", _), do: "node is the journeys.node(slug, def) definition"

  defp message("provider", %{fam: "messaging.provider.send"} = ctx),
    do: provider_problem(ctx.opts["provider"])

  defp message("provider", _ctx),
    do: "provider is only for messaging.provider.send:<slug> (messaging.provider(slug, def))"

  defp message("cacheTtlMs", _),
    do: "cacheTtlMs is #{@min_cache_ttl_ms}..#{@max_cache_ttl_ms} ms and needs deps"

  defp prefetch?(%{} = p) do
    Enum.all?(p, fn
      {"kv", l} -> is_list(l) and Enum.all?(l, &is_binary/1)
      {"eventCounts", l} -> is_list(l) and Enum.all?(l, &is_binary/1)
      {"props", b} -> is_boolean(b)
      _ -> false
    end)
  end

  defp prefetch?(_), do: false

  defp cors?(%{"origins" => [_ | _] = o} = c),
    do:
      Enum.all?(o, &is_binary/1) and is_boolean(Map.get(c, "credentials", false)) and
        is_list(Map.get(c, "expose", [])) and Enum.all?(Map.get(c, "expose", []), &is_binary/1)

  defp cors?(_), do: false

  defp rate?(%{"perSecond" => r} = l) when is_number(r) and r > 0,
    do:
      (is_nil(l["burst"]) or (is_integer(l["burst"]) and l["burst"] >= 1)) and
        Map.get(l, "by", "ip") in ~w(ip key user)

  defp rate?(_), do: false

  defp error(msg, hook \\ nil), do: diag("error", msg, hook)
  defp warn(msg, hook \\ nil), do: diag("warning", msg, hook)

  defp diag(sev, msg, hook) do
    d = %{"source" => "manifest", "severity" => sev, "message" => msg}
    if hook, do: Map.put(d, "hook", hook), else: d
  end
end
