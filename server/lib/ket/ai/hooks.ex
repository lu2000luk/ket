defmodule Ket.AI.Hooks do
  @moduledoc """
  The AI request hooks on the routing path (04 §7.3): `initial_pick/3` runs `ai.onRequest.initialPickModel`
  through `Ket.Scripts.Dispatch` (sync, fail-open; only when the environment has a handler: no ctx is built
  otherwise) and returns the pick and the effects; `apply_effects/3` folds the request effects into the routing
  state.

  The ctx is the script API's `AiRequestContext` (03 §7), built from what the proxy already holds: `request`
  (`api`, `kind`, `rawModel`, `lastUserMessage` (4 KB), `params`, `hasImages`, `metadata`, `estimatedInputTokens`;
  `messages` only when a handler declares `needs: ["messages"]`, else `[]`), `requestedModel` (the resolved alias's
  ModelRef, null for a direct model), `models` (every alias of the environment as a ModelRef, for `ctx.models`),
  `user` (null without a user id; `id` derived from `ket-user-id` / `ket-anonymous-id`, `props` from the shard
  profile cache with a 5 ms wait, `propsLoaded`), `client`, `conversation` (`Ket.AI.Conversations.view/3`, null
  without one), `spending` (zeros until #79) and `virtualKey` (null until #82). `conversation/3` runs the sync
  `ai.conversation.started` / `newMessage` hooks with the same ctx (ConversationContext).

  The result (`ModelPick`) is an alias slug, an `mdl_` id, `<provider>/<model>`, `raw:<provider>/<model>`, an alias
  placeholder `$$ket:alias=<alias>` (the `id` of a ModelRef, R-27: kept as is, resolved by the router's stage 4b), a
  ModelRef object, `{"model": …}`, `{"chain": […]}` or a list of those: the first is the pick, the rest a fallback
  chain. `resolve_alias/3` runs `ai.onRequest.resolveAlias` (stage 4b, 04 §7.3b) for one placeholder's alias. Effects: `ai.set_params` (camelCase `temperature`, `maxTokens`, `reasoningEffort` mapped to the ingress
  format's names), `ai.tag`, `ai.set_log_mode`, `ai.set_abort_behavior`; the `ai.conversation.*` effects are the
  router's (`Ket.AI.Conversations.changes/2`).
  """
  alias Ket.AI.{Catalog, Conversations}
  alias Ket.Scripts.Dispatch
  alias Ket.Scripts.Dispatch.Registry

  @hook "ai.onRequest.initialPickModel"
  @resolve_hook "ai.onRequest.resolveAlias"
  @placeholder "$$ket:alias="
  @last_user_max 4096
  @messages_max 20

  @type outcome :: %{
          pick: [term()] | nil,
          effects: [map()],
          status: String.t()
        }

  @doc "Whether `env_id` has an `initialPickModel` handler (no ctx is built otherwise)."
  @spec installed?(String.t()) :: boolean()
  def installed?(env_id), do: Registry.handlers(env_id, @hook) != []

  @doc """
  Runs the hook for one request. `input` is the router's (`env_id`, `rid`, `facts`, `user`, `headers`, `auth`,
  `conversation`), `requested` the alias slug resolved so far (nil for a direct model). `{pick, effects, status}` with
  status `none` (no handler), `ok`, or the first failed handler's status (`timeout`, `error`, `circuit_open`, ...).
  """
  @spec initial_pick(map(), map(), String.t() | nil) :: outcome()
  def initial_pick(snap, input, requested) do
    run(input, @hook, fn -> ctx(snap, input, requested) end, [])
  end

  @doc "Whether `env_id` has an `ai.onRequest.resolveAlias` handler."
  @spec resolver?(String.t()) :: boolean()
  def resolver?(env_id), do: Registry.handlers(env_id, @resolve_hook) != []

  @doc """
  Runs `ai.onRequest.resolveAlias` (stage 4b, 04 §7.3b) for `alias`: the AiRequestContext plus `alias`, with
  `requestedModel` that alias's ModelRef. `%{pick, status}`: `pick` is the first defined result as one name (a
  placeholder for another alias, `<provider>/<model>` for a raw ModelRef, or an alias slug), nil for none (fail-open).
  """
  @spec resolve_alias(map(), map(), String.t()) :: %{pick: String.t() | nil, status: String.t()}
  def resolve_alias(snap, input, alias) do
    out = run(input, @resolve_hook, fn -> resolve_ctx(snap, input, alias) end, [])
    %{pick: out.pick && hd(out.pick), status: out.status}
  end

  defp resolve_ctx(snap, input, alias),
    do: snap |> ctx(input, alias, @resolve_hook) |> Map.put("alias", alias)

  @doc "The placeholder a ModelRef carries as its `id` for `alias` (R-27)."
  @spec placeholder(String.t()) :: String.t()
  def placeholder(alias), do: @placeholder <> alias

  @conversation_hooks ["ai.conversation.started", "ai.conversation.newMessage"]

  @doc "Whether `env_id` has a sync conversation hook (`started` or `newMessage`)."
  @spec conversation?(String.t()) :: boolean()
  def conversation?(env_id),
    do: Enum.any?(@conversation_hooks, &(Registry.handlers(env_id, &1) != []))

  @doc """
  The sync conversation hooks of stage 3 (04 §7.1, §9.3): `ai.conversation.started` for a new conversation, then
  `ai.conversation.newMessage`, each with the ConversationContext; a handler's `setModel` / effort effects show in
  the next handler's `ctx.conversation` (`fanout: :chain`). Effects of both, in order; the status of the first
  failure (fail-open).
  """
  @spec conversation(map(), map(), String.t() | nil) :: outcome()
  def conversation(snap, input, requested) do
    conv = input.conversation
    hooks = if conv.state == "new", do: @conversation_hooks, else: tl(@conversation_hooks)

    Enum.reduce(hooks, %{pick: nil, effects: [], status: "none"}, fn hook, acc ->
      prior = Conversations.changes(acc.effects, Map.get(snap, :aliases, %{}))

      input = %{
        input
        | conversation: %{conv | entry: Conversations.put_changes(conv.entry, prior)}
      }

      chain = fn ctx, _result, effects -> chain_conversation(ctx, effects, snap) end
      out = run(input, hook, fn -> ctx(snap, input, requested, hook) end, chain: chain)

      %{
        acc
        | effects: acc.effects ++ out.effects,
          status:
            if(acc.status not in ["none", "ok"] or out.status == "none",
              do: acc.status,
              else: out.status
            )
      }
    end)
  end

  defp chain_conversation(%{"conversation" => %{} = c} = ctx, effects, snap) do
    ch = Conversations.changes(effects, Map.get(snap, :aliases, %{}))

    c =
      c
      |> then(
        &if(Map.has_key?(ch, :model_override),
          do: Map.put(&1, "model", ref_view(ch.model_override, ctx["models"])),
          else: &1
        )
      )
      |> then(
        &if(Map.has_key?(ch, :effort_override),
          do: Map.put(&1, "reasoningEffort", ch.effort_override),
          else: &1
        )
      )

    %{ctx | "conversation" => c}
  end

  defp chain_conversation(ctx, _effects, _snap), do: ctx

  defp ref_view(nil, _models), do: nil

  defp ref_view(ref, models),
    do: Enum.find(models || [], &(ref in [&1["alias"], &1["id"], &1["resolvedId"]]))

  defp run(input, hook, ctx_fun, extra) do
    opts =
      [
        trigger_id: input.rid,
        request_id: input.rid,
        user: input.user && input.user["id"]
      ] ++ extra

    case Dispatch.run(input.env_id, hook, ctx_fun, opts) do
      :none ->
        %{pick: nil, effects: [], status: "none"}

      {:ok, %{results: results, effects: effects} = out} ->
        %{
          pick: pick(results),
          effects: effects,
          status: status(Map.get(out, :failures, []))
        }

      {:error, %{details: %{status: s}}} ->
        %{pick: nil, effects: [], status: to_string(s)}

      _ ->
        %{pick: nil, effects: [], status: "error"}
    end
  end

  defp status([]), do: "ok"
  defp status([%{status: s} | _]), do: to_string(s)

  # the first defined result; a list or a chain is the fallback order
  defp pick([r | _]), do: names(r)
  defp pick(_), do: nil

  defp names(list) when is_list(list), do: list |> Enum.flat_map(&names/1) |> nonempty()
  defp names(%{"chain" => chain}) when is_list(chain), do: names(chain)
  # a ModelRef's placeholder id stays late-bound (R-27): stage 4b resolves it
  defp names(%{"id" => @placeholder <> a = id}) when a != "", do: [id]
  defp names(%{"alias" => a}) when is_binary(a) and a != "", do: [a]
  defp names(%{"id" => "raw:" <> direct}), do: [direct]
  defp names(%{"id" => "mdl_" <> _ = id}), do: [id]
  defp names(%{"model" => m}) when is_binary(m) and m != "", do: [m]
  defp names("raw:" <> direct), do: [direct]
  defp names(s) when is_binary(s) and s != "", do: [s]
  defp names(_), do: []

  defp nonempty([]), do: nil
  defp nonempty(l), do: l

  # --- ctx ----------------------------------------------------------------------------------------------------------

  @doc false
  def ctx(snap, input, requested, hook \\ @hook) do
    f = input.facts
    needs_messages? = Enum.any?(Registry.handlers(input.env_id, hook), &(&1[:needs] != nil))
    models = model_refs(snap)

    %{
      "request" => %{
        "id" => input.rid,
        "api" => f.api,
        "kind" => to_string(Map.get(input.req, :kind, :chat)),
        "rawModel" => f.model || "",
        "messages" => if(needs_messages?, do: Enum.take(f.messages, -@messages_max), else: []),
        "lastUserMessage" => f.last_user_message,
        "params" => f.params,
        "hasImages" => f.has_images,
        "metadata" => f.properties,
        "estimatedInputTokens" => f.est_input_tokens
      },
      "requestedModel" => requested && Enum.find(models, &(&1["alias"] == requested)),
      "models" => models,
      "user" => input.user,
      "client" => f.client,
      "conversation" => Conversations.view(Map.get(input, :conversation), models),
      "spending" => spending(),
      "virtualKey" => nil
    }
  end

  @doc "`ctx.spending` until the spend counters exist (#79): zeros."
  # shortcut: env spending is zeros until #79 brings the counters; read them here then
  def spending, do: %{"day" => zero(), "month" => zero()}

  defp zero,
    do: %{
      "requests" => 0,
      "tokens" => 0,
      "inputTokens" => 0,
      "outputTokens" => 0,
      "cacheReadTokens" => 0,
      "cacheWriteTokens" => 0,
      "costMicros" => 0
    }

  @doc """
  Every mapped or reserved alias of `snap` as a script-API ModelRef: `alias`, `id` (the placeholder
  `$$ket:alias=<alias>`, R-27), `resolvedId` (`mdl_…`, or the slug for a reserved alias not stored yet;
  informational), `provider` and `apiType` / `model` of its first target, `usageDescription`, `tags`,
  `contextWindow` and `pricing`.
  """
  @spec model_refs(map()) :: [map()]
  def model_refs(snap) do
    by_id = Map.new(Map.values(snap.providers), &{&1.id, &1})

    for {slug, a} <- Enum.sort(Map.get(snap, :aliases, %{})),
        do: model_ref(slug, a, by_id, snap.overrides)
  end

  defp model_ref(slug, a, by_id, overrides) do
    t = first_target(a.mapping)
    p = t && by_id[t["provider_id"]]
    data = (p && entry_data(Catalog.entry(p, t["upstream_model"], overrides))) || %{}

    %{
      "alias" => slug,
      "id" => placeholder(slug),
      "resolvedId" => a.id || slug,
      "usageDescription" => a.usage_description,
      "tags" => a.tags || [],
      "contextWindow" => data["context_window"] || 0,
      "pricing" => %{
        "inputPerMTokMicros" => data["price_input"] || 0,
        "outputPerMTokMicros" => data["price_output"] || 0
      }
    }
    |> Map.merge(provider_fields(p, t))
  end

  # `p` is only set when the alias has a first target `t`
  defp provider_fields(nil, t),
    do: %{"provider" => nil, "apiType" => nil, "model" => t && t["upstream_model"]}

  defp provider_fields(p, t),
    do: %{
      "provider" => p.slug,
      "apiType" => to_string(p.api_type),
      "model" => t["upstream_model"]
    }

  defp first_target(%{targets: [t | _]}), do: t
  defp first_target(_), do: nil

  defp entry_data(%{data: d}), do: d
  defp entry_data(_), do: nil

  @doc "The last user message text of decoded `messages` (OpenAI / Anthropic shapes), at most 4 KB."
  @spec last_user_message([map()]) :: String.t() | nil
  def last_user_message(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find(&(is_map(&1) and &1["role"] == "user"))
    |> case do
      nil -> nil
      m -> m |> Map.get("content") |> text() |> truncate()
    end
  end

  defp text(s) when is_binary(s), do: s

  defp text(parts) when is_list(parts),
    do:
      parts
      |> Enum.flat_map(fn
        %{"text" => t} when is_binary(t) -> [t]
        _ -> []
      end)
      |> Enum.join("\n")

  defp text(_), do: ""

  defp truncate(s) when byte_size(s) <= @last_user_max, do: s

  defp truncate(s) do
    cut = binary_part(s, 0, @last_user_max)
    # never split a UTF-8 sequence
    if String.valid?(cut), do: cut, else: String.slice(cut, 0, String.length(cut) - 1)
  end

  # --- effects ------------------------------------------------------------------------------------------------------

  @doc """
  Folds the request effects into `acc` (`params`, `tags`, `log_mode`, `abort`, `ignored`) for ingress `format`.
  """
  @spec apply_effects([map()], atom(), map()) :: map()
  def apply_effects(effects, format, acc) do
    Enum.reduce(effects, acc, fn e, acc -> effect(e["t"], e, format, acc) end)
  end

  # a hook may tag with any JSON value; maps and lists have no String.Chars
  defp tag_value(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_atom(v),
    do: to_string(v)

  defp tag_value(v), do: Jason.encode!(v)

  defp effect("ai.set_params", e, format, acc) do
    p = e["params"] || e["v"] || %{}
    %{acc | params: Map.merge(acc.params, params(format, p))}
  end

  defp effect("ai.tag", %{"key" => k, "value" => v}, _f, acc) when is_binary(k),
    do: %{acc | tags: Map.put(acc.tags, k, tag_value(v))}

  defp effect("ai.tag", %{"v" => %{} = m}, _f, acc),
    do: %{acc | tags: Map.merge(acc.tags, Map.new(m, fn {k, v} -> {k, tag_value(v)} end))}

  defp effect("ai.set_log_mode", e, _f, acc) do
    case e["mode"] || e["v"] do
      m when m in ["none", "metadata", "full"] -> %{acc | log_mode: m}
      _ -> acc
    end
  end

  defp effect("ai.set_abort_behavior", e, _f, acc) do
    case e["v"] || e["behavior"] do
      "cancel" -> %{acc | abort: :cancel}
      "drain" -> %{acc | abort: :drain}
      _ -> acc
    end
  end

  # conversation effects are applied by the router through Ket.AI.Conversations.changes/2
  defp effect("ai.conversation." <> _, _e, _f, acc), do: acc
  defp effect(t, _e, _f, acc) when is_binary(t), do: %{acc | ignored: acc.ignored ++ [t]}
  defp effect(_, _e, _f, acc), do: acc

  @doc "Script `setParams` names (03 §7) as the ingress format's body fields."
  @spec params(atom(), map()) :: map()
  def params(format, p) when is_map(p) do
    Enum.reduce(p, %{}, fn {k, v}, acc ->
      case field(format, k) do
        nil -> acc
        f -> Map.put(acc, f, v)
      end
    end)
  end

  def params(_format, _p), do: %{}

  defp field(_, "temperature"), do: "temperature"
  defp field(f, "maxTokens") when f in [:oa_chat, :an_msg], do: "max_tokens"
  defp field(:oa_resp, "maxTokens"), do: "max_output_tokens"
  defp field(:oa_chat, "reasoningEffort"), do: "reasoning_effort"
  defp field(_, _), do: nil
end
