defmodule Ket.Legal.Render do
  @moduledoc """
  Legal templates to documents (22 §12.1, §14.5): checks a template (`check/3`), fills it (`fill/3`) and lays it
  out as a PDF (`pdf/2`).

  A body is Markdown (`Ket.Legal.Markdown`) with Liquid in strict mode over these names:

    * `owner.*`: the company facts of `legal_settings` (`Ket.Legal.Settings.keys/0`);
    * `party.*`: the counterparty (`party_keys/0`), only in templates for customers;
    * `doc.*`: `number`, `title`, `type`, `version`, `locale`, `date` (today), `effective_at`, `expires_at`;
    * `generated.*`: the facts snapshot (`Ket.Legal.Facts`);
    * `vars.*`: the template's own variables, typed by `vars_schema`.

  Signature tags `{% signature "party" %}`, `{% initials "party" %}`, `{% date_signed "party" %}` (roles `owner`,
  `party`, `witness`; an optional second argument is the caption under the box) become field boxes in the PDF. They
  pass Liquid as private-use characters no value can contain, and values are Markdown-escaped, so nothing a
  counterparty typed becomes markup, a tag or a signature box. Printing an empty variable is an error that names it:
  a contract with a silent hole is worse than none. `{{ x | default: "…" }}` or `{% if x %}` allows it to be empty.
  """
  alias Ket.Error
  alias Ket.Flags.Schema
  alias Ket.Legal.{Facts, Markdown, Settings, Template}
  alias Ket.Messaging.Templates.{Filters, Liquid}

  @roles ~w(owner party witness)
  @filled_by ~w(owner party public)
  @party ~w(legal_name address country registration_number vat_number website contact_name contact_email contacts
    signatory_name signatory_title signatory_email)
  @doc_keys ~w(number title type version locale date effective_at expires_at)
  @tag ~r/\{%-?\s*(signature|initials|date_signed)\b(.*?)-?%\}/s
  @args ~r/\A\s*"([^"]*)"\s*(?:,\s*"([^"\n{}\\]{1,80})"\s*)?\z/u
  @both_sign ~w(dpa baa)

  @doc "The names under `party.*`."
  def party_keys, do: @party

  @doc "Who may fill a variable (`filled_by`)."
  def filled_by, do: @filled_by

  # --- check --------------------------------------------------------------------------------------------------------

  @doc """
  Checks a template `content` (`default_locale`, `locales`, `vars_schema`, `filled_by`) of `type` for `audience`:
  its shape, Liquid syntax, every name it uses, the signature tags and their roles. Every problem is listed in
  `details.errors` (`locale`, `message`).
  """
  @spec check(map(), String.t(), String.t()) :: :ok | {:error, Error.t()}
  def check(content, type, audience) do
    errors =
      case shape(content) ++ schema(content) do
        [] -> bodies(content, type, audience)
        errors -> errors
      end

    case errors do
      [] ->
        :ok

      [first | more] ->
        at = if first.locale, do: "#{first.locale}: ", else: ""
        more = if more != [], do: " (and #{length(more)} more)", else: ""

        {:error,
         Error.new(:invalid_input, "the template is not valid: #{at}#{first.message}#{more}", %{
           errors: errors
         })}
    end
  end

  defp bodies(content, type, audience) do
    for {loc, %{"body" => body}} <- content["locales"],
        m <- body(body, content, type, audience),
        do: err(loc, m)
  end

  defp shape(%{"default_locale" => default, "locales" => %{} = locs}) when map_size(locs) > 0 do
    max = max_kb()

    bad =
      Enum.flat_map(locs, fn
        {loc, %{"title" => t, "body" => b}} when is_binary(t) and is_binary(b) ->
          cond do
            not Settings.locale?(loc) ->
              [err(nil, "#{inspect(loc)} is not a locale such as en or pt-BR")]

            t == "" or String.length(t) > 300 ->
              [err(loc, "the title has 1..300 characters")]

            String.trim(b) == "" ->
              [err(loc, "the body is empty")]

            byte_size(b) > max * 1024 ->
              [err(loc, "the body is over #{max} KiB (KET_LEGAL_TEMPLATE_MAX_KB)")]

            true ->
              []
          end

        {loc, _} ->
          [err(nil, "#{loc} needs a title and a body")]
      end)

    if Map.has_key?(locs, default),
      do: bad,
      else: [err(nil, "default_locale #{inspect(default)} has no title and body") | bad]
  end

  defp shape(_),
    do: [err(nil, "content needs default_locale and locales: {<locale>: {title, body}}")]

  defp schema(content) do
    schema = content["vars_schema"] || %{}
    props = props(content)

    cond do
      not is_map(schema) or not is_map(props) ->
        [err(nil, "vars_schema must be a JSON Schema object with properties")]

      match?({:error, _}, Schema.check(schema)) ->
        {:error, {path, message}} = Schema.check(schema)
        [err(nil, "vars_schema#{path} #{message}")]

      true ->
        filled(content["filled_by"] || %{}, props)
    end
  end

  defp filled(filled, props) when is_map(filled) do
    for {name, who} <- filled, who not in @filled_by or not Map.has_key?(props, name) do
      if Map.has_key?(props, name),
        do: err(nil, "filled_by.#{name} is owner, party or public, not #{inspect(who)}"),
        else: err(nil, "filled_by names #{name}, which vars_schema does not declare")
    end
  end

  defp filled(_, _), do: [err(nil, "filled_by maps a variable to owner, party or public")]

  defp err(locale, message), do: %{locale: locale, message: message}

  defp props(content), do: (content["vars_schema"] || %{})["properties"] || %{}

  defp body(body, content, type, audience) do
    {src, fields, tag_errors} = tags(body)

    case Liquid.parse(src, :markdown) do
      {:ok, _tpl, info} ->
        tag_errors ++
          names(info, content, audience) ++
          unescaped(info, content) ++
          partials(info) ++ signatures(fields, type, audience)

      {:error, messages} ->
        tag_errors ++ messages
    end
  end

  defp partials(%{partials: 0}), do: []
  defp partials(_), do: ["{% render %} is not supported: a legal document is one text"]

  defp names(info, content, audience) do
    for [root | rest] = path <- info.vars,
        root not in info.locals,
        message = unknown(root, List.first(rest), content, audience),
        uniq: true,
        do: "#{Enum.join(path, ".")} #{message}"
  end

  defp unknown("owner", k, _, _), do: known(k, Settings.keys(), "a company fact")
  defp unknown("doc", k, _, _), do: known(k, @doc_keys, "a document field")
  defp unknown("generated", k, _, _), do: known(k, Facts.keys(), "a generated fact")

  defp unknown("party", k, _, "customer"), do: known(k, @party, "a party field")

  defp unknown("party", _, _, audience),
    do: "is not available: a document for the audience #{audience} has no party"

  defp unknown("vars", nil, _, _), do: nil

  defp unknown("vars", k, content, _) do
    if not Map.has_key?(props(content), k),
      do: "is not declared: add #{k} to the properties of vars_schema"
  end

  defp unknown(_, _, _, _),
    do: "is unknown: use owner.*, party.*, doc.*, generated.* or vars.*"

  defp known(nil, _keys, _what), do: nil

  defp known(k, keys, what),
    do: if(k not in keys, do: "is not #{what} (known: #{Enum.join(keys, ", ")})")

  @doc "The `generated.*` sections a body reads: a change of any other leaves its text as it is."
  @spec sections(String.t()) :: [String.t()]
  def sections(body) do
    {src, _, _} = tags(body)

    case Liquid.parse(src, :markdown) do
      {:ok, _tpl, info} -> for ["generated", k | _] <- info.vars, uniq: true, do: k
      _ -> []
    end
  end

  # a value somebody outside filled in is never markup
  defp unescaped(info, content) do
    outside = for {k, who} <- content["filled_by"] || %{}, who != "owner", do: k

    for path <- info.raw,
        match?(["party" | _], path) or match?(["vars"], path) or
          (hd(path) == "vars" and Enum.at(path, 1) in outside) or hd(path) in info.locals,
        do:
          "#{Enum.join(path, ".")} cannot be printed with raw: the counterparty may have typed it"
  end

  defp signatures(fields, _type, audience) when audience != "customer" do
    if fields == [],
      do: [],
      else: ["signature tags need the audience customer: nobody signs a document for #{audience}"]
  end

  defp signatures(fields, type, _audience) do
    signs = for {"signature", role, _} <- fields, uniq: true, do: role

    missing =
      if type in @both_sign,
        do:
          for(
            r <- ~w(owner party) -- signs,
            do: ~s(a #{type} is signed by both sides: add {% signature "#{r}" %})
          ),
        else: []

    alone =
      for {kind, role, _} <- fields, kind != "signature", role not in signs, uniq: true do
        ~s({% #{kind} "#{role}" %} needs a {% signature "#{role}" %} in the same document)
      end

    missing ++ alone
  end

  # each signature tag becomes U+E000 <index> U+E001; `{src, [{kind, role, caption}], errors}`
  defp tags(body) do
    body = body |> String.replace(~r/[\x{E000}-\x{E003}]/u, "") |> without_comments()

    {parts, {fields, errors, _}} =
      @tag
      |> Regex.split(body, include_captures: true)
      |> Enum.map_reduce({[], [], 1}, fn part, {fields, errors, line} ->
        next = line + length(:binary.matches(part, "\n"))

        case tag(part) do
          :text -> {part, {fields, errors, next}}
          {:ok, f} -> {"\u{E000}#{length(fields)}\u{E001}", {[f | fields], errors, next}}
          {:error, m} -> {"", {fields, ["line #{line}: #{m}" | errors], next}}
        end
      end)

    {IO.iodata_to_binary(parts), Enum.reverse(fields), Enum.reverse(errors)}
  end

  # comments are notes to whoever edits the template: neither checked nor printed (their lines stay, for messages)
  defp without_comments(body) do
    Regex.replace(~r/<!--(?!\s*pagebreak\s*-->).*?-->/s, body, fn comment ->
      String.duplicate("\n", length(:binary.matches(comment, "\n")))
    end)
  end

  defp tag(part) do
    case Regex.run(@tag, part) do
      [^part, kind, args] -> field(kind, args)
      _ -> :text
    end
  end

  defp field(kind, args) do
    case Regex.run(@args, args) do
      [_, role | caption] when role in @roles ->
        {:ok, {kind, role, List.first(caption)}}

      [_, role | _] ->
        {:error, "#{inspect(role)} is not a signature role: use owner, party or witness"}

      nil ->
        {:error,
         ~s(write the tag as {% #{kind} "party" %} or {% #{kind} "party", "Caption" %} with straight quotes)}
    end
  end

  # --- fill ---------------------------------------------------------------------------------------------------------

  @doc """
  What `fill/3` prints from: `ctx` has `company` (map), `party` (`Ket.Legal.Party` with its people, or nil), `doc`
  (map with `doc.*` keys), `facts` (a snapshot) and `vars`; undeclared fields of each are nil, so `{% if %}` works.
  """
  @spec data(map(), map()) :: map()
  def data(content, ctx) do
    %{
      "owner" => Map.merge(blank(Settings.keys()), ctx.company),
      "party" => party(ctx[:party]),
      "doc" => Map.merge(blank(@doc_keys), ctx.doc),
      "generated" => Map.merge(blank(Facts.keys()), ctx.facts || %{}),
      "vars" =>
        Map.new(props(content), fn {k, p} ->
          {k, Map.get(ctx.vars, k, if(is_map(p), do: p["default"]))}
        end)
    }
  end

  defp blank(keys), do: Map.new(keys, &{&1, nil})

  defp party(nil), do: blank(@party)

  defp party(p) do
    contacts = p.people["contacts"] || []
    first = List.first(contacts) || %{}
    signatory = p.people["signatory"] || %{}

    %{
      "legal_name" => p.legal_name,
      "address" => p.address,
      "country" => p.country,
      "registration_number" => p.registration_number,
      "vat_number" => p.vat_number,
      "website" => p.website,
      "contacts" => contacts,
      "contact_name" => first["name"],
      "contact_email" => first["email"],
      "signatory_name" => signatory["name"],
      "signatory_title" => signatory["title"],
      "signatory_email" => signatory["email"]
    }
  end

  @doc """
  The Markdown of `body` filled with `data` (`data/2`): `{:ok, markdown, missing}`, `missing` the names of the empty
  variables it prints (shown as `[party.vat_number]`). Signature tags stay as tags.
  """
  @spec fill(String.t(), map(), String.t()) ::
          {:ok, String.t(), [String.t()]} | {:error, Error.t()}
  def fill(body, data, locale) do
    {src, fields, errors} = tags(body)

    with [] <- errors,
         {:ok, tpl, _} <- Liquid.parse(src, :markdown),
         {:ok, out, 0} <- Liquid.render(tpl, data, mode: :markdown, strict: true, locale: locale) do
      missing = Filters.missing(out)

      md =
        out
        |> String.replace(~r/\x{E002}([^\x{E003}]*)\x{E003}/u, "\\[\\1\\]")
        |> String.replace(~r/\x{E000}(\d+)\x{E001}/u, &tag_text(&1, fields))
        # what conditions and comments left empty; a value has no line breaks
        |> String.replace(~r/\n([ \t]*\n){2,}/, "\n\n")
        |> String.trim()

      {:ok, md, missing}
    else
      {:error, messages} -> not_rendered(messages)
      messages -> not_rendered(messages)
    end
  end

  defp not_rendered(messages) do
    {:error,
     Error.new(:invalid_input, "the template does not render: #{List.first(messages)}", %{
       errors: Enum.map(messages, &%{locale: nil, message: &1})
     })}
  end

  defp tag_text(marker, fields) do
    {kind, role, caption} =
      Enum.at(fields, marker |> String.slice(1..-2//1) |> String.to_integer())

    caption = if caption, do: ~s(, "#{caption}"), else: ""
    ~s({% #{kind} "#{role}"#{caption} %})
  end

  @doc """
  Checks `vars` against the template's `vars_schema`; `partial: true` skips `required` (a draft may still be
  incomplete). Unknown names are refused.
  """
  @spec check_vars(map(), map(), keyword()) :: :ok | {:error, Error.t()}
  def check_vars(content, vars, opts \\ []) do
    schema = content["vars_schema"] || %{}
    schema = if opts[:partial], do: Map.delete(schema, "required"), else: schema
    known = Map.keys(props(content))

    with [] <- Map.keys(vars) -- known,
         :ok <- Schema.validate(schema, with_defaults(content, vars)) do
      :ok
    else
      {:error, {path, message}} ->
        name = path |> String.trim_leading("/") |> String.replace("/", ".")
        name = if name == "", do: "vars", else: "vars." <> name
        {:error, Error.new(:invalid_input, "#{name} #{message}", %{path: name})}

      [k | _] ->
        {:error,
         Error.new(
           :invalid_input,
           "vars.#{k} is not a variable of the template" <>
             if(known == [], do: "; it has none", else: " (it has: #{Enum.join(known, ", ")})"),
           %{path: "vars." <> k}
         )}
    end
  end

  defp with_defaults(content, vars) do
    for({k, %{"default" => d}} <- props(content), into: %{}, do: {k, d}) |> Map.merge(vars)
  end

  @doc "Whether documents of a template have a party."
  def party?(%Template{audience: a}), do: a == "customer"

  # --- pdf ----------------------------------------------------------------------------------------------------------

  @doc """
  Lays `markdown` out: `{:ok, %{pdf, pages, fields, sha256}}`. `meta`: `title`, `lang`, `paper`, `footer`. The same
  input is always the same bytes (the PDF id is a hash of it).
  """
  @spec pdf(String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def pdf(markdown, meta) do
    id =
      [markdown, meta.title, meta.lang, meta.paper, meta.footer]
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 32)

    input = Map.merge(meta, %{blocks: Markdown.blocks(markdown), id: id})

    with {:ok, out} <- renderer().legal(input, []) do
      {:ok, Map.put(out, :sha256, sha256(out.pdf))}
    end
  end

  @doc "The page sizes of an uploaded PDF (nil: none asked) and the characters of `text` no font can draw."
  @spec info(binary() | nil, String.t()) ::
          {:ok, %{pages: [%{w: number(), h: number()}], missing: [String.t()]}}
          | {:error, Error.t()}
  def info(pdf, text), do: renderer().legal_info(pdf, text, [])

  @doc """
  The bytes that turn `pdf` into the signed file (`runtime/render/src/stamp.ts` `StampInput`): `{:ok, %{update:,
  missing:, contents: %{at:, length:} | nil}}`.
  """
  @spec stamp(binary(), map()) :: {:ok, map()} | {:error, Error.t()}
  def stamp(pdf, input), do: renderer().legal_stamp(pdf, input, [])

  @doc "Lower-case hex SHA-256."
  def sha256(bin), do: :sha256 |> :crypto.hash(bin) |> Base.encode16(case: :lower)

  # `config :ket, Ket.Legal, renderer:` replaces the workerd render in tests
  defp renderer,
    do: Application.get_env(:ket, Ket.Legal, [])[:renderer] || Ket.Scripts.Render

  defp max_kb, do: Application.get_env(:ket, :boot, [])[:legal_template_max_kb] || 256
end
