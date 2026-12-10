defmodule Ket.Live.Spec do
  @moduledoc """
  A live subscription (26 §16.1): `{"id", "source", "metric", "matchers", "by", "agg"}` as a stream asks for it,
  checked and normalized.

    * `id`: the tile id (1–32 letters, digits, `-`, `_`).
    * `source`: `krm` (KRM samples; every point carries `monitor`, its `krm_` id) or `otel` (OTLP metrics; every
      point carries `service.name`).
    * `metric`: the metric name.
    * `matchers`: at most 20 `[label, op, value]`, `op` one of `=`, `!=`, `=~`, `!~`. `=~` and `!~` take
      alternatives `a|b|c` (what a multi-select variable fills in), never a pattern: no regex runs on the ingest
      path. A missing label is `""`.
    * `by`: at most 10 labels to group by.
    * `agg`: `avg` (default), `min`, `max`, `sum`, `count`, `last` or `p95`.

  The normalized spec (`%{matchers, by, step_ms, p95}`) is part of the `:pg` group name, so tiles with equal specs
  share one fold; the aggregation is applied where the partials are merged.
  """

  alias Ket.Error
  alias Ket.Live.Agg

  @sources ~w(krm otel)
  @ops ~w(= != =~ !~)
  @meta ~r/[.*+?()\[\]{}^$\\]/

  @type t :: %{
          id: String.t(),
          source: String.t(),
          metric: String.t(),
          agg: String.t(),
          spec: %{matchers: list(), by: [String.t()], step_ms: pos_integer(), p95: boolean()}
        }

  @doc "Checks one subscription at a stream step of `step_s` seconds."
  @spec check(term(), pos_integer()) :: {:ok, t()} | {:error, Error.t()}
  def check(%{} = s, step_s) do
    agg = s["agg"] || "avg"

    with :ok <- id(s["id"]),
         :ok <- one_of("source", s["source"], @sources),
         :ok <- metric(s["metric"]),
         :ok <- one_of("agg", agg, Agg.aggs()),
         {:ok, by} <- by(s["by"] || []),
         {:ok, matchers} <- matchers(s["matchers"] || []) do
      {:ok,
       %{
         id: s["id"],
         source: s["source"],
         metric: s["metric"],
         agg: agg,
         spec: %{matchers: matchers, by: by, step_ms: step_s * 1000, p95: agg == "p95"}
       }}
    end
  end

  def check(_s, _step_s), do: bad("a subscription is an object")

  defp id(id) when is_binary(id) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]{1,32}\z/, id),
      do: :ok,
      else: bad("a subscription id is 1 to 32 letters, digits, - or _")
  end

  defp id(_), do: bad("every subscription has an id")

  defp metric(m) when is_binary(m) and byte_size(m) in 1..256, do: :ok
  defp metric(_), do: bad("metric is a name of at most 256 bytes")

  defp one_of(_k, v, list) when is_binary(v) and v != "" do
    if v in list, do: :ok, else: bad("#{v} is not one of #{Enum.join(list, ", ")}")
  end

  defp one_of(k, _v, list), do: bad("#{k} is one of #{Enum.join(list, ", ")}")

  defp by(by) when is_list(by) and length(by) <= 10 do
    if Enum.all?(by, &label?/1), do: {:ok, Enum.uniq(by)}, else: bad("by lists label names")
  end

  defp by(_), do: bad("by lists at most 10 labels")

  defp label?(l), do: is_binary(l) and byte_size(l) in 1..256

  @doc "Checks and normalizes `[label, op, value]` matchers."
  @spec matchers(term()) :: {:ok, list()} | {:error, Error.t()}
  def matchers(ms) when is_list(ms) and length(ms) <= 20 do
    Enum.reduce_while(ms, {:ok, []}, fn m, {:ok, acc} ->
      case matcher(m) do
        {:ok, m} -> {:cont, {:ok, [m | acc]}}
        err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, acc |> Enum.reverse() |> Enum.uniq()}
      err -> err
    end
  end

  def matchers(_), do: bad("matchers lists at most 20 [label, op, value]")

  defp matcher([l, op, v]) when op in @ops and is_binary(v) and byte_size(v) <= 4096 do
    cond do
      not label?(l) ->
        bad("a matcher's label is a name")

      op in ["=~", "!~"] and Regex.match?(@meta, v) ->
        bad("#{op} takes alternatives a|b|c, not a pattern")

      true ->
        kind = if op in ["=", "=~"], do: :in, else: :not_in
        values = if op in ["=", "!="], do: [v], else: v |> String.split("|") |> Enum.uniq()
        {:ok, {l, kind, Enum.sort(values)}}
    end
  end

  defp matcher(_), do: bad(~s(a matcher is [label, op, value] with op one of = != =~ !~))

  @doc "Whether `labels` pass every matcher."
  @spec matches?([{String.t(), :in | :not_in, [String.t()]}], map()) :: boolean()
  def matches?(matchers, labels) do
    Enum.all?(matchers, fn {l, kind, values} ->
      Map.get(labels, l, "") in values == (kind == :in)
    end)
  end

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}
end
