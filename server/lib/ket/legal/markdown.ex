defmodule Ket.Legal.Markdown do
  @moduledoc """
  The Markdown of legal documents (22 §12.1), parsed once into the blocks both outputs use: the PDF layout
  (`runtime/render/src/legal.ts`) and `html/1`. Supported: headings, paragraphs, bold, italics, code, links
  (`[text](https://…)`, `<https://…>`, `mailto:`), quotes, pipe tables, `---`, nested lists with `-`, `1.`, `1)` or
  `(a)` markers, `<br>`, a trailing backslash as a line break, `<!-- pagebreak -->` and the signature tags
  (`{% signature "party" %}`, `Ket.Legal.Render`). Other HTML prints as written, never as markup: a document can hold
  text typed by its counterparty.
  """

  @type run :: %{
          optional(:s) => String.t(),
          optional(:b) => true,
          optional(:i) => true,
          optional(:u) => String.t(),
          optional(:f) => String.t(),
          optional(:w) => String.t(),
          optional(:l) => String.t()
        }
  @type block :: map()

  @item ~r/\A(\s*)([-*+]|\d{1,4}[.)]|\((?:[a-z]|[ivxl]{2,5}|\d{1,3})\))\s+(.*)\z/su
  @delimiter ~r/\A\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*\z/
  @punct ~c"!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~"

  # --- blocks -------------------------------------------------------------------------------------------------------

  @doc "The blocks of `md`."
  @spec blocks(String.t()) :: [block()]
  def blocks(md) do
    md
    |> String.replace(~r/\r\n?/, "\n")
    |> String.replace(~r/^[ \t]*<!--\s*pagebreak\s*-->[ \t]*$/m, "\n\f\n")
    # an escaped `<` comes from a value: it never starts a comment that would hide the text after it
    |> String.replace(~r/(?<!\\)<!--.*?-->/s, "")
    |> String.split("\n")
    |> parse(%{para: [], out: [], lists: []})
  end

  # state: `para` the open paragraph's lines (reversed), `out` blocks (reversed), `lists` the indents of the open list
  # levels, innermost first
  defp parse([], st), do: st |> flush() |> Map.fetch!(:out) |> Enum.reverse()

  defp parse([line | rest] = lines, st) do
    text = String.trim(line)

    cond do
      line == "\f" ->
        parse(rest, add(st, %{t: "pb"}))

      # ends the paragraph; the list stays open for an indented one
      text == "" ->
        parse(rest, flush(st))

      text =~ ~r/\A(-{3,}|\*{3,}|_{3,})\z/ ->
        parse(rest, add(st, %{t: "hr"}))

      text =~ ~r/\A\#{1,6}\s/ ->
        [marks, title] = String.split(text, ~r/\s+/, parts: 2)
        title = String.replace(title, ~r/\s+#+\z/, "")
        parse(rest, add(st, %{t: "h", l: byte_size(marks), r: inline(title)}))

      String.starts_with?(text, ">") ->
        quoted(lines, st)

      table?(lines) ->
        table(lines, st)

      item = Regex.run(@item, line, capture: :all_but_first) ->
        parse(rest, item(flush(st), item))

      true ->
        parse(rest, continue(st, line))
    end
  end

  defp add(st, block) do
    st = flush(st)
    %{st | out: [block | st.out], lists: []}
  end

  defp continue(%{para: []} = st, line) do
    # after a blank line, only an indented line still belongs to the open list
    if st.lists != [] and indent(line) == 0,
      do: %{st | lists: [], para: [line]},
      else: %{st | para: [line]}
  end

  defp continue(st, line), do: %{st | para: [line | st.para]}

  defp item(st, [spaces, marker, text]) do
    at = indent(spaces)
    lists = [at | Enum.drop_while(st.lists, &(&1 >= at))]
    marker = if marker in ["-", "*", "+"], do: "•", else: marker
    %{st | lists: lists, para: [{marker, text}]}
  end

  defp flush(%{para: []} = st), do: st

  defp flush(%{para: para} = st) do
    {marker, lines} =
      case Enum.reverse(para) do
        [{marker, first} | more] -> {marker, [first | more]}
        lines -> {nil, lines}
      end

    runs = lines |> Enum.map_join("\n", &String.trim_leading/1) |> String.trim() |> inline()

    block =
      if st.lists == [],
        do: %{t: "p", r: runs},
        else: %{t: "li", d: length(st.lists) - 1, m: marker, r: runs}

    %{st | para: [], out: [block | st.out]}
  end

  defp indent(line) do
    line
    |> String.replace("\t", "    ")
    |> then(&(String.length(&1) - String.length(String.trim_leading(&1))))
  end

  defp quoted(lines, st) do
    {inner, rest} = Enum.split_while(lines, &String.starts_with?(String.trim(&1), ">"))

    blocks =
      inner
      |> Enum.map(&String.replace(&1, ~r/\A\s*>\s?/, ""))
      |> parse(%{para: [], out: [], lists: []})
      |> Enum.map(fn
        %{t: "p"} = p -> Map.update(p, :q, 1, &(&1 + 1))
        b -> b
      end)

    st = flush(st)
    parse(rest, %{st | lists: [], out: Enum.reverse(blocks) ++ st.out})
  end

  defp table?([head, delimiter | _]),
    do:
      String.contains?(head, "|") and String.contains?(delimiter, "-") and
        delimiter =~ @delimiter and length(cells(head)) == length(cells(delimiter))

  defp table?(_), do: false

  defp table([head, delimiter | rest], st) do
    header = cells(head)
    n = length(header)
    {rows, rest} = Enum.split_while(rest, &(String.contains?(&1, "|") and String.trim(&1) != ""))

    block = %{
      t: "tb",
      h: Enum.map(header, &inline/1),
      rows:
        for(
          row <- rows,
          do:
            row
            |> cells()
            |> Stream.concat(Stream.cycle([""]))
            |> Enum.take(n)
            |> Enum.map(&inline/1)
        ),
      a: Enum.map(cells(delimiter), &align/1)
    }

    parse(rest, add(st, block))
  end

  defp align(cell) do
    case {String.starts_with?(cell, ":"), String.ends_with?(cell, ":")} do
      {true, true} -> "c"
      {false, true} -> "r"
      _ -> "l"
    end
  end

  # the cells of a table line, split at unescaped pipes
  defp cells(line) do
    line
    |> String.trim()
    |> String.replace(~r/\A\|/, "")
    |> String.replace(~r/(?<!\\)\|\z/, "")
    |> String.split(~r/(?<!\\)\|/)
    |> Enum.map(&String.trim/1)
  end

  # --- inline -------------------------------------------------------------------------------------------------------

  @doc "The runs of one line of text."
  @spec inline(String.t()) :: [run()]
  def inline(text), do: text |> tokens(" ", []) |> style(%{}, []) |> merge()

  # tokens: a string, `{:mark, "**"}` (may open or close), `{:run, run}`, `{:link, runs, url}`
  defp tokens("", _prev, acc), do: Enum.reverse(acc)

  defp tokens("\\\n" <> rest, _prev, acc), do: tokens(trim(rest), "\n", ["\n" | acc])

  defp tokens(<<?\\, c, rest::binary>>, _prev, acc) when c in @punct,
    do: tokens(rest, <<c>>, [<<c>> | acc])

  defp tokens("  \n" <> rest, _prev, acc), do: tokens(trim(rest), "\n", ["\n" | acc])
  defp tokens("\n" <> rest, _prev, acc), do: tokens(rest, " ", [" " | acc])

  defp tokens("`" <> rest, prev, acc) do
    case String.split(rest, "`", parts: 2) do
      [code, rest] -> tokens(rest, "`", [code | acc])
      _ -> literal("`" <> rest, prev, acc)
    end
  end

  defp tokens("<" <> rest = all, prev, acc) do
    cond do
      m = Regex.run(~r{\Abr\s*/?>\s*}i, rest) ->
        tokens(skip(rest, m), "\n", ["\n" | acc])

      m = Regex.run(~r{\A((?:https?://|mailto:)[^\s<>]+)>}, rest) ->
        url = m |> Enum.at(1) |> String.replace(~r/\\([[:punct:]])/, "\\1")
        shown = String.replace_prefix(url, "mailto:", "")
        tokens(skip(rest, m), ">", [{:link, [%{s: shown}], url} | acc])

      true ->
        literal(all, prev, acc)
    end
  end

  defp tokens("[" <> rest = all, prev, acc) do
    case Regex.run(~r/\A((?:[^\[\]\\]|\\.)+)\]\(\s*((?:[^\s()\\]|\\.)+)\s*\)/s, rest) do
      [_, text, url] = m -> tokens(skip(rest, m), ")", [{:link, inline(text), url} | acc])
      nil -> literal(all, prev, acc)
    end
  end

  defp tokens("{%" <> rest = all, prev, acc) do
    case Regex.run(~r/\A (signature|initials|date_signed) "(\w+)"(?:, "([^"]+)")? %}/u, rest) do
      [_, kind, role | label] = m ->
        run = %{f: kind, w: role, l: List.first(label) || label(kind)}
        tokens(skip(rest, m), " ", [{:run, run} | acc])

      nil ->
        literal(all, prev, acc)
    end
  end

  defp tokens(<<c, c, rest::binary>>, prev, acc) when c in [?*, ?_],
    do: mark(<<c, c>>, rest, prev, acc)

  defp tokens(<<c, rest::binary>>, prev, acc) when c in [?*, ?_],
    do: mark(<<c>>, rest, prev, acc)

  defp tokens(text, prev, acc), do: literal(text, prev, acc)

  # emphasis touches a word on one side; `_` inside a word is an underscore
  defp mark(m, rest, prev, acc) do
    next = String.first(rest) || " "
    opens = next =~ ~r/\S/
    closes = prev =~ ~r/\S/
    inside = String.starts_with?(m, "_") and prev =~ ~r/\w/u and next =~ ~r/\w/u

    token = if (opens or closes) and not inside, do: {:mark, m, opens, closes}, else: m
    tokens(rest, m, [token | acc])
  end

  # plain text up to the next special character
  defp literal(<<c::utf8, rest::binary>>, _prev, acc) do
    case Regex.run(~r/\A[^\\\n`<\[{*_ ]+/u, rest) do
      [plain] -> tokens(skip(rest, [plain]), String.last(plain), [<<c::utf8>> <> plain | acc])
      nil -> tokens(rest, <<c::utf8>>, [<<c::utf8>> | acc])
    end
  end

  defp skip(text, [m | _]), do: binary_part(text, byte_size(m), byte_size(text) - byte_size(m))
  defp trim(text), do: String.trim_leading(text)

  defp label("signature"), do: "Signature"
  defp label("initials"), do: "Initials"
  defp label("date_signed"), do: "Date"

  # marks to styles: a mark closes when the same one is open, else opens when the same one still follows
  defp style([], _open, acc), do: Enum.reverse(acc)

  defp style([{:mark, m, opens, closes} | rest], open, acc) do
    cond do
      open[m] && closes ->
        style(rest, Map.delete(open, m), acc)

      opens and not Map.has_key?(open, m) and Enum.any?(rest, &match?({:mark, ^m, _, true}, &1)) ->
        style(rest, Map.put(open, m, true), acc)

      true ->
        style([m | rest], open, acc)
    end
  end

  defp style([{:run, run} | rest], open, acc), do: style(rest, open, [run | acc])

  defp style([{:link, runs, url} | rest], open, acc) do
    url = String.replace(url, ~r/\\([[:punct:]])/, "\\1")

    # javascript: and other schemes keep their text only
    link =
      if url =~ ~r{\A(https?://|mailto:)[^\s"<>]+\z}, do: %{u: url}, else: %{}

    linked = for r <- runs, do: r |> Map.merge(styles(open)) |> Map.merge(link)
    style(rest, open, Enum.reverse(linked) ++ acc)
  end

  defp style([text | rest], open, acc) when is_binary(text),
    do: style(rest, open, [Map.put(styles(open), :s, text) | acc])

  defp styles(open) do
    %{}
    |> then(&if(open["**"] || open["__"], do: Map.put(&1, :b, true), else: &1))
    |> then(&if(open["*"] || open["_"], do: Map.put(&1, :i, true), else: &1))
  end

  defp merge([%{s: a} = x, %{s: b} = y | rest]) do
    if Map.delete(x, :s) == Map.delete(y, :s),
      do: merge([%{x | s: a <> b} | rest]),
      else: [x | merge([y | rest])]
  end

  defp merge([x | rest]), do: [x | merge(rest)]
  defp merge([]), do: []

  # --- html ---------------------------------------------------------------------------------------------------------

  @doc """
  `blocks` as HTML: headings, paragraphs, lists, tables, quotes and links with every text escaped, and a
  `<span class="ket-field" data-kind data-role>` per signature field.
  """
  @spec html([block()]) :: String.t()
  def html(blocks) do
    {out, open} = Enum.reduce(blocks, {[], []}, &html_block/2)
    IO.iodata_to_binary([out, close(open)])
  end

  defp html_block(%{t: "li"} = b, {out, open}) do
    tag = list_tag(b.m)
    text = runs_html(b.r)

    cond do
      # a further paragraph of the open item
      b.m == nil and open != [] ->
        inner = Enum.take_while(open, &(elem(&1, 0) > b.d))
        {[out, close(inner), "<p>", text, "</p>"], open -- inner}

      match?([{d, ^tag} | _] when d == b.d, Enum.drop_while(open, &(elem(&1, 0) > b.d))) ->
        inner = Enum.take_while(open, &(elem(&1, 0) > b.d))
        {[out, close(inner), "</li><li>", text], open -- inner}

      true ->
        keep = Enum.drop_while(open, &(elem(&1, 0) >= b.d))
        gone = Enum.take(open, length(open) - length(keep))
        {[out, close(gone), open_list(tag, b.m), "<li>", text], [{b.d, tag} | keep]}
    end
  end

  defp html_block(b, {out, open}), do: {[out, close(open), plain_block(b), "\n"], []}

  defp plain_block(%{t: "h"} = b), do: ["<h#{b.l}>", runs_html(b.r), "</h#{b.l}>"]

  defp plain_block(%{t: "p"} = b) do
    q = Map.get(b, :q, 0)

    [
      List.duplicate("<blockquote>", q),
      "<p>",
      runs_html(b.r),
      "</p>",
      List.duplicate("</blockquote>", q)
    ]
  end

  defp plain_block(%{t: "tb"} = b) do
    [
      "<table><thead>",
      row_html(b.h, b.a, "th"),
      "</thead><tbody>",
      Enum.map(b.rows, &row_html(&1, b.a, "td")),
      "</tbody></table>"
    ]
  end

  defp plain_block(%{t: "hr"}), do: "<hr>"
  defp plain_block(%{t: "pb"}), do: ~s(<hr class="ket-pagebreak">)

  defp row_html(cells, aligns, tag) do
    [
      "<tr>",
      for(
        {c, a} <- Enum.zip(cells, aligns),
        do: ["<", tag, align_html(a), ">", runs_html(c), "</", tag, ">"]
      ),
      "</tr>"
    ]
  end

  defp align_html("c"), do: ~s( align="center")
  defp align_html("r"), do: ~s( align="right")
  defp align_html(_), do: ""

  defp list_tag("•"), do: "ul"
  defp list_tag(nil), do: "ul"
  defp list_tag(_), do: "ol"

  defp open_list("ul", _marker), do: "<ul>"

  defp open_list("ol", marker) do
    case Regex.run(~r/\A\(?([a-z]+|\d+)/, marker) do
      [_, <<c, _::binary>> = n] when c in ?0..?9 -> ~s(<ol start="#{n}">)
      _ -> ~s(<ol type="a">)
    end
  end

  defp close(open), do: for({_, tag} <- open, do: ["</li></", tag, ">"])

  defp runs_html(runs), do: Enum.map(runs, &run_html/1)

  defp run_html(%{f: kind, w: role, l: label}),
    do: ~s(<span class="ket-field" data-kind="#{kind}" data-role="#{role}">#{esc(label)}</span>)

  defp run_html(%{s: s} = r) do
    text = s |> esc() |> String.replace("\n", "<br>")
    text = if r[:b], do: ["<strong>", text, "</strong>"], else: text
    text = if r[:i], do: ["<em>", text, "</em>"], else: text

    if r[:u],
      do: [~s(<a href="), esc(r.u), ~s(" rel="noopener noreferrer">), text, "</a>"],
      else: text
  end

  defp esc(s), do: Plug.HTML.html_escape(s)
end
