defmodule Ket.Messaging.Templates.Compile do
  @moduledoc """
  The save-time check of a template (05 §11.5, both sources): per locale and part, Liquid parses, MJML compiles
  (once, here: the stored `compiled` holds the HTML with its Liquid still in it), every variable resolves against
  the §11.5.2 namespace and `vars_schema`, and a `marketing` email body prints `{{ ket.unsubscribe_url }}` and
  `{{ ket.postal_address }}` (CAN-SPAM). `raw` on `user.*`, `event.*` or `vars.*` is a warning.

  Parts per channel: email `subject` (required), `preheader`, `mjml`, `html` or `tsx` (one required), `text`; Slack and
  Discord `subject` (the title) and `text` (required); webhook `json` (required) and `subject`; in-app `json`.
  `json` bodies are Liquid producing JSON (every output JSON-escaped). A `tsx` body is a React email (19 §10,
  `Ket.Messaging.Templates.ReactEmail`): its front matter gives `subject` / `preheader` when the parts lack them and
  `render` (`static`, `per_message`); it compiles to `html` and `text` Liquid (`format: "tsx"`, `render`, and for
  `per_message` the `bundle` it renders per recipient), then gets the same checks.

  `compile/2`: `{:ok, compiled}` (`%{"default_locale", "locales" => %{loc => parts}, "flags", "warnings"}`) or
  `{:error, %Ket.Error{code: :template_invalid, details: %{errors: [%{locale, part, message}]}}}`.
  """
  alias Ket.Error
  alias Ket.Flags.Schema, as: FlagSchema
  alias Ket.Messaging.Templates.{Context, Liquid, MJML, ReactEmail}
  alias Ket.UiKit.Manifest

  @locale ~r/\A[a-z]{2,3}(-[A-Za-z0-9]{2,8}){0,2}\z/
  @max_part 512 * 1024
  @max_locales 50
  @modes %{
    "subject" => :header,
    "preheader" => :header,
    "html" => :html,
    "text" => :text,
    "json" => :json
  }

  # compiled locale keys that are not Liquid parts
  @meta ~w(format render bundle)

  @doc "The Liquid escaping mode of a compiled part."
  def mode(part), do: Map.fetch!(@modes, part)

  @doc "The render mode of `part` for a `channel`: Slack and Discord text escapes chat markup (mentions, links)."
  def mode("slack", "text"), do: :slack
  def mode("discord", "text"), do: :discord
  def mode(_ch, part), do: mode(part)
  @doc "The keys of a compiled locale that describe it rather than being rendered."
  def meta_parts, do: @meta

  @doc "Checks `vars_schema`: the JSON Schema subset of `Ket.Flags.Schema` plus `kv` and `event_counts` name lists."
  @spec check_schema(term()) :: :ok | {:error, Error.t()}
  def check_schema(%{} = s) do
    case for(k <- ~w(kv event_counts), v = s[k], not string_list?(v), do: k) do
      [k | _] -> invalid_schema("vars_schema.#{k} must be a list of names")
      [] -> json_schema(Map.drop(s, ~w(kv event_counts)))
    end
  end

  def check_schema(_), do: invalid_schema("vars_schema must be an object")

  defp json_schema(s) do
    case FlagSchema.check(s) do
      :ok -> :ok
      {:error, {path, msg}} -> invalid_schema("vars_schema#{path} #{msg}")
    end
  end

  defp string_list?(v), do: is_list(v) and Enum.all?(v, &is_binary/1)

  defp invalid_schema(msg), do: {:error, Error.new(:invalid_input, msg, %{field: "vars_schema"})}

  @doc "Compiles `content` (`default_locale`, `locales`) of a template with `channel`, `category`, `vars_schema`."
  @spec compile(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def compile(t, content) do
    with {:ok, default, locales} <- shape(content),
         results = for({loc, parts} <- Enum.sort(locales), do: {loc, locale(t, loc, parts)}),
         [] <- for({_, {:error, es}} <- results, e <- es, do: e) do
      {:ok, compiled(default, results)}
    else
      [_ | _] = errors -> {:error, invalid(errors)}
      {:error, _} = e -> e
    end
  end

  defp compiled(default, results) do
    infos = for {_, {:ok, _, info}} <- results, do: info

    %{
      "default_locale" => default,
      "locales" => for({loc, {:ok, parts, _info}} <- results, into: %{}, do: {loc, parts}),
      "flags" => infos |> Enum.flat_map(& &1.flags) |> Enum.uniq() |> Enum.sort(),
      "warnings" => infos |> Enum.flat_map(& &1.warnings) |> Enum.uniq()
    }
  end

  @doc "A `template_invalid` error of `errors` (`[%{locale, part, message}]`), the first one in the message."
  @spec invalid([map()]) :: Error.t()
  def invalid([first | _] = errors) do
    where = Enum.reject([first[:locale], first[:part]], &is_nil/1) |> Enum.join(" ")
    msg = if where == "", do: first.message, else: "#{where}: #{first.message}"
    Error.new(:template_invalid, "template invalid: " <> msg, %{errors: Enum.take(errors, 50)})
  end

  defp shape(%{"locales" => %{} = locales} = c) when map_size(locales) in 1..@max_locales do
    default = c["default_locale"] || locales |> Map.keys() |> Enum.min()

    cond do
      bad = Enum.find(Map.keys(locales), &(not Regex.match?(@locale, &1))) ->
        {:error, invalid([%{locale: bad, part: nil, message: "is not a locale tag (en, pt-BR)"}])}

      not Map.has_key?(locales, default) ->
        {:error,
         invalid([%{locale: default, part: nil, message: "default_locale has no content"}])}

      true ->
        {:ok, default, locales}
    end
  end

  defp shape(_),
    do:
      {:error,
       invalid([
         %{locale: nil, part: nil, message: "content needs locales (1 to #{@max_locales})"}
       ])}

  defp locale(t, loc, parts) when is_map(parts) do
    with {:ok, parts} <- parts(t.channel, loc, front(parts)),
         {:ok, parts, warnings} <- body(t, loc, parts) do
      analyze(t, loc, parts, warnings)
    end
  end

  defp locale(_t, loc, _),
    do: {:error, [%{locale: loc, part: nil, message: "must be an object of parts"}]}

  # the parts a channel takes, as strings within the size limit
  defp parts(channel, loc, parts) do
    {required, allowed} = spec(channel)
    parts = Map.take(parts, allowed)

    errors =
      for(
        p <- required,
        not present?(parts, p),
        do: "#{Enum.join(List.wrap(p), " or ")} is required"
      ) ++
        for {p, v} <- parts,
            not (is_binary(v) and byte_size(v) <= @max_part),
            do: "#{p} must be text up to 512 KiB"

    errors =
      if channel == "email" and Enum.count(~w(mjml html tsx), &Map.has_key?(parts, &1)) > 1,
        do: ["give one body: mjml, html or tsx" | errors],
        else: errors

    if errors == [],
      do: {:ok, parts},
      else: {:error, Enum.map(errors, &%{locale: loc, part: nil, message: &1})}
  end

  defp spec("email"),
    do: {["subject", ["mjml", "html", "tsx"]], ~w(subject preheader mjml html tsx text)}

  defp spec(ch) when ch in ~w(slack discord), do: {["text"], ~w(subject text)}
  defp spec("webhook"), do: {["json"], ~w(subject json)}
  defp spec("in_app"), do: {["json"], ~w(json)}

  defp present?(parts, ps) when is_list(ps), do: Enum.any?(ps, &present?(parts, &1))
  defp present?(parts, p), do: is_binary(parts[p]) and parts[p] != ""

  # a React email's front matter fills subject and preheader the parts lack
  defp front(%{"tsx" => src} = parts) when is_binary(src) do
    fm = Manifest.front_matter(src)
    Enum.reduce(~w(subject preheader), parts, &put_front(&2, &1, fm[&1]))
  end

  defp front(parts), do: parts

  defp put_front(parts, _k, v) when v in [nil, ""], do: parts
  defp put_front(parts, k, v), do: Map.put_new(parts, k, v)

  # TSX → static Liquid HTML and text (per_message keeps the bundle for the per-recipient render)
  defp body(t, loc, %{"tsx" => src} = parts) do
    path = "templates/#{t.key || "draft"}/email.tsx"

    case ReactEmail.compile(Map.get(t, :project_id), path, src) do
      {:ok, out, diags} ->
        meta =
          if out["render"] == "per_message",
            do: %{
              "bundle" => %{"file" => out["bundle"], "text" => not Map.has_key?(parts, "text")}
            },
            else: %{}

        parts =
          parts
          |> Map.delete("tsx")
          |> Map.merge(%{"html" => out["html"], "format" => "tsx", "render" => out["render"]})
          |> Map.put_new("text", out["text"])
          |> Map.merge(meta)

        {:ok, parts,
         for(d <- diags, d["severity"] == "warning", do: "#{loc} tsx: #{d["message"]}")}

      {:error, diags} ->
        {:error, tsx_errors(loc, Enum.filter(diags, &(&1["severity"] == "error")))}
    end
  end

  # MJML → HTML (its Liquid stays for the per-message render)
  defp body(_t, loc, %{"mjml" => src} = parts) do
    case MJML.to_html(src) do
      {:ok, html} ->
        {:ok, parts |> Map.delete("mjml") |> Map.merge(%{"html" => html, "format" => "mjml"}), []}

      {:error, :unavailable} ->
        {:error,
         [
           %{
             locale: loc,
             part: "mjml",
             message: "MJML is unavailable on this server (mjml_unavailable); use raw HTML",
             reason: "mjml_unavailable"
           }
         ]}

      {:error, msg} ->
        {:error, [%{locale: loc, part: "mjml", message: String.slice(msg, 0, 300)}]}
    end
  end

  defp body(_t, _loc, %{"html" => _} = parts), do: {:ok, Map.put(parts, "format", "html"), []}
  defp body(_t, _loc, parts), do: {:ok, parts, []}

  defp tsx_errors(loc, []),
    do: [%{locale: loc, part: "tsx", message: "the React email did not compile"}]

  defp tsx_errors(loc, diags) do
    for d <- diags do
      %{
        locale: loc,
        part: "tsx",
        message: "line #{d["line"]}, column #{d["col"]}: #{d["message"]}",
        reason: d["code"]
      }
    end
  end

  defp analyze(t, loc, parts, extra_warnings) do
    results =
      for {p, src} <- parts, p not in @meta do
        case Liquid.parse(src, mode(p)) do
          {:ok, _tpl, info} -> {p, {:ok, info}}
          {:error, msgs} -> {p, {:error, Enum.map(msgs, &%{locale: loc, part: p, message: &1})}}
        end
      end

    parse_errors = for {_, {:error, es}} <- results, e <- es, do: e
    infos = for {p, {:ok, info}} <- results, into: %{}, do: {p, info}
    schema = t.vars_schema || %{}

    errors =
      parse_errors ++
        Enum.flat_map(infos, fn {p, info} -> var_errors(info, schema, loc, p) end) ++
        can_spam(t, infos, loc)

    if errors == [],
      do: {:ok, parts, Map.update!(info(infos, loc), :warnings, &(&1 ++ extra_warnings))},
      else: {:error, errors}
  end

  defp info(infos, loc) do
    %{
      flags: for(i <- Map.values(infos), ["flags", k | _] <- i.vars, do: k),
      warnings:
        for(
          {p, i} <- infos,
          [root | _] = path <- i.raw,
          root in ~w(user event vars),
          do: "#{loc} #{p}: raw output of end-user data #{Enum.join(path, ".")}"
        )
    }
  end

  defp var_errors(info, schema, loc, part) do
    partials =
      if info.partials > 0, do: ["render tags (partials) are not supported"], else: []

    msgs =
      for [root | rest] <- info.vars,
          root not in info.locals,
          msg = var_error(root, rest, schema),
          do: msg

    Enum.map(Enum.uniq(partials ++ msgs), &%{locale: loc, part: part, message: &1})
  end

  defp var_error(root, rest, schema) do
    if root in Context.roots(),
      do: path_error(root, rest, schema),
      else: "unknown variable #{root} (#{Enum.join(Context.roots(), ", ")})"
  end

  defp path_error("ket", [key | _], _schema) do
    if key in Context.ket_keys(), do: nil, else: "unknown variable ket.#{key}"
  end

  defp path_error("vars", [key | _], %{"properties" => %{} = props}) do
    if Map.has_key?(props, key),
      do: nil,
      else: "vars.#{key} is not declared in vars_schema.properties"
  end

  defp path_error("user", ["kv", key | _], schema) do
    if key in List.wrap(schema["kv"]),
      do: nil,
      else: "user.kv.#{key} is not listed in vars_schema.kv"
  end

  defp path_error(_root, _rest, _schema), do: nil

  # CAN-SPAM (05 §11.4): a marketing email prints the unsubscribe link and the postal address
  defp can_spam(%{channel: "email", category: "marketing"}, infos, loc) do
    vars = for p <- ~w(html text), i = infos[p], v <- i.vars, do: v

    for {key, label} <- [
          {"unsubscribe_url", "unsubscribe link"},
          {"postal_address", "postal address"}
        ],
        ["ket", key] not in vars,
        do: %{
          locale: loc,
          part: "html",
          message: "a marketing email needs the #{label} {{ ket.#{key} }} (CAN-SPAM)",
          reason: "can_spam"
        }
  end

  defp can_spam(_t, _infos, _loc), do: []
end
