defmodule Ket.AI.Router do
  @moduledoc """
  Smart routing (04 §7.1): `plan/2` turns a parsed request into the ordered targets the proxy's attempt loop walks.

    1. resolve the requested model (`Ket.AI.Snapshot.resolve/3`): an alias, a direct `<provider>/<model>`, or
       `ket.auto` (smartDecide over the deciding set, `Ket.AI.Decide`; no decision falls back to `default`);
    2. env routing rules (`Ket.AI.RoutingRules`, first match wins): `route` replaces the alias, `params` set request
       fields, `deny` fails the request;
    3. (conversation hooks and overrides: #78);
    4. hook `ai.onRequest.initialPickModel` (`Ket.AI.Hooks`): its pick replaces the alias and the rest of a returned
       list is a fallback chain; its effects set params, tags, log mode and abort behaviour;
    5. filter each alias's targets: OpenRouter `provider{}` preferences (`only`, `ignore`, `zdr`,
       `data_collection: "deny"`, `max_price`, `require_parameters`), capabilities the request needs (tools, vision,
       json_schema; known catalog rows only), context window ≥ estimated input × 1.1, breaker not open;
    6. order (§7.6): priority tiers, then a weighted random pick by strategy (`priority_weighted`: weight × health;
       `lowest_cost`: health / eff_price²; `lowest_latency`: health / ttft²; `balanced`: weight × health /
       (eff_price × ttft)), the rest by weight; `provider.order` puts the listed providers first, `provider.sort`
       (`price`, `throughput`, `latency`) sorts instead of load balancing;
    7. append the cross-alias fallback chain (the hook's list, else the OpenRouter `models[]` body field), each
       alias's targets ordered the same way; `provider.allow_fallbacks: false` keeps the first target only.

  Before stage 1 (04 §25.1): a request preset (`model: "@preset/<name>"` or `preset: "<name>"`,
  `Ket.AI.RequestPresets`) merges its template into the request, then variant suffixes (`m:nitro`, `Ket.AI.Variants`)
  are split off the model name: `:nitro`/`:floor` sort (body `provider.sort`), `:free` keeps price-0 targets,
  `:thinking` keeps `reasoning` targets and sets each target's reasoning fields (`variant_params`), `:extended` puts
  larger context windows first, `:online` adds the web plugin. An unknown suffix after a resolvable name is
  `invalid_model_variant`. The plan carries the rewritten `body`, `variant`, `preset` and `guardrails`.

  `ket-route: <prv_id>/<model>` (`sk` keys only) pins one target and skips stages 1 to 7.

  Every stage appends `%{stage, decision, us}` to `trace` (the `route_trace` of `ai_requests`). `reason` is the
  `ket-route-reason` header value: `alias`, `direct`, `rule:<rtr_id>`, `hook` or `debug`.

  Effective price `eff_price = price_input × (1 − hit × (1 − price_cache_read / price_input)) + price_output ×
  out_ratio` uses the per-target EWMAs of `Ket.AI.Router.Health` (out_ratio 0.25 before any data); a target without
  a catalog price counts as 1000 USD per million tokens, and one without a TTFT as 1 s.
  """
  alias Ket.AI.{Catalog, Decide, Hooks, RequestPresets, RoutingRules, Snapshot, Variants}
  alias Ket.AI.Router.Health
  alias Ket.Error

  @max_chain 10
  @default_out_ratio 0.25
  @unknown_price 1.0e9
  @unknown_ttft 1000.0
  @sampling ~w(temperature top_p top_k seed frequency_penalty presence_penalty repetition_penalty min_p top_a)
  @apis %{
    oa_chat: "openai.chat",
    oa_resp: "openai.responses",
    an_msg: "anthropic.messages",
    gm_gen: "gemini.generate"
  }

  @type plan :: %{
          targets: [map()],
          model: String.t() | nil,
          reason: String.t(),
          trace: [map()],
          params: map(),
          tags: map(),
          log_mode: String.t() | nil,
          abort: :cancel | :drain | nil,
          hook_status: String.t(),
          ignored_effects: [String.t()],
          prefs: map(),
          body: map() | nil,
          variant: String.t() | nil,
          preset: map() | nil,
          guardrails: [String.t()]
        }

  @doc """
  The routing plan for one request. `input`: `env_id`, `rid`, `req` (`Ket.AI.Formats.request/0`), `headers`
  (lowercased request headers), `auth` (`kind`, `key_id`).
  """
  @spec plan(map(), map()) :: {:ok, plan()} | {:error, Error.t()}
  def plan(snap, input) do
    case pinned(snap, input) do
      nil -> pipeline(snap, input)
      other -> other
    end
  end

  # --- debug pin ----------------------------------------------------------------------------------------------------

  # shortcut: `ai:debug` is granted to every sk key until per-key grants exist (#145)
  defp pinned(snap, %{auth: %{kind: :sk}} = input) do
    case header(input.headers, "ket-route") do
      nil ->
        nil

      route ->
        with [prv, model] when model != "" <- String.split(route, "/", parts: 2),
             %{} = p <- Enum.find(Map.values(snap.providers), &(&1.id == prv)) do
          t = %{
            provider: p,
            upstream_model: model,
            on_client_abort: :cancel,
            kind: :chat,
            alias: nil,
            alias_id: nil,
            route_reason: :debug,
            default_params: %{},
            params_override: %{},
            forward_provider_prefs: false,
            mapping: nil
          }

          {:ok,
           base(%{targets: [t], model: input.req.model, reason: "debug"}, input, "debug", route)}
        else
          _ ->
            {:error,
             Error.new(
               :invalid_input,
               "ket-route is <prv_id>/<upstream_model> of a provider here"
             )}
        end
    end
  end

  defp pinned(_snap, _input), do: nil

  defp base(fields, input, stage, decision),
    do:
      Map.merge(
        %{
          body: input.req.body,
          variant: nil,
          preset: nil,
          guardrails: [],
          targets: [],
          model: nil,
          reason: "alias",
          trace: [%{stage: stage, decision: decision, us: 0}],
          params: %{},
          tags: %{},
          log_mode: nil,
          abort: nil,
          hook_status: "none",
          ignored_effects: [],
          prefs: %{}
        },
        fields
      )

  # --- the pipeline -------------------------------------------------------------------------------------------------

  defp pipeline(snap, input) do
    with {:ok, input, pre} <- prelude(snap, input), do: stages(snap, input, pre)
  end

  @doc """
  The steps before stage 1 (04 §25.1): the request preset merged in and the variant suffixes split off the model.
  `{:ok, input_with_rewritten_req, %{preset, variants, guardrails, log_mode, trace}}`. `input` needs `req` and `auth`.
  """
  @spec prelude(map(), map()) :: {:ok, map(), map()} | {:error, Error.t()}
  def prelude(snap, input) do
    t0 = System.monotonic_time(:microsecond)

    with {:ok, req, used} <- RequestPresets.expand(snap, input.req, input.auth.kind) do
      {model, vs} = variants(snap, input, req.model)
      req = %{req | model: model, body: Variants.body(req.body, vs)}

      # the preset's system prompt counts toward the context fit (est_input_tokens is from the raw client body)
      req =
        case used && used.template["system"] do
          sys when is_binary(sys) and is_map_key(req, :est_input_tokens) ->
            %{req | est_input_tokens: req.est_input_tokens + div(byte_size(sys), 4)}

          _ ->
            req
        end

      trace =
        if used || vs != [],
          do: [
            %{
              stage: "preset",
              decision: prelude_decision(used, vs),
              us: System.monotonic_time(:microsecond) - t0
            }
          ],
          else: []

      {:ok, %{input | req: req},
       %{
         preset: used && Map.take(used, [:id, :name, :version, :label]),
         variants: vs,
         guardrails: RequestPresets.guardrails(used, req.body),
         log_mode: used && used.template["log_level"],
         trace: trace
       }}
    end
  end

  defp prelude_decision(used, vs) do
    p = if used, do: "@preset/#{used.name} v#{used.version}", else: nil
    v = if vs != [], do: "variant " <> Variants.label(vs), else: nil
    [p, v] |> Enum.reject(&is_nil/1) |> Enum.join(", ")
  end

  # a name that resolves as written keeps its colons; otherwise known suffixes are variants
  defp variants(snap, input, name) do
    case Variants.split(name) do
      {_, []} -> {name, []}
      {base, vs} -> if resolvable?(snap, input, name), do: {name, []}, else: {base, vs}
    end
  end

  defp resolvable?(_snap, _input, "ket.auto"), do: true

  defp resolvable?(snap, input, name),
    do: match?({:ok, _}, Snapshot.resolve(snap, alias_slug(snap, name), input.auth.kind))

  # `m:bogus` where `m` resolves: the suffix is an unknown variant (at most 8 prefixes tried)
  defp unknown_variant(snap, input, name) when is_binary(name) do
    parts = String.split(name, ":")

    (length(parts) - 1)..1//-1
    |> Enum.take(8)
    |> Enum.find_value(fn k ->
      # only a word that looks like a variant (`:fast`), so `oai/llama3:8b` keeps its own error
      suffix = Enum.at(parts, k)

      if Regex.match?(~r/\A[a-z]{1,32}\z/, suffix) and
           resolvable?(snap, input, parts |> Enum.take(k) |> Enum.join(":")),
         do: Variants.unknown(suffix)
    end)
  end

  defp unknown_variant(_snap, _input, _name), do: nil

  defp stages(snap, input, pre) do
    body = input.req.body
    prefs = prefs(body)
    rules = Map.get(snap, :rules, [])
    hook? = Hooks.installed?(input.env_id)
    auto? = input.req.model == "ket.auto"

    input =
      if rules != [] or hook? or auto?,
        do: Map.merge(input, %{facts: facts(input), user: user(input)}),
        else: Map.merge(input, %{facts: nil, user: nil})

    st = %{
      model: input.req.model,
      reason: "alias",
      trace: pre.trace,
      params: %{},
      tags: %{},
      log_mode: pre.log_mode,
      abort: nil,
      hook_status: "none",
      ignored_effects: [],
      chain: chain_field(body),
      prefs: prefs,
      variants: pre.variants,
      preset_name: pre.preset && pre.preset.name
    }

    with {:ok, st} <- timed("resolve", fn -> resolve_requested(snap, input, st) end),
         {:ok, st} <- timed("rules", fn -> apply_rules(snap, input, rules, st) end),
         {:ok, st} <- timed("hook", fn -> run_hook(snap, input, hook?, st) end),
         {:ok, targets, st} <- order_all(snap, input, st) do
      {:ok,
       st
       |> Map.take([
         :model,
         :reason,
         :params,
         :tags,
         :log_mode,
         :abort,
         :hook_status,
         :ignored_effects,
         :prefs
       ])
       |> Map.merge(%{
         targets: targets,
         trace: Enum.reverse(st.trace),
         body: input.req.body,
         variant: Variants.label(pre.variants),
         preset: pre.preset,
         guardrails: pre.guardrails
       })}
    end
  end

  defp timed(stage, fun) do
    t0 = System.monotonic_time(:microsecond)

    case fun.() do
      {:ok, st, decision} ->
        {:ok, trace(st, stage, decision, System.monotonic_time(:microsecond) - t0)}

      {:error, _} = e ->
        e
    end
  end

  defp trace(st, stage, decision, us),
    do: %{st | trace: [%{stage: stage, decision: decision, us: us} | st.trace]}

  # stage 1
  defp resolve_requested(snap, input, st) do
    case resolve(snap, input, st.model) do
      {:ok, name, targets, why} ->
        reason = if hd(targets)[:alias], do: "alias", else: "direct"
        {:ok, Map.merge(st, %{model: name, targets: targets, reason: reason}), why}

      {:error, e} ->
        {:error, unknown_variant(snap, input, st.model) || e}
    end
  end

  # {:ok, model name, targets, trace decision}
  defp resolve(snap, input, "ket.auto") do
    {name, why} = auto(snap, input)

    case Snapshot.resolve(snap, name, input.auth.kind) do
      {:ok, ts} -> {:ok, name, ts, why}
      e -> e
    end
  end

  defp resolve(snap, input, name) do
    name = alias_slug(snap, name)

    case Snapshot.resolve(snap, name, input.auth.kind) do
      {:ok, ts} -> {:ok, name || "default", ts, name || "default"}
      e -> e
    end
  end

  # an `mdl_` id names its alias
  defp alias_slug(snap, "mdl_" <> _ = id) do
    Enum.find_value(Map.get(snap, :aliases, %{}), id, fn {slug, a} -> if a.id == id, do: slug end)
  end

  defp alias_slug(_snap, name), do: name

  # ket.auto (04 §2.2, OD-63/64): smartDecide over the deciding set, `default` when there is no decision
  # shortcut: the per-conversation pin (auto_pin) needs conversation state (#78); the decision cache stands in
  defp auto(snap, input) do
    f = input.facts || facts(input)

    args = %{
      "mode" => "pickModel",
      "input" =>
        (f.last_user_message || "") <>
          "\n[messages: #{f.messages_length}, tools: #{f.has_tools}, images: #{f.has_images}, est_tokens: #{f.est_input_tokens}]"
    }

    case Decide.run(input.env_id, args, snap: snap, parent_request_id: input.rid) do
      {:ok, %{choice: c, status: s}} when is_binary(c) -> {c, "ket.auto:#{c} (#{s})"}
      {:ok, %{status: s}} -> {"default", "ket.auto:default (#{s})"}
      {:error, _} -> {"default", "ket.auto:default (no candidates)"}
    end
  end

  # stage 2
  defp apply_rules(_snap, _input, [], st), do: {:ok, st, "none"}

  defp apply_rules(snap, input, rules, st) do
    ctx = rule_ctx(input, st, rules)

    case RoutingRules.match(rules, ctx) do
      nil ->
        {:ok, st, "no match"}

      %{action: %{"deny" => code} = a, id: id, name: name} ->
        {:error,
         Error.new(
           RoutingRules.deny_atom(code),
           a["message"] || "denied by routing rule #{name}",
           %{rule_id: id}
         )}

      %{action: a, id: id} ->
        st = %{st | params: Map.merge(st.params, a["params"] || %{})}

        case a["route"] do
          nil ->
            {:ok, %{st | reason: "rule:" <> id}, "#{id}: params"}

          route ->
            with {:ok, name, ts, _} <- resolve(snap, input, route) do
              {:ok, Map.merge(st, %{model: name, targets: ts, reason: "rule:" <> id}),
               "#{id}: route #{name}"}
            end
        end
    end
  end

  @doc false
  # the KEX context of the routing variables (Ket.AI.RoutingRules.vars/0)
  def rule_ctx(input, st, rules) do
    f = input.facts
    u = input.user || %{}

    %{
      "request" => %{
        "model" => st.model,
        "format" => f.api,
        "kind" => "chat",
        "messages_length" => f.messages_length,
        "est_input_tokens" => f.est_input_tokens,
        "has_tools" => f.has_tools,
        "has_images" => f.has_images,
        "stream" => input.req.stream,
        "properties" => f.properties,
        "variant" => Variants.label(Map.get(st, :variants, [])),
        "preset" => Map.get(st, :preset_name)
      },
      "user" => %{
        "id" => u["id"],
        "appId" => u["appId"],
        "anonymousId" => u["anonymousId"],
        "props" => u["props"] || %{},
        "cohorts" => u["cohorts"] || [],
        "spending" => nil
      },
      "client" => f.client,
      "key" => %{"name" => nil, "kind" => to_string(input.auth.kind)},
      "conversation" => nil,
      "spending" => nil,
      "flags" => flags(input, RoutingRules.flag_keys(rules))
    }
  end

  defp flags(_input, []), do: %{}

  defp flags(input, keys) do
    u = input.user || %{}

    ctx = %{
      "user" =>
        Map.reject(
          %{"appId" => u["appId"], "anonymousId" => u["anonymousId"], "props" => u["props"]},
          fn {_, v} -> is_nil(v) end
        )
    }

    case Ket.Flags.Snapshot.evaluate_all(input.env_id, ctx, keys: keys, trusted: true) do
      {:ok, _v, results} when is_map(results) -> Map.new(results, fn {k, r} -> {k, r.value} end)
      _ -> %{}
    end
  end

  # stage 4
  defp run_hook(_snap, _input, false, st), do: {:ok, st, "none"}

  defp run_hook(snap, input, true, st) do
    requested = if hd(st.targets)[:alias], do: st.model
    out = Hooks.initial_pick(snap, input, requested)

    acc =
      Hooks.apply_effects(out.effects, input.req.format, %{
        params: st.params,
        tags: st.tags,
        log_mode: st.log_mode,
        abort: st.abort,
        ignored: st.ignored_effects
      })

    st =
      Map.merge(st, %{
        params: acc.params,
        tags: acc.tags,
        log_mode: acc.log_mode,
        abort: acc.abort,
        ignored_effects: acc.ignored,
        hook_status: out.status
      })

    case out.pick do
      nil ->
        {:ok, st, "keep (#{out.status})"}

      [first | rest] ->
        case resolve(snap, input, first) do
          {:ok, name, ts, _} ->
            {:ok, Map.merge(st, %{model: name, targets: ts, reason: "hook", chain: rest}),
             "pick #{name}"}

          {:error, e} ->
            {:ok, st, "pick #{first} ignored: #{e.code}"}
        end
    end
  end

  # stages 5 to 7
  defp order_all(snap, input, st) do
    t0 = System.monotonic_time(:microsecond)
    needs = input.req |> needs() |> Map.merge(Variants.needs(st.variants))
    primary = select(snap, input.env_id, st.targets, st.prefs, needs)

    chain =
      if st.prefs["allow_fallbacks"] == false,
        do: [],
        else: chain_targets(snap, input, st, needs)

    # allow_fallbacks false: the providers of `order` (already narrowed to them), else the first target
    targets =
      cond do
        st.prefs["allow_fallbacks"] != false -> dedupe(primary ++ chain)
        match?([_ | _], st.prefs["order"]) -> primary
        true -> Enum.take(primary, 1)
      end

    targets =
      if "thinking" in st.variants,
        do: Enum.map(targets, &thinking(snap, input, &1)),
        else: targets

    st =
      trace(
        st,
        "targets",
        Enum.map(targets, &target_name/1),
        System.monotonic_time(:microsecond) - t0
      )

    case targets do
      [] ->
        {:error,
         Error.new(
           :no_healthy_target,
           "no target of #{st.model} is healthy and matches this request (capabilities, context, provider preferences)"
         )}

      ts ->
        {:ok, ts, st}
    end
  end

  defp chain_targets(snap, input, st, needs) do
    st.chain
    |> Enum.take(@max_chain)
    |> Enum.flat_map(fn name ->
      case resolve(snap, input, name) do
        {:ok, _name, ts, _} -> select(snap, input.env_id, ts, st.prefs, needs)
        {:error, _} -> []
      end
    end)
  end

  defp thinking(snap, input, t) do
    data =
      case Catalog.entry(t.provider, t.upstream_model, Map.get(snap, :overrides, %{})) do
        %{data: d} -> d
        _ -> nil
      end

    Map.put(t, :variant_params, Variants.thinking(input.req.format, t, data, input.req.body))
  end

  defp dedupe(ts), do: Enum.uniq_by(ts, &{&1.provider.id, &1.upstream_model})

  defp target_name(t), do: "#{t.provider.slug}/#{t.upstream_model}"

  # --- filter and order ---------------------------------------------------------------------------------------------

  @doc """
  Filters and orders one alias's (or a direct model's) targets for a request with `needs` under OpenRouter
  provider preferences `prefs` (string keys).
  """
  @spec select(map(), String.t(), [map()], map(), map()) :: [map()]
  def select(snap, env_id, targets, prefs, needs) do
    now = System.monotonic_time(:millisecond)
    overrides = Map.get(snap, :overrides, %{})

    targets
    |> Enum.map(fn t ->
      key = Health.key(env_id, t)
      data = with %{data: d} <- Catalog.entry(t.provider, t.upstream_model, overrides), do: d
      %{t: t, key: key, data: data, factor: Health.factor(key, now)}
    end)
    |> Enum.filter(&(&1.factor > 0 and eligible?(&1, prefs, needs)))
    |> order_extended(prefs, needs)
    |> Enum.map(& &1.t)
  end

  # :extended (04 §25.1): the larger context windows first (stable, unknown windows last)
  # variants compose: an explicit sort/order (`:floor`, `:nitro`, provider.order) stays primary over :extended
  defp order_extended(cands, prefs, needs) do
    if is_list(prefs["order"]) or prefs["sort"] in ["price", "throughput", "latency"],
      do: cands |> extended(needs) |> order(prefs),
      else: cands |> order(prefs) |> extended(needs)
  end

  defp extended(cands, %{extended: true}), do: Enum.sort_by(cands, &(-window(&1.data)))
  defp extended(cands, _needs), do: cands

  defp window(%{"context_window" => cw}) when is_integer(cw), do: cw
  defp window(_), do: 0

  # :free: only known catalog rows priced 0
  defp free?(d, needs) do
    not Map.get(needs, :free, false) or
      (is_map(d) and d["price_input"] == 0 and (d["price_output"] || 0) == 0 and
         (d["price_request"] || 0) == 0)
  end

  defp eligible?(%{t: t, data: d}, prefs, needs) do
    p = t.provider

    member?(prefs["only"], p, true) and not member?(prefs["ignore"], p, false) and
      (prefs["zdr"] != true or p.settings["zdr"] == true) and
      (prefs["data_collection"] != "deny" or p.settings["zdr"] == true or
         p.settings["no_train"] == true) and
      within_price?(d, prefs["max_price"]) and capable?(d, needs, prefs["require_parameters"]) and
      fits?(d, needs.est_tokens) and free?(d, needs)
  end

  # a provider is named by slug or prv_ id
  defp member?(nil, _p, default), do: default
  defp member?(list, p, _default) when is_list(list), do: p.slug in list or p.id in list
  defp member?(_, _p, default), do: default

  # max_price is USD per million tokens (OpenRouter); catalog prices are micro-USD per million
  defp within_price?(nil, _), do: true
  defp within_price?(_d, nil), do: true

  defp within_price?(d, max) when is_map(max) do
    Enum.all?(
      [
        {"prompt", "price_input"},
        {"completion", "price_output"},
        {"request", "price_request"},
        {"image", "price_image"}
      ],
      fn
        {k, f} ->
          case {max[k], d[f]} do
            {m, p} when is_number(m) and is_integer(p) -> p <= m * 1_000_000
            _ -> true
          end
      end
    )
  end

  defp within_price?(_d, _), do: true

  # unknown models pass (#75: they pass with a warning at set_targets)
  defp capable?(nil, _needs, _require), do: true

  defp capable?(d, needs, require) do
    caps = d["capabilities"] || []

    wanted =
      [
        {needs.tools, "tools"},
        {needs.vision, "vision"},
        {needs.json_schema, "json_schema"},
        {Map.get(needs, :reasoning, false), "reasoning"}
      ] ++
        if require == true, do: [{needs.sampling, "sampling_params"}], else: []

    Enum.all?(wanted, fn {need, cap} -> not need or cap in caps end)
  end

  defp fits?(%{"context_window" => cw}, est) when is_integer(cw) and cw > 0, do: est * 1.1 <= cw
  defp fits?(_, _), do: true

  defp order(cands, %{"order" => order} = prefs) when is_list(order) and order != [] do
    {listed, rest} = Enum.split_with(cands, &member?(order, &1.t.provider, false))
    idx = fn c -> Enum.find_index(order, &(&1 in [c.t.provider.slug, c.t.provider.id])) end
    listed = Enum.sort_by(listed, idx)

    if prefs["allow_fallbacks"] == false,
      do: listed,
      else: listed ++ order(rest, Map.delete(prefs, "order"))
  end

  defp order(cands, %{"sort" => sort}) when sort in ["price", "throughput", "latency"] do
    case sort do
      "price" -> Enum.sort_by(cands, &eff_price/1)
      _ -> Enum.sort_by(cands, &lat/1)
    end
  end

  defp order(cands, _prefs) do
    cands
    |> Enum.with_index()
    |> Enum.group_by(fn {c, _} -> c.t[:priority] || 0 end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {_tier, cs} -> tier(Enum.map(cs, &elem(&1, 0))) end)
  end

  # one weighted random first pick, then the rest by weight (listed order on ties)
  defp tier([c]), do: [c]

  defp tier(cands) do
    weighted = Enum.map(cands, &{&1, weight(&1)})

    case pick(weighted) do
      nil ->
        cands

      first ->
        rest = weighted |> List.delete(first) |> Enum.sort_by(&elem(&1, 1), :desc)
        Enum.map([first | rest], &elem(&1, 0))
    end
  end

  @doc false
  def weight(%{t: t, factor: h} = c) do
    w = (t[:weight] || 100) * 1.0

    case strategy(t) do
      :lowest_cost -> h / :math.pow(eff_price(c), 2)
      :lowest_latency -> h / :math.pow(lat(c), 2)
      :balanced -> w * h / (eff_price(c) * lat(c))
      _ -> w * h
    end
  end

  defp strategy(%{mapping: %{strategy: s}}), do: s
  defp strategy(_), do: :priority_weighted

  defp pick(weighted) do
    total = weighted |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    if total <= 0 do
      nil
    else
      r = :rand.uniform() * total

      Enum.reduce_while(weighted, r, fn {_, w} = item, left ->
        if left <= w, do: {:halt, item}, else: {:cont, left - w}
      end)
      |> case do
        {_, _} = item -> item
        _ -> List.last(weighted)
      end
    end
  end

  @doc false
  def eff_price(%{data: %{"price_input" => pi} = d, key: key}) when is_integer(pi) do
    po = d["price_output"] || 0
    cr = d["price_cache_read"] || pi
    hit = Health.hit_rate(key) || 0.0
    out = Health.out_ratio(key) || @default_out_ratio
    discount = if pi > 0, do: 1 - cr / pi, else: 0
    max(pi * (1 - hit * discount) + po * out, 1.0)
  end

  def eff_price(_), do: @unknown_price

  defp lat(%{key: key}), do: max(Health.ttft_ms(key) || @unknown_ttft, 1.0)

  # --- request facts --------------------------------------------------------------------------------------------------

  @doc "OpenRouter `provider{}` preferences of a decoded body (string keys), `%{}` when absent."
  @spec prefs(map() | nil) :: map()
  def prefs(%{"provider" => %{} = p}), do: p
  def prefs(_), do: %{}

  # OpenRouter `models[]`: the fallback models after `model`
  defp chain_field(%{"models" => models} = body) when is_list(models) do
    names = Enum.filter(models, &(is_binary(&1) and &1 != ""))
    Enum.reject(names, &(&1 == body["model"]))
  end

  defp chain_field(_), do: []

  defp needs(req) do
    b = req.body || %{}
    rf = b["response_format"]

    %{
      tools: tools?(b),
      vision: images?(b),
      json_schema: is_map(rf) and rf["type"] == "json_schema",
      sampling: Enum.any?(@sampling, &Map.has_key?(b, &1)),
      est_tokens: req.est_input_tokens
    }
  end

  defp tools?(b), do: match?([_ | _], b["tools"]) or match?([_ | _], b["functions"])

  defp images?(b) do
    msgs = messages(b)

    Enum.any?(msgs, fn
      %{"content" => parts} when is_list(parts) ->
        Enum.any?(parts, &(is_map(&1) and &1["type"] in ["image_url", "image", "input_image"]))

      _ ->
        false
    end)
  end

  defp messages(%{"messages" => m}) when is_list(m), do: m
  defp messages(%{"input" => m}) when is_list(m), do: m
  defp messages(_), do: []

  @doc false
  # what rules and hooks read about the request (decoded once; Gemini bodies only when needed)
  def facts(input) do
    req = input.req
    b = req.body || gemini_body(req)
    msgs = messages(b)

    %{
      api: Map.get(@apis, req.format, to_string(req.format)),
      model: req.model,
      messages: msgs,
      messages_length: length(msgs),
      last_user_message: last_user(req.format, b, msgs),
      est_input_tokens: req.est_input_tokens,
      has_tools: tools?(b),
      has_images: images?(b),
      params:
        Map.reject(
          %{
            "temperature" => b["temperature"],
            "maxTokens" =>
              b["max_tokens"] || b["max_completion_tokens"] || b["max_output_tokens"],
            "reasoningEffort" => b["reasoning_effort"] || get_in(b, ["reasoning", "effort"]),
            "tools" => if(is_list(b["tools"]), do: length(b["tools"]), else: 0),
            "stream" => req.stream
          },
          fn {_, v} -> is_nil(v) or v == :null end
        ),
      properties: properties(input.headers, b),
      client: header(input.headers, "ket-client")
    }
  end

  defp gemini_body(%{format: :gm_gen, raw: raw}) do
    case Ket.AI.Usage.decode(raw) do
      %{} = m -> m
      _ -> %{}
    end
  end

  defp gemini_body(_), do: %{}

  defp last_user(:gm_gen, b, _msgs) do
    b
    |> Map.get("contents", [])
    |> List.wrap()
    |> Enum.filter(&(is_map(&1) and &1["role"] in ["user", nil]))
    |> List.last()
    |> case do
      %{"parts" => parts} when is_list(parts) ->
        Hooks.last_user_message([%{"role" => "user", "content" => parts}])

      _ ->
        nil
    end
  end

  defp last_user(:oa_resp, %{"input" => s}, _msgs) when is_binary(s),
    do: Hooks.last_user_message([%{"role" => "user", "content" => s}])

  defp last_user(_format, _b, msgs), do: Hooks.last_user_message(msgs)

  # ket-properties (JSON object ≤ 4 KB) over OpenAI `metadata` (string map)
  defp properties(headers, b) do
    from_header =
      case header(headers, "ket-properties") do
        h when is_binary(h) and byte_size(h) <= 4096 ->
          case Ket.AI.Usage.decode(h) do
            %{} = m -> m
            _ -> %{}
          end

        _ ->
          %{}
      end

    meta = if is_map(b["metadata"]), do: b["metadata"], else: %{}
    Map.merge(meta, from_header)
  end

  @doc false
  # ctx.user (03 §7 User): the derived usr_ id of the app user id (else the anonymous id) and the shard's cached
  # profile, waited for at most 5 ms
  def user(input) do
    b = input.req.body || %{}
    h = input.headers

    app =
      valid_id(header(h, "ket-user-id")) || valid_id(b["user"]) ||
        valid_id(b["safety_identifier"]) ||
        valid_id(get_in(b, ["metadata", "user_id"]))

    anon = valid_id(header(h, "ket-anonymous-id"))

    id =
      cond do
        app -> Ket.ID.derive_user(input.env_id, :app_user, app)
        anon -> Ket.ID.derive_user(input.env_id, :anonymous, anon)
        true -> nil
      end

    if id, do: profile(input, id, app, anon)
  end

  defp valid_id(s) when is_binary(s) and byte_size(s) in 1..200, do: s
  defp valid_id(_), do: nil

  defp profile(input, id, app, anon) do
    base = %{
      "id" => id,
      "appId" => app,
      "anonymousId" => anon,
      # shortcut: a vk caller's ket-user-token check arrives with #82; only sk callers are verified until then
      "verified" => input.auth.kind == :sk,
      "props" => %{},
      "propsLoaded" => false,
      "createdAt" => nil,
      "counts" => %{},
      "cohorts" => []
    }

    case cached_profile(input.env_id, id) do
      {:ok, p} ->
        Map.merge(base, %{
          "props" => stringify(Map.get(p, :props) || %{}),
          "propsLoaded" => true,
          "createdAt" => Map.get(p, :first_seen),
          "counts" => stringify(Map.get(p, :event_counts) || %{}),
          "cohorts" => Map.get(p, :cohorts) || []
        })

      _ ->
        base
    end
  end

  defp cached_profile(env_id, id) do
    Ket.Shard.user_profile(env_id, id, timeout: 5)
  catch
    _, _ -> :miss
  end

  defp stringify(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp header(headers, name) do
    case List.keyfind(headers, name, 0) do
      {_, v} -> v
      nil -> nil
    end
  end
end
