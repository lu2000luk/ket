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
  profile cache with a 5 ms wait, `propsLoaded`), `client`, `conversation` (null until #78), `spending` (zeros until
  #79) and `virtualKey` (null until #82).

  The result (`ModelPick`) is an alias slug, an `mdl_` id, `<provider>/<model>`, `raw:<provider>/<model>`, a
  ModelRef object, `{"model": …}`, `{"chain": […]}` or a list of those: the first is the pick, the rest a fallback
  chain. Effects: `ai.set_params` (camelCase `temperature`, `maxTokens`, `reasoningEffort` mapped to the ingress
  format's names), `ai.tag`, `ai.set_log_mode`, `ai.set_abort_behavior`; the `ai.conversation.*` effects wait for
  conversation state (#78) and are reported as `ignored`.
  """
  alias Ket.Scripts.Dispatch
  alias Ket.Scripts.Dispatch.Registry

  @hook "ai.onRequest.initialPickModel"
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
  Runs the hook for one request. `input` is the router's (`env_id`, `rid`, `facts`, `user`, `headers`, `auth`),
  `requested` the alias slug resolved so far (nil for a direct model). `{pick, effects, status}` with status `none`
  (no handler), `ok`, or the first failed handler's status (`timeout`, `error`, `circuit_open`, ...).
  """
  @spec initial_pick(map(), map(), String.t() | nil) :: outcome()
  def initial_pick(snap, input, requested) do
    ctx_fun = fn -> ctx(snap, input, requested) end

    opts = [
      trigger_id: input.rid,
      request_id: input.rid,
      user: input.user && input.user["id"]
    ]

    case Dispatch.run(input.env_id, @hook, ctx_fun, opts) do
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
  def ctx(snap, input, requested) do
    f = input.facts
    needs_messages? = Enum.any?(Registry.handlers(input.env_id, @hook), &(&1[:needs] != nil))
    models = model_refs(snap)

    %{
      "request" => %{
        "id" => input.rid,
        "api" => f.api,
        "kind" => "chat",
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
      "conversation" => nil,
      "spending" => %{"day" => zero(), "month" => zero()},
      "virtualKey" => nil
    }
  end

  defp zero, do: %{"requests" => 0, "tokens" => 0, "costMicros" => 0}

  @doc """
  Every mapped or reserved alias of `snap` as a script-API ModelRef: `alias`, `id` (`mdl_…`, or the slug for a
  reserved alias not stored yet), `provider` and `apiType` / `model` of its first target, `usageDescription`,
  `tags`, `contextWindow` and `pricing`.
  """
  @spec model_refs(map()) :: [map()]
  def model_refs(snap) do
    by_id = Map.new(Map.values(snap.providers), &{&1.id, &1})

    for {slug, a} <- Enum.sort(Map.get(snap, :aliases, %{})) do
      t = first_target(a.mapping)
      p = t && by_id[t["provider_id"]]
      data = p && entry_data(Ket.AI.Catalog.entry(p, t["upstream_model"], snap.overrides))

      %{
        "alias" => slug,
        "id" => a.id || slug,
        "provider" => p && p.slug,
        "apiType" => p && to_string(p.api_type),
        "model" => t && t["upstream_model"],
        "usageDescription" => a.usage_description,
        "tags" => a.tags || [],
        "contextWindow" => (data && data["context_window"]) || 0,
        "pricing" => %{
          "inputPerMTokMicros" => (data && data["price_input"]) || 0,
          "outputPerMTokMicros" => (data && data["price_output"]) || 0
        }
      }
    end
  end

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

  # shortcut: conversation effects need the conversation state of #78; until then they are reported, not applied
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
