defmodule Ket.Obs.LogQL.Pipeline do
  @moduledoc """
  The LogQL stages that run on Ket's side (21 §5.3.3), over entries `%{ts, ns, line, labels, value}`: line
  filters, `| json`, `| logfmt`, label filters, `| line_format`, `| label_format`, `| drop`, `| keep` and
  `| unwrap`. `run/2` answers the entries the stages keep, in order. The stages the store can answer (the selector
  and the leading line and label filters) run in SQL (`Ket.Obs.LogQL.Compile`) and are not repeated here.

  Regexes run with a PCRE match limit (RE2 has none to bound), after `Ket.Obs.LogQL.Parser` refused lookaround and
  backreferences. A parser that fails adds `__error__` (`JSONParserErr`, `LogfmtParserErr`), as Loki does; a
  label filter whose value does not convert drops the entry; an unwrap that does not convert drops the sample.
  """

  alias Ket.Obs.LogQL.Parser

  @match_limit 100_000

  @doc "Applies `stages` to `entries` (an enumerable); entries a stage drops are left out."
  @spec run(Enumerable.t(), [tuple()]) :: [map()]
  def run(entries, []), do: Enum.to_list(entries)

  def run(entries, stages) do
    compiled = Enum.map(stages, &compile/1)
    Enum.flat_map(entries, &apply_all(&1, compiled))
  end

  defp apply_all(entry, stages) do
    Enum.reduce_while(stages, entry, fn stage, e ->
      case stage(stage, e) do
        nil -> {:halt, nil}
        e -> {:cont, e}
      end
    end)
    |> List.wrap()
  end

  # regexes compiled once per query
  defp compile({:line, kind, alts}) when kind in [:match, :not_match],
    do: {:line, kind, Enum.map(alts, &regex(&1, false))}

  defp compile({:label_filter, c}), do: {:label_filter, compile_cond(c)}
  defp compile({kind, ms}) when kind in [:drop, :keep], do: {kind, Enum.map(ms, &compile_match/1)}
  defp compile(stage), do: stage

  defp compile_cond({op, a, b}) when op in [:and, :or], do: {op, compile_cond(a), compile_cond(b)}

  defp compile_cond({:cmp, l, op, {:str, s}}) when op in ["=~", "!~"],
    do: {:cmp, l, op, {:re, regex(s, true)}}

  defp compile_cond(c), do: c

  defp compile_match({l, {op, v}}) when op in ["=~", "!~"], do: {l, {op, {:re, regex(v, true)}}}
  defp compile_match(m), do: m

  @doc false
  # a Loki regex as PCRE: label matchers and filters are anchored, line filters are not
  # sobelow_skip ["DOS.Regex"]
  def regex(re, anchored?) do
    src = if anchored?, do: "\\A(?:" <> re <> ")\\z", else: re
    Regex.compile!(src, "u")
  end

  @doc false
  # bounded PCRE run: a pattern that backtracks past the limit counts as no match
  def re_match?(%Regex{re_pattern: re}, s),
    do: :re.run(s, re, [{:match_limit, @match_limit}, {:capture, :none}]) == :match

  # ---- stages ----

  defp stage({:line, :contains, alts}, e),
    do: keep_if(e, Enum.any?(alts, &String.contains?(e.line, &1)))

  defp stage({:line, :not_contains, alts}, e),
    do: keep_if(e, not Enum.any?(alts, &String.contains?(e.line, &1)))

  defp stage({:line, :match, res}, e), do: keep_if(e, Enum.any?(res, &re_match?(&1, e.line)))

  defp stage({:line, :not_match, res}, e),
    do: keep_if(e, not Enum.any?(res, &re_match?(&1, e.line)))

  defp stage({:json, params}, e), do: json(e, params)
  defp stage({:logfmt, params, flags}, e), do: logfmt(e, params, flags)
  defp stage({:label_filter, c}, e), do: keep_if(e, cond?(c, e.labels))
  defp stage({:line_format, tpl}, e), do: %{e | line: render(tpl, e)}

  defp stage({:label_format, fs}, e),
    do: %{e | labels: Enum.reduce(fs, e.labels, &label_format(&1, &2, e))}

  defp stage({:drop, ms}, e), do: %{e | labels: Map.reject(e.labels, &drop?(&1, ms))}
  defp stage({:keep, ms}, e), do: %{e | labels: Map.filter(e.labels, &keep?(&1, ms))}
  defp stage({:unwrap, l, conv}, e), do: unwrap(e, l, conv)

  defp keep_if(e, true), do: e
  defp keep_if(_e, false), do: nil

  # ---- parsers ----

  defp json(e, params) do
    case Jason.decode(e.line) do
      {:ok, %{} = doc} -> %{e | labels: add_labels(e.labels, json_labels(doc, params))}
      _ -> %{e | labels: Map.put(e.labels, "__error__", "JSONParserErr")}
    end
  end

  defp json_labels(doc, []), do: flatten(doc, "")

  defp json_labels(doc, params) do
    for {label, path} <- params, v = dig(doc, path), v != nil, into: %{}, do: {label, scalar(v)}
  end

  defp flatten(map, prefix) do
    Enum.reduce(map, %{}, fn {k, v}, acc ->
      key = prefix <> sanitize(k)

      case v do
        %{} = m -> Map.merge(acc, flatten(m, key <> "_"))
        l when is_list(l) -> acc
        nil -> acc
        v -> Map.put(acc, key, scalar(v))
      end
    end)
  end

  defp dig(v, []), do: v
  defp dig(%{} = m, [k | rest]) when is_binary(k), do: dig(Map.get(m, k), rest)
  defp dig(l, [i | rest]) when is_list(l) and is_integer(i), do: dig(Enum.at(l, i), rest)
  defp dig(_v, _path), do: nil

  defp logfmt(e, params, flags) do
    case logfmt_pairs(e.line, flags) do
      {:ok, pairs} ->
        %{e | labels: add_labels(e.labels, logfmt_found(pairs, params))}

      :error ->
        %{e | labels: Map.put(e.labels, "__error__", "LogfmtParserErr")}
    end
  end

  defp logfmt_found(pairs, []), do: Map.new(pairs, fn {k, v} -> {sanitize(k), v} end)

  defp logfmt_found(pairs, params),
    do: for({label, key} <- params, {^key, v} <- pairs, into: %{}, do: {label, v})

  @doc false
  # `k=v k2="quoted \\"v\\"" flag`: `{:ok, [{k, v}]}`; standalone keys only with --keep-empty; --strict fails on a
  # malformed token
  def logfmt_pairs(line, flags), do: lf(String.trim_leading(line), [], flags)

  defp lf("", acc, _flags), do: {:ok, Enum.reverse(acc)}

  defp lf(s, acc, flags) do
    case take_key(s, "") do
      {"", <<_::utf8, rest::binary>>} ->
        if :strict in flags, do: :error, else: lf(String.trim_leading(rest), acc, flags)

      {k, "=" <> rest} ->
        lf_value(k, rest, acc, flags)

      {k, rest} ->
        acc = if :keep_empty in flags, do: [{k, ""} | acc], else: acc
        lf(String.trim_leading(rest), acc, flags)
    end
  end

  defp lf_value(k, "\"" <> rest, acc, flags) do
    case quoted(rest, "") do
      {v, rest} -> lf(String.trim_leading(rest), [{k, v} | acc], flags)
      :error -> if :strict in flags, do: :error, else: {:ok, Enum.reverse(acc)}
    end
  end

  defp lf_value(k, rest, acc, flags) do
    {v, rest} = take_value(rest, "")
    acc = if v != "" or :keep_empty in flags, do: [{k, v} | acc], else: acc
    lf(String.trim_leading(rest), acc, flags)
  end

  defp take_key(<<c::utf8, _::binary>> = s, acc) when c in [?\s, ?\t, ?\n, ?=], do: {acc, s}
  defp take_key(<<c::utf8, rest::binary>>, acc), do: take_key(rest, acc <> <<c::utf8>>)
  defp take_key("", acc), do: {acc, ""}

  defp take_value(<<c::utf8, _::binary>> = s, acc) when c in [?\s, ?\t, ?\n], do: {acc, s}
  defp take_value(<<c::utf8, rest::binary>>, acc), do: take_value(rest, acc <> <<c::utf8>>)
  defp take_value("", acc), do: {acc, ""}

  defp quoted(<<?", rest::binary>>, acc), do: {acc, rest}
  defp quoted(<<?\\, c::utf8, rest::binary>>, acc), do: quoted(rest, acc <> <<c::utf8>>)
  defp quoted(<<c::utf8, rest::binary>>, acc), do: quoted(rest, acc <> <<c::utf8>>)
  defp quoted(_s, _acc), do: :error

  # an extracted label that collides with an existing one is renamed `<name>_extracted`, as Loki does
  defp add_labels(labels, found) do
    Enum.reduce(found, labels, fn {k, v}, acc ->
      if Map.has_key?(labels, k), do: Map.put(acc, k <> "_extracted", v), else: Map.put(acc, k, v)
    end)
  end

  @doc "A key as a label name: characters outside `[A-Za-z0-9_]` become `_`, a leading digit gets a `_`."
  @spec sanitize(String.t()) :: String.t()
  def sanitize(k) do
    s = Regex.replace(~r/[^A-Za-z0-9_]/, k, "_")
    if s =~ ~r/\A[0-9]/ or s == "", do: "_" <> s, else: s
  end

  @doc "A JSON value as label text (strings as is, other scalars as JSON)."
  def scalar(v) when is_binary(v), do: v
  def scalar(v) when is_boolean(v) or is_number(v), do: to_string(v)
  def scalar(nil), do: ""
  def scalar(v), do: Jason.encode!(v)

  # ---- label filters ----

  defp cond?({:and, a, b}, labels), do: cond?(a, labels) and cond?(b, labels)
  defp cond?({:or, a, b}, labels), do: cond?(a, labels) or cond?(b, labels)

  defp cond?({:cmp, l, op, v}, labels), do: cmp(Map.get(labels, l, ""), op, v)

  defp cmp(x, op, {:str, s}) when op in ["=", "=="], do: x == s
  defp cmp(x, "!=", {:str, s}), do: x != s
  defp cmp(x, "=~", {:re, re}), do: re_match?(re, x)
  defp cmp(x, "!~", {:re, re}), do: not re_match?(re, x)
  defp cmp(x, op, {:num, n}), do: number_cmp(to_number(x), op, n)
  defp cmp(x, op, {:dur, s}), do: number_cmp(to_duration(x), op, s)
  defp cmp(x, op, {:bytes, b}), do: number_cmp(to_bytes(x), op, b)

  defp number_cmp(nil, _op, _n), do: false
  defp number_cmp(x, op, n) when op in ["=", "=="], do: x == n
  defp number_cmp(x, "!=", n), do: x != n
  defp number_cmp(x, ">", n), do: x > n
  defp number_cmp(x, ">=", n), do: x >= n
  defp number_cmp(x, "<", n), do: x < n
  defp number_cmp(x, "<=", n), do: x <= n

  @doc false
  def to_number(x) when is_binary(x) do
    case Float.parse(String.trim(x)) do
      {f, ""} -> f
      _ -> nil
    end
  end

  def to_number(_x), do: nil

  defp to_duration(x) do
    case Parser.duration_seconds(x) do
      {:ok, s} -> s
      :error -> nil
    end
  end

  defp to_bytes(x) do
    case Parser.bytes(x) do
      {:ok, b} -> b
      :error -> nil
    end
  end

  # ---- formatting ----

  @doc false
  def render(tpl, e) do
    Enum.map_join(tpl, fn
      :line -> e.line
      {:label, l} -> Map.get(e.labels, l, "")
      text -> text
    end)
  end

  defp label_format({dst, {:rename, src}}, labels, _e) do
    case Map.pop(labels, src) do
      {nil, labels} -> labels
      {v, labels} -> Map.put(labels, dst, v)
    end
  end

  defp label_format({dst, {:tpl, tpl}}, labels, e),
    do: Map.put(labels, dst, render(tpl, %{e | labels: labels}))

  defp drop?({k, v}, ms), do: Enum.any?(ms, &label_match?(&1, k, v))
  defp keep?({k, v}, ms), do: Enum.any?(ms, &label_match?(&1, k, v))

  defp label_match?({l, nil}, k, _v), do: l == k
  defp label_match?({l, {op, x}}, k, v), do: l == k and match_value?(op, v, x)

  defp match_value?("=", v, x), do: v == x
  defp match_value?("!=", v, x), do: v != x
  defp match_value?("=~", v, {:re, re}), do: re_match?(re, v)
  defp match_value?("!~", v, {:re, re}), do: not re_match?(re, v)

  # ---- unwrap ----

  defp unwrap(e, l, conv) do
    case convert(Map.get(e.labels, l), conv) do
      nil -> nil
      v -> %{e | value: v, labels: Map.delete(e.labels, l)}
    end
  end

  defp convert(nil, _conv), do: nil
  defp convert(x, nil), do: to_number(x)
  defp convert(x, :duration), do: to_duration(x)
  defp convert(x, :bytes), do: to_bytes(x)
end
