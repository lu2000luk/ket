defmodule Ket.Obs.Tiles.Text do
  @moduledoc """
  The query-language text of a dashboard tile (PromQL, LogQL, TraceQL) in Grafana's variable syntax (26 §19, #560),
  so a query imported from Grafana is stored as it was written.

  `fill/4` replaces `$name`, `${name}`, `${name:format}` and `[[name]]` with the dashboard's params and, given the
  tile's window (`from_ms`, `to_ms`, `step_s`), Grafana's built-ins `$__interval`, `$__interval_ms`,
  `$__rate_interval`, `$__auto`, `$__range`, `$__range_s`, `$__range_ms`, `$__from` and `$__to`
  (https://grafana.com/docs/grafana/latest/dashboards/variables/add-template-variables/#global-variables). An empty
  param means "every value": inside a regex matcher (`=~`, `!~`) it is `.*` (`.+` for a whole LogQL matcher, whose
  selectors must not match the empty string), and `label="$param"` becomes that regex matcher. A `$name` that is
  neither stays as written; `${name}` empties. Values are escaped for their string literal only: inside a regex matcher
  a value is a regex (the dashboard escapes the ones picked from a list of label values before it asks).
  """

  alias Ket.Error
  alias Ket.Obs.{LogQL, PromQL, TraceQL}

  # Grafana's $__rate_interval: at least four scrapes of 15 s (its default scrape interval)
  @scrape_s 15
  @ref ~r/\$\{(\w+)(?::[^}]*)?\}|\[\[(\w+)(?::[^\]]*)?\]\]|\$(\w+)/
  @literal ~r/"(?:[^"\\]|\\.)*"|`([^`]*)`/
  @regex_matcher ~r/(=~|!~)(\s*)"((?:[^"\\]|\\.)*)"/
  @equals ~r/(?<![=!<>~|])=(\s*)"(\$\w+|\$\{\w+(?::[^}]*)?\}|\[\[\w+(?::[^\]]*)?\]\])"/
  @parsers %{"promql" => PromQL.Parser, "logql" => LogQL.Parser, "traceql" => TraceQL.Parser}

  @doc "`text` of `lang` with `vars` (and the built-ins of window `w`) filled in."
  @spec fill(String.t(), String.t(), map(), map() | nil) :: String.t()
  def fill(lang, text, vars, w \\ nil) do
    vars = Map.merge(vars, builtins(w))

    text =
      Regex.replace(@equals, quoted(lang, text), fn whole, space, ref ->
        if refs(ref, vars, "") == "", do: ~s(=~#{space}"#{every(lang)}"), else: whole
      end)

    @regex_matcher
    |> Regex.replace(text, fn _m, op, space, lit ->
      case refs(lit, vars, ".*") do
        ".*" when lang == "logql" and op == "=~" -> ~s(#{op}#{space}"#{every(lang)}")
        v -> ~s(#{op}#{space}"#{v}")
      end
    end)
    |> refs(vars, "")
  end

  # a raw `...` literal has no escapes, so one with a variable is written as the "..." of the same string
  defp quoted(lang, text) when is_map_key(@parsers, lang) do
    Regex.replace(@literal, text, fn lit, raw ->
      if raw =~ @ref, do: ~s("#{escape(raw)}"), else: lit
    end)
  end

  defp quoted(_legend, text), do: text

  defp every("logql"), do: ".+"
  defp every(_lang), do: ".*"

  @doc """
  What `text` of `lang` (its variables filled) answers: `{:ok, :series | :logs | :traces}`, or the parser's error, whose
  `details.unsupported` names a construct outside Ket's subset (21 §5).
  """
  @spec check(String.t(), String.t(), map()) ::
          {:ok, :series | :logs | :traces} | {:error, Error.t()}
  def check(lang, text, vars) do
    w = %{from_ms: 0, to_ms: 3_600_000, step_s: 60}

    with {:ok, ast} <- @parsers[lang].parse(fill(lang, text, vars, w)),
         {:ok, ast} <- runnable(lang, ast),
         do: {:ok, answers(lang, ast)}
  end

  defp runnable("traceql", %{metrics: m} = ast) when m != nil, do: TraceQL.metrics_only(ast)
  defp runnable(_lang, ast), do: {:ok, ast}

  defp answers("logql", {:log, _}), do: :logs
  defp answers("traceql", %{metrics: nil}), do: :traces
  defp answers(_lang, _ast), do: :series

  @doc "A series' name from a Grafana legend (`{{instance}} {{mode}}`), nil without one."
  @spec legend(String.t() | nil, map()) :: String.t() | nil
  def legend(l, _labels) when l in [nil, "", "__auto"], do: nil

  def legend(l, labels) do
    case ~r/\{\{\s*([^{}]*?)\s*\}\}/ |> Regex.replace(l, fn _m, k -> to_string(labels[k]) end) do
      "" -> nil
      name -> name
    end
  end

  defp refs(s, vars, empty) do
    Regex.replace(@ref, s, fn whole, braced, bracketed, bare ->
      if bare == "",
        do: value(vars, braced <> bracketed, "", empty),
        else: value(vars, bare, whole, empty)
    end)
  end

  defp value(vars, name, unset, empty) do
    case Map.fetch(vars, name) do
      {:ok, v} when v in ["", nil] -> empty
      {:ok, v} when is_binary(v) or is_number(v) or is_boolean(v) -> v |> to_string() |> escape()
      {:ok, _} -> empty
      # an unset `${name}` empties, as it always did; a `$name` that is no param is the query's own text
      :error -> if unset == "", do: empty, else: unset
    end
  end

  # a param stays inside its string literal
  defp escape(v),
    do:
      v
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")

  defp builtins(nil), do: %{}

  defp builtins(w) do
    ms = w.to_ms - w.from_ms
    s = max(div(ms, 1000), 1)

    %{
      "__interval" => "#{w.step_s}s",
      "__interval_ms" => w.step_s * 1000,
      "__rate_interval" => "#{max(w.step_s + @scrape_s, 4 * @scrape_s)}s",
      "__auto" => "#{w.step_s}s",
      "__range" => "#{s}s",
      "__range_s" => s,
      "__range_ms" => ms,
      "__from" => w.from_ms,
      "__to" => w.to_ms
    }
  end
end
