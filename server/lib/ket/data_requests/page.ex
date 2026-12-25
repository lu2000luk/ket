defmodule Ket.DataRequests.Page do
  @moduledoc """
  The HTML of a data request form (14 §16): the hosted pages, the draft preview of the builder and the form fragment the
  widget puts into its shadow root. One renderer, so page, preview and widget look and read the same, and everything
  works without JavaScript: which fields belong to a request type, and which types to a jurisdiction, is decided by CSS
  `:has()` rules made for the form (a browser without `:has()` shows all of them). A form with an error comes back with
  what was typed, a summary linking to each field and the error at the field.

  Views (`document/4`, `body/3`):

    * `{:form, %{token, suggest, values, errors, captcha, type}}` (`widget`, `user?`: a user token says who asks), `{:sent, %{submission, notice}}` (check your email),
      `{:code, %{submission, errors, notice}}`, `{:verify, %{type}}` (the emailed link: asks, since scanners open links)
    * `{:status, public, %{token, errors, text, notice, fields}}`, `{:download, %{errors, url}}`
    * `{:message, key}`: one string of the form, `closed_md` and `sign_in` too
  """
  alias Ket.DataRequests.{Definition, Form, Markdown, Theme}

  @css_file Path.expand("../../../priv/static/dsr/page.css", __DIR__)
  @external_resource @css_file
  @css @css_file |> File.read!() |> String.trim()

  @rtl ~w(ar fa he ur ps yi ckb dv)
  # the languages' own names; any other locale shows its tag
  @languages %{
    "ar" => "العربية",
    "bg" => "Български",
    "ca" => "Català",
    "cs" => "Čeština",
    "da" => "Dansk",
    "de" => "Deutsch",
    "el" => "Ελληνικά",
    "en" => "English",
    "es" => "Español",
    "et" => "Eesti",
    "fa" => "فارسی",
    "fi" => "Suomi",
    "fr" => "Français",
    "ga" => "Gaeilge",
    "he" => "עברית",
    "hi" => "हिन्दी",
    "hr" => "Hrvatski",
    "hu" => "Magyar",
    "id" => "Bahasa Indonesia",
    "is" => "Íslenska",
    "it" => "Italiano",
    "ja" => "日本語",
    "ko" => "한국어",
    "lt" => "Lietuvių",
    "lv" => "Latviešu",
    "mt" => "Malti",
    "nb" => "Norsk bokmål",
    "nl" => "Nederlands",
    "no" => "Norsk",
    "pl" => "Polski",
    "pt" => "Português",
    "ro" => "Română",
    "sk" => "Slovenčina",
    "sl" => "Slovenščina",
    "sv" => "Svenska",
    "th" => "ไทย",
    "tr" => "Türkçe",
    "uk" => "Українська",
    "vi" => "Tiếng Việt",
    "zh" => "中文"
  }

  @doc """
  A whole page. `opts`: `nonce` (of the style and script tags), `script` (address of the enhancement script), `scheme`
  (`light`, `dark`; wins over the theme's), `base` (before the logo's path).
  """
  @spec document(Form.t(), String.t(), tuple(), keyword()) :: iodata()
  def document(f, locale, view, opts \\ []) do
    s = Definition.strings(f, locale)
    nonce = if n = opts[:nonce], do: ~s( nonce="#{n}"), else: ""
    form? = elem(view, 0) == :form
    errors = if form? or elem(view, 0) in [:code, :download, :status], do: errors(view), else: []

    [
      ~s(<!doctype html><html lang="),
      esc(locale),
      ~s(" dir="#{dir(locale)}"><head><meta charset="utf-8">),
      ~s(<meta name="viewport" content="width=device-width,initial-scale=1"><title>),
      if(errors != [], do: esc(s["error.title"] <> ": "), else: ""),
      esc(title(s, view)),
      "</title><style#{nonce}>",
      css(f, ":root", opts[:scheme]),
      "</style></head><body>",
      ~s(<main class="dsr">),
      logo(f, opts[:base] || ""),
      body(f, locale, view),
      if(form?, do: languages(f, locale, s), else: ""),
      "</main>",
      scripts(view, opts, nonce),
      "</body></html>"
    ]
  end

  defp scripts(view, opts, nonce) do
    own = if url = opts[:script], do: ~s(<script#{nonce} src="#{esc(url)}" defer></script>)

    case {view, opts[:nonce]} do
      {{:form, %{captcha: %{} = c}}, n} when is_binary(n) -> [cap(c, n), own || ""]
      _ -> [own || ""]
    end
  end

  @doc "The shared styles of public pages (`.dsr`), without a theme."
  @spec base_css() :: String.t()
  def base_css, do: @css

  @doc "The styles: the shared ones, the theme on `sel` and the form's own rules."
  @spec css(Form.t(), String.t(), String.t() | nil) :: String.t()
  def css(f, sel, scheme \\ nil), do: Theme.css(f.theme, sel, scheme) <> @css <> rules(f)

  @doc "The text direction of `locale`."
  @spec dir(String.t()) :: String.t()
  def dir(locale) do
    if locale |> String.downcase() |> String.split("-") |> hd() |> Kernel.in(@rtl),
      do: "rtl",
      else: "ltr"
  end

  # `base` goes before its path in a page of another origin
  defp logo(f, base) do
    case f.theme["logo"] do
      l when is_binary(l) and l != "" -> ~s(<img class="logo" src="#{esc(base <> l)}" alt="">)
      _ -> ""
    end
  end

  defp title(s, {k, _}) when k in [:sent, :code, :form], do: s["title"]
  defp title(s, {:verify, _}), do: s["confirm_title"]
  defp title(s, {:status, _, _}), do: s["status_title"]
  defp title(s, {:download, _}), do: s["download_title"]
  defp title(s, {:message, _}), do: s["title"]

  defp errors({:status, _, v}), do: Map.to_list(v[:errors] || %{})
  defp errors({_, v}), do: Map.to_list(v[:errors] || %{})

  # -- the views

  @doc "The content of `view` without the page around it."
  @spec body(Form.t(), String.t(), tuple()) :: iodata()
  def body(f, locale, {:form, v}) do
    s = Definition.strings(f, locale)

    [
      # inside another page the title is not the page's first heading
      if(v[:widget],
        do: ~s(<h2 class="title" id="title">#{esc(s["title"])}</h2>),
        else: h1(s, "title")
      ),
      md("intro", s["intro_md"]),
      form(f, locale, v, s)
    ]
  end

  def body(f, locale, {:sent, v}) do
    s = Definition.strings(f, locale)
    [h1(s, "title"), note(s["check_email"]), again(s, v, "sent")]
  end

  def body(f, locale, {:code, v}) do
    s = Definition.strings(f, locale)
    code = %{key: "code", label: s["code"], errors: v[:errors] || %{}}

    [
      h1(s, "title"),
      md("intro", s["check_email"]),
      ~s(<form method="post" novalidate>),
      hidden("step", "verify"),
      hidden("submission", v.submission),
      code_field(code, s),
      button(s["confirm"]),
      "</form>",
      again(s, v, "code")
    ]
  end

  def body(f, locale, {:verify, v}) do
    s = Definition.strings(f, locale)

    [
      h1(s, "confirm_title"),
      md("intro", Definition.label(f, v.type, locale)),
      ~s(<form method="post">),
      button(s["confirm"]),
      "</form>"
    ]
  end

  def body(f, locale, {:status, p, v}) do
    s = Definition.strings(f, locale)

    [
      h1(s, "status_title"),
      if(v[:notice], do: note(s[v.notice]), else: ""),
      if(p.can_download, do: note(s["status_download"]), else: ""),
      ~s(<dl class="facts">),
      fact(s["status_type"], esc(p.type_label)),
      fact(s["status_state"], esc(p.state_label)),
      fact(s["status_submitted"], date(p.submitted_at)),
      if(p.deadline_at && p.state not in ~w(completed rejected expired),
        do: fact(s["status_deadline"], date(p.deadline_at)),
        else: ""
      ),
      if(p.reason, do: fact(s["status_reason"], esc(p.reason)), else: ""),
      if(p.message, do: fact(s["status_question"], esc(p.message)), else: ""),
      "</dl>",
      if(p.state == "needs_info", do: reply(f, s, v), else: "")
    ]
  end

  def body(f, locale, {:download, %{url: url}}) when is_binary(url) do
    s = Definition.strings(f, locale)

    [
      h1(s, "download_title"),
      md("intro", s["download_valid"]),
      ~s(<p class="mt"><a class="btn" rel="noreferrer" href="),
      esc(url),
      ~s(">#{esc(s["download"])}</a></p>)
    ]
  end

  def body(f, locale, {:download, v}) do
    s = Definition.strings(f, locale)
    code = %{key: "code", label: s["download_code"], errors: v[:errors] || %{}}

    [
      h1(s, "download_title"),
      ~s(<form method="post" novalidate>),
      code_field(code, s),
      button(s["download_continue"]),
      "</form>"
    ]
  end

  def body(f, locale, {:message, key}) do
    s = Definition.strings(f, locale)
    [h1(s, "title"), md("intro", s[key])]
  end

  defp again(s, v, back) do
    [
      ~s(<form method="post">),
      hidden("step", "resend"),
      hidden("back", back),
      hidden("submission", v.submission),
      if(v[:notice], do: note(s["resent"]), else: ""),
      ~s(<div class="actions"><button class="btn ghost">#{esc(s["resend"])}</button></div></form>)
    ]
  end

  defp reply(f, s, v) do
    e = v[:errors] || %{}

    file =
      if Enum.any?(f.fields, &(&1["kind"] == "file")),
        do:
          ~s(<div class="field" id="f-files"><label for="i-files">#{esc(s["status_files"])}) <>
            ~s( <span class="opt">\(#{esc(s["optional"])}\)</span></label>#{error("files", e, s)}) <>
            file_input("files", "files[files][]", "", e) <> "</div>",
        else: ""

    [
      ~s(<form method="post" action="/p/v1/dsr/status/#{esc(v.token)}/reply" enctype="multipart/form-data" novalidate>),
      ~s(<div class="field" id="f-text"><label for="i-text">#{esc(s["status_reply"])}</label>),
      error("text", e, s),
      ~s(<textarea id="i-text" name="text" required#{invalid("text", e)}>),
      "\n",
      esc(v[:text]),
      "</textarea></div>",
      file,
      button(s["status_send"]),
      "</form>"
    ]
  end

  defp code_field(c, s) do
    ~s(<div class="field" id="f-code"><label for="i-code">#{esc(c.label)}</label>#{error("code", c.errors, s)}) <>
      ~s(<input class="code" id="i-code" name="code" inputmode="numeric" autocomplete="one-time-code" maxlength="12") <>
      ~s( required autofocus#{invalid("code", c.errors)}></div>)
  end

  # -- the form

  defp form(f, locale, v, s) do
    d = Definition.public(f, locale)
    vals = v[:values] || %{}
    e = v[:errors] || %{}
    fields = if v[:user?], do: Enum.reject(d.fields, &(&1.key == "app_user_id")), else: d.fields
    file? = Enum.any?(fields, &(&1.kind == "file"))

    [
      ~s(<form method="post" novalidate),
      if(file?, do: ~s( enctype="multipart/form-data"), else: ""),
      ~s( data-strings="#{esc(client_strings(s))}" data-limits="#{esc(Jason.encode!(d.limits))}">),
      hidden("form_token", v[:token]),
      hidden("locale", locale),
      summary(fields, e, s, v[:files?] == true),
      ~s(<div class="trap" aria-hidden="true"><label>Website <input name="website" tabindex="-1" autocomplete="off"></label></div>),
      jurisdiction(d, vals["jurisdiction"] || v[:suggest], e, s),
      types(d, vals["type"] || v[:type], e, s),
      for(field <- fields, do: field(field, d, vals, e, s, v[:user?] == true)),
      captcha(v[:captcha], v[:widget] == true, e, s),
      md("legal", s["legal_md"]),
      button(s["submit"]),
      "</form>"
    ]
  end

  # what the script on the page says without asking the server
  defp client_strings(s),
    do: s |> Map.filter(fn {k, _} -> String.starts_with?(k, "error.") end) |> Jason.encode!()

  # every error, linked to its field in the order of the form
  defp summary(fields, e, s, files?) do
    order = ["jurisdiction", "type"] ++ Enum.map(fields, & &1.key) ++ ["captcha"]
    names = Map.new(fields, &{&1.key, &1.label})
    names = Map.merge(%{"jurisdiction" => s["jurisdiction"], "type" => s["request_type"]}, names)

    fields_wrong =
      for k <- order, code = e[k] do
        ~s(<li><a href="#f-#{k}">#{esc(lead(names[k]) <> text(s, code))}</a></li>)
      end

    others = for {k, code} <- e, k not in order, do: ~s(<li>#{esc(text(s, code))}</li>)

    # a browser never fills a file input again
    again =
      if files? and not is_map_key(e, "form"),
        do: [~s(<li data-files>#{esc(s["error.files_again"])}</li>)],
        else: []

    case fields_wrong ++ others do
      [] ->
        ~s(<div class="summary" role="alert" tabindex="-1"></div>)

      items ->
        [
          ~s(<div class="summary" role="alert" tabindex="-1" autofocus><h2>),
          esc(s["error.title"]),
          ["</h2><ul>", items, again, "</ul></div>"]
        ]
    end
  end

  # the name before its error: "Email address: ...", but "What would you like to do? ..."
  defp lead(nil), do: ""
  defp lead(n), do: n <> if(n =~ ~r/[?!.:？]$/u, do: " ", else: ": ")

  defp jurisdiction(d, chosen, e, s) do
    j = d.jurisdictions
    shown = if j.selector == "fixed", do: Enum.filter(j.options, &(&1.value == j.fixed)), else: []

    case {j.selector, j.options} do
      {"fixed", _} ->
        for(o <- shown, do: md("note", o.note_md))

      {_, [only]} ->
        [hidden("jurisdiction", only.value), md("note", only.note_md)]

      {selector, options} ->
        # "ask" never picks for the visitor
        empty? = selector == "ask" or chosen not in values(options)

        [
          ~s(<div class="field" id="f-jurisdiction"><label for="i-jurisdiction">#{esc(s["jurisdiction"])}</label>),
          error("jurisdiction", e, s),
          ~s(<select id="i-jurisdiction" name="jurisdiction" required#{invalid("jurisdiction", e)}>),
          if(empty?, do: ~s(<option value="">#{esc(s["choose"])}</option>), else: ""),
          for(o <- options, do: option(o, chosen)),
          "</select></div>",
          Enum.map(options, &place_note/1)
        ]
    end
  end

  defp place_note(%{note_md: n}) when n in [nil, ""], do: ""

  defp place_note(o),
    do: ~s(<div class="note md" id="n-#{o.value}">#{Markdown.html(o.note_md)}</div>)

  defp values(options), do: Enum.map(options, & &1.value)

  defp option(o, chosen),
    do:
      ~s(<option value="#{esc(o.value)}"#{if o.value == chosen, do: " selected"}>#{esc(o.label)}</option>)

  defp types(%{request_types: [t]}, _chosen, _e, _s), do: hidden("type", t.type)

  defp types(d, chosen, e, s) do
    [
      ~s(<fieldset class="field" id="f-type"#{invalid("type", e)}><legend>#{esc(s["request_type"])}</legend>),
      error("type", e, s),
      ~s(<div class="choices">),
      for t <- d.request_types do
        ~s(<label class="choice" id="t-#{t.type}"><input type="radio" name="type" value="#{t.type}" required) <>
          ~s(#{if t.type == chosen, do: " checked"}><span>#{esc(t.label)}#{hint(t.help)}</span></label>)
      end,
      "</div></fieldset>"
    ]
  end

  defp hint(h) when h in [nil, ""], do: ""
  defp hint(h), do: ~s(<span class="hint">#{esc(h)}</span>)

  defp field(field, d, vals, e, s, user?) do
    key = field.key
    applies = for t <- d.request_types, field.types == nil or t.type in field.types, do: t
    needed = for t <- applies, needed?(field, t, user?), do: t.type
    required = if needed != [], do: " required", else: ""
    optional = ~s( <span class="opt">\(#{esc(s["optional"])}\)</span>)
    only = if field.types, do: ~s( data-for="#{Enum.join(field.types, " ")}"), else: ""
    part = if field.identity, do: "identity", else: "answers"

    c = %{
      field: field,
      id: "i-#{key}",
      name: "#{part}[#{key}]",
      value: vals[part][key],
      attrs: required <> invalid(key, e, hint?(field)),
      optional: if(needed == [], do: optional, else: ""),
      error: error(key, e, s),
      s: s
    }

    open = ~s( class="field" id="f-#{key}" data-need="#{Enum.join(needed, " ")}") <> only
    if applies == [], do: "", else: control(c, open)
  end

  # whether a hint with an id of its own is shown at the control
  defp hint?(field), do: field.help not in [nil, ""] and field.kind != "checkbox"

  # an email check needs the address too; a user token proves who asks, so no identity field is needed then
  defp needed?(field, type, user?) do
    if user? and field.identity,
      do: false,
      else: field.required or (field.kind == "email" and type.email != "off")
  end

  defp control(%{field: %{kind: "checkbox"} = field} = c, open) do
    on = if c.value in ["true", "on", "1", true], do: " checked"

    ~s(<div#{open}>#{c.error}<label class="choice check"><input type="checkbox" id="#{c.id}" name="#{c.name}") <>
      ~s( value="true"#{on}#{c.attrs}><span>#{esc(field.label)}#{c.optional}#{hint(field.help)}</span></label></div>)
  end

  defp control(%{field: %{kind: "multi_select"} = field} = c, open) do
    chosen = List.wrap(c.value)

    boxes =
      for o <- field.options do
        ~s(<label class="choice"><input type="checkbox" name="#{c.name}[]" value="#{esc(o.value)}") <>
          ~s(#{if o.value in chosen, do: " checked"}><span>#{esc(o.label)}</span></label>)
      end

    ~s(<fieldset#{open}><legend>#{esc(field.label)}#{c.optional}</legend>#{help(field)}#{c.error}) <>
      ~s(<div class="choices">#{boxes}</div></fieldset>)
  end

  defp control(%{field: field} = c, open) do
    ~s(<div#{open}><label for="#{c.id}">#{esc(field.label)}#{c.optional}</label>#{help(field)}#{c.error}) <>
      input(field, c) <> "</div>"
  end

  defp help(%{help: h}) when h in [nil, ""], do: ""
  defp help(%{help: h, key: k}), do: ~s(<p class="hint" id="h-#{k}">#{esc(h)}</p>)

  defp input(%{kind: "textarea"}, c),
    do: ~s(<textarea id="#{c.id}" name="#{c.name}"#{c.attrs}>\n#{esc(c.value)}</textarea>)

  defp input(%{kind: "select"} = field, c) do
    options = Enum.map_join(field.options, &option(&1, c.value))

    ~s(<select id="#{c.id}" name="#{c.name}"#{c.attrs}><option value="">#{esc(c.s["choose"])}</option>#{options}</select>)
  end

  defp input(%{kind: "file", key: k}, c), do: file_input(k, "files[#{k}][]", c.attrs, %{})

  defp input(%{kind: kind}, c) do
    more =
      case kind do
        "email" ->
          ~s(type="email" autocomplete="email" spellcheck="false" autocapitalize="off")

        "phone" ->
          ~s(type="tel" autocomplete="tel")

        "date" ->
          ~s(type="date")

        k when k in ~w(app_user_id account_id) ->
          ~s(type="text" autocomplete="off" spellcheck="false" autocapitalize="off")

        _ ->
          ~s(type="text")
      end

    ~s(<input id="#{c.id}" name="#{c.name}" #{more} value="#{esc(c.value)}"#{c.attrs}>)
  end

  defp file_input(key, name, attrs, e),
    do:
      ~s(<input id="i-#{key}" name="#{name}" type="file" multiple accept="application/pdf,image/png,image/jpeg,image/webp"#{attrs}#{invalid(key, e)}>)

  # -- captcha

  defp captcha(nil, _widget?, _e, _s), do: ""

  # a preview: the place of it
  defp captcha(%{script: ""}, _widget?, _e, _s), do: ~s(<div class="note">CAPTCHA</div>)

  # the widget shows it once the server asks for it
  defp captcha(c, widget?, e, s),
    do:
      ~s(<div class="field" id="f-captcha"#{if widget? and c.mode != "always", do: " hidden"}>#{error("captcha", e, s)}<cap-widget data-cap-api-endpoint="#{esc(c.endpoint)}">) <>
        ~s(</cap-widget><noscript><p class="note">#{esc(s["captcha_noscript"])}</p></noscript></div>)

  defp cap(c, nonce),
    do:
      ~s(<script nonce="#{nonce}">window.CAP_SCRIPT_NONCE=window.CAP_CSS_NONCE="#{nonce}"</script>) <>
        ~s(<script nonce="#{nonce}" src="#{esc(c.script)}" defer></script>)

  # -- rules

  # a field only with its request types, a type only where it is offered, a note only for its jurisdiction. What is
  # chosen stays visible, and an unchosen jurisdiction hides nothing.
  defp rules(f) do
    types = for t <- f.request_types, t["enabled"], do: t

    case field_rules(f.fields, Enum.map(types, & &1["type"])) ++ place_rules(f, types) do
      [] -> ""
      rules -> "@supports selector(:has(*)){#{rules}}"
    end
  end

  defp field_rules(fields, names) do
    for x <- fields, only = x["types"], length(names) > 1, names -- only != [] do
      chosen = for t <- only, t in names, do: "#t-#{t} :checked"
      if chosen != [], do: hide_unless(chosen, "#f-#{x["key"]}"), else: ""
    end
  end

  defp place_rules(f, types) do
    j = f.jurisdictions
    pick = fn v -> ~s(#i-jurisdiction option[value="#{v}"]:checked) end
    selects? = j["selector"] != "fixed" and length(j["enabled"]) > 1

    offered =
      for t <- types, only = t["jurisdictions"], selects?, j["enabled"] -- only != [] do
        hide_unless(
          Enum.map(["" | only], pick) ++ ["#t-#{t["type"]} :checked"],
          "#t-#{t["type"]}"
        )
      end

    notes =
      for {name, note} <- j["notes"], note != %{}, selects? do
        hide_unless([pick.(name)], "#n-#{name}")
      end

    offered ++ notes
  end

  defp hide_unless(chosen, what),
    do: "form:not(:has(#{Enum.join(chosen, ",")})) #{what}{display:none}"

  # -- small parts

  defp languages(%{locales: [_]}, _locale, _s), do: ""

  defp languages(f, locale, s) do
    [
      ~s(<nav class="langs" aria-label="#{esc(s["language"])}">),
      for l <- f.locales do
        current = if l == locale, do: ~s( aria-current="true")

        ~s(<a href="?lang=#{esc(l)}" lang="#{esc(l)}" hreflang="#{esc(l)}"#{current}>#{esc(language(l))}</a>)
      end,
      "</nav>"
    ]
  end

  @doc "A language's own name; the tag of one that is not listed."
  @spec language(String.t()) :: String.t()
  def language(l), do: @languages[l] || named(String.split(l, "-", parts: 2)) || l

  defp named([l, region]), do: @languages[l] && "#{@languages[l]} (#{region})"
  defp named(_), do: nil

  defp h1(s, key), do: ["<h1>", esc(s[key]), "</h1>"]

  defp note(text),
    do: ~s(<div class="note md mt" role="status">#{Markdown.html(text)}</div>)

  defp fact(name, html), do: ["<div><dt>", esc(name), "</dt><dd>", html, "</dd></div>"]

  # one form for every reader: no locale data on the server
  defp date(at) do
    d = at |> DateTime.to_date() |> Date.to_iso8601()
    ~s(<time datetime="#{d}">#{d}</time>)
  end

  defp md(_class, text) when text in [nil, ""], do: ""
  defp md("note", text), do: ~s(<div class="note md">#{Markdown.html(text)}</div>)
  defp md(class, text), do: ~s(<div class="md #{class}">#{Markdown.html(text)}</div>)

  defp button(label),
    do: ~s(<div class="actions"><button class="btn">#{esc(label)}</button></div>)

  defp hidden(name, value), do: ~s(<input type="hidden" name="#{name}" value="#{esc(value)}">)

  defp error(key, errors, s) do
    if code = errors[key],
      do: ~s(<p class="err" id="e-#{key}">#{esc(text(s, code))}</p>),
      else: ""
  end

  defp invalid(key, errors, help? \\ false) do
    ids = if(help?, do: ["h-#{key}"], else: []) ++ if(errors[key], do: ["e-#{key}"], else: [])

    if(errors[key], do: ~s( aria-invalid="true"), else: "") <>
      if(ids != [], do: ~s( aria-describedby="#{Enum.join(ids, " ")}"), else: "")
  end

  defp text(s, code), do: s["error." <> code] || s["error.unavailable"]

  defp esc(nil), do: ""
  defp esc(v) when is_binary(v), do: Plug.HTML.html_escape(v)
  # a client may send a list or a map where a text belongs
  defp esc(_), do: ""
end
