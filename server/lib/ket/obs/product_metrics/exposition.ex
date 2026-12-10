defmodule Ket.Obs.ProductMetrics.Exposition do
  @moduledoc """
  Product metrics (21 §5.4) as a Prometheus scrape body: the text exposition format 0.0.4 or OpenMetrics 1.0
  (`format/1` picks by `Accept`). Input is `Ket.Obs.ProductMetrics.values/2` (read from the app DB, never the
  analytics backend).

    * a counter family is `<family>_total` (0.0.4: the family itself; OpenMetrics: the family without the suffix)
      plus `<family>_created` (OpenMetrics: in the family; 0.0.4: a gauge family of its own)
    * a histogram has `_bucket` (cumulative, `le` ending with `+Inf`), `_sum`, `_count` and `_created`
    * `ket_product_metric_series_dropped_total{metric}` counts the series the cardinality guard folded
    * label keys become Prometheus label names (`prop.plan` → `prop_plan`); values are escaped
  """

  @text "text/plain; version=0.0.4; charset=utf-8"
  @om "application/openmetrics-text; version=1.0.0; charset=utf-8"
  @dropped "ket_product_metric_series_dropped"

  @doc "`:openmetrics` when the `Accept` header asks for it, else `:text`."
  @spec format(String.t() | nil) :: :text | :openmetrics
  def format(accept) when is_binary(accept),
    do:
      if(String.contains?(accept, "application/openmetrics-text"), do: :openmetrics, else: :text)

  def format(_), do: :text

  @doc "The content type of a format."
  def content_type(:text), do: @text
  def content_type(:openmetrics), do: @om

  @doc "The scrape body of `metrics` in `format`."
  @spec render([map()], :text | :openmetrics) :: iodata()
  def render(metrics, format) do
    families = Enum.map(metrics, &family(&1, format))
    dropped = dropped(metrics, format)
    eof = if format == :openmetrics, do: ["# EOF\n"], else: []
    [families, dropped, eof]
  end

  defp family(%{kind: "counter"} = m, :text) do
    name = total(m.family)
    created = m.family <> "_created"

    [
      head(name, "counter", m),
      for(s <- m.series, do: sample(name, s.labels, s.value)),
      head(created, "gauge", m),
      for(s <- m.series, do: sample(created, s.labels, seconds(m.created_at)))
    ]
  end

  defp family(%{kind: "counter"} = m, :openmetrics) do
    [
      head(m.family, "counter", m),
      for s <- m.series do
        [
          sample(total(m.family), s.labels, s.value),
          sample(m.family <> "_created", s.labels, seconds(m.created_at))
        ]
      end
    ]
  end

  defp family(%{kind: "gauge"} = m, _format),
    do: [head(m.family, "gauge", m), for(s <- m.series, do: sample(m.family, s.labels, s.value))]

  defp family(%{kind: "histogram"} = m, format) do
    created =
      if format == :text,
        do: [
          head(m.family <> "_created", "gauge", m),
          for(s <- m.series, do: sample(m.family <> "_created", s.labels, seconds(m.created_at)))
        ],
        else: []

    [
      head(m.family, "histogram", m),
      for s <- m.series do
        [
          for {b, c} <- Enum.zip(m.bounds, s.buckets) do
            sample(m.family <> "_bucket", Map.put(s.labels, "le", le(b)), c)
          end,
          sample(m.family <> "_bucket", Map.put(s.labels, "le", "+Inf"), s.count),
          sample(m.family <> "_sum", s.labels, s.sum),
          sample(m.family <> "_count", s.labels, s.count),
          if(format == :openmetrics,
            do: sample(m.family <> "_created", s.labels, seconds(m.created_at)),
            else: []
          )
        ]
      end,
      created
    ]
  end

  defp dropped([], _format), do: []

  defp dropped(metrics, format) do
    name = if format == :text, do: @dropped <> "_total", else: @dropped

    [
      "# HELP #{name} Series the cardinality guard folded into __other__, per product metric.\n",
      "# TYPE #{name} counter\n",
      for(m <- metrics, do: sample(@dropped <> "_total", %{"metric" => m.name}, m.dropped_total))
    ]
  end

  defp head(name, type, m) do
    help = m.description || m.title || m.name
    ["# HELP ", name, " ", escape_help(help), "\n# TYPE ", name, " ", type, "\n"]
  end

  defp sample(name, labels, value) when map_size(labels) == 0,
    do: [name, " ", number(value), "\n"]

  defp sample(name, labels, value) do
    pairs =
      labels
      |> Enum.map(fn {k, v} -> {label_name(k), v} end)
      |> Enum.sort()
      |> Enum.map_join(",", fn {k, v} -> ~s(#{k}="#{escape_value(v)}") end)

    [name, "{", pairs, "} ", number(value), "\n"]
  end

  defp total(family), do: family <> "_total"

  @doc "A label key as a Prometheus label name: invalid characters become `_`."
  @spec label_name(String.t()) :: String.t()
  def label_name("le"), do: "le"

  def label_name(k) do
    name = String.replace(k, ~r/[^A-Za-z0-9_]/, "_")
    if name =~ ~r/\A[0-9]/, do: "_" <> name, else: name
  end

  defp escape_value(v),
    do:
      v
      |> to_string()
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")

  defp escape_help(v), do: v |> String.replace("\\", "\\\\") |> String.replace("\n", "\\n")

  defp le(b), do: float(b * 1.0)

  defp seconds(%DateTime{} = t), do: DateTime.to_unix(t, :millisecond) / 1000
  defp seconds(_), do: 0

  @doc "A sample value: integral values below 2^53 without a fraction, others in Erlang's shortest float form."
  @spec number(number()) :: String.t()
  def number(v) when is_integer(v), do: Integer.to_string(v)

  def number(v) when is_float(v) do
    if v == Float.round(v) and abs(v) < 9.0e15, do: Integer.to_string(trunc(v)), else: float(v)
  end

  defp float(f), do: :erlang.float_to_binary(f, [:short])
end
