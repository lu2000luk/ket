defmodule Ket.AI.PromptCache do
  @moduledoc """
  Provider prompt-cache markers (04 §8.2, §8.3) and the per-node cache table the caching features share.

  Same-format passthrough forwards markers byte for byte (Anthropic block and top-level `cache_control`, OpenAI
  `prompt_cache_*`, Gemini `cachedContent`). The one passthrough edit is OpenRouter's content-part `cache_control`
  extension sent to an `openai` apiType target (`for_openai/2`): removed (OpenAI caches automatically), or turned into
  `prompt_cache_breakpoint{ttl}` for models listed in the provider's `settings.prompt_cache_breakpoint_models`.

  The translation helpers (`to_anthropic/1`, `strip/1`, `last_marker/1`, `reject_cached_content/2`) implement the
  rest of the §8.3 matrix on decoded bodies for the translator (#74). TTLs: OA `30m` ↔ AN default (5 min), OA `12h`
  ↔ AN `1h`. Anthropic takes at most 4 breakpoints: `to_anthropic/1` keeps the last 4 in prefix order (tools,
  system, messages) and returns a warning.

  The table (`cache/0`, a Cachex) holds the sticky-routing warm set (`Ket.AI.Router.Sticky`) and the Gemini explicit cache names (`Ket.AI.Adapter.Google.CacheManager`). It runs in
  the `ai` role, beside `rpm_cache/0` (per-key request rates); without it every lookup misses.
  """
  import Cachex.Spec, only: [hook: 1]

  alias Ket.Error

  @cache :ket_ai_prompt_cache
  @max_entries 200_000
  @max_breakpoints 4
  @rpm :ket_ai_prompt_rpm
  @max_rpm 50_000
  @conversations :ket_ai_conversations_mem
  @max_conversations 100_000

  @doc false
  # per-key request rates live apart so client-chosen keys cannot evict warm keys or Gemini cache names
  def child_spec(:rpm),
    do:
      Supervisor.child_spec(
        {Cachex,
         [@rpm, [hooks: [hook(module: Cachex.Limit.Scheduled, args: {@max_rpm, [], []})]]]},
        id: @rpm
      )

  # unstored conversations (`Ket.AI.Conversations`, storage off): client-chosen keys, so apart from the warm set too
  def child_spec(:conversations),
    do:
      Supervisor.child_spec(
        {Cachex,
         [
           @conversations,
           [hooks: [hook(module: Cachex.Limit.Scheduled, args: {@max_conversations, [], []})]]
         ]},
        id: @conversations
      )

  def child_spec(_),
    do:
      Supervisor.child_spec(
        {Cachex,
         [@cache, [hooks: [hook(module: Cachex.Limit.Scheduled, args: {@max_entries, [], []})]]]},
        id: @cache
      )

  @doc "The shared Cachex name."
  def cache, do: @cache

  @doc "The Cachex of unstored conversations' entries (`Ket.AI.Conversations`, \"Store conversations\" off)."
  def conversations, do: @conversations

  @doc "The Cachex of per-key request rates (`Ket.AI.Router.Sticky`)."
  def rpm_cache, do: @rpm

  @doc "Whether the raw body may carry a marker (a byte test that skips the decode walk)."
  @spec markers?(binary()) :: boolean()
  def markers?(raw),
    do: :binary.match(raw, ["\"cache_control\"", "\"prompt_cache_breakpoint\""]) != :nomatch

  @doc """
  Content-part `cache_control` for an `openai` apiType target (§8.3 row 1): removed, or with `explicit` turned into
  `prompt_cache_breakpoint{ttl}` (`30m`, `12h` for an AN `1h`). A top-level `cache_control` is removed.
  """
  @spec for_openai(map(), boolean()) :: map()
  def for_openai(body, explicit) do
    {body, _} =
      walk(Map.delete(body, "cache_control"), nil, fn part, acc ->
        case Map.pop(part, "cache_control") do
          {nil, part} ->
            {part, acc}

          {cc, part} when explicit ->
            {Map.put_new(part, "prompt_cache_breakpoint", %{"ttl" => oa_ttl(ttl(cc))}), acc}

          {_cc, part} ->
            {part, acc}
        end
      end)

    body
  end

  @doc """
  An OA-shaped body's markers as Anthropic block `cache_control` (§8.3 rows 1, 2): `prompt_cache_breakpoint{ttl}` and
  OpenRouter `cache_control{ttl}` become `{"type": "ephemeral", "ttl"?}`, `prompt_cache_options.ttl` is the default
  TTL, `prompt_cache_options` and `prompt_cache_key` are dropped (Anthropic has neither; the key stays the sticky
  fallback), and only the last 4 markers are kept. Returns the body and the warnings (`ket-warning` values).
  """
  @spec to_anthropic(map()) :: {map(), [String.t()]}
  def to_anthropic(body) do
    default = get_in_map(body, ["prompt_cache_options", "ttl"])
    body = Map.drop(body, ["prompt_cache_options", "prompt_cache_key"])

    {body, n} = walk(body, 0, &an_marker(&1, &2, default))

    if n > @max_breakpoints do
      {drop_first_markers(body, n - @max_breakpoints),
       ["#{n} cache breakpoints, Anthropic takes 4: kept the last 4"]}
    else
      {body, []}
    end
  end

  defp an_marker(part, n, default) do
    {bp, part} = Map.pop(part, "prompt_cache_breakpoint")

    cond do
      is_map(part["cache_control"]) ->
        {Map.put(part, "cache_control", an_cc(ttl(part["cache_control"]) || default)), n + 1}

      bp != nil ->
        {Map.put(part, "cache_control", an_cc(ttl(bp) || default)), n + 1}

      true ->
        {part, n}
    end
  end

  # removes the first `drop` markers in prefix order
  defp drop_first_markers(body, drop) do
    {body, _} =
      walk(body, 0, fn part, seen ->
        cc? = Map.has_key?(part, "cache_control")

        cond do
          cc? and seen < drop -> {Map.delete(part, "cache_control"), seen + 1}
          cc? -> {part, seen + 1}
          true -> {part, seen}
        end
      end)

    body
  end

  @doc "Every marker removed (targets that cache implicitly, §8.3)."
  @spec strip(map()) :: map()
  def strip(body) do
    {body, _} =
      walk(Map.delete(body, "cache_control"), nil, fn part, acc ->
        {Map.drop(part, ["cache_control", "prompt_cache_breakpoint"]), acc}
      end)

    body
  end

  @doc "Number of block-level markers in prefix order."
  @spec count(map()) :: non_neg_integer()
  def count(body) do
    {_, n} = walk(body, 0, fn part, n -> {part, if(marker?(part), do: n + 1, else: n)} end)
    n
  end

  @doc """
  Index of the last message (in `messages`, else `input`) holding a marker, or nil: the cached prefix of a Gemini
  explicit cache ends there (§8.6, only the last breakpoint counts).
  """
  @spec last_marker(map()) :: non_neg_integer() | nil
  def last_marker(body) do
    msgs = if is_list(body["messages"]), do: body["messages"], else: List.wrap(body["input"])

    msgs
    |> Enum.with_index()
    |> Enum.filter(fn {m, _} ->
      is_map(m) and is_list(m["content"]) and
        Enum.any?(m["content"], &(is_map(&1) and marker?(&1)))
    end)
    |> List.last()
    |> case do
      {_, i} -> i
      nil -> nil
    end
  end

  @doc "A Gemini `cachedContent` reference cannot reach another apiType (§8.3 last row)."
  @spec reject_cached_content(map() | binary(), atom()) :: :ok | {:error, Error.t()}
  def reject_cached_content(_body, :gm_gen), do: :ok

  def reject_cached_content(body, _egress) do
    has =
      if is_binary(body),
        do: :binary.match(body, "\"cachedContent\"") != :nomatch,
        else: is_binary(body["cachedContent"])

    if has,
      do:
        {:error,
         Error.new(
           :unsupported_feature,
           "cachedContent is a Gemini resource: only a google target can use it"
         )},
      else: :ok
  end

  # --- walking ----------------------------------------------------------------------------------------------------

  @doc """
  Maps `fun` over every marker-carrying object of a body in prefix order: `tools`, `system` blocks, then the
  content parts of `messages` (or Responses `input`).
  """
  @spec walk(map(), acc, (map(), acc -> {map(), acc})) :: {map(), acc} when acc: term()
  def walk(body, acc, fun) do
    {body, acc} = list(body, "tools", acc, fun)
    {body, acc} = list(body, "system", acc, fun)
    {body, acc} = messages(body, "messages", acc, fun)
    messages(body, "input", acc, fun)
  end

  defp list(map, k, acc, fun) do
    case map[k] do
      l when is_list(l) ->
        {l, acc} = Enum.map_reduce(l, acc, &map_part(&1, &2, fun))
        {Map.put(map, k, l), acc}

      _ ->
        {map, acc}
    end
  end

  defp map_part(x, a, fun) when is_map(x), do: fun.(x, a)
  defp map_part(x, a, _fun), do: {x, a}

  defp messages(body, k, acc, fun) do
    case body[k] do
      l when is_list(l) ->
        {l, acc} =
          Enum.map_reduce(l, acc, fn
            %{} = m, a -> list(m, "content", a, fun)
            x, a -> {x, a}
          end)

        {Map.put(body, k, l), acc}

      _ ->
        {body, acc}
    end
  end

  defp marker?(part),
    do: Map.has_key?(part, "cache_control") or Map.has_key?(part, "prompt_cache_breakpoint")

  defp ttl(%{"ttl" => t}) when is_binary(t), do: t
  defp ttl(_), do: nil

  defp get_in_map(m, [k]), do: if(is_map(m), do: m[k])
  defp get_in_map(m, [k | rest]), do: if(is_map(m), do: get_in_map(m[k], rest))

  @doc "OA TTL → Anthropic TTL (nil = Anthropic's 5 min default)."
  def an_ttl(t) when t in ["12h", "1h"], do: "1h"
  def an_ttl(_), do: nil

  @doc "Anthropic (or OpenRouter) TTL → OA explicit TTL."
  def oa_ttl(t) when t in ["1h", "12h"], do: "12h"
  def oa_ttl(_), do: "30m"

  defp an_cc(t) do
    case an_ttl(t) do
      nil -> %{"type" => "ephemeral"}
      ttl -> %{"type" => "ephemeral", "ttl" => ttl}
    end
  end
end
