defmodule Ket.Cloudflare.Observability do
  @moduledoc """
  The `observability` block of a worker's settings (28 §3.4, §8.4) as pure functions on Cloudflare's JSON.

  `normal/1` spells the shorthands out (`enabled` alone means logs), so a block sent back to Cloudflare always names
  both signals and nothing depends on how a PATCH merges what is missing. `enable/3` adds Ket's destinations and keeps
  every other setting and destination; `disable/4` takes them out again and restores what was there before, as far as
  nobody changed it since. `toml/1`, `jsonc/1` and `diff/2` write the block as Wrangler config.

  https://developers.cloudflare.com/workers/wrangler/configuration/#observability
  """

  @signals ~w(traces logs)
  # the keys Wrangler documents, in the order they are written
  @top ~w(enabled head_sampling_rate redact_query_string)
  @section ~w(enabled destinations head_sampling_rate persist invocation_logs)

  @type block :: map()

  @doc "The signals of a block, as its keys."
  def signals, do: @signals

  @doc "The block with both signals spelled out and without nulls; nil is a worker without observability."
  @spec normal(block() | nil) :: block()
  def normal(block) do
    block = compact(block || %{})
    on? = block["enabled"] == true
    top = Map.take(block, ["head_sampling_rate"])

    logs =
      block["logs"] ||
        if(on?, do: Map.merge(%{"persist" => true, "head_sampling_rate" => 1}, top), else: %{})

    logs = Map.merge(%{"enabled" => on?, "invocation_logs" => true, "destinations" => []}, logs)

    traces =
      Map.merge(%{"enabled" => false, "destinations" => []}, block["traces"] || %{})

    Map.merge(block, %{"enabled" => on?, "logs" => logs, "traces" => traces})
  end

  defp compact(map) do
    for {k, v} <- map, v != nil, into: %{}, do: {k, if(is_map(v), do: compact(v), else: v)}
  end

  @doc "Whether `signal` is on and names every one of `names`."
  @spec exports?(block(), String.t(), [String.t()]) :: boolean()
  def exports?(block, signal, names) do
    section = normal(block)[signal]
    section["enabled"] == true and names -- section["destinations"] == []
  end

  @doc """
  The block with `names` (`%{"traces" => [...], "logs" => [...]}`) as further destinations. `opts` (nil keeps what the
  worker has): `head_sampling_rate` (1 for a signal that was off), `persist` (false for one that was off),
  `invocation_logs`, `propagation_policy`.
  """
  @spec enable(block() | nil, map(), map()) :: block()
  def enable(block, names, opts) do
    block = normal(block)

    for {signal, [_ | _] = names} <- names, reduce: Map.put(block, "enabled", true) do
      acc -> Map.put(acc, signal, on(block[signal], signal, names, opts))
    end
  end

  defp on(section, signal, names, opts) do
    was_on? = section["enabled"] == true

    section
    |> Map.merge(%{
      "enabled" => true,
      "destinations" => Enum.uniq(section["destinations"] ++ names),
      "head_sampling_rate" =>
        opts[:head_sampling_rate] || (was_on? && section["head_sampling_rate"]) || 1,
      "persist" =>
        first([opts[:persist], if(was_on?, do: Map.get(section, "persist", true))], false)
    })
    |> extra(signal, opts)
  end

  defp extra(section, "logs", %{invocation_logs: v}) when is_boolean(v),
    do: Map.put(section, "invocation_logs", v)

  defp extra(section, "traces", %{propagation_policy: v}) when is_binary(v),
    do: Map.put(section, "propagation_policy", v)

  defp extra(section, _signal, _opts), do: section

  defp first(values, default), do: Enum.find(values, default, &(&1 != nil))

  @doc "The block without `names` in its lists; the rest stays."
  @spec without(block(), map()) :: block()
  def without(block, names) do
    for {signal, names} <- names, reduce: normal(block) do
      acc -> update_in(acc, [signal, "destinations"], &(&1 -- names))
    end
  end

  @doc """
  The block after Ket's `names` leave it. A signal that still is as Ket `written` it and loses all of Ket's names
  (`last`: its signals) gets its section from `before` back; one that was changed since only loses the names, and is
  turned off when nothing would take its data any more. `before` and `written` are nil for a worker Ket did not
  turn on.
  """
  @spec disable(block(), map(), block() | nil, {block() | nil, [String.t()]}) :: block()
  def disable(block, names, before, {written, last}) do
    current = normal(block)
    before = before && normal(before)
    written = normal(written)

    new =
      for {signal, [_ | _] = gone} <- names, reduce: current do
        acc ->
          restore? = before != nil and signal in last and current[signal] == written[signal]
          back = if restore?, do: before[signal], else: strip(current[signal], gone)
          Map.put(acc, signal, back)
      end

    if new == current, do: current, else: Map.put(new, "enabled", on_after?(new, before))
  end

  # as it was, when both signals are; else on while one of them is
  defp on_after?(new, before) do
    if before != nil and sections(new) == sections(before),
      do: before["enabled"],
      else: Enum.any?(@signals, &new[&1]["enabled"])
  end

  defp strip(section, gone) do
    left = section["destinations"] -- gone
    section = Map.put(section, "destinations", left)
    # neither kept at Cloudflare nor sent anywhere
    if left == [] and section["persist"] == false,
      do: Map.put(section, "enabled", false),
      else: section
  end

  defp sections(block), do: Map.take(block, @signals)

  @doc """
  What undo restores after the block changed at Cloudflare: `before`, with the section of each signal that has none of
  Ket's `names`, or lost one, taken from the `current` block (that is the worker's own config by now).
  """
  @spec rebase(block() | nil, block(), map()) :: block()
  def rebase(nil, current, names), do: without(current, names)

  def rebase(before, current, names) do
    clean = without(current, names)

    for signal <- @signals, lost?(current, signal, names[signal] || []), reduce: normal(before) do
      acc -> Map.put(acc, signal, clean[signal])
    end
  end

  @doc "The `current` block with the export back where it lost Ket's `names`, with the options it was `written` with."
  @spec again(block(), map(), block()) :: block()
  def again(current, names, written) do
    current = normal(current)

    for signal <- @signals,
        own = names[signal] || [],
        own != [],
        lost?(current, signal, own),
        reduce: current do
      acc ->
        section = normal(written)[signal]
        left = current[signal]["destinations"]

        acc
        |> Map.put("enabled", true)
        |> Map.put(signal, %{
          section
          | "enabled" => true,
            "destinations" => Enum.uniq(left ++ own)
        })
    end
  end

  defp lost?(_block, _signal, []), do: true
  defp lost?(block, signal, names), do: not exports?(block, signal, names)

  # --- wrangler -----------------------------------------------------------------------------------------------------

  @doc "The block as the `[observability]` part of a `wrangler.toml`; empty when everything is off."
  @spec toml(block()) :: String.t()
  def toml(block) do
    Enum.map_join(tables(block), "\n", fn {name, pairs} ->
      "[#{name}]\n" <> Enum.map_join(pairs, &"#{elem(&1, 0)} = #{literal(elem(&1, 1))}\n")
    end)
  end

  @doc "The same for a `wrangler.jsonc`: an object with the key `observability`."
  @spec jsonc(block()) :: String.t()
  def jsonc(block) do
    case tables(block) do
      [] ->
        "{}\n"

      [{_, top} | tables] ->
        parts =
          Enum.map(top, &pair(&1, "    ")) ++
            for {"observability." <> name, pairs} <- tables do
              "    \"#{name}\": {\n" <>
                Enum.map_join(pairs, ",\n", &pair(&1, "      ")) <> "\n    }"
            end

        "{\n  \"observability\": {\n" <> Enum.join(parts, ",\n") <> "\n  }\n}\n"
    end
  end

  # written by hand: Jason sorts the keys of a map, and the order is what makes the snippet readable
  defp pair({k, v}, indent), do: "#{indent}\"#{k}\": #{literal(v)}"

  # `[{table, [{key, value}]}]`, the ones that say nothing left out
  defp tables(block) do
    sections =
      for s <- @signals ++ ["issues"],
          section = block[s],
          section != nil,
          not silent?(s, section, block),
          do: {"observability.#{s}", pairs(section, @section)}

    if sections == [] and block["enabled"] != true,
      do: [],
      else: [{"observability", pairs(block, @top)} | sections]
  end

  # with the block on, logs that are off have to be said: `enabled` alone turns them on
  defp silent?("logs", section, block),
    do:
      section["enabled"] != true and section["destinations"] in [nil, []] and
        block["enabled"] != true

  defp silent?(_signal, section, _block),
    do: section["enabled"] != true and section["destinations"] in [nil, []]

  defp pairs(map, keys) do
    for k <- keys, v <- [map[k]], v not in [nil, []], do: {k, v}
  end

  defp literal(list) when is_list(list), do: "[" <> Enum.map_join(list, ", ", &literal/1) <> "]"
  defp literal(n) when is_float(n) and n == trunc(n), do: to_string(trunc(n))
  defp literal(v), do: Jason.encode!(v)

  @doc "A line diff of two texts: lines start with `+ `, `- ` or two spaces; empty when they are equal."
  @spec diff(String.t(), String.t()) :: String.t()
  def diff(same, same), do: ""

  def diff(old, new) do
    for {op, lines} <- List.myers_difference(lines(old), lines(new)), line <- lines, into: "" do
      %{eq: "  ", ins: "+ ", del: "- "}[op] <> line <> "\n"
    end
  end

  defp lines(text), do: String.split(text, "\n", trim: false) |> Enum.drop(-1)
end
