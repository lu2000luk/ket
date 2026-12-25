defmodule Ket.Otel.Forward.Pipeline do
  @moduledoc """
  What a destination's rules do to one item (21 §5.2), pure: `route/3` runs signal, filter, sampling, PII and
  attribute operations; `aggregate/2` prepares a batch. The forwarders (`Ket.Otel.Forward.Worker`) and the preview
  (`Ket.Otel.Forward.Preview`) run the same functions.

  An item takes the first enabled rule, by position, whose signals and filter it matches; that rule alone decides
  the rest, so a rule with `sample_pct: 0` in front of another excludes what it matches. A filter that fails on an
  item (a comparison with a missing attribute) does not match it.

  Sampling hashes the trace id (SHA-256, the same answer on every node and independent of an SDK's own ratio
  sampler), so a trace is kept or dropped whole and its log records follow it; a record without a trace id is
  sampled on its own content. Events are sampled by their user.

  Metric points whose series become the same after the rule removed what told them apart are combined within the
  batch: delta sums and histograms add up, cumulative ones add the newest point of each original series, gauges keep
  the newest, exponential histograms are brought to the coarsest scale first, summaries keep count and sum only.

  shortcut: combining sees one batch, so cumulative series that are exported at different moments can combine into a
  smaller total than before; keep the last point of every original series per rule if destinations need exact
  cumulative totals after a drop.
  """

  alias Ket.Compliance.PII
  alias Ket.Flags.KIR.Eval
  alias Ket.Otel.Forward.{Item, Rule}

  @type rule :: map()
  @type route ::
          {:send, rule(), Item.t()}
          | {:sampled_out, rule(), Item.t()}
          | {:unmatched, :signal | :filter}

  @doc """
  Where `entry` (a WAL entry) goes under the compiled `rules` of one destination. `opts`: `policy` (the env's PII
  policy, whose pepper hashes), `destination` (the install's id as 16 bytes: what was pulled from it is never sent
  back).
  """
  @spec route({atom(), map()}, [rule()], map()) :: route()
  def route({_kind, c} = entry, rules, opts) do
    pulled? = pulled?(c)
    items = %{false => nil, true => nil}

    if pulled? and c[:integration_id] == opts[:destination],
      do: {:unmatched, :signal},
      else: first(rules, entry, pulled?, items, :signal, opts)
  end

  @doc "Whether the columns are of an item an integration pulled (21 §4.2) or a peer pushed."
  def pulled?(%{pulled: p}), do: p
  def pulled?(c), do: Map.get(c, :source, "otlp") != "otlp"

  defp first([], _entry, _pulled?, _items, step, _opts), do: {:unmatched, step}

  defp first([r | rest], {kind, _} = entry, pulled?, items, step, opts) do
    if signal(kind) in r.signals and (r.include_pulled or not pulled?) do
      item = items[r.raw?] || Item.new(entry, r.raw?)

      if matches?(r, item),
        do: decide(r, item, opts),
        else: first(rest, entry, pulled?, Map.put(items, r.raw?, item), :filter, opts)
    else
      first(rest, entry, pulled?, items, step, opts)
    end
  end

  defp signal(:otel_span), do: "traces"
  defp signal(:otel_log), do: "logs"
  defp signal(:otel_metric), do: "metrics"
  defp signal(:event), do: "events"
  defp signal(:alert), do: "alerts"

  defp matches?(%{filter: b}, _item) when is_boolean(b), do: b

  defp matches?(%{filter: kir}, item),
    do: Eval.eval_condition(kir, Item.vars(item), unit: item.trace_id) == {:ok, true}

  defp decide(r, item, opts) do
    if kept?(r, item),
      do: {:send, r, item |> pii(r, opts[:policy]) |> attributes(r)},
      else: {:sampled_out, r, item}
  end

  # --- sampling -----------------------------------------------------------------------------------------------------

  defp kept?(%{sample_pct: pct}, _item) when pct >= 100, do: true
  defp kept?(%{keep_errors: true}, %{error?: true}), do: true
  defp kept?(%{sample_pct: pct}, item), do: sampled?(sample_key(item), pct)

  @doc "Whether `key` (a trace id) falls in `pct` percent; a key in a smaller share is in every larger one."
  @spec sampled?(binary(), number()) :: boolean()
  def sampled?(key, pct) do
    <<n::32, _::binary>> = :crypto.hash(:sha256, key)
    n < pct / 100 * 4_294_967_296
  end

  defp sample_key(%{trace_id: ""} = i),
    do: :erlang.term_to_binary({i.time_ns, i.service, i[:body], i.attrs}, [:deterministic])

  defp sample_key(%{trace_id: id}), do: id

  # --- PII and attributes ---------------------------------------------------------------------------------------------

  # `env_policy_plus`: on the item's, resource's, events' and links' attributes
  defp pii(item, %{pii: []}, _policy), do: item

  defp pii(item, %{pii: keys}, policy) do
    scrub = fn attrs -> scrub(attrs, keys, policy) end
    nested = fn list -> Enum.map(list, &Map.update(&1, "attributes", %{}, scrub)) end
    item = %{item | attrs: scrub.(item.attrs), resource: scrub.(item.resource)}

    if item.signal == "traces",
      do: %{item | events: nested.(item.events), links: nested.(item.links)},
      else: item
  end

  defp scrub(attrs, keys, policy) do
    for {k, v} <- attrs, action = action(keys, k), action != "drop", into: %{} do
      {k, protect(action, v, policy)}
    end
  end

  defp action(keys, k),
    do: Enum.find_value(keys, "keep", fn {glob, action} -> Rule.matches?(glob, k) && action end)

  defp protect("keep", v, _policy), do: v
  defp protect("mask", _v, _policy), do: "[masked]"
  defp protect("hash", v, policy) when is_binary(v), do: PII.pseudonym(policy, v)
  defp protect("hash", v, policy), do: PII.pseudonym(policy, Jason.encode!(v))

  defp attributes(item, %{attributes: ops}), do: Enum.reduce(ops, item, &op/2)

  defp op({:drop, on, globs}, item), do: reject(item, on, &Rule.match_any?(globs, &1))
  defp op({:keep_only, on, globs}, item), do: reject(item, on, &(not Rule.match_any?(globs, &1)))
  defp op({:set, on, k, v}, item), do: Map.update!(item, on, &Map.put(&1, k, v))

  defp op({:rename, on, from, to}, item) do
    Map.update!(item, on, fn attrs ->
      case Map.pop(attrs, from, :none) do
        {:none, _} -> attrs
        {v, attrs} -> Map.put(attrs, to, v)
      end
    end)
  end

  defp reject(item, on, fun),
    do: Map.update!(item, on, &Map.reject(&1, fn {k, _} -> fun.(k) end))

  # --- metric re-aggregation ------------------------------------------------------------------------------------------

  @doc """
  The items a batch sends for `items` of `rule`: `[{item, sources}]`, `sources` the indexes of the items combined
  into it. Only metric points under a rule that changes attributes combine.
  """
  @spec aggregate([Item.t()], rule()) :: [{Item.t(), [non_neg_integer()]}]
  def aggregate(items, rule) do
    indexed = Enum.with_index(items)

    if (rule.pii != [] or rule.attributes != []) and match?([%{signal: "metrics"} | _], items) do
      groups = Enum.group_by(indexed, fn {i, _} -> series(i) end)

      indexed
      |> Enum.map(fn {i, _} -> series(i) end)
      |> Enum.uniq()
      |> Enum.flat_map(&combine(groups[&1]))
    else
      Enum.map(indexed, fn {i, n} -> {i, [n]} end)
    end
  end

  defp series(%{c: c} = i) do
    bounds = if c.kind == "histogram", do: c.bucket_bounds
    {i.name, c.kind, c.unit, c.temporality, c.monotonic, i.attrs, i.resource, i.scope, bounds}
  end

  defp combine(group) do
    if group |> Enum.uniq_by(fn {i, _} -> i.series end) |> length() == 1 do
      Enum.map(group, fn {i, n} -> {i, [n]} end)
    else
      points = Enum.map(group, &elem(&1, 0))
      [{merge(points), Enum.map(group, &elem(&1, 1))}]
    end
  end

  @delta 1
  @max_buckets 160

  defp merge([%{c: %{kind: "gauge"}} | _] = points), do: Enum.max_by(points, & &1.time_ns)

  defp merge(points) do
    addends = if hd(points).c.temporality == @delta, do: points, else: newest(points)
    last = Enum.max_by(addends, & &1.time_ns)

    %{
      last
      | start_ns: points |> Enum.map(& &1.start_ns) |> Enum.min(),
        c: Map.merge(last.c, add(last.c.kind, Enum.map(addends, & &1.c)))
    }
  end

  # the newest point of each original series
  defp newest(points) do
    points
    |> Enum.group_by(& &1.series)
    |> Enum.map(fn {_, ps} -> Enum.max_by(ps, & &1.time_ns) end)
  end

  defp add("sum", cs), do: %{value: total(cs, :value)}

  defp add("histogram", cs),
    do: Map.put(stats(cs), :bucket_counts, cs |> Enum.map(& &1.bucket_counts) |> zip_add())

  defp add("exp_histogram", cs) do
    {scale, pos, neg} = exponential(cs, cs |> Enum.map(& &1.exp_scale) |> Enum.min())
    {offset, counts} = dense(pos)
    {neg_offset, neg_counts} = dense(neg)

    Map.merge(stats(cs), %{
      exp_scale: scale,
      exp_zero_count: total(cs, :exp_zero_count),
      exp_offset: offset,
      bucket_counts: counts,
      exp_negative_offset: neg_offset,
      exp_negative_counts: neg_counts
    })
  end

  # quantiles do not add up
  defp add("summary", cs), do: Map.merge(stats(cs), %{quantiles: [], quantile_values: []})

  defp stats(cs) do
    filled = Enum.filter(cs, &(&1.count > 0))

    %{
      count: total(cs, :count),
      sum: total(cs, :sum),
      min: filled |> Enum.map(& &1.min) |> Enum.min(fn -> 0.0 end),
      max: filled |> Enum.map(& &1.max) |> Enum.max(fn -> 0.0 end)
    }
  end

  defp total(cs, key), do: cs |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum()

  defp zip_add(lists), do: lists |> Enum.zip_with(&Enum.sum/1)

  # both bucket ranges at the finest scale, from `scale` down, that keeps each within the SDKs' usual 160 buckets
  defp exponential(cs, scale) do
    pos = rescaled(cs, scale, :exp_offset, :bucket_counts)
    neg = rescaled(cs, scale, :exp_negative_offset, :exp_negative_counts)

    if width(pos) > @max_buckets or width(neg) > @max_buckets,
      do: exponential(cs, scale - 1),
      else: {scale, pos, neg}
  end

  # bucket `i` of scale `s` is part of bucket `i >> (s - scale)` of the coarser `scale` (OTel exponential histograms)
  defp rescaled(cs, scale, offset_key, counts_key) do
    for c <- cs, {n, i} <- Enum.with_index(Map.fetch!(c, counts_key)), n > 0, reduce: %{} do
      acc ->
        at = Bitwise.bsr(Map.fetch!(c, offset_key) + i, c.exp_scale - scale)
        Map.update(acc, at, n, &(&1 + n))
    end
  end

  defp width(buckets) when buckets == %{}, do: 0

  defp width(buckets) do
    {lo, hi} = buckets |> Map.keys() |> Enum.min_max()
    hi - lo + 1
  end

  defp dense(buckets) when buckets == %{}, do: {0, []}

  defp dense(buckets) do
    {lo, hi} = buckets |> Map.keys() |> Enum.min_max()
    {lo, Enum.map(lo..hi, &Map.get(buckets, &1, 0))}
  end
end
