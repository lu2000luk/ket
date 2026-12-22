defmodule Ket.DataRequests.Markdown do
  @moduledoc """
  The markdown of a form's texts (14 §14.4) as HTML: headings, lists, paragraphs (a line break stays one), bold, italic,
  code and http(s), mailto and tel links. Everything else, raw HTML too, is shown as typed.
  """

  @link ~r/\[([^\]\n]+)\]\(((?:https?:\/\/|mailto:|tel:)[^)\s]+)\)/
  @bare ~r/https?:\/\/[^\s<>"\x00]+[^\s<>"\x00.,;:!?)]/
  @code ~r/`([^`\n]+)`/

  @doc "`text` as HTML, `\"\"` for nothing."
  @spec html(String.t() | nil) :: String.t()
  def html(nil), do: ""

  def html(text) do
    text
    |> String.replace(["\r\n", "\r"], "\n")
    |> String.replace("\0", "")
    # a heading stands alone without a blank line around it
    |> String.replace(~r/^(\#{1,6} .*)$/m, "\n\\1\n")
    |> String.split(~r/\n[ \t]*\n/, trim: true)
    |> Enum.map_join(&(&1 |> String.trim("\n") |> block()))
  end

  defp block(""), do: ""

  defp block("#" <> _ = b) do
    case Regex.run(~r/\A(\#{1,6}) (.*)\z/, b) do
      # the page's title is its only h1
      [_, marks, text] -> tag("h#{min(byte_size(marks) + 1, 4)}", inline(text))
      nil -> paragraph(b)
    end
  end

  defp block(b) do
    lines = String.split(b, "\n")

    cond do
      Enum.all?(lines, &(&1 =~ ~r/\A\s*[-*] /)) -> list("ul", lines, ~r/\A\s*[-*] /)
      Enum.all?(lines, &(&1 =~ ~r/\A\s*\d+[.)] /)) -> list("ol", lines, ~r/\A\s*\d+[.)] /)
      true -> paragraph(b)
    end
  end

  defp list(kind, lines, mark),
    do: tag(kind, Enum.map_join(lines, &tag("li", inline(String.replace(&1, mark, "")))))

  defp paragraph(b), do: tag("p", b |> inline() |> String.replace("\n", "<br>"))

  defp tag(name, inner), do: "<#{name}>#{inner}</#{name}>"

  # code and links are set aside first, so emphasis marks inside an address stay part of it
  defp inline(text) do
    {text, held} = hold({text, []}, @code, fn [_, c] -> tag("code", esc(c)) end)
    {text, held} = hold({text, held}, @link, fn [_, label, url] -> link(url, label) end)
    {text, held} = hold({text, held}, @bare, fn [url] -> link(url, url) end)
    out = text |> esc() |> emphasis()

    Enum.reduce(held, out, fn {n, html}, out -> String.replace(out, "\0#{n}\0", html) end)
  end

  defp hold({text, held}, re, fun) do
    case Regex.run(re, text) do
      nil ->
        {text, held}

      [whole | _] = m ->
        n = length(held)
        text = String.replace(text, whole, "\0#{n}\0", global: false)
        hold({text, [{n, fun.(m)} | held]}, re, fun)
    end
  end

  defp link(url, label),
    do: ~s(<a href="#{esc(url)}" target="_blank" rel="noopener noreferrer">#{esc(label)}</a>)

  defp emphasis(html) do
    html
    |> String.replace(~r/\*\*(.+?)\*\*/s, "<strong>\\1</strong>")
    |> String.replace(~r/(?<![\w*])\*([^*\s][^*]*)\*(?![\w*])/, "<em>\\1</em>")
    |> String.replace(~r/(?<!\w)_([^_\s][^_]*)_(?!\w)/, "<em>\\1</em>")
  end

  defp esc(s), do: Plug.HTML.html_escape(s)
end
