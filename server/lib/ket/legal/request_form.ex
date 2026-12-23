defmodule Ket.Legal.RequestForm do
  @moduledoc """
  The parts of a request page (22 §16.1) as JSON maps with string keys, the same shape in `draft` and `published`:

    * `documents`: `[%{"template", "label", "help", "approval", "vars"}]`, the customer templates offered. `approval`
      `auto` issues at once, `review` (default) waits for a member. `vars`: the template variables the page asks for, in
      order; nil: all its `public` ones. `party` variables may be listed, `owner` ones never.
    * `fields`: `address`, `country`, `registration_number`, `vat_number`, `website`, `signatory_title`, each
      `required`, `optional` or `off`; the company's name and the signer's name and email are always asked for.
      `custom_fields`: `[%{"key", "kind", "label", "help", "required", "options"}]`, answers for the owner.
    * `verification`: `email` (`link` or `code`), its lifetimes, and `require_domain_match`: the email must be at the
      domain of the website, at one of `allowed_domains`, or at the domain (`group_property`) of a group of
      `group_type`.
    * `protection` (captcha, rates, `allowed_origins`, form times, `retention_days`), `signing` (`provider`,
      `countersign`, `member_id`, `expiry_days`), `content` (texts of `Ket.Legal.RequestCopy`), `locales` (the first is
      the default), `theme`, `notify` (integrations told about a request that waits).

  Labels and helps are `%{locale => text}`. `fill/1` puts the defaults under what a member gave. `inputs/3` is the form
  of one document, which `Ket.Legal.RequestHtml` draws and `parse/4` checks.
  """
  alias Ket.DataRequests.{Captcha, Theme}

  alias Ket.Legal.{
    Authorities,
    Documents,
    Facts,
    Mail,
    Party,
    Render,
    RequestCopy,
    RequestPage,
    Settings,
    Templates
  }

  alias Ket.{Error, Integrations, Tenancy}

  @parts ~w(documents fields custom_fields verification protection signing content locales theme notify)a
  @company ~w(address country registration_number vat_number website)
  @fields %{
    "address" => "required",
    "country" => "required",
    "registration_number" => "optional",
    "vat_number" => "off",
    "website" => "optional",
    "signatory_title" => "required"
  }
  @verification %{
    "email" => "link",
    "link_ttl_min" => 1440,
    "code_ttl_min" => 15,
    "code_attempts" => 5,
    "expires_days" => 7,
    "require_domain_match" => false,
    "allowed_domains" => [],
    "group_type" => nil,
    "group_property" => "domain"
  }
  @rate %{
    "ip_per_hour" => 5,
    "ip_per_day" => 20,
    "page_per_hour" => 200,
    "address_open" => 3,
    "emails_per_request" => 3,
    "emails_per_address_day" => 5
  }
  @protection %{
    "rate" => @rate,
    "allowed_origins" => [],
    "min_fill_s" => 3,
    "form_ttl_s" => 86_400,
    "retention_days" => 90
  }
  @signing %{
    "provider" => "ket",
    "countersign" => "manual",
    "member_id" => nil,
    "expiry_days" => nil
  }

  # an address there says nothing about a company
  @free_mail ~w(gmail.com googlemail.com outlook.com hotmail.com live.com msn.com yahoo.com ymail.com aol.com icloud.com
    me.com mac.com proton.me protonmail.com pm.me gmx.de gmx.net gmx.com web.de t-online.de freenet.de mail.com
    mail.ru yandex.ru yandex.com qq.com 163.com 126.com naver.com zoho.com fastmail.com tutanota.com tuta.com hey.com
    orange.fr free.fr laposte.net libero.it virgilio.it wp.pl o2.pl seznam.cz btinternet.com comcast.net)

  @email ~r/\A[^\s@<>"',;:()\[\]\\]{1,64}@[^\s@<>"',;:()\[\]\\]+\.[^\s@<>"',;:()\[\]\\.]{2,}\z/u
  @domain ~r/\A[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+\z/

  @countries_file Path.expand("../../../priv/legal/countries.tsv", __DIR__)
  @external_resource @countries_file
  @countries @countries_file
             |> File.read!()
             |> String.split("\n", trim: true)
             |> Enum.map(&(&1 |> String.split("\t") |> List.to_tuple()))
  @codes Enum.map(@countries, &elem(&1, 0))

  @doc "The parts of a page, in the order of the builder."
  def parts, do: @parts

  @doc "The defaults of the parts that have some."
  def defaults,
    do: %{
      fields: @fields,
      verification: @verification,
      protection: @protection,
      rate: @rate,
      signing: @signing
    }

  @doc "`[{code, English name}]` of the countries, by name."
  def countries, do: @countries

  # --- the definition ----------------------------------------------------------------------------------------------

  @doc "A new page: `attrs` (string keys) over the defaults."
  @spec new(map()) :: map()
  def new(attrs) do
    %{
      "documents" => [%{"template" => "ket-dpa"}],
      "fields" => %{},
      "custom_fields" => [],
      "verification" => %{},
      "protection" => %{},
      "signing" => %{},
      "content" => %{},
      "locales" => ["en"],
      "theme" => %{},
      "notify" => []
    }
    |> Map.merge(attrs)
    |> fill()
  end

  @doc "`parts` with every default filled in below them."
  @spec fill(map()) :: map()
  def fill(parts), do: Map.new(parts, fn {k, v} -> {k, fill(k, v)} end)

  defp fill("documents", docs) do
    base = %{"label" => %{}, "help" => %{}, "approval" => "review", "vars" => nil}
    for d <- docs, do: Map.merge(base, drop_nil(d))
  end

  defp fill("custom_fields", fields) do
    base = %{"label" => %{}, "help" => %{}, "required" => false, "options" => []}
    for f <- fields, do: Map.merge(base, drop_nil(f))
  end

  defp fill("fields", f), do: Map.merge(@fields, drop_nil(f))

  defp fill("verification", v) do
    v = Map.merge(@verification, drop_nil(v))
    Map.update!(v, "allowed_domains", &Enum.map(&1, fn d -> d |> String.trim() |> bare() end))
  end

  defp fill("signing", s), do: Map.merge(@signing, drop_nil(s))

  defp fill("protection", p) do
    p = drop_nil(p)
    captcha = drop_nil(p["captcha"] || %{})
    mode = captcha["mode"] || if(captcha["integration"], do: "suspicious", else: "off")

    @protection
    |> Map.merge(p)
    |> Map.put("rate", Map.merge(@rate, drop_nil(p["rate"] || %{})))
    |> Map.put("captcha", %{"integration" => captcha["integration"], "mode" => mode})
  end

  defp fill(_part, v), do: v

  defp drop_nil(m), do: Map.reject(m, fn {_, v} -> is_nil(v) end)

  @doc "The cross-field rules of a draft (types and ranges are the Op schema's)."
  @spec check(map()) :: :ok | {:error, Error.t()}
  def check(f) do
    problems =
      Enum.flat_map(~w(documents custom_fields signing locales verification content)a, fn part ->
        part_problems(part, f[to_string(part)])
      end) ++ Theme.problems(f["theme"])

    if problems == [],
      do: :ok,
      else:
        {:error,
         Error.new(:invalid_input, "the page is not valid: " <> Enum.join(problems, "; "), %{
           problems: problems
         })}
  end

  defp part_problems(:documents, l),
    do: for(t <- dups(l, "template"), do: "documents: #{t} is offered twice")

  defp part_problems(:custom_fields, l) do
    empty = for %{"kind" => "select", "options" => [], "key" => k} <- l, do: k

    for(k <- dups(l, "key"), do: "custom_fields: the key #{k} is used twice") ++
      for(k <- empty, do: "custom_fields.#{k}: options are needed")
  end

  defp part_problems(:signing, %{"provider" => "default", "countersign" => "auto"}),
    do: [
      "signing.countersign: auto signs only with Ket's own signature, set signing.provider to ket"
    ]

  defp part_problems(:signing, _), do: []
  defp part_problems(:locales, []), do: ["locales: at least one locale is needed"]

  defp part_problems(:locales, l),
    do: for(x <- l, not Settings.locale?(x), do: "locales: #{inspect(x)} is no locale")

  defp part_problems(:verification, v),
    do: Enum.flat_map(v["allowed_domains"], &domain_problem/1)

  defp part_problems(:content, content) do
    for {l, texts} <- content, {k, t} <- texts, why = RequestCopy.problem(k, t) do
      "content.#{l}.#{k} #{why}"
    end
  end

  defp dups(list, key) do
    values = Enum.map(list, & &1[key])
    Enum.uniq(values -- Enum.uniq(values))
  end

  defp domain_problem(d) do
    cond do
      not (d =~ @domain) ->
        ["verification.allowed_domains: #{inspect(d)} is not a domain such as example.com"]

      d in @free_mail ->
        ["verification.allowed_domains: anybody can get an address at #{d}"]

      true ->
        []
    end
  end

  @doc "What stops the draft of `page` from being published: `[%{code, message}]`."
  @spec publish_problems(RequestPage.t()) :: [%{code: String.t(), message: String.t()}]
  def publish_problems(page) do
    f = page.draft

    if(f["documents"] == [],
      do: [{"no_document", "offer at least one document (documents)"}],
      else: []
    )
    |> Enum.concat(Enum.flat_map(f["documents"], &document_problems(page, &1)))
    |> Enum.concat(setting_problems(page))
    |> Enum.uniq()
    |> Enum.map(fn {code, message} -> %{code: code, message: message} end)
  end

  defp setting_problems(page) do
    f = page.draft
    captcha = f["protection"]["captcha"]
    target = target(page)

    mail =
      case Mail.ready(page.env_id) do
        :ok -> []
        {:error, e} -> [{"no_email", e.message}]
      end

    captcha =
      if captcha["mode"] != "off" and
           not (is_binary(captcha["integration"]) and
                  match?({:ok, _}, Captcha.install(guard(page), captcha["integration"]))),
         do: [
           {"captcha_integration",
            "protection.captcha names no usable cap integration: install one or set the mode to off"}
         ],
         else: []

    notify =
      for name <- f["notify"],
          not match?({:ok, _}, Integrations.resolve(target, name)),
          do:
            {"notify_integration",
             "notify names the integration #{name}, which does not exist here"}

    mail ++ captcha ++ notify
  end

  defp document_problems(page, doc) do
    case offer(page, doc) do
      {:ok, o} ->
        var_problems(o) ++ signer_problems(page, o) ++ trial_problems(page, o)

      {:error, e} ->
        [{"template", "#{doc["template"]}: #{e.message}"}]
    end
  end

  defp var_problems(%{doc: doc, content: content, key: key}) do
    props = props(content)
    by = content["filled_by"] || %{}
    asked = asked(content, doc)

    unknown =
      for name <- asked, not is_map_key(props, name) or by[name] not in ~w(party public) do
        {"variable",
         "#{key}: vars.#{name} is not a variable a customer fills in: mark it party or public in the template's filled_by"}
      end

    unasked =
      for name <- content["vars_schema"]["required"] || [],
          name not in asked,
          is_nil(props[name]["default"]) do
        {"variable",
         "#{key}: vars.#{name} is required and nobody fills it in: give it a default in the template, or let the page ask for it"}
      end

    shape =
      for name <- asked, p = props[name], kind(p) == :unsupported do
        {"variable",
         "#{key}: a page cannot ask for vars.#{name}: use a text, number, boolean or list of texts"}
      end

    unknown ++ unasked ++ shape
  end

  defp signer_problems(page, %{content: content, key: key}) do
    bodies = for {_, %{"body" => body}} <- content["locales"], do: body
    s = page.draft["signing"]
    settings = Documents.settings(page.project_id)
    id = signer_id(s, settings)

    party =
      if Enum.all?(bodies, &signs?(&1, "party")),
        do: [],
        else: [
          {"no_signature",
           "#{key} has no place for the customer's signature: add {% signature \"party\" %}"}
        ]

    owner =
      cond do
        not Enum.any?(bodies, &signs?(&1, "owner")) ->
          []

        not Authorities.member?(settings, id) ->
          [
            {"countersign",
             "#{key} needs your signature: name a signing authority in signing.member_id (legal_settings.update signing_authorities)"}
          ]

        s["countersign"] == "auto" and not auto?(settings, id) ->
          [
            {"countersign",
             "signing.countersign auto needs a stored signature of #{id} with auto_countersign (legal_settings.set_signature)"}
          ]

        true ->
          []
      end

    party ++ owner
  end

  defp auto?(settings, id),
    do: match?({:ok, %{"auto" => true}}, Authorities.signature(settings, id))

  @doc "Whether the template text has a box `role` signs in."
  def signs?(body, role), do: body =~ ~r/\{%-?\s*(signature|initials|date_signed)\s+"#{role}"/

  @doc "The member who signs for the owner: the page's, else the first signing authority."
  def signer_id(signing, settings),
    do: signing["member_id"] || List.first(settings.signing_authorities)

  # a customer who gave only what the page insists on: whatever the text still lacks would stop every request
  defp trial_problems(page, o) do
    f = page.draft
    given = &(f["fields"][&1] == "required")

    party =
      struct(
        %Party{
          legal_name: "Example GmbH",
          people: %{
            "signatory" =>
              %{"name" => "Erika Muster", "email" => "erika@example.com"}
              |> Map.merge(if given.("signatory_title"), do: %{"title" => "CEO"}, else: %{}),
            "contacts" => [%{"name" => "Erika Muster", "email" => "erika@example.com"}]
          }
        },
        for(
          k <- @company,
          given.(k),
          do: {String.to_existing_atom(k), if(k == "country", do: "DE", else: "…")}
        )
      )

    asked = asked(o.content, o.doc)

    case filled(page, o, party, %{}, hd(f["locales"])) do
      {:ok, %{missing: missing}} ->
        for name <- missing,
            why = missing(name, asked),
            do: {"empty_variable", "#{o.key}: #{why}"}

      {:error, e} ->
        [{"template", "#{o.key}: #{e.message}"}]
    end
  end

  defp missing("owner." <> k, _),
    do: "the text prints owner.#{k}, which is empty (legal_settings.update company)"

  defp missing("party." <> k, _),
    do: "the text prints party.#{k}, so the page must ask for it: make it required in fields"

  defp missing("vars." <> k, asked),
    do: if(k not in asked, do: "the text prints vars.#{k}, which nobody fills in")

  defp missing(k, _), do: "the text prints #{k}, which is empty"

  # --- what it offers ----------------------------------------------------------------------------------------------

  @doc "The page's ids for an integration or a mail."
  def target(page) do
    project = Tenancy.get_project(page.project_id)
    %{org_id: project && project.org_id, project_id: page.project_id, env_id: page.env_id}
  end

  @doc "What `Ket.DataRequests.Captcha` needs of the published page (of the draft when it never was)."
  def guard(page),
    do: Map.put(target(page), :protection, (page.published || page.draft)["protection"])

  @doc "One offered document: `%{doc, key, type, template, content}`."
  @spec offer(RequestPage.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def offer(page, doc) do
    with {:ok, t} <- Templates.get(page.project_id, doc["template"]),
         :ok <- customer(t),
         {:ok, env} <- Facts.env(page.project_id, page.env_id),
         {:ok, v} <- Templates.current(t, env),
         do:
           {:ok, %{doc: doc, key: t.key, type: t.type, template: t, content: v.content, env: env}}
  end

  defp customer(t) do
    if Render.party?(t),
      do: :ok,
      else:
        {:error, Error.new(:invalid_input, "it is not for customers (audience #{t.audience})")}
  end

  @doc "What the offered document is called in `locale`: its label, else the template's title."
  def label(o, f, locale) do
    text(o.doc["label"], f, locale) ||
      (o.content["locales"][doc_locale(o.content, locale, nil)] || %{})["title"] || o.key
  end

  @doc "A `%{locale => text}` value in `locale`, else in the page's first one."
  def text(map, f, locale) do
    [locale, hd(f["locales"])] |> Enum.map(&(map || %{})[&1]) |> Enum.find(&(&1 not in [nil, ""]))
  end

  # the language of the document: the page's when the template has it
  def doc_locale(content, locale, settings) do
    has = &is_map_key(content["locales"], &1)
    language = locale |> String.split("-") |> hd()
    default = settings && settings.default_locale

    Enum.find(
      [locale, language, default],
      content["default_locale"],
      &(is_binary(&1) and has.(&1))
    )
  end

  @doc """
  The text of an offered document for `party`, not stored: `{:ok, %{markdown, missing, title, locale, settings}}`.
  """
  def filled(page, o, party, vars, locale) do
    settings = Documents.settings(page.project_id)
    locale = doc_locale(o.content, locale, settings)
    title = o.content["locales"][locale]["title"]

    d = %{
      number: nil,
      title: title,
      type: o.type,
      locale: locale,
      effective_at: nil,
      expires_at: nil
    }

    ctx = %{
      company: settings.company,
      party: party,
      facts: Facts.snapshot(target(page).org_id, o.env, settings),
      vars: vars,
      doc: Documents.doc(%{d | number: "DRAFT"}, 1)
    }

    body = o.content["locales"][locale]["body"]

    with {:ok, md, missing} <- Render.fill(body, Render.data(o.content, ctx), locale),
         do:
           {:ok,
            %{markdown: md, missing: missing, title: title, locale: locale, settings: settings}}
  end

  # --- the form of one document --------------------------------------------------------------------------------------

  defp props(content), do: (content["vars_schema"] || %{})["properties"] || %{}

  defp asked(content, %{"vars" => names}) when is_list(names) and is_map(content), do: names

  defp asked(content, _doc) do
    public =
      for {k, "public"} <- content["filled_by"] || %{}, is_map_key(props(content), k), do: k

    Enum.sort(public)
  end

  defp kind(%{"enum" => [_ | _]}), do: :select

  defp kind(%{"type" => "string"} = p),
    do: if((p["maxLength"] || 0) > 200, do: :textarea, else: :text)

  defp kind(%{"type" => t}) when t in ~w(integer number), do: :number
  defp kind(%{"type" => "boolean"}), do: :checkbox
  defp kind(%{"type" => "array", "items" => %{"type" => "string"}}), do: :lines
  defp kind(_), do: :unsupported

  @doc """
  The questions of offer `o` in `locale`, in order: `[%{name, section, kind, label, help, required, max, options,
  autocomplete}]`. `label` is a text or `{:key, key}` of the copy.
  """
  @spec inputs(map(), map(), String.t()) :: [map()]
  def inputs(f, o, locale), do: asked_always(f) ++ asked_vars(o) ++ asked_custom(f, locale)

  @always [
    {"legal_name", :company, :text, 300, "organization"},
    {"address", :company, :textarea, 1000, "street-address"},
    {"country", :company, :country, 2, "country"},
    {"registration_number", :company, :text, 100, nil},
    {"vat_number", :company, :text, 50, nil},
    {"website", :company, :website, 500, "url"},
    {"signatory_name", :signatory, :text, 100, "name"},
    {"signatory_title", :signatory, :text, 300, "organization-title"},
    {"email", :signatory, :email, 254, "email"}
  ]
  defp asked_always(f) do
    for {k, section, kind, max, auto} <- @always,
        rule = f["fields"][k] || "required",
        rule != "off",
        do: input(k, section, kind, max, auto, rule == "required")
  end

  defp asked_vars(o) do
    for k <- asked(o.content, o.doc), p = props(o.content)[k], kind(p) != :unsupported do
      %{
        name: "vars." <> k,
        section: :details,
        kind: kind(p),
        label: p["title"] || k |> String.replace("_", " ") |> String.capitalize(),
        help: p["description"],
        required: k in (o.content["vars_schema"]["required"] || []),
        max: p["maxLength"] || 1000,
        options: Enum.map(p["enum"] || [], &{to_string(&1), to_string(&1)}),
        autocomplete: nil,
        preset: p["default"],
        schema: p
      }
    end
  end

  defp asked_custom(f, locale) do
    for c <- f["custom_fields"] do
      %{
        name: "custom." <> c["key"],
        section: :more,
        kind: String.to_existing_atom(c["kind"]),
        label: text(c["label"], f, locale) || c["key"],
        help: text(c["help"], f, locale),
        required: c["required"],
        max: if(c["kind"] == "textarea", do: 5000, else: 500),
        options: Enum.map(c["options"], &{&1, &1}),
        autocomplete: nil
      }
    end
  end

  defp input(name, section, kind, max, auto, required),
    do: %{
      name: name,
      section: section,
      kind: kind,
      label: {:key, name},
      help: if(name == "email", do: {:key, "email_help"}),
      required: required,
      max: max,
      options: [],
      autocomplete: auto
    }

  @doc "The answers of a stored `body` as the form posts them."
  @spec values(map()) :: map()
  def values(body) do
    text = fn
      l when is_list(l) -> Enum.join(l, "\n")
      true -> "1"
      false -> ""
      v -> to_string(v)
    end

    body["company"]
    |> Map.merge(%{"signatory_name" => body["name"], "signatory_title" => body["title"]})
    |> Map.merge(Map.new(body["vars"], fn {k, v} -> {"vars." <> k, v} end))
    |> Map.merge(Map.new(body["custom"], fn {k, v} -> {"custom." <> k, v} end))
    |> Map.new(fn {k, v} -> {k, text.(v)} end)
  end

  @doc """
  Checks the answers to `inputs`: `{:ok, body}` (`Ket.Legal.Request`) or `{:error, %{input name => {copy key, values}}}`.
  `email` set: the proven address, which can no longer change.
  """
  @spec parse(map(), map(), map(), String.t() | nil) :: {:ok, map()} | {:error, map()}
  def parse(f, o, params, email \\ nil) do
    {values, errors} =
      f
      |> inputs(o, hd(f["locales"]))
      |> Enum.reject(&(email != nil and &1.name == "email"))
      |> Enum.reduce({%{}, %{}}, fn i, {values, errors} ->
        case value(i, clean(params[i.name], i.kind), o) do
          {:ok, nil} -> {values, errors}
          {:ok, v} -> {Map.put(values, i.name, v), errors}
          {:error, why} -> {values, Map.put(errors, i.name, why)}
        end
      end)

    body = %{
      "company" => Map.take(values, ["legal_name" | @company]),
      "name" => values["signatory_name"],
      "title" => values["signatory_title"],
      "email" => email || values["email"],
      "vars" => under(values, "vars."),
      "custom" => under(values, "custom.")
    }

    errors = if errors == %{}, do: domain_errors(f, body), else: errors
    if errors == %{}, do: {:ok, body}, else: {:error, errors}
  end

  defp under(values, prefix),
    do:
      for(
        {k, v} <- values,
        String.starts_with?(k, prefix),
        into: %{},
        do: {String.replace_prefix(k, prefix, ""), v}
      )

  defp clean(v, _kind) when not is_binary(v), do: ""

  defp clean(v, kind) do
    v = v |> String.replace_invalid("") |> String.replace("\r\n", "\n")

    if kind in [:textarea, :lines],
      do: v |> String.replace(~r/[^\P{C}\n]/u, " ") |> String.trim(),
      else: v |> String.replace(~r/[\p{C}\s]+/u, " ") |> String.trim()
  end

  defp value(%{kind: :checkbox} = i, v, _o) do
    cond do
      v in ["1", "on", "true"] -> {:ok, true}
      i.required -> {:error, {"err_required", %{}}}
      true -> {:ok, if(i.section == :details, do: false)}
    end
  end

  defp value(%{required: true}, "", _o), do: {:error, {"err_required", %{}}}
  defp value(_i, "", _o), do: {:ok, nil}

  defp value(%{max: max, kind: kind}, v, _o)
       when kind != :lines and kind != :number and byte_size(v) > max * 4,
       do: {:error, {"err_long", %{"max" => max}}}

  defp value(%{kind: :country}, v, _o),
    do: if(v in @codes, do: {:ok, v}, else: {:error, {"err_country", %{}}})

  defp value(%{kind: :email}, v, _o),
    do:
      if(String.length(v) <= 254 and v =~ @email,
        do: {:ok, v},
        else: {:error, {"err_email", %{}}}
      )

  defp value(%{kind: :website, max: max}, v, _o) do
    url = if v =~ ~r{\Ahttps?://}i, do: v, else: "https://" <> v

    if String.length(url) <= max and not (url =~ ~r/\s/) and domain(url) != nil,
      do: {:ok, url},
      else: {:error, {"err_website", %{}}}
  end

  defp value(%{section: :details} = i, v, o), do: var(i, v, o)

  defp value(%{kind: :select} = i, v, _o),
    do: if({v, v} in i.options, do: {:ok, v}, else: {:error, {"err_choice", %{}}})

  defp value(%{max: max}, v, _o),
    do: if(String.length(v) <= max, do: {:ok, v}, else: {:error, {"err_long", %{"max" => max}}})

  defp var(%{name: "vars." <> name} = i, v, o) do
    v = cast(i, v)

    case Render.check_vars(o.content, %{name => v}, partial: true) do
      :ok ->
        {:ok, v}

      {:error, e} ->
        problem = String.replace(e.message, ~r/\Avars\.\S+ /, "")
        {:error, {"err_value", %{"problem" => problem}}}
    end
  end

  # what is no number stays a text, which the schema refuses with its reason
  defp cast(%{kind: :number}, v) do
    case {Integer.parse(v), Float.parse(v)} do
      {{n, ""}, _} -> n
      {_, {n, ""}} -> n
      _ -> v
    end
  end

  defp cast(%{kind: :lines}, v),
    do: v |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  # an enum may hold numbers
  defp cast(%{kind: :select, schema: p}, v), do: Enum.find(p["enum"], v, &(to_string(&1) == v))
  defp cast(_i, v), do: v

  @doc "How long something works, in words."
  @spec valid(pos_integer()) :: String.t()
  def valid(minutes) when minutes >= 120, do: "#{div(minutes, 60)} hours"
  def valid(minutes), do: "#{minutes} minutes"

  # --- domains ------------------------------------------------------------------------------------------------------

  @doc "The domain of an email address or http(s) URL, without `www.`; nil without one."
  @spec domain(String.t() | nil) :: String.t() | nil
  def domain(nil), do: nil

  def domain(text) do
    host =
      if text =~ ~r{\Ahttps?://}i,
        do: URI.parse(text).host || "",
        else: text |> String.split("@") |> List.last()

    host = bare(host)
    if host =~ @domain, do: host
  rescue
    URI.Error -> nil
  end

  defp bare(host),
    do:
      host |> String.downcase() |> String.trim_trailing(".") |> String.replace_prefix("www.", "")

  @doc "Whether an address at `domain` belongs to no company in particular."
  def free_mail?(domain), do: domain in @free_mail

  @doc "Whether two domains are the same or one is below the other."
  def same_domain?(a, b) when is_binary(a) and is_binary(b),
    do: a == b or String.ends_with?(a, "." <> b) or String.ends_with?(b, "." <> a)

  def same_domain?(_, _), do: false

  # compares only what was typed: whether a domain is allowed or known is told to nobody before the mailbox is proven
  defp domain_errors(%{"verification" => %{"require_domain_match" => true} = v} = f, body) do
    mail = domain(body["email"])
    site = domain(body["company"]["website"])
    others? = v["allowed_domains"] != [] or v["group_type"] != nil

    cond do
      free_mail?(mail) ->
        %{"email" => {"err_free_mail", %{"domain" => mail}}}

      same_domain?(mail, site) or others? ->
        %{}

      site ->
        %{"email" => {"err_domain", %{"domain" => site}}}

      f["fields"]["website"] != "off" ->
        %{"website" => {"err_domain_needed", %{}}}

      # a member looks at it
      true ->
        %{}
    end
  end

  defp domain_errors(_f, _body), do: %{}
end
