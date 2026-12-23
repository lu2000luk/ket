defmodule Ket.Legal.Page do
  @moduledoc """
  The HTML of the public legal pages (22 §13.4): a published document with its languages, versions and changelog, and
  the small forms around sub-processor notices. No JavaScript anywhere. The look comes from the shared page styles and
  the three theme inputs of the data request pages (`Ket.DataRequests.Theme`), the texts from `Ket.Legal.Copy`.
  """
  alias Ket.DataRequests
  alias Ket.DataRequests.Theme
  alias Ket.Legal.{Copy, Markdown, Notices}

  @css_file Path.expand("../../../priv/static/legal/page.css", __DIR__)
  @external_resource @css_file
  @css File.read!(@css_file)

  @typedoc "`page` (`legal_settings.page`), `locale`, `nonce` of the style tag, `base` before the logo's path."
  @type opts :: map()

  @doc """
  A document page. `v`: `title`, `markdown`, `version`, `published_at`, `current` (the current version's number),
  `effective_at` (a day that has not come yet, or nil), `notice` (or nil), `path`, `query` (the language, or `""`),
  `locales` (`[{locale, href}]`), `log` (`[%{version, published_at, note, notice}]`), `subscribe` (path or nil),
  `url` (canonical address), `locale`.
  """
  @spec document(map(), opts()) :: iodata()
  def document(v, o) do
    t = &Copy.text(o.page, o.locale, &1, &2)
    past? = v.version != v.current

    head = [
      if(past?, do: ~s(<meta name="robots" content="noindex">), else: ""),
      ~s(<link rel="canonical" href="#{esc(v.url)}">)
    ]

    shell(v.title, head, o, [
      cond do
        past? ->
          note(Markdown.html(Markdown.blocks(t.("past", %{"url" => v.path <> v.query}))))

        v.effective_at ->
          note([
            "<p>",
            esc(t.("effective", %{"date" => date(v.effective_at)})),
            "</p>",
            if(v.notice, do: changes(v.notice, o), else: "")
          ])

        true ->
          ""
      end,
      "<article>",
      article(v.markdown),
      "</article><footer>",
      if(v.subscribe,
        do: [
          ~s(<div class="row"><a href="),
          esc(v.subscribe),
          ~s(" target="_top">),
          esc(t.("subscribe", %{})),
          "</a></div>"
        ],
        else: ""
      ),
      log(v, t, o),
      files(v, t),
      languages(v, t),
      "</footer>"
    ])
  end

  defp note(inner), do: [~s(<div class="note md" role="note">), inner, "</div>"]

  defp changes(notice, o),
    do: ["<ul>", for(l <- changed(notice["changes"], o), do: ["<li>", esc(l), "</li>"]), "</ul>"]

  # the lines of a mail without their dashes
  defp changed(changes, o) do
    changes
    |> Notices.lines(o.page, o.locale)
    |> String.split("\n")
    |> Enum.map(&String.trim_leading(&1, "- "))
  end

  @doc "Markdown as safe HTML; a wide table scrolls in its own box."
  def article(markdown), do: markdown |> Markdown.blocks() |> Markdown.html() |> wide_tables()

  # a wide table scrolls in its own box, which the keyboard can reach
  defp wide_tables(html) do
    html
    |> String.replace("<table>", ~s(<div class="scroll" tabindex="0"><table>))
    |> String.replace("</table>", "</table></div>")
  end

  defp log(v, t, o) do
    [
      "<details><summary>",
      esc(t.("versions", %{})),
      ~s(</summary><ol class="log">),
      for e <- v.log do
        current? = e.version == v.current
        href = if current?, do: v.path <> v.query, else: "#{v.path}/v/#{e.version}#{v.query}"

        [
          ~s(<li><span class="when"><a href="),
          esc(href),
          ~s("),
          if(e.version == v.version, do: ~s( aria-current="page"), else: ""),
          ">",
          esc(t.("version", %{"version" => e.version})),
          "</a><span>",
          esc(t.("published", %{"date" => date(e.published_at)})),
          "</span>",
          if(current?, do: ["<span>", esc(t.("current", %{})), "</span>"], else: ""),
          "</span>",
          entry(e.notice, e.note, o),
          "</li>"
        ]
      end,
      "</ol></details>"
    ]
  end

  defp entry(%{"changes" => [_ | _] = changes} = notice, _note, o),
    do: [Enum.map(changed(changes, o), &what/1), entry(nil, notice["note"], o)]

  defp entry(_, note, _o) when note in [nil, ""], do: ""
  defp entry(_, note, _o), do: what(note)

  defp what(text), do: [~s(<span class="what">), esc(text), "</span>"]

  defp files(v, t) do
    at = if v.version == v.current, do: v.path, else: "#{v.path}/v/#{v.version}"

    [
      ~s(<div class="row"><span>),
      esc(t.("published", %{"date" => date(v.published_at)})),
      "</span>",
      for(
        {ext, key} <- [{"pdf", "pdf"}, {"md", "markdown"}],
        do: [~s(<a href="), esc("#{at}.#{ext}#{v.query}"), ~s(">), esc(t.(key, %{})), "</a>"]
      ),
      "</div>"
    ]
  end

  defp languages(%{locales: [_]}, _t), do: ""

  defp languages(v, t) do
    [
      ~s(<nav class="row" aria-label="),
      esc(t.("languages", %{})),
      ~s(">),
      for {locale, href} <- v.locales do
        [
          ~s(<a hreflang="),
          esc(locale),
          ~s(" lang="),
          esc(locale),
          ~s(" href="),
          esc(href),
          ~s("),
          if(locale == v.locale, do: ~s( aria-current="page"), else: ""),
          ">",
          esc(DataRequests.Page.language(locale)),
          "</a>"
        ]
      end,
      "</nav>"
    ]
  end

  @doc "A page that says `key` and `<key>_text`; `values` fill both."
  @spec message(String.t(), map(), opts()) :: iodata()
  def message(key, values, o) do
    title = Copy.text(o.page, o.locale, key, values)

    shell(
      title,
      noindex(),
      o,
      heading(title, Copy.text(o.page, o.locale, key <> "_text", values))
    )
  end

  @doc """
  A page that asks and posts to itself: `confirm`, `unsubscribe` (only a button), `subscribe` (an address),
  `objection` (a text). `v`: `values` of the texts, `params` typed before, `error` (a copy key).
  """
  @spec form(String.t(), map(), opts()) :: iodata()
  def form(kind, v, o) do
    t = &Copy.text(o.page, o.locale, &1, v[:values] || %{})
    title = t.(kind)
    typed = v[:params] || %{}

    shell(title, noindex(), o, [
      heading(title, t.(kind <> "_text")),
      ~s(<form method="post">),
      fields(kind, typed, v[:error] && t.(v[:error]), t),
      ~s(<div class="actions"><button class="btn">),
      esc(t.(kind <> "_button")),
      "</button></div></form>"
    ])
  end

  defp fields("subscribe", typed, error, t) do
    [
      field("email", t.("email"), error, fn attrs ->
        ~s(<input type="email" name="email" autocomplete="email" required maxlength="254" value="#{esc(typed["email"])}"#{attrs}>)
      end),
      # a robot fills every field; people never see this one
      ~s(<div class="trap" aria-hidden="true"><label>Website <input name="website" tabindex="-1" autocomplete="off"></label></div>)
    ]
  end

  defp fields("objection", typed, error, t) do
    [
      field("text", t.("objection_reason"), error, fn attrs ->
        ~s(<textarea name="text" required maxlength="5000" rows="6"#{attrs}>#{esc(typed["text"])}</textarea>)
      end),
      field("name", t.("objection_name"), nil, fn attrs ->
        ~s(<input name="name" autocomplete="name" maxlength="300" value="#{esc(typed["name"])}"#{attrs}>)
      end)
    ]
  end

  defp fields(_kind, _typed, _error, _t), do: ""

  defp field(name, label, error, input) do
    attrs =
      ~s( id="#{name}") <>
        if(error,
          do: ~s( aria-invalid="true" aria-describedby="#{name}-error" autofocus),
          else: ""
        )

    [
      ~s(<div class="field"><label for="#{name}">),
      esc(label),
      "</label>",
      input.(attrs),
      if(error, do: [~s(<p class="err" id="#{name}-error">), esc(error), "</p>"], else: ""),
      "</div>"
    ]
  end

  defp heading(title, text),
    do: ["<h1>", esc(title), ~s(</h1><div class="md"><p>), esc(text), "</p></div>"]

  defp noindex, do: ~s(<meta name="robots" content="noindex">)

  @doc "The page around `body`: styles, theme, logo; `head` goes into its `<head>`."
  @spec shell(String.t(), iodata(), opts(), iodata()) :: iodata()
  def shell(title, head, o, body) do
    theme = o.page["theme"] || %{}
    logo = theme["logo"]

    [
      ~s(<!doctype html><html lang="),
      esc(o.locale),
      ~s(" dir="#{DataRequests.Page.dir(o.locale)}"><head><meta charset="utf-8">),
      ~s(<meta name="viewport" content="width=device-width,initial-scale=1"><title>),
      esc(title),
      "</title>",
      head,
      ~s(<style nonce="#{o.nonce}">),
      Theme.css(theme, ":root"),
      DataRequests.Page.base_css(),
      @css,
      "</style></head><body>",
      ~s(<main class="dsr legal">),
      if(logo in [nil, ""],
        do: "",
        else: ~s(<img class="logo" src="#{esc(o[:base] || "")}#{esc(logo)}" alt="">)
      ),
      body,
      "</main></body></html>"
    ]
  end

  defp date(%DateTime{} = at), do: at |> DateTime.to_date() |> Date.to_iso8601()
  defp date(%Date{} = d), do: Date.to_iso8601(d)
  defp date(d), do: to_string(d)

  defp esc(v), do: v |> to_string() |> Plug.HTML.html_escape()
end
