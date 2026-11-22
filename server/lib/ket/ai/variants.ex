defmodule Ket.AI.Variants do
  @moduledoc """
  Model variant suffixes (04 §25.1), parsed by `Ket.AI.Router` before stage 1 and recorded as the request's
  `variant`: any model slug or alias may end in `:nitro` (sort targets by throughput), `:floor` (by effective price),
  `:free` (only targets whose catalog price is 0), `:online` (the `web` plugin), `:thinking` (reasoning on at the
  model's default effort) or `:extended` (the larger-context targets first, as the §7.7 context fallback). They
  compose (`m:online:nitro`). A name that resolves as written is never split, so upstream names with colons
  (`ollama/llama3:8b`, OpenRouter's own `x:free`) keep working.

  `:nitro` and `:floor` set `provider.sort` in the body (so an OpenRouter target that forwards `provider{}` sorts the
  same way), `:online` adds `{"id": "web"}` to `plugins`. shortcut: Ket runs no web search of its own until #163;
  until then only OpenRouter targets search (natively) and other providers never see `plugins`.
  """
  alias Ket.Error

  @known ~w(nitro floor free online thinking extended)
  # Anthropic thinking budgets by effort (budget_tokens ≥ 1024 and below max_tokens)
  @budgets %{"minimal" => 1024, "low" => 2048, "medium" => 8192, "high" => 16_384}

  @doc "The variant suffixes."
  def known, do: @known

  @doc """
  Peels known suffixes off the right of `name`: `{base, variants}` (written order, no duplicates). `":nitro"` is the
  default model with `:nitro`; a bare `"nitro"` is a name.
  """
  @spec split(String.t() | nil) :: {String.t() | nil, [String.t()]}
  def split(name) when is_binary(name) do
    {vs, base} = name |> String.split(":") |> Enum.reverse() |> Enum.split_while(&(&1 in @known))

    case base do
      [] -> {name, []}
      _ -> {base |> Enum.reverse() |> Enum.join(":"), vs |> Enum.reverse() |> Enum.uniq()}
    end
  end

  def split(name), do: {name, []}

  @doc "The `variant` value of a request (`\"online:nitro\"`), nil without variants."
  @spec label([String.t()]) :: String.t() | nil
  def label([]), do: nil
  def label(vs), do: Enum.join(vs, ":")

  @doc "The error for an unknown suffix after a model that resolves."
  @spec unknown(String.t()) :: Error.t()
  def unknown(suffix),
    do:
      Error.new(
        :invalid_model_variant,
        "unknown model variant :#{suffix} (variants are #{Enum.map_join(@known, ", ", &(":" <> &1))})",
        %{variant: suffix, known: @known}
      )

  @doc "The request body with the body-level effects of `vs` (`provider.sort`, the web plugin)."
  @spec body(map() | nil, [String.t()]) :: map() | nil
  def body(body, vs) when is_map(body), do: Enum.reduce(vs, body, &apply_body/2)
  def body(body, _vs), do: body

  defp apply_body("nitro", b), do: sort(b, "throughput")
  defp apply_body("floor", b), do: sort(b, "price")

  defp apply_body("online", b) do
    plugins = if is_list(b["plugins"]), do: b["plugins"], else: []

    if Enum.any?(plugins, &(is_map(&1) and &1["id"] == "web")),
      do: b,
      else: Map.put(b, "plugins", plugins ++ [%{"id" => "web"}])
  end

  defp apply_body(_, b), do: b

  defp sort(b, how) do
    prefs = if is_map(b["provider"]), do: b["provider"], else: %{}
    Map.put(b, "provider", Map.put(prefs, "sort", how))
  end

  @doc "The target-filter needs of `vs` (merged into `Ket.AI.Router`'s request needs)."
  @spec needs([String.t()]) :: map()
  def needs(vs),
    do: %{free: "free" in vs, reasoning: "thinking" in vs, extended: "extended" in vs}

  @doc """
  The request fields `:thinking` sets for target `t` (catalog `data`) in ingress `format`, under the client's body:
  OpenRouter `reasoning: {enabled: true}` (its default effort), OpenAI `reasoning_effort` / Responses
  `reasoning.effort` at the model's default effort (`medium`, else the catalog's first `effort_levels` entry), and
  Anthropic `thinking` with a budget for that effort below the body's `max_tokens` (none when `max_tokens` ≤ 1024).
  shortcut: Gemini bodies are forwarded unchanged (§19 L1), so `:thinking` only filters their targets.
  """
  @spec thinking(atom(), map(), map() | nil, map() | nil) :: map()
  def thinking(format, t, data, body) do
    effort = effort(data)

    case {format, t.provider.api_type} do
      {f, :openrouter} when f in [:oa_chat, :oa_resp] -> %{"reasoning" => %{"enabled" => true}}
      {:oa_chat, _} -> %{"reasoning_effort" => effort}
      {:oa_resp, _} -> %{"reasoning" => %{"effort" => effort}}
      {:an_msg, _} -> anthropic(effort, body)
      _ -> %{}
    end
  end

  defp effort(%{"effort_levels" => [_ | _] = levels}),
    do: if("medium" in levels, do: "medium", else: hd(levels))

  defp effort(_), do: "medium"

  defp anthropic(effort, body) do
    budget = Map.get(@budgets, effort, 8192)

    budget =
      case body do
        %{"max_tokens" => max} when is_integer(max) -> min(budget, max - 1)
        _ -> budget
      end

    if budget >= 1024,
      do: %{"thinking" => %{"type" => "enabled", "budget_tokens" => budget}},
      else: %{}
  end
end
