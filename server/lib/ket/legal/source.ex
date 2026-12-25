defmodule Ket.Legal.Source do
  @moduledoc """
  The file form of a legal template (22 §12), the same for the built-in ones (`priv/legal/templates`) and a
  project's repository (`legal/`):

    * `<key>.md`: front matter (`---`, `key: value` lines, `---`) with `name`, `title`, `type`, `audience`, `locale` (all
      optional: type `custom`, locale `en`, name and title from the key), then the body;
    * `<key>.<locale>.md`: the same document in another locale (front matter `title`);
    * `<key>.json`: `{"vars_schema": {…}, "filled_by": {…}}`, for a template with variables of its own.
  """
  alias Ket.Legal.{Settings, Template}

  @name ~r/\A([a-z0-9][a-z0-9_-]{0,63})(?:\.([A-Za-z0-9-]+))?\.(md|json)\z/

  @type item :: %{
          key: String.t(),
          name: String.t(),
          type: String.t(),
          audience: String.t(),
          content: map(),
          digest: String.t()
        }

  @doc """
  The templates of `files` (`%{name => bytes}`), sorted by key: `{:ok, [item]}` or `{:error, {file, message}}`. Files
  with other names (a README) are left alone.
  """
  @spec parse(%{String.t() => binary()}) ::
          {:ok, [item()]} | {:error, {String.t(), String.t()}}
  def parse(files) do
    known =
      for {file, bin} <- files,
          [_, key, locale, ext] <- [Regex.run(@name, file)],
          do: {key, locale, ext, file, bin}

    known
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn {key, parts}, {:ok, acc} ->
      case item(key, parts) do
        {:ok, item} -> {:cont, {:ok, [item | acc]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
    |> then(fn
      {:ok, items} -> {:ok, Enum.reverse(items)}
      e -> e
    end)
  end

  defp item(key, parts) do
    main = Enum.find(parts, &match?({_, "", "md", _, _}, &1))
    others = for {_, loc, "md", file, bin} <- parts, loc != "", do: {loc, file, bin}
    json = Enum.find(parts, &match?({_, "", "json", _, _}, &1))

    with {:main, {_, _, _, file, bin}} <- {:main, main},
         {:ok, front, body} <- text(file, bin),
         front = defaults(front, key),
         :ok <- known_fields(file, front),
         {:ok, vars} <- vars(json),
         {:ok, locales} <- locales(others, front, body) do
      content = Map.merge(vars, %{"default_locale" => front["locale"], "locales" => locales})

      {:ok,
       %{
         key: key,
         name: front["name"],
         type: front["type"],
         audience: front["audience"],
         content: content,
         digest: digest(content)
       }}
    else
      {:main, nil} ->
        {_, _, _, file, _} = hd(parts)
        {:error, {file, "needs #{key}.md beside it, the template in its default locale"}}

      e ->
        e
    end
  end

  defp defaults(front, key) do
    name = front["name"] || front["title"] || humanize(key)
    type = front["type"] || "custom"

    Map.merge(
      %{
        "name" => name,
        "title" => name,
        "type" => type,
        "audience" => Template.default_audience(type),
        "locale" => "en"
      },
      front
    )
  end

  # the default text and those of `<key>.<locale>.md`
  defp locales(others, %{"title" => title} = front, body) do
    default = %{front["locale"] => %{"title" => title, "body" => body}}

    Enum.reduce_while(others, {:ok, default}, fn {loc, file, bin}, {:ok, acc} ->
      case text(file, bin) do
        {:ok, f, b} ->
          {:cont, {:ok, Map.put(acc, loc, %{"title" => f["title"] || title, "body" => b})}}

        e ->
          {:halt, e}
      end
    end)
  end

  defp known_fields(file, %{"type" => type, "audience" => audience, "locale" => locale}) do
    cond do
      type not in Template.types() ->
        {:error, {file, "type #{type} is unknown: use #{Enum.join(Template.types(), ", ")}"}}

      audience not in Template.audiences() ->
        {:error, {file, "audience #{audience} is unknown: use customer, own or public"}}

      not Settings.locale?(locale) ->
        {:error, {file, "locale #{locale} is not a locale such as en or pt-BR"}}

      true ->
        :ok
    end
  end

  defp vars(nil), do: {:ok, %{"vars_schema" => %{}, "filled_by" => %{}}}

  defp vars({_, _, _, file, bin}) do
    case Jason.decode(bin) do
      {:ok, %{} = m} ->
        {:ok, %{"vars_schema" => m["vars_schema"] || %{}, "filled_by" => m["filled_by"] || %{}}}

      _ ->
        {:error, {file, "is not a JSON object with vars_schema and filled_by"}}
    end
  end

  # front matter fields and the body
  defp text(file, bin) do
    if String.valid?(bin) do
      body = String.replace(bin, "\r\n", "\n")

      case Regex.run(~r/\A---\n(.*?)\n---\n(.*)\z/s, body) do
        [_, front, body] -> {:ok, fields(front), String.trim_leading(body)}
        nil -> {:ok, %{}, body}
      end
    else
      {:error, {file, "is not UTF-8 text"}}
    end
  end

  # `key: value` lines (no YAML parser at runtime); a value may be quoted
  defp fields(front) do
    for line <- String.split(front, "\n"),
        [k, v] <- [String.split(line, ":", parts: 2)],
        into: %{},
        do: {String.trim(k), v |> String.trim() |> unquote_value()}
  end

  defp unquote_value(<<q, _, _::binary>> = v) when q in [?", ?'] do
    if String.ends_with?(v, <<q>>), do: String.slice(v, 1..-2//1), else: v
  end

  defp unquote_value(v), do: v

  defp humanize(key), do: key |> String.replace(~r/[-_]+/, " ") |> String.capitalize()

  @doc "The digest of a template content: the same text is the same version."
  @spec digest(map()) :: String.t()
  def digest(content) do
    content
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end
end
