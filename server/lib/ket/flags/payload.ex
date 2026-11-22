defmodule Ket.Flags.Payload do
  @moduledoc """
  Builds the flag payload (05 §4.3, what server SDKs download from `/f/v1/rules`) from flag definitions, and its
  etag. Pure: the caller (store, snapshot) reads the rows.

  Each input flag is a map or struct with the atom keys of the 05 §2.1 columns, `flags` and `flag_env_states`
  merged: `id, key, value_type, variants, enum_values, salt, archived_at, client_visible` and `version, enabled,
  off_variant, default_serve, rules, targets, prerequisites, bucket_by, track_exposures, hook_enabled,
  allow_user_overrides, locality`, plus an optional `experiment` (`%{id:, rule_id:}`, the running experiment on
  this flag), an optional `guard` (rule ids, `$default` for the default, under a guarded rollout plan, 05 §5.2:
  the flag becomes `server` locality and, in the server form, those rules carry `"guard": true` so
  `Ket.Flags.Eval` marks their control group) and `policies` (`%{"pol_.." => serving state}` of the policies its
  `policy` rules name, from `Ket.Flags.Store`: `key`, `salt`, `status`, `holdoutBp`, `exploreBp`, `variants` of
  this flag, `exclude` (`%{"kir", "regex"}`), `model`, `modelAt`, `maxAgeMs`; a policy rule is `%{"id", "kir",
  "regex", "policy" => %{"id", "fallback"}}` and is always `server` locality). JSON columns hold decoded JSON
  (string or atom keys). A stored rule is
  `%{"id", "kir", "regex" => %{"x0" => src}, "serve"}` or `%{"id", "kir", "regex", "rollout", "split", "salt"?}`:
  `kir` and `regex` are what `Ket.Flags.Expr.compile/2` returned (`kex`, the source, is ignored here).

  Opts: `:env` (env id), `:version` (`environments.config_version`), `:generated_at` (epoch ms, default now),
  `:now` (epoch ms for the archive cutoff, default `:generated_at`), `:segments` (`%{cohort_key => kir}` for the
  property cohorts rules reference with `seg`), `:server` (true: Ket's own form, where `server`-locality flags are
  complete and carry `overrides`/`hook`; default false: the SDK form, where they are stubs).

  Every flag, stubs included and in both forms, carries `clientVisible` (`flags.client_visible`; always false for
  branch flags, R-15), so a server SDK can build a browser bootstrap (05 §6.5) locally with exactly the flags a pk
  caller would see.

  Output is deterministic: flags are sorted by key, set and regex ids are numbered in that order, so equal input
  gives an equal payload (except `generatedAt`) and an equal etag.
  """

  @archive_ms 30 * 86_400_000
  @max_local_set 50_000

  @type result :: %{payload: map(), etag: String.t()}

  @spec build([map()], keyword()) :: result()
  def build(flags, opts \\ []) do
    generated_at = opts[:generated_at] || System.os_time(:millisecond)
    cutoff = (opts[:now] || generated_at) - @archive_ms
    server? = opts[:server] == true

    flags =
      flags
      |> Enum.map(&row/1)
      |> Enum.reject(&expired?(&1, cutoff))
      |> Enum.sort_by(& &1.key)

    server_keys = server_keys(flags)

    {out, acc} =
      Enum.map_reduce(flags, %{sets: %{}, regex: %{}, segs: []}, fn f, acc ->
        flag(f, f.key in server_keys, server?, acc)
      end)

    # a segment the caller lacks stays unresolved: KIR loading fails and that rule never matches
    segments = Map.take(opts[:segments] || %{}, acc.segs)

    body = %{
      "v" => 1,
      "env" => opts[:env],
      "version" => opts[:version],
      "flags" => out,
      "sets" => Map.new(acc.sets, fn {v, id} -> {id, v} end),
      "regex" => Map.new(acc.regex, fn {v, id} -> {id, v} end),
      "segments" => segments
    }

    %{payload: Map.put(body, "generatedAt", generated_at), etag: etag(body)}
  end

  @json ~w(variants enum_values default_serve rules targets prerequisites experiment policies)a

  # JSON columns may come with atom keys from callers that built them by hand; the payload is string-keyed
  defp row(%_{} = s), do: s |> Map.from_struct() |> row()

  defp row(m) do
    Enum.reduce(@json, m, fn k, m ->
      case m do
        %{^k => v} when v != nil -> %{m | k => v |> Jason.encode!() |> Jason.decode!()}
        _ -> m
      end
    end)
  end

  defp expired?(%{archived_at: nil}, _), do: false
  defp expired?(%{archived_at: at}, cutoff), do: ms(at) < cutoff
  defp expired?(_, _), do: false

  defp ms(%DateTime{} = t), do: DateTime.to_unix(t, :millisecond)
  defp ms(%NaiveDateTime{} = t), do: t |> DateTime.from_naive!("Etc/UTC") |> ms()
  defp ms(n) when is_integer(n), do: n

  # a flag is server-evaluated when the compiler said so, when it needs the User Store or a hook, when a target set
  # is too big for SDKs, or when a prerequisite is server-evaluated (fixpoint; prerequisites are a DAG ≤ 5 deep)
  defp server_keys(flags) do
    own =
      for f <- flags,
          to_string(f[:locality]) == "server" or f[:hook_enabled] == true or policy?(f) or
            f[:guard] not in [nil, []] or
            f[:allow_user_overrides] == true or f[:value_type] == "branch" or
            Enum.any?(Map.values(f[:targets] || %{}), &(length(&1) > @max_local_set)),
          into: MapSet.new(),
          do: f.key

    propagate(flags, own)
  end

  defp policy?(f), do: Enum.any?(f[:rules] || [], &is_map_key(&1, "policy"))

  defp propagate(flags, set) do
    more =
      for f <- flags,
          not MapSet.member?(set, f.key),
          Enum.any?(f[:prerequisites] || [], &MapSet.member?(set, &1["flag"])),
          do: f.key

    if more == [], do: set, else: propagate(flags, MapSet.union(set, MapSet.new(more)))
  end

  defp flag(f, server_locality?, server?, acc) do
    base =
      %{"key" => f.key, "type" => f.value_type, "fv" => f.version}
      |> put_if("enum", f[:value_type] == "enum", f[:enum_values])
      |> Map.put("locality", if(server_locality?, do: "server", else: "local"))
      |> Map.put("clientVisible", f[:client_visible] != false and f[:value_type] != "branch")

    if server_locality? and not server?,
      do: {base, acc},
      else: full(f, base, server?, acc)
  end

  defp full(f, base, server?, acc) do
    variants = for v <- f.variants, do: [v["key"], v["value"]]
    targets = f[:targets] || %{}

    {targets, acc} =
      variants
      |> Enum.filter(fn [k, _] -> Map.has_key?(targets, k) end)
      |> Enum.map_reduce(acc, fn [k, _], acc ->
        {id, acc} = intern(acc, :sets, targets[k] |> Enum.uniq() |> Enum.sort())
        {[k, ["set", id]], acc}
      end)

    {rules, acc} = Enum.map_reduce(f[:rules] || [], acc, &rule(&1, &2, f[:policies] || %{}))
    guard = guarded(f, server?)
    rules = Enum.map(rules, &put_if(&1, "guard", &1["id"] in guard, true))

    out =
      Map.merge(base, %{
        "id" => f[:id],
        "salt" => f.salt,
        "enabled" => f.enabled == true,
        "variants" => variants,
        "off" => f.off_variant,
        "prereq" => for(p <- f[:prerequisites] || [], do: [p["flag"], p["variants"]]),
        "targets" => targets,
        "rules" => rules,
        "default" => put_if(serve(f.default_serve), "guard", "$default" in guard, true),
        "bucketBy" => f[:bucket_by] || "user",
        "track" => f[:track_exposures] != false,
        "exp" => exp(f[:experiment])
      })
      |> put_if("archived", f[:archived_at] != nil, true)

    out =
      if server?,
        do:
          Map.merge(out, %{
            "overrides" => f[:allow_user_overrides] == true,
            "hook" => f[:hook_enabled] == true
          }),
        else: out

    {out, acc}
  end

  # rules under a guarded rollout (05 §5.2), marked in Ket's own form only
  defp guarded(f, true), do: f[:guard] || []
  defp guarded(_f, _server?), do: []

  # a policy rule (05 §8.6.4): its condition and the policy's serving state (`policies`, read by the store)
  defp rule(%{"policy" => %{"id" => id} = ref} = r, acc, policies) do
    {kir, acc} = rewrite(r["kir"], r["regex"] || %{}, acc)
    info = Map.get(policies, id, %{"status" => "missing"})

    {exclude, acc} =
      case info["exclude"] do
        %{"kir" => x} = e -> rewrite(x, e["regex"] || %{}, acc)
        _ -> {nil, acc}
      end

    policy = Map.merge(info, %{"id" => id, "fallback" => ref["fallback"], "exclude" => exclude})

    {%{"id" => r["id"], "if" => kir, "policy" => policy}, acc}
  end

  defp rule(r, acc, _policies) do
    {kir, acc} = rewrite(r["kir"], r["regex"] || %{}, acc)

    out =
      r |> Map.take(~w(salt)) |> Map.merge(%{"id" => r["id"], "if" => kir}) |> Map.merge(serve(r))

    {out, acc}
  end

  # a fixed serve (`variant` in default_serve, `serve` in rules) or a rollout + split
  defp serve(%{"split" => split} = s),
    do: %{"rollout" => s["rollout"] || 100_000, "split" => split}

  defp serve(%{"serve" => v}), do: %{"serve" => v}
  defp serve(%{"variant" => v}), do: %{"serve" => v}

  defp exp(nil), do: nil
  defp exp(e), do: %{"id" => e["id"], "rule" => e["rule_id"]}

  # renumbers per-expression regex ids into the payload table and collects referenced segments
  defp rewrite(["re", a, id], regex, acc) do
    {a, acc} = rewrite(a, regex, acc)
    {new, acc} = intern(acc, :regex, Map.fetch!(regex, id))
    {["re", a, new], acc}
  end

  defp rewrite(["seg", id] = node, _, acc),
    do: {node, if(id in acc.segs, do: acc, else: %{acc | segs: acc.segs ++ [id]})}

  defp rewrite([op | _] = node, _, acc) when op in ["v", "has", "bucket", "layer", "srv"],
    do: {node, acc}

  defp rewrite([op | args], regex, acc) when is_binary(op) do
    {args, acc} = Enum.map_reduce(args, acc, &rewrite(&1, regex, &2))
    {[op | args], acc}
  end

  defp rewrite(literal, _, acc), do: {literal, acc}

  # equal contents share one id; ids are numbered in first-use order
  defp intern(acc, table, value) do
    ids = Map.fetch!(acc, table)

    case ids do
      %{^value => id} ->
        {id, acc}

      _ ->
        id = if(table == :sets, do: "s", else: "x") <> Integer.to_string(map_size(ids))
        {id, Map.put(acc, table, Map.put(ids, value, id))}
    end
  end

  defp put_if(m, _k, false, _v), do: m
  defp put_if(m, k, true, v), do: Map.put(m, k, v)

  @doc "The etag of a payload body without `generatedAt` (a hash of its deterministic term)."
  def etag(body),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(body, [:deterministic]))
      |> binary_part(0, 16)
      |> Base.url_encode64(padding: false)
end
