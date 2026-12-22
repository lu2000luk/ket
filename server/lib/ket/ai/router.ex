defmodule Ket.AI.Router do
  @moduledoc """
  Smart routing (04 §7.1): `plan/2` turns a parsed request into the ordered targets the proxy's attempt loop walks.

    1. resolve the requested model (`Ket.AI.Snapshot.resolve/3`): an alias, a direct `<provider>/<model>`, or
       `ket.auto` (smartDecide over the deciding set, `Ket.AI.Decide`; no decision falls back to `default`);
    2. env routing rules (`Ket.AI.RoutingRules`, first match wins): `route` replaces the alias, `params` set request
       fields, `deny` fails the request;
    3. conversation (`Ket.AI.Conversations`, 04 §9): the sync hooks `ai.conversation.started` (first request) and
       `ai.conversation.newMessage` run with the ConversationContext and their effects persist; then the conversation's
       overrides apply (3b): `model_override` replaces the alias (reason `conversation`), `effort_override` sets the
       format's effort field (clamped to the target's levels, `Ket.AI.ParamMatrix.levels/3`), `params_override` sets params;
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

  Stage 4b (04 §7.3b, R-27): an alias placeholder `$$ket:alias=<alias>` (a ModelRef `id`: a hook pick or its fallback
  chain, possibly a cached hook result, a conversation `setModel` override, or a requested model from a script's
  `ai.complete`) is resolved where it is met: the sync hook `ai.onRequest.resolveAlias` first (a raw model, another
  placeholder up to 3 hops, else `alias_loop`, or nothing: fail-open), then the env rules whose `when` reads
  `request.model` (with `request.model` = the alias; `route` and `deny` apply), then the alias table. An unknown
  alias fails the request with `unknown_model`, except in a stored conversation override or a fallback chain entry,
  which are skipped as before. Each resolution appends a `4b` trace entry (`%{alias, hops: [%{alias, result,
  status}], model}`) right after the entry of the stage that met it.

  Before stage 1 (04 §25.1): a request preset (`model: "@preset/<name>"` or `preset: "<name>"`,
  `Ket.AI.RequestPresets`) merges its template into the request, then variant suffixes (`m:nitro`, `Ket.AI.Variants`)
  are split off the model name: `:nitro`/`:floor` sort (body `provider.sort`), `:free` keeps price-0 targets,
  `:thinking` keeps `reasoning` targets and sets each target's reasoning fields (`variant_params`), `:extended` puts
  larger context windows first, `:online` adds the web plugin. An unknown suffix after a resolvable name is
  `invalid_model_variant`. The plan carries the rewritten `body`, `variant`, `preset` and `guardrails`.

  `ket-route: <prv_id>/<model>` (`sk` keys only) pins one target and skips stages 1 to 7 (and the conversation).

  Every stage appends `%{stage, decision, us}` to `trace` (the `route_trace` of `ai_requests`). `reason` is the
  `ket-route-reason` header value: `alias`, `direct`, `rule:<rtr_id>`, `conversation`, `hook` or `debug`. `conversation`
  is the request's conversation (`Ket.AI.Conversations.open/2` plus `length`, with this request's changes applied),
  `cache_reset` `conversation_set_model` / `effort_change` when an override moves this conversation off its last
  target or effort, `bg_ctx` the ctx the `.background` conversation hooks get after the response (nil without one).

  Effective price `eff_price = price_input × (1 − hit × (1 − price_cache_read / price_input)) + price_output ×
  out_ratio` uses the per-target EWMAs of `Ket.AI.Router.Health` (out_ratio 0.25 before any data); a target without
  a catalog price counts as 1000 USD per million tokens, and one without a TTFT as 1 s.
  """
  alias Ket.AI.{
    Catalog,
    Conversations,
    Decide,
    Hooks,
    ParamMatrix,
    RequestPresets,
    RoutingRules,
    Snapshot,
    Transforms,
    Usage,
    Variants
  }

  alias Ket.AI.Router.Health
  alias Ket.Error

  @placeholder "$$ket:alias="
  @max_hops 3
  # resolveAlias runs per request, across every placeholder of every stage (04 §7.3b): a cap on the added latency
  @max_late_calls 8
  @max_chain 10
  @default_out_ratio 0.25
  @unknown_price 1.0e9
  @unknown_ttft 1000.0
  @sampling ~w(temperature top_p top_k seed frequency_penalty presence_penalty repetition_penalty min_p top_a)
  @apis %{
    oa_chat: "openai.chat",
    oa_resp: "openai.responses",
    an_msg: "anthropic.messages",
    gm_gen: "gemini.generate",
    oa_embed: "openai.embeddings",
    rerank: "ket.rerank",
    or_decision: "ket.decisions"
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
          conversation: map() | nil,
          conversation_hook_status: String.t(),
          cache_reset: String.t() | nil,
          bg_ctx: map() | nil,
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
          prefs: %{},
          conversation: nil,
          conversation_hook_status: "none",
          cache_reset: nil,
          bg_ctx: nil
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
    f = stage_flags(snap, input)
    conv = f.conv

    input =
      if needs_facts?(rules, f, input.req.model),
        do: Map.merge(input, %{facts: facts(input), user: user(input)}),
        else: Map.merge(input, %{facts: nil, user: nil})

    input =
      Map.put(input, :conversation, conv && Map.put(conv, :length, conv_length(input, conv)))

    st = initial_stage(input, pre, prefs)
    rescue? = rescue?(rules, f)

    with {:ok, st} <- timed("resolve", fn -> resolve_requested(snap, input, st, rescue?) end),
         {:ok, st} <- timed("rules", fn -> apply_rules(snap, input, rules, st) end),
         {:ok, st} <-
           timed("conversation", fn -> run_conversation(snap, input, f.conv_hook?, st) end),
         {:ok, st} <-
           timed("hook", fn -> run_hook(snap, %{input | conversation: st.conv}, f.hook?, st) end),
         {:ok, targets, st} <-
           Ket.Trace.span("ai.route.targets", fn -> order_all(snap, input, st) end) do
      {:ok, stage_result(snap, input, pre, st, targets, f.bg?)}
    end
  end

  # R-29 (04 §16.1): a script's own inference skips stages 3, 3b and 4 (no conversation, no AI script hooks), so a
  # hook that calls a model cannot re-enter itself; stage 4b (alias placeholders) still runs
  defp stage_flags(_snap, %{auth: %{origin: :script}}),
    do: %{hook?: false, conv: nil, conv_hook?: false, bg?: false}

  defp stage_flags(snap, input) do
    # 13 §15.1 `ai.hooks.check`: the deployment bitmap; no AI hook deployed is a skipped (zero-length) check
    hook? =
      Ket.Trace.span("ai.hooks.check", fn ->
        installed = Hooks.installed?(input.env_id)
        unless installed, do: Ket.Trace.set(%{"ket.skipped" => true})
        installed
      end)

    conv = open_conversation(snap, input)

    %{
      hook?: hook?,
      conv: conv,
      conv_hook?: conv != nil and Hooks.conversation?(input.env_id),
      bg?: conv != nil and Conversations.background?(input.env_id)
    }
  end

  defp needs_facts?(rules, f, model),
    do: rules != [] or f.hook? or model == "ket.auto" or f.conv_hook? or f.bg?

  # a conversation's model override or setModel may also route an unresolved name
  defp rescue?(rules, f) do
    rules != [] or f.hook? or f.conv_hook? or
      (f.conv != nil and f.conv.entry.model_override != nil)
  end

  defp initial_stage(input, pre, prefs) do
    %{
      model: input.req.model,
      reason: "alias",
      trace: pre.trace,
      params: %{},
      tags: %{},
      log_mode: pre.log_mode,
      abort: nil,
      hook_status: "none",
      ignored_effects: [],
      chain: chain_field(input.req.body),
      chain_kind: input.auth.kind,
      unresolved: nil,
      prefs: prefs,
      conv: input.conversation,
      conv_status: "none",
      cache_reset: nil,
      variants: pre.variants,
      preset_name: pre.preset && pre.preset.name,
      # stage 4b entries of the running stage, newest first (flushed after its own entry)
      late: [],
      late_calls: 0,
      late_facts: nil
    }
  end

  defp stage_result(snap, input, pre, st, targets, bg?) do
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
      conversation: st.conv,
      conversation_hook_status: st.conv_status,
      cache_reset: cache_reset(st, targets),
      bg_ctx: if(bg?, do: bg_ctx(snap, %{input | conversation: st.conv}, st)),
      body: input.req.body,
      variant: Variants.label(pre.variants),
      preset: pre.preset,
      guardrails: pre.guardrails
    })
  end

  # each 04 §7.1 stage is also a child span of `ai.route` (13 §15.1)
  defp timed(stage, fun) do
    t0 = System.monotonic_time(:microsecond)

    case Ket.Trace.span("ai.route." <> stage, fun) do
      {:ok, st, decision} ->
        {:ok, trace(st, stage, decision, System.monotonic_time(:microsecond) - t0)}

      {:error, _} = e ->
        e
    end
  end

  defp trace(st, stage, decision, us),
    do: %{
      st
      | trace: st.late ++ [%{stage: stage, decision: decision, us: us} | st.trace],
        late: []
    }

  # stage 1
  # a placeholder from the caller is honored only for a secret key (a script's ai.complete): a virtual-key caller's
  # `$$ket:alias=` is a plain alias lookup, never a resolveAlias run
  defp resolve_requested(snap, %{auth: %{kind: :sk}} = input, st, rescue?) do
    case late(snap, input, st, st.model) do
      {:ok, st, model} ->
        requested(snap, input, %{st | model: model}, model, rescue?)

      # an unknown alias is rescuable like a requested unknown alias (rules, hooks)
      {:error, %Error{code: :unknown_model} = e} when rescue? ->
        @placeholder <> a = st.model
        {:ok, Map.merge(st, %{model: a, targets: [], unresolved: e}), "unresolved: unknown_model"}

      {:error, e} ->
        {:error, e}
    end
  end

  defp resolve_requested(snap, input, st, rescue?),
    do: requested(snap, input, st, st.model, rescue?)

  defp requested(snap, input, st, model, rescue?) do
    case resolve(snap, input, model) do
      {:ok, name, targets, why} ->
        reason = if hd(targets)[:alias], do: "alias", else: "direct"
        {:ok, Map.merge(st, %{model: name, targets: targets, reason: reason}), why}

      # a rule or the hook may still route a name that does not resolve (`default -> ket.auto`, legacy names); the
      # original error stands when none does
      {:error, %Error{code: code} = e}
      when rescue? and code in [:unknown_model, :no_healthy_target, :model_not_allowed] ->
        {:ok, Map.merge(st, %{targets: [], unresolved: e}), "unresolved: #{code}"}

      {:error, e} ->
        {:error, unknown_variant(snap, input, st.model) || e}
    end
  end

  # {:ok, model name, targets, trace decision}; `kind` is the caller's key kind, `:sk` for admin-authored routes
  defp resolve(snap, input, name, kind \\ nil)

  defp resolve(snap, input, "ket.auto", kind) do
    {name, why} = auto(snap, input)

    case Snapshot.resolve(snap, name, kind || input.auth.kind) do
      {:ok, ts} -> {:ok, name, ts, why}
      e -> e
    end
  end

  # a placeholder no stage resolved (an OpenRouter models[] entry): the alias table only
  defp resolve(snap, input, @placeholder <> a, kind), do: resolve(snap, input, a, kind)

  defp resolve(snap, input, name, kind) do
    name = alias_slug(snap, name)

    case Snapshot.resolve(snap, name, kind || input.auth.kind) do
      {:ok, ts} -> {:ok, name || "default", ts, name || "default"}
      e -> e
    end
  end

  # an `mdl_` id names its alias
  defp alias_slug(snap, "mdl_" <> _ = id) do
    Enum.find_value(Map.get(snap, :aliases, %{}), id, fn {slug, a} -> if a.id == id, do: slug end)
  end

  defp alias_slug(_snap, name), do: name

  # ket.auto (04 §2.2, OD-63/64): smartDecide over the deciding set, `default` when there is no decision; the
  # pick is pinned per conversation for auto_pin_ttl_min (§8.4), refreshed on each use
  defp auto(snap, input) do
    conv = input[:conversation]
    now = System.os_time(:millisecond)
    set = snap |> Decide.deciding_set() |> Enum.map(&elem(&1, 0))

    case Conversations.pinned(conv, set, now) do
      nil ->
        {name, why} = decide_auto(snap, input)
        if conv && name in set, do: Conversations.persist(conv, Conversations.pin(name, now))
        {name, why}

      pinned ->
        Conversations.persist(conv, Conversations.pin(pinned, now))
        {pinned, "ket.auto:#{pinned} (pinned)"}
    end
  end

  defp decide_auto(snap, input) do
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
    # 13 §15.1: the rules' KEX comes compiled in the snapshot (`kex.compile` cached), then its variables and eval
    Ket.Trace.span("kex.compile", fn -> Ket.Trace.cache_hit("kex") end)
    ctx = Ket.Trace.span("kex.vars", fn -> rule_ctx(input, st, rules) end)

    case Ket.Trace.span("kex.eval", fn -> RoutingRules.match(rules, ctx) end) do
      nil ->
        {:ok, st, "no match"}

      %{action: %{"deny" => code} = a, id: id, name: name} ->
        {:error,
         Error.new(
           RoutingRules.deny_atom(code),
           a["message"] || "denied by routing rule #{name}",
           %{rule_id: id, own_message: is_binary(a["message"])}
         )}

      %{action: a, id: id} ->
        st = %{st | params: Map.merge(st.params, a["params"] || %{})}
        rule_route(snap, input, st, a["route"], id)
    end
  end

  defp rule_route(_snap, _input, st, nil, id),
    do: {:ok, %{st | reason: "rule:" <> id}, "#{id}: params"}

  defp rule_route(snap, input, st, route, id) do
    with {:ok, name, ts, _} <- resolve(snap, input, route, :sk) do
      {:ok, Map.merge(st, %{model: name, targets: ts, reason: "rule:" <> id}),
       "#{id}: route #{name}"}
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
        "kind" => to_string(Map.get(input.req, :kind, :chat)),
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
      "conversation" => rule_conversation(input[:conversation]),
      "spending" => nil,
      "flags" => flags(input, RoutingRules.flag_keys(rules))
    }
  end

  defp rule_conversation(nil), do: nil

  defp rule_conversation(c) do
    e = c.entry
    %{"length" => c.length, "tokens" => e.tokens_in + e.tokens_out + e.cache_read + e.cache_write}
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
    requested = if List.first(st.targets)[:alias], do: st.model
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

    # setModel from this sync hook also applies to this request when it picks nothing (03 §7); a pick drops the
    # ket.auto pin (04 §8.4)
    changes = Conversations.changes(out.effects, Map.get(snap, :aliases, %{}))

    changes = unpin(changes, out.pick, st.conv)
    st = conv_changes(st, changes)
    hook_pick(snap, input, st, out, changes)
  end

  defp unpin(changes, pick, conv) do
    if pick && conv && conv.entry.auto_pin,
      do: Map.put(changes, :auto_pin, nil),
      else: changes
  end

  defp hook_pick(snap, input, st, %{pick: nil}, %{model_override: m}) when is_binary(m) do
    case late_resolve(snap, input, st, m) do
      {:ok, st, name, ts} ->
        {:ok, Map.merge(st, %{model: name, targets: ts, reason: "conversation"}),
         "setModel #{name}"}

      {:error, e} ->
        {:ok, st, "setModel #{m} ignored: #{e.code}"}
    end
  end

  defp hook_pick(_snap, _input, st, %{pick: nil} = out, _changes),
    do: {:ok, st, "keep (#{out.status})"}

  defp hook_pick(snap, input, st, %{pick: [first | rest]}, _changes) do
    # an unknown alias in a placeholder pick fails the request (04 §7.3b); other names fail open as before
    with {:ok, st, name} <- late(snap, input, st, first) do
      {st, rest} = late_chain(snap, input, st, rest)

      case resolve(snap, input, name, :sk) do
        {:ok, name, ts, _} ->
          {:ok,
           Map.merge(st, %{
             model: name,
             targets: ts,
             reason: "hook",
             chain: rest,
             chain_kind: :sk
           }), "pick #{name}"}

        {:error, e} ->
          {:ok, st, "pick #{first} ignored: #{e.code}"}
      end
    end
  end

  # --- stage 4b -----------------------------------------------------------------------------------------------------

  # a placeholder becomes a concrete name, recorded as a `4b` entry after the running stage's; others pass unchanged
  defp late(snap, input, st, name) do
    case late_st(snap, input, st, name) do
      {:ok, st, name} -> {:ok, st, name}
      {:error, e, _st} -> {:error, e}
    end
  end

  # as late/4, the state (hook calls spent, facts) kept on errors too
  defp late_st(snap, input, st, @placeholder <> a) do
    t0 = System.monotonic_time(:microsecond)
    {input, st} = with_facts(input, st)

    case late_alias(snap, input, st, a, []) do
      {:ok, name, hops} ->
        entry = %{
          stage: "4b",
          decision: %{alias: a, hops: hops, model: name},
          us: System.monotonic_time(:microsecond) - t0
        }

        {:ok, %{st | late: [entry | st.late], late_calls: st.late_calls + length(hops)}, name}

      {:error, e, hops} ->
        {:error, e, %{st | late_calls: st.late_calls + length(hops)}}
    end
  end

  defp late_st(_snap, _input, st, name), do: {:ok, st, name}

  # late/4 then resolve/4: `{:ok, st, name, targets}`
  defp late_resolve(snap, input, st, name) do
    with {:ok, st, name} <- late(snap, input, st, name),
         {:ok, name, ts, _} <- resolve(snap, input, name, :sk),
         do: {:ok, st, name, ts}
  end

  # fallback chain entries: a placeholder that does not resolve is dropped, like any other unusable entry
  defp late_chain(snap, input, st, names) do
    {names, st} =
      names
      |> Enum.take(@max_chain)
      |> Enum.flat_map_reduce(st, fn n, st ->
        case late_st(snap, input, st, n) do
          {:ok, st, name} -> {[name], st}
          {:error, _, st} -> {[], st}
        end
      end)

    {st, names}
  end

  defp late_alias(snap, input, st, a, hops) do
    out =
      cond do
        st.late_calls + length(hops) >= @max_late_calls -> %{pick: nil, status: "budget"}
        Hooks.resolver?(input.env_id) -> Hooks.resolve_alias(snap, input, a)
        true -> %{pick: nil, status: "none"}
      end

    hops = hops ++ [%{alias: a, result: out.pick, status: out.status}]

    case out.pick do
      @placeholder <> _ when length(hops) > @max_hops -> {:error, alias_loop(hops), hops}
      @placeholder <> b -> late_alias(snap, input, st, b, hops)
      nil -> with {:error, e} <- late_table(snap, input, st, a, hops), do: {:error, e, hops}
      name -> {:ok, name, hops}
    end
  end

  defp alias_loop(hops),
    do:
      Error.new(
        :alias_loop,
        "ai.onRequest.resolveAlias chained more than #{@max_hops} alias placeholders from #{hd(hops).alias}",
        %{aliases: Enum.map(hops, & &1.alias)}
      )

  # no hook result: the env rules that read request.model (as stage 2 with this alias requested), else the table
  defp late_table(snap, input, st, a, hops) do
    rules = Enum.filter(Map.get(snap, :rules, []), &Map.get(&1, :model?, false))
    hit = rules != [] && RoutingRules.match(rules, rule_ctx(input, %{st | model: a}, rules))

    case hit do
      %{action: %{"deny" => code} = act, id: id, name: name} ->
        {:error,
         Error.new(
           RoutingRules.deny_atom(code),
           act["message"] || "denied by routing rule #{name}",
           %{rule_id: id, own_message: is_binary(act["message"])}
         )}

      %{action: %{"route" => route}} when is_binary(route) and route != "" ->
        {:ok, route, hops}

      _ ->
        known_alias(snap, a, hops)
    end
  end

  defp known_alias(snap, a, hops) do
    if Map.has_key?(Map.get(snap, :aliases, %{}), a),
      do: {:ok, a, hops},
      else:
        {:error,
         Error.new(:unknown_model, "unknown model alias #{inspect(a)} in #{@placeholder}#{a}")}
  end

  # the resolveAlias ctx is the AiRequestContext: build the facts the earlier stages skipped
  # (once per request: kept in `st.late_facts`)
  defp with_facts(input, st) do
    input = %{input | conversation: st.conv}

    cond do
      input.facts != nil or not Hooks.resolver?(input.env_id) ->
        {input, st}

      st.late_facts != nil ->
        {Map.merge(input, st.late_facts), st}

      true ->
        f = %{facts: facts(input), user: user(input)}
        {Map.merge(input, f), %{st | late_facts: f}}
    end
  end

  # stage 3
  defp run_conversation(_snap, %{conversation: nil}, _hook?, st), do: {:ok, st, "none"}

  defp run_conversation(snap, input, hook?, st) do
    {st, fired} =
      if hook? do
        requested = if List.first(st.targets)[:alias], do: st.model
        out = Hooks.conversation(snap, input, requested)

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
            tags: acc.tags,
            log_mode: acc.log_mode,
            abort: acc.abort,
            ignored_effects: acc.ignored,
            conv_status: out.status
          })

        changes = Conversations.changes(out.effects, Map.get(snap, :aliases, %{}))
        {conv_changes(st, changes), "hooks #{out.status}"}
      else
        {st, "no hook"}
      end

    e = st.conv.entry
    params = Map.merge(st.params, Hooks.params(input.req.format, e.params_override || %{}))
    decision = "#{st.conv.state}, #{fired}"

    {st, decision} =
      case e.model_override do
        nil ->
          {st, decision}

        m ->
          case late_resolve(snap, input, st, m) do
            {:ok, st, name, ts} ->
              {Map.merge(st, %{model: name, targets: ts, reason: "conversation"}),
               "#{decision}, override #{name}"}

            {:error, err} ->
              {st, "#{decision}, override #{m} ignored: #{err.code}"}
          end
      end

    # after the model override: the effort is clamped to the levels of the model actually called
    {:ok,
     %{st | params: Map.merge(params, effort(snap, input.req, st.targets, e.effort_override))},
     decision}
  end

  # persists a request's conversation changes and notes what moves the prompt cache
  defp conv_changes(st, changes) when changes == %{}, do: st
  defp conv_changes(%{conv: nil} = st, _changes), do: st

  defp conv_changes(st, changes) do
    before = st.conv.entry

    reset =
      cond do
        Map.get(changes, :model_override, before.model_override) != before.model_override ->
          "conversation_set_model"

        Map.get(changes, :effort_override, before.effort_override) != before.effort_override ->
          st.cache_reset || "effort_change"

        true ->
          st.cache_reset
      end

    %{st | conv: Conversations.persist(st.conv, changes), cache_reset: reset}
  end

  # a model override resets the prompt cache only when it moves the conversation off its last target
  defp cache_reset(%{conv: %{entry: %{last_target: last}}} = st, [t | _]) when last != nil do
    cond do
      st.cache_reset == nil and st.reason != "conversation" -> nil
      last != {t.provider.id, t.upstream_model} -> "conversation_set_model"
      st.cache_reset == "effort_change" -> "effort_change"
      true -> nil
    end
  end

  defp cache_reset(_st, _targets), do: nil

  defp bg_ctx(snap, input, st) do
    requested = if List.first(st.targets)[:alias], do: st.model
    Hooks.ctx(snap, input, requested, "ai.conversation.newMessage.background")
  end

  # the conversation's effort override as the ingress format's field, clamped to the first target's levels
  defp effort(_snap, _req, _targets, nil), do: %{}

  defp effort(snap, req, targets, level) do
    level = clamp(snap, targets, level)
    b = req.body || %{}

    case req.format do
      :oa_chat -> %{"reasoning_effort" => level}
      :oa_resp -> %{"reasoning" => Map.merge(obj(b["reasoning"]), %{"effort" => level})}
      :an_msg -> %{"output_config" => Map.merge(obj(b["output_config"]), %{"effort" => level})}
      # shortcut: Gemini bodies are forwarded unchanged; the thinkingConfig mapping comes with translation (#74)
      _ -> %{}
    end
  end

  defp obj(%{} = m), do: m
  defp obj(_), do: %{}

  # the catalog row's levels, else the param matrix's (`ParamMatrix.levels/3`); unknown levels keep the override
  defp clamp(snap, [t | _], level) do
    data =
      with %{data: d} <-
             Catalog.entry(t.provider, t.upstream_model, Map.get(snap, :overrides, %{})),
           do: d

    levels = ParamMatrix.levels(t.provider.api_type, t.upstream_model, data)

    with {:ok, e} <- ParamMatrix.effort(level),
         c when c != nil <- ParamMatrix.clamp_effort(e, levels),
         do: Atom.to_string(c),
         else: (_ -> level)
  end

  defp clamp(_snap, _targets, level), do: level

  # stages 5 to 7
  defp order_all(snap, input, st) do
    t0 = System.monotonic_time(:microsecond)
    needs = input.req |> needs() |> Map.merge(Variants.needs(st.variants))
    primary = select(snap, input.env_id, st.targets, st.prefs, needs)

    chain =
      if st.prefs["allow_fallbacks"] == false,
        do: [],
        else: chain_targets(snap, input, st, needs)

    targets = combine(st.prefs, primary, chain)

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
      [] when st.targets == [] and st.unresolved != nil -> {:error, st.unresolved}
      [] -> none_fit(snap, input, st, needs)
      ts -> {:ok, ts, st}
    end
  end

  # allow_fallbacks false: the providers of `order` (already narrowed to them), else the first target
  defp combine(prefs, primary, chain) do
    cond do
      prefs["allow_fallbacks"] != false -> dedupe(primary ++ chain)
      match?([_ | _], prefs["order"]) -> primary
      true -> Enum.take(primary, 1)
    end
  end

  defp none_fit(snap, input, st, needs) do
    if select(snap, input.env_id, st.targets, st.prefs, %{needs | est_tokens: 0}) != [],
      do:
        {:error,
         Error.new(
           :context_length_exceeded,
           "the request is larger than the context window of every target of #{st.model}"
         )},
      else: no_target(st)
  end

  defp no_target(st) do
    {:error,
     Error.new(
       :no_healthy_target,
       "no target of #{st.model} is healthy and matches this request (capabilities, context, provider preferences)"
     )}
  end

  defp chain_targets(snap, input, st, needs) do
    st.chain
    |> Enum.take(@max_chain)
    |> Enum.flat_map(fn name ->
      case resolve(snap, input, name, st.chain_kind) do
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
    |> then(fn cands ->
      fit = Enum.filter(cands, &(&1.factor > 0 and eligible?(&1, prefs, needs)))
      # targets that only middle-out (04 §25.3) makes fit serve when none fits as is
      if fit == [],
        do:
          Enum.filter(
            cands,
            &(&1.factor > 0 and eligible?(&1, prefs, Map.put(needs, :trim, true)))
          ),
        else: fit
    end)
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

  defp eligible?(%{t: t, data: d}, prefs, needs),
    do: provider_allowed?(t.provider, prefs) and model_allowed?(d, prefs, needs)

  defp provider_allowed?(p, prefs) do
    member?(prefs["only"], p, true) and not member?(prefs["ignore"], p, false) and
      (prefs["zdr"] != true or p.settings["zdr"] == true) and
      (prefs["data_collection"] != "deny" or p.settings["zdr"] == true or
         p.settings["no_train"] == true)
  end

  defp model_allowed?(d, prefs, needs) do
    within_price?(d, prefs["max_price"]) and capable?(d, needs, prefs["require_parameters"]) and
      fits_or_trims?(d, needs) and free?(d, needs)
  end

  defp fits_or_trims?(d, needs),
    do: fits?(d, needs.est_tokens) or (needs[:trim] == true and trims?(d, needs[:transforms]))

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

  # middle-out (04 §25.3) trims the prompt to the target's window after routing; an invalid list is the proxy's 400
  defp trims?(d, requested) do
    case Transforms.plan(requested, Transforms.limits(d, nil)) do
      {:ok, ts} -> List.keymember?(ts, "middle-out", 0)
      {:error, _} -> true
    end
  end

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

    if total <= 0, do: nil, else: draw(weighted, :rand.uniform() * total)
  end

  defp draw(weighted, r) do
    Enum.reduce_while(weighted, r, fn {_, w} = item, left ->
      if left <= w, do: {:halt, item}, else: {:cont, left - w}
    end)
    |> case do
      {_, _} = item -> item
      _ -> List.last(weighted)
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

  # --- conversation ---------------------------------------------------------------------------------------------------

  # count_tokens is not a message of the conversation
  defp open_conversation(_snap, %{req: %{op: :count_tokens}}), do: nil
  # conversations are chat-only (04 §24.1)
  defp open_conversation(_snap, %{req: %{kind: kind}}) when kind != :chat, do: nil

  defp open_conversation(snap, input) do
    {uid, _app, _anon} = user_ids(input)

    input.env_id
    |> Conversations.identify(
      input.req.format,
      input.req.body,
      input.headers,
      {uid, input.auth[:key_id]}
    )
    |> Conversations.open(store: store?(snap, input))
  end

  @doc """
  Whether this request's conversation is stored (owner item 3i): the env's "Store conversations", else a virtual
  key's `store_conversations` when set, then the `ket-store-conversation` header (`false` from any key, `true` only
  from an `sk` key: an end user must not turn on history an admin turned off).
  """
  @spec store?(map(), map()) :: boolean()
  def store?(snap, input) do
    base =
      case input.auth do
        %{kind: :vk, vk: %{store_conversations: v}} when is_boolean(v) -> v
        _ -> Map.get(snap, :store_conversations, true)
      end

    case input.headers |> header("ket-store-conversation") |> flag() do
      false -> false
      true when input.auth.kind == :sk -> true
      _ -> base
    end
  end

  defp flag(v) when is_binary(v) do
    case String.downcase(String.trim(v)) do
      f when f in ["false", "0", "off", "no"] -> false
      t when t in ["true", "1", "on", "yes"] -> true
      _ -> nil
    end
  end

  defp flag(_), do: nil

  # messages in the conversation as of this request (§9.3): the request's messages[] for stateless APIs, the stored
  # count plus this input for a stateful Responses request (previous_response_id)
  defp conv_length(input, conv) do
    b = input.req.body || %{}
    n = if input.facts, do: input.facts.messages_length, else: length(messages(b))

    if is_binary(b["previous_response_id"]), do: conv.entry.messages + max(n, 1), else: n
  end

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
      # shortcut: the estimate is raw body bytes / 4, so inline base64 images would fail every window; image requests
      # skip the context filter until the estimate counts text only
      est_tokens: if(images?(b), do: 0, else: req.est_input_tokens),
      transforms: b["transforms"]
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
  defp messages(%{"contents" => m}) when is_list(m), do: m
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
            "reasoningEffort" => b["reasoning_effort"] || dig(b, ["reasoning", "effort"]),
            "tools" => if(is_list(b["tools"]), do: length(b["tools"]), else: 0),
            "stream" => req.stream
          },
          fn {_, v} -> is_nil(v) or v == :null end
        ),
      properties: properties(input.headers, b),
      client: header(input.headers, "ket-client")
    }
  end

  # get_in that tolerates untrusted shapes (a string or list where a map is expected)
  defp dig(v, []), do: v
  defp dig(%{} = m, [k | rest]), do: dig(Map.get(m, k), rest)
  defp dig(_, _), do: nil

  defp gemini_body(%{format: :gm_gen, raw: raw}) do
    case Usage.decode(raw) do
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

  # the other kinds' prompt text (04 §24.1): embedding input, rerank query, decision state
  defp last_user(:oa_embed, %{"input" => s}, _msgs) when is_binary(s), do: s
  defp last_user(:oa_embed, %{"input" => [s | _]}, _msgs) when is_binary(s), do: s
  defp last_user(:rerank, %{"query" => s}, _msgs) when is_binary(s), do: s
  defp last_user(:or_decision, %{"state" => s}, _msgs) when is_binary(s), do: s

  defp last_user(:or_decision, %{"state" => items}, _msgs) when is_list(items),
    do:
      items
      |> Enum.flat_map(fn
        s when is_binary(s) -> [s]
        %{"type" => "text", "text" => s} when is_binary(s) -> [s]
        _ -> []
      end)
      |> Enum.join("\n")

  defp last_user(_format, _b, msgs), do: Hooks.last_user_message(msgs)

  # ket-properties (JSON object ≤ 4 KB) over OpenAI `metadata` (string map)
  defp properties(headers, b) do
    from_header =
      case header(headers, "ket-properties") do
        h when is_binary(h) and byte_size(h) <= 4096 ->
          case Usage.decode(h) do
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
    {id, app, anon} = user_ids(input)
    if id, do: profile(input, id, app, anon)
  end

  # the derived usr_ id, the app user id and the anonymous id of a request (no profile read)
  defp user_ids(input) do
    b = input.req.body || %{}
    h = input.headers

    app =
      valid_id(header(h, "ket-user-id")) || valid_id(b["user"]) ||
        valid_id(b["safety_identifier"]) ||
        valid_id(dig(b, ["metadata", "user_id"]))

    anon = valid_id(header(h, "ket-anonymous-id"))

    id =
      cond do
        app -> Ket.ID.derive_user(input.env_id, :app_user, app)
        anon -> Ket.ID.derive_user(input.env_id, :anonymous, anon)
        true -> nil
      end

    {id, app, anon}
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
