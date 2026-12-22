defmodule Ket.DataRequests.Definition do
  @moduledoc """
  The parts of a data request form (14 §14.1-§14.4, §19) as JSON maps with string keys, the same shape in the draft
  columns and in the frozen `published` copy:

    * `request_types`: `[%{"type", "enabled", "label", "help", "jurisdictions", "email", "auto_create"}]`. `email`
      (`link`, `code`, `off`) replaces the form's email check for one type; a sale opt-out is `off` by default (the law
      forbids asking for a verifiable request, Cal. Code Regs. tit. 11 §7026(d)). `auto_create` false leaves the type
      to a member; default false for `erase` and `rectify`.
    * `fields`: `[%{"key", "kind", "label", "help", "required", "types", "options", "maps_to"}]`. Identity kinds
      (`email`, `app_user_id`, `account_id`, `phone`) use their kind as key. `types` limits a field to request types;
      `maps_to` names the profile property a rectification sets, or `reference`.
    * `verification`: `email`, `user_token`, `manual` and the lifetimes.
    * `jurisdictions`: `selector` (`ask`, `geo`, `fixed`), `fixed`, `enabled`, `notes`, `deadlines`.
    * `content`: `%{locale => %{"strings" => %{}, "emails" => %{}}}`; `locales`: the first is the default.
    * `theme`, `protection` (captcha, rates, sizes, `allowed_origins`), `routing` (`notify`, `assignee_member_id`,
      `auto_create`).

  Texts that vary by locale (`label`, `help`, `notes`) are `%{locale => text}`. `fill/2` puts the defaults under what
  a member gave, so a stored form always has every setting.
  """
  alias Ket.Compliance.{DSR, Jurisdictions}
  alias Ket.DataRequests.{Captcha, Copy, Form, Mail, Theme}
  alias Ket.{Error, Integrations}
  alias Ket.Messaging.Templates.Liquid

  @parts ~w(request_types fields verification jurisdictions content locales theme protection routing)a
  @identity ~w(email app_user_id account_id phone)
  @custom ~w(text textarea select multi_select checkbox date file)
  @off_by_default ~w(appeal manual)
  @opt_outs ~w(opt_out_sale limit_sensitive)
  @us ~w(ccpa us_state)

  @verification %{
    "email" => "link",
    "user_token" => "off",
    "manual" => false,
    "link_ttl_s" => 86_400,
    "code_ttl_s" => 900,
    "code_attempts" => 5,
    "expires_s" => 604_800
  }
  @rate %{
    "ip_per_hour" => 5,
    "ip_per_day" => 20,
    "subject_open" => 3,
    "subject_per_30_days" => 10,
    "form_per_hour" => 500,
    "emails_per_submission" => 3,
    "emails_per_address_day" => 10
  }
  @protection %{
    "rate" => @rate,
    "allowed_origins" => [],
    "min_fill_s" => 3,
    "form_ttl_s" => 86_400,
    "max_answer_bytes" => 65_536,
    "max_file_bytes" => 10_485_760,
    "max_files" => 3,
    "max_downloads" => 5,
    "download_link_ttl_s" => 900
  }

  @doc "The parts of a form, in column order."
  def parts, do: @parts

  @doc "The identity field kinds, and the other ones."
  def identity_kinds, do: @identity
  def custom_kinds, do: @custom

  @doc "The defaults of `verification`, `protection` and `protection.rate`."
  def defaults, do: %{verification: @verification, protection: @protection, rate: @rate}

  @doc "`attrs` (string keys, only the parts given) with every default filled in below them."
  @spec fill(map()) :: map()
  def fill(attrs) do
    Map.new(attrs, fn {part, v} -> {part, fill(to_string(part), v)} end)
  end

  @doc "A new form's parts: `attrs` over the defaults."
  @spec new(map()) :: map()
  def new(attrs) do
    %{
      "request_types" => for(t <- DSR.types(), do: %{"type" => t}),
      "fields" => [
        %{"key" => "email", "kind" => "email", "required" => true},
        %{
          "key" => "correction",
          "kind" => "textarea",
          "types" => ["rectify"],
          "required" => true
        },
        %{
          "key" => "details",
          "kind" => "textarea",
          "types" => ~w(object restrict appeal manual)
        }
      ],
      "verification" => %{},
      "jurisdictions" => %{},
      "content" => %{},
      "locales" => ["en"],
      "theme" => %{},
      "protection" => %{},
      "routing" => %{}
    }
    |> Map.merge(attrs)
    |> fill()
  end

  defp fill("request_types", types) do
    for t <- types do
      type = t["type"]

      Map.merge(
        %{
          "enabled" => type not in @off_by_default,
          "label" => %{},
          "help" => %{},
          "jurisdictions" => if(type in @opt_outs, do: @us),
          "email" => if(type == "opt_out_sale", do: "off"),
          "auto_create" => type not in ~w(erase rectify)
        },
        drop_nil(t)
      )
    end
  end

  defp fill("fields", fields) do
    for f <- fields do
      Map.merge(
        %{
          "label" => %{},
          "help" => %{},
          "required" => false,
          "types" => nil,
          "options" => [],
          "maps_to" => nil
        },
        drop_nil(f)
      )
    end
  end

  defp fill("verification", v), do: Map.merge(@verification, drop_nil(v))

  defp fill("jurisdictions", j),
    do:
      Map.merge(
        %{
          "selector" => "geo",
          "fixed" => nil,
          "enabled" => Jurisdictions.names(),
          "notes" => %{},
          "deadlines" => %{}
        },
        drop_nil(j)
      )

  defp fill("protection", p) do
    p = drop_nil(p)
    captcha = drop_nil(p["captcha"] || %{})
    # on for suspicious clients once a Cap integration is named (14 §19)
    mode = captcha["mode"] || if(captcha["integration"], do: "suspicious", else: "off")

    @protection
    |> Map.merge(p)
    |> Map.put("rate", Map.merge(@rate, drop_nil(p["rate"] || %{})))
    |> Map.put("captcha", %{"integration" => captcha["integration"], "mode" => mode})
  end

  defp fill("routing", r) do
    r =
      Map.merge(
        %{"notify" => [], "auto_create" => true, "assignee_member_id" => nil},
        drop_nil(r)
      )

    Map.update!(r, "notify", fn l -> for n <- l, do: Map.put_new(n, "on", ["needs_review"]) end)
  end

  defp fill(_part, v), do: v

  defp drop_nil(m), do: Map.reject(m, fn {_, v} -> is_nil(v) end)

  # -- checks

  @doc "The cross-field rules of a draft (types and sizes are the Op schema's): `:ok` or `invalid_input`."
  @spec check(Form.t()) :: :ok | {:error, Error.t()}
  def check(%Form{} = f) do
    case Enum.reject(draft_problems(f), &is_nil/1) do
      [] -> :ok
      problems -> {:error, invalid("the form has #{length(problems)} problem(s)", problems)}
    end
  end

  defp draft_problems(f) do
    types = Enum.map(f.request_types, & &1["type"])
    keys = Enum.map(f.fields, & &1["key"])

    [
      dup(types) && "request_types: #{dup(types)} is listed twice",
      dup(keys) && "fields: the key #{dup(keys)} is used twice",
      f.locales == [] && "locales: at least one locale is needed",
      f.jurisdictions["enabled"] == [] && "jurisdictions.enabled: at least one is needed",
      (f.jurisdictions["selector"] == "fixed" and is_nil(f.jurisdictions["fixed"])) &&
        "jurisdictions.fixed: name the jurisdiction the fixed selector uses"
    ]
    |> Enum.map(&(&1 || nil))
    |> Kernel.++(Enum.flat_map(f.fields, &field_problems/1))
    |> Kernel.++(email_problems(f.content))
    |> Kernel.++(Theme.problems(f.theme))
  end

  defp dup(list), do: List.first(list -- Enum.uniq(list))

  defp field_problems(%{"kind" => k, "key" => key} = f) do
    at = "fields.#{key}"

    [
      if(k in @identity and key != k,
        do: "#{at}: the key of an identity field is its kind, #{k}"
      ),
      if(k not in @identity and key in @identity, do: "#{at}: this key is an identity field's"),
      if(k in ~w(select multi_select) and f["options"] == [], do: "#{at}: options are needed"),
      if(k in ["file" | @identity] and is_binary(f["maps_to"]),
        do: "#{at}: only an answer field can map to a profile property"
      )
    ]
  end

  defp email_problems(content) do
    for {locale, c} <- content,
        {kind, tpl} <- c["emails"] || %{},
        {part, mode} <- [{"subject", :header}, {"body", :text}],
        src = tpl[part],
        is_binary(src),
        {:error, errors} <- [Liquid.parse(src, mode)],
        do: "content.#{locale}.emails.#{kind}.#{part}: #{Enum.join(errors, "; ")}"
  end

  @doc """
  What stops the draft from being published, as `[%{code, message}]`: `no_request_type`, `no_identity_field`,
  `no_email_channel` (an email check without an email connection or `KET_SMTP_URL`), `no_public_url`,
  `no_requester_check`, `captcha_integration`, `notify_integration`.
  """
  @spec publish_problems(Form.t()) :: [map()]
  def publish_problems(%Form{} = f) do
    types = for t <- f.request_types, t["enabled"], do: t["type"]
    # an email check some type uses
    mails? = Enum.any?(types, &(email_mode(f, &1) != "off"))

    [{types == [], "no_request_type", "enable at least one request type"}]
    |> Enum.concat(requester_problems(f, mails?))
    |> Enum.concat(if mails?, do: mail_problems(f), else: [])
    |> Enum.concat(integration_problems(f))
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(fn {_, code, message} -> %{code: code, message: message} end)
  end

  defp requester_problems(f, mails?) do
    token? = f.verification["user_token"] != "off"
    identity? = Enum.any?(f.fields, &(&1["kind"] in @identity))
    email? = Enum.any?(f.fields, &(&1["kind"] == "email" and &1["required"]))

    [
      {not identity? and not token?, "no_identity_field",
       "add an identity field (email or app_user_id)"},
      {mails? and not email? and not token?, "no_requester_check",
       "the email check needs a required email field, or accept user tokens (verification.user_token)"}
    ]
  end

  defp mail_problems(f) do
    [
      {not Mail.available?(f.env_id), "no_email_channel",
       "the email check needs an email connection in this environment (channel_connections) or KET_SMTP_URL"},
      {Mail.base() == "", "no_public_url",
       "KET_PUBLIC_URL is not set, so emails cannot link to this install"}
    ]
  end

  defp integration_problems(f) do
    captcha = {
      f.protection["captcha"]["mode"] != "off" and not captcha?(f),
      "captcha_integration",
      "protection.captcha names no usable cap integration: install one or set the mode to off"
    }

    missing = fn name -> not match?({:ok, _}, Integrations.resolve(target(f), name)) end

    [
      captcha
      | for(
          %{"integration" => name} <- f.routing["notify"],
          do:
            {missing.(name), "notify_integration",
             "routing.notify names the integration #{name}, which does not exist here"}
        )
    ]
  end

  defp target(f), do: Map.take(f, [:org_id, :project_id, :env_id])

  defp captcha?(f) do
    name = f.protection["captcha"]["integration"]
    is_binary(name) and match?({:ok, _}, Captcha.install(f, name))
  end

  @doc "The frozen copy the public is served until the next publish."
  @spec freeze(Form.t()) :: map()
  def freeze(%Form{} = f),
    do: Map.new(@parts, &{Atom.to_string(&1), Map.fetch!(f, &1)}) |> Map.put("name", f.name)

  @doc "The published copy as a form struct (the row's ids with the frozen parts)."
  @spec published(Form.t()) :: Form.t()
  def published(%Form{published: %{} = p} = f),
    do: struct(f, for(k <- [:name | @parts], do: {k, p[Atom.to_string(k)]}))

  # -- reads

  @doc "The email check of request type `type`: `link`, `code` or `off`."
  @spec email_mode(Form.t(), String.t()) :: String.t()
  def email_mode(f, type), do: type(f, type)["email"] || f.verification["email"]

  @doc "The settings of request type `type`, `%{}` when the form does not list it."
  @spec type(Form.t(), String.t()) :: map()
  def type(f, type), do: Enum.find(f.request_types, %{}, &(&1["type"] == type))

  @doc "The fields asked for request type `type`."
  @spec fields(Form.t(), String.t()) :: [map()]
  def fields(f, type), do: Enum.filter(f.fields, &(&1["types"] == nil or type in &1["types"]))

  @doc "The locale of `locales` a requester gets: an exact match of a wanted one, then its language, then the first."
  @spec locale(Form.t(), [String.t()]) :: String.t()
  def locale(%{locales: [default | _] = locales}, wanted) do
    Enum.find_value(wanted, default, fn w ->
      Enum.find(locales, &(String.downcase(&1) == String.downcase(w))) ||
        Enum.find(locales, &(language(&1) == language(w)))
    end)
  end

  defp language(l), do: l |> String.downcase() |> String.split(["-", "_"]) |> hd()

  @doc "Every string of the form in `locale`: its own, the first locale's, the English default."
  @spec strings(Form.t(), String.t()) :: %{String.t() => String.t()}
  def strings(f, locale) do
    own = fn l -> filled(get_in(f.content, [l, "strings"])) end
    Copy.strings() |> Map.merge(own.(hd(f.locales))) |> Map.merge(own.(locale))
  end

  @doc "The label of request type `type` in `locale`."
  @spec label(Form.t(), String.t(), String.t()) :: String.t()
  def label(f, type, locale),
    do: text(type(f, type)["label"], f, locale) || strings(f, locale)["type.#{type}"] || type

  @doc "What each field and its options are called in `locale`: `[%{key, label, options: [%{value, label}]}]`."
  @spec labels(Form.t(), String.t()) :: [map()]
  def labels(f, locale) do
    s = strings(f, locale)

    for field <- f.fields do
      %{
        key: field["key"],
        label: text(field["label"], f, locale) || s["field.#{field["key"]}"] || field["key"],
        options:
          for(
            o <- field["options"],
            do: %{value: o["value"], label: text(o["label"], f, locale) || o["value"]}
          )
      }
    end
  end

  defp text(map, f, locale), do: blank((map || %{})[locale]) || blank((map || %{})[hd(f.locales)])
  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v), do: v

  @doc "The email template `kind` (`subject`, `body`) of the form in `locale`."
  @spec email(Form.t(), String.t(), String.t()) :: %{String.t() => String.t()}
  def email(f, kind, locale) do
    own = fn l -> filled(get_in(f.content, [l, "emails", kind])) end
    Copy.emails()[kind] |> Map.merge(own.(hd(f.locales))) |> Map.merge(own.(locale))
  end

  defp filled(map), do: Map.reject(map || %{}, fn {_, v} -> v in [nil, ""] end)

  @doc "The strings each locale but the English default leaves to a fallback, `%{locale => [key]}` (the builder's markers)."
  @spec missing(Form.t()) :: %{String.t() => [String.t()]}
  def missing(f) do
    for l <- f.locales, l != "en", into: %{} do
      own = f.content[l] || %{}
      strings = Map.keys(Copy.strings()) -- Map.keys(own["strings"] || %{})
      emails = Copy.email_kinds() -- Map.keys(own["emails"] || %{})
      {l, Enum.sort(strings) ++ Enum.map(Enum.sort(emails), &"emails.#{&1}")}
    end
  end

  @doc """
  What the page and the widget need of a form in `locale`: no routing, no limits but the sizes a client checks, no
  verification detail but the email mode per type.
  """
  @spec public(Form.t(), String.t()) :: map()
  def public(f, locale) do
    s = strings(f, locale)
    j = f.jurisdictions

    %{
      id: f.id,
      version: f.version,
      status: f.status,
      locale: locale,
      locales: f.locales,
      strings: s,
      request_types:
        for t <- f.request_types, t["enabled"] do
          %{
            type: t["type"],
            label: label(f, t["type"], locale),
            help: text(t["help"], f, locale),
            jurisdictions: t["jurisdictions"],
            email: email_mode(f, t["type"])
          }
        end,
      fields:
        for {field, names} <- Enum.zip(f.fields, labels(f, locale)) do
          Map.merge(names, %{
            kind: field["kind"],
            identity: field["kind"] in @identity,
            help: text(field["help"], f, locale),
            required: field["required"],
            types: field["types"]
          })
        end,
      jurisdictions: %{
        selector: j["selector"],
        fixed: j["fixed"],
        options:
          for(
            n <- j["enabled"],
            do: %{
              value: n,
              label: s["jurisdiction.#{n}"],
              note_md: text(j["notes"][n], f, locale)
            }
          )
      },
      user_token: f.verification["user_token"],
      theme: f.theme,
      captcha: Captcha.public(f),
      limits: Map.take(f.protection, ~w(min_fill_s max_answer_bytes max_file_bytes max_files))
    }
  end

  @doc false
  def invalid(message, problems),
    do:
      Error.new(:invalid_input, message <> ": " <> Enum.join(problems, "; "), %{
        problems: problems
      })
end
