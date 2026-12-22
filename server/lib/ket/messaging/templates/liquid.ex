defmodule Ket.Messaging.Templates.Liquid do
  @moduledoc """
  Liquid through `solid` (strict parsing, 05 §11.5) with Ket's escaping rules (§11.5.2):

    * `:html` (HTML and MJML bodies): every `{{ }}` output is HTML-escaped unless `raw` is its last filter;
    * `:json` (webhook, Slack, Discord and in-app bodies): every output is JSON-string escaped unless its last
      filter is `json` (a JSON value) or `raw`;
    * `:header` (subject, preheader): not escaped, but CR, LF and control characters are stripped;
    * `:text`: no escaping;
    * `:markdown` (legal documents, `Ket.Legal.Render`): Markdown characters are backslash-escaped and a line break is
      `<br>`; a value that prints as nothing leaves a marker with its name (`Filters.missing/1`) unless it
      has a `default` with a literal value.

  `parse/2` rewrites the parse tree once (an escape filter appended to each output; `assign` values are left
  alone, so an assigned value is escaped where it is printed; a printed `capture` was escaped inside it) and
  `analyze/1` lists what the source references: variable paths, `raw` outputs, local names, partials. A name that
  is both captured and re-bound (assign, for, tablerow, counter) is escaped where it is printed.
  """
  alias Ket.Messaging.Templates.Filters
  alias Solid.{AccessLiteral, Filter, Literal, Object, Variable}
  alias Solid.Tags.{AssignTag, CaptureTag, CounterTag, ForTag, RenderTag, TablerowTag}

  @type mode :: :html | :json | :header | :text | :markdown
  @escape "ket_escape"
  @control ~r/[\x00-\x1F\x7F]/u

  @doc "Parses `src` for `mode`: `{:ok, template, analysis}` or `{:error, [message]}` (line and column first)."
  @spec parse(String.t(), mode()) :: {:ok, Solid.Template.t(), map()} | {:error, [String.t()]}
  def parse(src, mode) when is_binary(src) do
    case Solid.parse(src) do
      {:ok, tpl} ->
        info = analyze(tpl.parsed_template)

        # a capture name that assign/for/tablerow/counter also binds may hold end-user data: escape it
        tree = rewrite(tpl.parsed_template, mode, info.captures -- info.rebound)
        {:ok, %{tpl | parsed_template: tree}, info}

      {:error, %Solid.TemplateError{errors: errors}} ->
        {:error,
         Enum.map(errors, fn e ->
           "line #{e.meta[:line]}, column #{e.meta[:column]}: #{e.reason}"
         end)}
    end
  end

  @doc """
  Renders a parsed template over `data` (string keys). `opts`: `mode`, `strict` (unknown variables are errors:
  previews and test sends), and the filter options of `Ket.Messaging.Templates.Filters` (`locale`, `tz`, `now`,
  `channel`). `{:ok, output, unknown_count}` or `{:error, [message]}`.
  """
  @spec render(Solid.Template.t(), map(), keyword()) ::
          {:ok, String.t(), non_neg_integer()} | {:error, [String.t()]}
  def render(tpl, data, opts) do
    mode = Keyword.fetch!(opts, :mode)
    strict = Keyword.get(opts, :strict, false)

    # unknown variables are always collected (counted in production, errors when strict); the render goes on
    case Solid.render(tpl, data, custom_filters: Filters.fun(mode, opts), strict_variables: true) do
      {:ok, out, errors} -> {:ok, finish(IO.iodata_to_binary(out), mode), length(errors)}
      {:error, errors, _partial} when strict -> {:error, Enum.map(errors, &message/1)}
      {:error, errors, out} -> {:ok, finish(IO.iodata_to_binary(out), mode), length(errors)}
    end
  rescue
    e -> {:error, [Exception.message(e)]}
  end

  defp finish(out, :header), do: out |> String.replace(@control, "") |> String.trim()
  defp finish(out, _mode), do: out

  defp message(%{__exception__: true} = e), do: Exception.message(e)
  defp message(e), do: inspect(e)

  # --- rewrite -----------------------------------------------------------------------------------------------------

  defp rewrite(tree, :text, _captures), do: walk(tree, &drop_raw/1)
  defp rewrite(tree, mode, captures), do: walk(tree, &escape(&1, mode, captures))

  # an `assign` keeps its value as computed; everything else is walked
  defp walk(%AssignTag{} = t, _f), do: t
  defp walk(%Object{} = o, f), do: f.(o)

  defp walk(%_{} = s, f),
    do: s |> Map.from_struct() |> Enum.reduce(s, fn {k, v}, acc -> %{acc | k => walk(v, f)} end)

  defp walk(l, f) when is_list(l), do: Enum.map(l, &walk(&1, f))
  defp walk(t, f) when is_tuple(t), do: t |> Tuple.to_list() |> walk(f) |> List.to_tuple()
  defp walk(%{} = m, f), do: Map.new(m, fn {k, v} -> {k, walk(v, f)} end)
  defp walk(v, _f), do: v

  defp drop_raw(%Object{filters: fs} = o) do
    case List.last(fs) do
      %Filter{function: "raw"} -> %{o | filters: Enum.drop(fs, -1)}
      _ -> o
    end
  end

  defp escape(%Object{filters: fs} = o, mode, captures) do
    last = List.last(fs)

    cond do
      match?(%Filter{function: "raw"}, last) -> %{o | filters: Enum.drop(fs, -1)}
      mode == :json and match?(%Filter{function: "json"}, last) -> o
      fs == [] and captured?(o.argument, captures) -> o
      true -> %{o | filters: fs ++ [%{escape_filter(o) | positional_arguments: printed(o, mode)}]}
    end
  end

  defp captured?(%Variable{identifier: id, accesses: []}, captures), do: id in captures
  defp captured?(_arg, _captures), do: false

  # the name of a printed variable, for the marker of an empty one
  defp printed(%Object{argument: %Variable{identifier: id, accesses: acc}} = o, :markdown)
       when is_binary(id) do
    # `default: "text"` allows it to be empty; `default: other.name` may still print nothing
    if Enum.any?(
         o.filters,
         &match?(%Filter{function: "default", positional_arguments: [%Literal{} | _]}, &1)
       ),
       do: [],
       else: [%Literal{loc: o.loc, value: Enum.join(path(id, acc), ".")}]
  end

  defp printed(_o, _mode), do: []

  defp escape_filter(o),
    do: %Filter{loc: o.loc, function: @escape, positional_arguments: [], named_arguments: %{}}

  # --- analysis ----------------------------------------------------------------------------------------------------

  @doc """
  What a parse tree references: `vars` (paths: the root name and the literal keys after it), `raw` (paths printed
  through `raw`), `locals` (assigned, captured, loop and counter names), `captures`, `rebound` (locals bound by
  anything but `capture`), `partials` (render tags).
  """
  @spec analyze(term()) :: map()
  def analyze(tree) do
    acc = %{
      vars: [],
      raw: [],
      locals: ["forloop", "tablerowloop"],
      captures: [],
      rebound: [],
      partials: 0
    }

    tree
    |> collect(acc)
    |> Map.new(fn {k, v} -> {k, if(is_list(v), do: Enum.uniq(v), else: v)} end)
  end

  defp collect(%Variable{identifier: id, accesses: acc} = v, a) when is_binary(id) do
    a = %{a | vars: [path(id, acc) | a.vars]}
    collect(Map.from_struct(v).accesses, a)
  end

  defp collect(%Object{argument: %Variable{identifier: id, accesses: acc}, filters: fs} = o, a)
       when is_binary(id) do
    a =
      if match?(%Filter{function: "raw"}, List.last(fs)),
        do: %{a | raw: [path(id, acc) | a.raw]},
        else: a

    collect_fields(o, a)
  end

  defp collect(%AssignTag{argument: v} = t, a), do: collect_fields(t, rebind(a, v))

  defp collect(%CaptureTag{argument: v} = t, a),
    do: collect_fields(t, %{local(a, v) | captures: [name(v) | a.captures]})

  defp collect(%ForTag{variable: v} = t, a), do: collect_fields(t, rebind(a, v))
  defp collect(%TablerowTag{variable: v} = t, a), do: collect_fields(t, rebind(a, v))
  defp collect(%CounterTag{argument: v} = t, a), do: collect_fields(t, rebind(a, v))
  defp collect(%RenderTag{} = t, a), do: collect_fields(t, %{a | partials: a.partials + 1})
  defp collect(%_{} = s, a), do: collect_fields(s, a)
  defp collect(l, a) when is_list(l), do: Enum.reduce(l, a, &collect/2)
  defp collect(t, a) when is_tuple(t), do: t |> Tuple.to_list() |> collect(a)
  defp collect(%{} = m, a), do: m |> Map.values() |> collect(a)
  defp collect(_v, a), do: a

  defp collect_fields(s, a), do: s |> Map.from_struct() |> Map.values() |> collect(a)

  defp local(a, v), do: %{a | locals: [name(v) | a.locals]}
  defp rebind(a, v), do: %{local(a, v) | rebound: [name(v) | a.rebound]}

  defp name(%Variable{identifier: id}) when is_binary(id), do: id
  defp name(v), do: to_string(v)

  defp path(id, accesses) do
    keys =
      Enum.reduce_while(accesses, [], fn
        %AccessLiteral{value: k}, ks when is_binary(k) -> {:cont, [k | ks]}
        _, ks -> {:halt, ks}
      end)

    [id | Enum.reverse(keys)]
  end
end
