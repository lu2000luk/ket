defmodule Ket.Analytics.Schema.Parser do
  @moduledoc false
  # The ClickHouse DDL reader behind `Ket.Analytics.Schema` (run at its compile time).

  @col_keywords ~w(DEFAULT MATERIALIZED ALIAS EPHEMERAL CODEC COMMENT TTL)
  @clauses ~r/\A[[:blank:]]*(ENGINE\s*=|PARTITION BY|PRIMARY KEY|ORDER BY|SAMPLE BY|TTL|SETTINGS)\s*/
  @copy ~r/\ACREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?\{database\}\.(\w+)\s*(?:\{on_cluster\})?\s*AS\s+\{database\}\.(\w+)\s*(.*)\z/s
  @create ~r/\ACREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?\{database\}\.(\w+)[^(]*\(/s
  @mv ~r/\ACREATE\s+MATERIALIZED\s+VIEW\s+(?:IF\s+NOT\s+EXISTS\s+)?\{database\}\.(\w+).*?\bTO\s+\{database\}\.(\w+)\s+AS\s+(.*)\z/s
  @alter ~r/\AALTER\s+TABLE\s+\{database\}\.(\w+)\s*(?:\{on_cluster\})?\s*(.*)\z/s

  @doc false
  # run at compile time over the compiled-in priv/ch/migrations files; no request input reaches `files`
  # sobelow_skip ["Traversal.FileModule"]
  def parse(files) do
    Enum.reduce(files, {%{}, [], []}, fn file, acc ->
      [v, _] = file |> Path.basename(".sql") |> String.split("_", parts: 2)
      version = String.to_integer(v)

      file
      |> File.read!()
      |> statements()
      |> Enum.reduce(acc, &apply_stmt(&1, version, &2))
    end)
  end

  defp statements(sql) do
    sql
    |> String.split(~r/;[ \t]*(?:\r?\n|$)/)
    |> Enum.map(&split_header/1)
    |> Enum.reject(fn {_h, body} -> body == "" end)
  end

  # the comment block directly above the statement, and the statement without comments
  defp split_header(chunk) do
    lines = String.split(chunk, ~r/\r?\n/)
    {pre, rest} = Enum.split_while(lines, &(String.trim(&1) == "" or comment?(&1)))
    header = pre |> Enum.reverse() |> Enum.take_while(&comment?/1) |> Enum.reverse()

    cluster_only =
      Enum.any?(lines, &Regex.match?(~r/^--\s*ket:cluster_only\s*$/, String.trim(&1)))

    body =
      rest
      |> Enum.map(&String.replace(&1, ~r/\s--.*$/, ""))
      |> Enum.reject(&comment?/1)
      |> Enum.join("\n")
      |> String.trim()

    {{Enum.join(header, "\n"), cluster_only}, body}
  end

  defp comment?(line), do: String.starts_with?(String.trim_leading(line), "--")

  defp apply_stmt({{header, cluster_only}, body}, version, {tables, rollups, order} = acc) do
    cond do
      m = Regex.run(@copy, body) ->
        [_, name, from, tail] = m
        copy = Map.fetch!(tables, from)
        spec = table(name, version, [], tail, header, cluster_only)
        put_table(acc, name, %{spec | columns: copy.columns})

      m = Regex.run(@create, body, return: :index) ->
        [{_, open}, {ns, nl} | _] = m
        name = binary_part(body, ns, nl)
        {cols, tail} = block(body, open)
        put_table(acc, name, table(name, version, cols, tail, header, cluster_only))

      m = Regex.run(@mv, body) ->
        [_, mv, target, select] = m
        source = Regex.run(~r/\bFROM\s+\{database\}\.(\w+)/, select, capture: :all_but_first)
        rollup = %{name: mv, target: target, source: source && hd(source), version: version}
        {tables, rollups ++ [rollup], order}

      m = Regex.run(@alter, body) ->
        [_, name, actions] = m

        case tables do
          %{^name => t} -> {Map.put(tables, name, alter(t, actions)), rollups, order}
          _ -> acc
        end

      true ->
        acc
    end
  end

  defp put_table({tables, rollups, order} = acc, name, spec) do
    if Map.has_key?(tables, name),
      do: acc,
      else: {Map.put(tables, name, spec), rollups, [name | order]}
  end

  # the text inside the parenthesis opened at `open - 1` and the text after its close
  defp block(body, open) do
    rest = binary_part(body, open, byte_size(body) - open)
    {inner, tail} = take_group(rest, 1, [])
    {split_top(inner, ?,), tail}
  end

  defp take_group(<<?), rest::binary>>, 1, acc),
    do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

  defp take_group(<<?), rest::binary>>, d, acc), do: take_group(rest, d - 1, [?) | acc])
  defp take_group(<<?(, rest::binary>>, d, acc), do: take_group(rest, d + 1, [?( | acc])

  defp take_group(<<?', rest::binary>>, d, acc) do
    {lit, rest} = take_quoted(rest, [?'])
    take_group(rest, d, [lit | acc])
  end

  defp take_group(<<c, rest::binary>>, d, acc), do: take_group(rest, d, [c | acc])

  defp take_quoted(<<?\\, c, rest::binary>>, acc), do: take_quoted(rest, [c, ?\\ | acc])
  defp take_quoted(<<?', rest::binary>>, acc), do: {[?' | acc] |> Enum.reverse(), rest}
  defp take_quoted(<<c, rest::binary>>, acc), do: take_quoted(rest, [c | acc])

  @doc false
  # splits at `sep` outside parentheses and quotes; parts trimmed, empty ones dropped
  def split_top(text, sep), do: split_top(text, sep, 0, false, [], [])

  defp split_top(<<>>, _sep, _d, _q, cur, parts), do: finish([cur | parts])

  defp split_top(<<?\\, c, rest::binary>>, sep, d, true, cur, parts),
    do: split_top(rest, sep, d, true, [c, ?\\ | cur], parts)

  defp split_top(<<?', rest::binary>>, sep, d, q, cur, parts),
    do: split_top(rest, sep, d, not q, [?' | cur], parts)

  defp split_top(<<c, rest::binary>>, sep, d, true, cur, parts),
    do: split_top(rest, sep, d, true, [c | cur], parts)

  defp split_top(<<?(, rest::binary>>, sep, d, q, cur, parts),
    do: split_top(rest, sep, d + 1, q, [?( | cur], parts)

  defp split_top(<<?), rest::binary>>, sep, d, q, cur, parts),
    do: split_top(rest, sep, d - 1, q, [?) | cur], parts)

  defp split_top(<<c, rest::binary>>, sep, 0, false, cur, parts) when c == sep,
    do: split_top(rest, sep, 0, false, [], [cur | parts])

  defp split_top(<<c, rest::binary>>, sep, d, q, cur, parts),
    do: split_top(rest, sep, d, q, [c | cur], parts)

  defp finish(parts) do
    parts
    |> Enum.reverse()
    |> Enum.map(&(&1 |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()))
    |> Enum.reject(&(&1 == ""))
  end

  defp table(name, version, elems, tail, header, cluster_only) do
    clauses = clauses(tail)
    {engine, args} = engine(clauses["ENGINE"])

    %{
      name: name,
      version: version,
      columns: for(e <- elems, c <- [column(e)], c != nil, do: c),
      engine: engine,
      engine_args: args,
      partition_by: clauses["PARTITION BY"],
      order_by: clauses["ORDER BY"],
      ttl: clauses["TTL"],
      cluster_only: cluster_only,
      sql_exposed: exposed(header),
      dsr: dsr(header)
    }
  end

  # a clause starts a line; continuation lines belong to the clause above
  defp clauses(tail) do
    tail
    |> String.split(~r/\r?\n/)
    |> Enum.reduce([], &clause_line/2)
    |> Map.new(fn {k, v} -> {k, v |> IO.iodata_to_binary() |> String.trim()} end)
  end

  defp clause_line(line, acc) do
    case {Regex.run(@clauses, line, return: :index), acc} do
      {[{0, len}, {ks, kl}], _} ->
        key = line |> binary_part(ks, kl) |> String.replace(~r/\s*=$/, "")
        [{key, [binary_part(line, len, byte_size(line) - len)]} | acc]

      {nil, [{k, v} | rest]} ->
        [{k, [v, "\n", line]} | rest]

      {nil, []} ->
        acc
    end
  end

  defp engine(nil), do: {nil, nil}

  defp engine(text) do
    text = String.replace(text, "{engine}", "")

    case Regex.run(~r/\A(\w+)(?:\((.*)\))?\s*\z/s, text) do
      [_, kind, args] -> {kind, args}
      [_, kind] -> {kind, nil}
      nil -> {text, nil}
    end
  end

  defp column(elem) do
    if Regex.match?(~r/\A(INDEX|PROJECTION|CONSTRAINT)\b/i, elem), do: nil, else: col_def(elem)
  end

  defp col_def(elem) do
    [name | words] = split_top(String.replace(elem, ~r/\s+/, " "), ?\s)
    {type, rest} = Enum.split_while(words, &(not keyword?(&1)))

    {kind, default} =
      case rest do
        [k | expr] when k in ~w(DEFAULT MATERIALIZED ALIAS EPHEMERAL) ->
          d = expr |> Enum.take_while(&(not keyword?(&1))) |> Enum.join(" ")
          {kind(k), if(d == "", do: nil, else: d)}

        _ ->
          {:plain, nil}
      end

    %{name: String.trim(name, "`"), type: Enum.join(type, " "), default: default, kind: kind}
  end

  # `CODEC(ZSTD(1))` is one word: a keyword may run into its parenthesis
  defp keyword?(word),
    do: Enum.any?(@col_keywords, &(word == &1 or String.starts_with?(word, &1 <> "(")))

  defp kind("DEFAULT"), do: :plain
  defp kind("MATERIALIZED"), do: :materialized
  defp kind("ALIAS"), do: :alias
  defp kind("EPHEMERAL"), do: :ephemeral

  defp alter(t, actions) do
    actions
    |> split_top(?,)
    |> Enum.reduce(t, &action/2)
  end

  defp action(a, t) do
    a = String.replace(a, ~r/\s+/, " ")

    cond do
      m = Regex.run(~r/\AADD COLUMN (?:IF NOT EXISTS )?(.*?)(?: (AFTER) (\S+)| (FIRST))?\z/s, a) ->
        add_column(t, m)

      m = Regex.run(~r/\AMODIFY COLUMN (?:IF EXISTS )?(.*)\z/, a) ->
        c = col_def(Enum.at(m, 1))

        %{
          t
          | columns:
              Enum.map(t.columns, &if(&1.name == c.name, do: %{&1 | type: c.type}, else: &1))
        }

      m = Regex.run(~r/\ADROP COLUMN (?:IF EXISTS )?(\S+)\z/, a) ->
        %{t | columns: Enum.reject(t.columns, &(&1.name == Enum.at(m, 1)))}

      m = Regex.run(~r/\AMODIFY TTL (.*)\z/, a) ->
        %{t | ttl: Enum.at(m, 1)}

      # the sorting key gains columns added in the same ALTER (ai_spend_* gain `app`, 0165)
      m = Regex.run(~r/\AMODIFY ORDER BY (.*)\z/, a) ->
        %{t | order_by: String.trim(Enum.at(m, 1))}

      true ->
        t
    end
  end

  defp add_column(t, [_, def_text | pos]) do
    c = col_def(def_text)

    cond do
      Enum.any?(t.columns, &(&1.name == c.name)) ->
        t

      match?(["AFTER", _], pos) ->
        i = Enum.find_index(t.columns, &(&1.name == List.last(pos))) || length(t.columns) - 1
        %{t | columns: List.insert_at(t.columns, i + 1, c)}

      pos != [] and List.last(pos) == "FIRST" ->
        %{t | columns: [c | t.columns]}

      true ->
        %{t | columns: t.columns ++ [c]}
    end
  end

  defp exposed(header) do
    case Regex.run(~r/--\s*ket:sql_exposed:\s*(true|false)/, header) do
      [_, v] -> v == "true"
      nil -> nil
    end
  end

  defp dsr(header) do
    cond do
      m = Regex.run(~r/--\s*ket:dsr\s+subject_columns=(\S+)(?:\s+mode=(\S+))?/, header) ->
        [_, cols | mode] = m
        {:subject, String.split(cols, ","), List.first(mode)}

      m = Regex.run(~r/--\s*ket:dsr\s+exempt=(\S+)/, header) ->
        {:exempt, Enum.at(m, 1)}

      true ->
        nil
    end
  end
end
