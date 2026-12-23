defmodule Ket.Ops.Legal.Common do
  @moduledoc false
  # shared inputs, checks and views of the legal Ops (22 §18)
  alias Ket.{Actor, Error}
  alias Ket.Compliance.Banner

  alias Ket.Legal.{
    Copy,
    Document,
    Documents,
    Facts,
    Notices,
    Parties,
    Publishing,
    Render,
    RepoSource,
    Ropa,
    Sealed,
    Settings,
    Template,
    Templates
  }

  alias Ket.Ops.Git.Browse
  alias OpenApiSpex.Schema

  @ids %{
    project: "prj_01h455vb4pex5vsknk084sn02q",
    env: "env_01h455vb4pex5vsknk084sn02q",
    template: "lgt_01h455vb4pex5vsknk084sn02q",
    party: "lgp_01h455vb4pex5vsknk084sn02q",
    document: "lgd_01h455vb4pex5vsknk084sn02q",
    version: "ldv_01h455vb4pex5vsknk084sn02q",
    member: "mem_01h455vb4pex5vsknk084sn02q"
  }
  @now "2026-12-10T09:00:00.000000Z"

  def ids, do: @ids
  def now, do: @now

  def string(what, extra \\ %{}), do: struct(%Schema{type: :string, description: what}, extra)
  def nullable(what, extra \\ %{}), do: string(what, Map.put(extra, :nullable, true))
  def date(what), do: nullable(what, %{format: :date})
  def at(what), do: string(what, %{format: :"date-time"})
  def at_or_null(what), do: nullable(what, %{format: :"date-time"})

  def project, do: string("Project id (`prj_...`)")
  def template_id, do: string("template id (`lgt_...`) or key, e.g. `ket-dpa`")
  def document_id, do: string("document id (`lgd_...`) or number, e.g. `DPA-2026-0001`")
  def party_id, do: string("party id (`lgp_...`)")
  def type, do: string("what kind of document", %{enum: Template.types()})

  def audience,
    do:
      string(
        "customer: signed with a party; own: the owner's records; public: a policy to publish",
        %{enum: Template.audiences()}
      )

  def env(what), do: string(what <> " (`env_...` or its slug)")

  def locale, do: string("locale, e.g. en or pt-BR", %{maxLength: 20})

  def number(what, extra \\ %{}), do: struct(%Schema{type: :integer, description: what}, extra)

  def tags,
    do: %Schema{type: :array, maxItems: 20, items: %Schema{type: :string, maxLength: 64}}

  def vars,
    do: %Schema{
      type: :object,
      additionalProperties: true,
      description: "values of the template's own variables (`vars.*`), by name"
    }

  def content,
    do: %Schema{
      type: :object,
      description:
        "the template text. Markdown with Liquid: owner.*, party.*, doc.*, generated.*, vars.*; signature tags " <>
          "{% signature \"party\" %}, {% initials \"party\" %}, {% date_signed \"party\" %} (roles owner, party, witness)",
      properties: %{
        default_locale: locale(),
        locales: %Schema{
          type: :object,
          description: "by locale; an update replaces all of them",
          additionalProperties: %Schema{
            type: :object,
            properties: %{
              title: string("document title", %{maxLength: 300}),
              body: string("Markdown body")
            },
            required: [:title, :body]
          }
        },
        vars_schema: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "JSON Schema of `vars` (type object; properties with type, title, description, default, enum; required)"
        },
        filled_by: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string, enum: Render.filled_by()},
          description:
            "who fills a variable: owner (default), party, or public (a requester on a public request page)"
        }
      }
    }

  @person %{
    name: "full name",
    title: "job title",
    email: "email address"
  }

  def signatory do
    %Schema{
      type: :object,
      nullable: true,
      description: "who signs for the party (personal data: null without `pii:read`)",
      properties: Map.new(@person, fn {k, d} -> {k, nullable(d, %{maxLength: 300})} end),
      additionalProperties: false
    }
  end

  def contacts do
    %Schema{
      type: :array,
      maxItems: 20,
      description: "contacts, the main one first (personal data: empty without `pii:read`)",
      items: %Schema{
        type: :object,
        properties: %{
          name: nullable("full name", %{maxLength: 300}),
          email: nullable("email address", %{maxLength: 300}),
          phone: nullable("phone number", %{maxLength: 300}),
          role: nullable("what to contact them about, e.g. privacy", %{maxLength: 300})
        },
        additionalProperties: false
      }
    }
  end

  @doc false
  # the writable company fields of a party
  def party_fields(nullable?) do
    f = if nullable?, do: &nullable/2, else: &string/2

    %{
      legal_name: string("registered company name", %{minLength: 1, maxLength: 300}),
      address: f.("registered address", %{maxLength: 1000}),
      country: f.("two-letter country code, e.g. DE", %{minLength: 2, maxLength: 2}),
      registration_number: f.("company register number", %{maxLength: 100}),
      vat_number: f.("VAT number", %{maxLength: 50}),
      website: f.("http(s) URL", %{maxLength: 500}),
      group_type: f.("group type of the linked customer account", %{maxLength: 64}),
      group_key: f.("group key of the linked customer account", %{maxLength: 200}),
      signatory: signatory(),
      contacts: contacts(),
      notices: %Schema{
        type: :boolean,
        description:
          "tell its contacts about sub-processor changes while it has a DPA (default true)"
      }
    }
  end

  @doc false
  # string keys down to the leaves: a cast struct or atom map to the JSON shape the context stores
  def json(%_{} = s), do: s |> Map.from_struct() |> json()

  def json(%{} = m),
    do: for({k, v} <- m, v != nil, into: %{}, do: {to_string(k), json(v)})

  def json(l) when is_list(l), do: Enum.map(l, &json/1)
  def json(v), do: v

  @doc false
  # the env a document reads its facts and repo template from: the named one, a script's or bound key's own, else
  # the first production one
  def env_for(actor, project_id, ref), do: Facts.env(project_id, ref || own_env(actor))

  defp own_env(%Actor{kind: kind, env_ids: [env]}) when kind != :member, do: env
  defp own_env(_), do: nil

  @doc false
  def date_in(nil), do: nil
  def date_in(%Date{} = d), do: d
  def date_in(%DateTime{} = d), do: DateTime.to_date(d)
  def date_in(s) when is_binary(s), do: Date.from_iso8601!(s)

  @doc false
  # hunks of two texts, for the *.diff Ops
  def diff(a, b) do
    {hunks, added, deleted} = Browse.hunks(Browse.lines(a || ""), Browse.lines(b || ""))
    %{hunks: hunks, added: added, deleted: deleted}
  end

  def diff_properties do
    %{
      added: number("added lines"),
      deleted: number("deleted lines"),
      hunks: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            old_start: %Schema{type: :integer},
            old_lines: %Schema{type: :integer},
            new_start: %Schema{type: :integer},
            new_lines: %Schema{type: :integer},
            lines: %Schema{
              type: :array,
              items: %Schema{type: :string},
              description: "each prefixed with a space, `-` or `+`"
            }
          }
        }
      }
    }
  end

  @doc false
  def diff_example do
    %{
      added: 1,
      deleted: 1,
      hunks: [
        %{
          old_start: 12,
          old_lines: 1,
          new_start: 12,
          new_lines: 1,
          lines: ["-within 72 hours", "+within 48 hours"]
        }
      ]
    }
  end

  @doc false
  def fields_schema do
    %Schema{
      type: :array,
      description:
        "boxes the signature tags laid out: PDF points from the bottom left corner of the page",
      items: %Schema{
        type: :object,
        properties: %{
          kind: string("", %{enum: ~w(signature initials date_signed)}),
          role: string("", %{enum: ~w(owner party witness)}),
          page: number("1-based page"),
          x: %Schema{type: :number},
          y: %Schema{type: :number},
          w: %Schema{type: :number},
          h: %Schema{type: :number}
        }
      }
    }
  end

  @doc false
  def field_example,
    do: %{kind: "signature", role: "party", page: 4, x: 62, y: 412.5, w: 180, h: 42}

  # --- templates ----------------------------------------------------------------------------------------------------

  def template_properties do
    %{
      id: string("`lgt_` id"),
      project_id: string(""),
      key: string("the name scripts and files use"),
      name: string(""),
      type: type(),
      audience: audience(),
      source:
        string(
          "builtin: shipped with Ket, read-only; stored: edited here; repo: legal/<key>.md",
          %{
            enum: Template.sources()
          }
        ),
      version: number("the last published, shipped or deployed version; 0: never published"),
      has_draft: %Schema{type: :boolean, description: "unpublished changes (stored templates)"},
      script_send: %Schema{
        type: :boolean,
        description: "scripts may send its documents for signature (legal_envelopes.request)"
      },
      draft_note: nullable("what changed in the draft"),
      created_by: nullable(""),
      created_at: at(""),
      updated_at: at("")
    }
  end

  @doc false
  def template(%Template{} = t) do
    %{
      id: t.id,
      project_id: t.project_id,
      key: t.key,
      name: t.name,
      type: t.type,
      audience: t.audience,
      source: t.source,
      version: t.version,
      has_draft: t.draft != nil,
      script_send: t.script_send,
      draft_note: t.draft_note,
      created_by: t.created_by,
      created_at: t.inserted_at,
      updated_at: t.updated_at
    }
  end

  @doc false
  def template_example(over \\ %{}) do
    Map.merge(
      %{
        id: @ids.template,
        project_id: @ids.project,
        key: "acme-nda",
        name: "Mutual NDA",
        type: "custom",
        audience: "customer",
        source: "stored",
        version: 1,
        has_draft: false,
        script_send: false,
        draft_note: nil,
        created_by: @ids.member,
        created_at: @now,
        updated_at: @now
      },
      over
    )
  end

  def content_example do
    %{
      default_locale: "en",
      locales: %{
        en: %{
          title: "Mutual NDA",
          body:
            "# Mutual NDA\n\nBetween {{ owner.legal_name }} and {{ party.legal_name }}, for {{ vars.months }} months.\n\n" <>
              "{% signature \"owner\" %} {% signature \"party\" %}\n"
        }
      },
      vars_schema: %{
        type: "object",
        properties: %{months: %{type: "integer", title: "Term in months", default: 24}}
      },
      filled_by: %{months: "owner"}
    }
  end

  @doc false
  def detail(%Template{} = t, content, version) do
    t
    |> template()
    |> Map.merge(%{
      content: content,
      shown_version: version,
      envs: if(t.source == "repo", do: RepoSource.envs(t), else: [])
    })
  end

  @doc false
  # the draft or version `n` an Op shows: 0 is the draft
  def content_of(t, nil) do
    with {:ok, content} <- Templates.draft(t),
         do: {:ok, content, if(t.draft, do: 0, else: t.version)}
  end

  def content_of(%{draft: nil} = t, 0),
    do: {:error, Error.new(:not_found, "#{t.key} has no unpublished draft")}

  def content_of(t, 0), do: {:ok, t.draft, 0}

  def content_of(t, n), do: with({:ok, v} <- Templates.version(t, n), do: {:ok, v.content, n})

  # --- parties ------------------------------------------------------------------------------------------------------

  @doc false
  def party_view(p, mask?) do
    people = if mask?, do: %{}, else: p.people

    %{
      id: p.id,
      project_id: p.project_id,
      legal_name: p.legal_name,
      address: p.address,
      country: p.country,
      registration_number: p.registration_number,
      vat_number: p.vat_number,
      website: p.website,
      group_type: p.group_type,
      group_key: p.group_key,
      signatory: people["signatory"],
      contacts: people["contacts"] || [],
      notices: p.notices,
      masked: mask? and p.people != %{},
      created_by: p.created_by,
      created_at: p.inserted_at,
      updated_at: p.updated_at
    }
  end

  @doc false
  def party_example(over \\ %{}) do
    Map.merge(
      %{
        id: @ids.party,
        project_id: @ids.project,
        legal_name: "Example GmbH",
        address: "Beispielweg 1, 10115 Berlin",
        country: "DE",
        registration_number: "HRB 12345",
        vat_number: "DE123456789",
        website: "https://example.com",
        group_type: nil,
        group_key: nil,
        signatory: %{name: "Erika Muster", title: "CEO", email: "erika@example.com"},
        contacts: [%{name: "Privacy team", email: "privacy@example.com"}],
        notices: true,
        masked: false,
        created_by: @ids.member,
        created_at: @now,
        updated_at: @now
      },
      over
    )
  end

  # --- documents ----------------------------------------------------------------------------------------------------

  def document_properties do
    %{
      id: string("`lgd_` id"),
      project_id: string(""),
      env_id: nullable("the environment its facts and repo template come from"),
      number: string("unique in the project"),
      type: type(),
      audience: audience(),
      title: string(""),
      status:
        string(
          "draft: changed since its last render; ready: its current version matches its data; published: that version is public",
          %{
            enum: Document.statuses()
          }
        ),
      template_id: nullable("null: an uploaded PDF"),
      template_version: %Schema{type: :integer, nullable: true},
      party_id: nullable(""),
      party_name: nullable("the party's legal name"),
      locale: nullable(""),
      vars: %Schema{type: :object, additionalProperties: true},
      tags: %Schema{type: :array, items: %Schema{type: :string}},
      current_version: number("0: never rendered"),
      effective_at: date(""),
      expires_at: date(""),
      renewal_days: %Schema{type: :integer, nullable: true},
      slug: nullable("the last part of its public address"),
      published_version: %Schema{
        type: :integer,
        nullable: true,
        description: "the version its public address shows; null: not public"
      },
      published_at: at_or_null(""),
      public_url: nullable("its public address while it is published"),
      facts_changed: %Schema{
        type: :boolean,
        nullable: true,
        description:
          "the install changed since the published version, in something its text prints (legal_facts.diff); only " <>
            "legal_documents.list and .get check it, null elsewhere"
      },
      void_reason: nullable("why it is void"),
      created_by: nullable(""),
      created_at: at(""),
      updated_at: at("")
    }
  end

  @doc false
  def document(d, party_name, facts_changed \\ nil) do
    d
    |> Map.take([
      :id,
      :project_id,
      :env_id,
      :number,
      :type,
      :audience,
      :title,
      :status,
      :template_id,
      :template_version,
      :party_id,
      :locale,
      :vars,
      :tags,
      :current_version,
      :effective_at,
      :expires_at,
      :renewal_days,
      :slug,
      :published_version,
      :published_at,
      :void_reason,
      :created_by,
      :updated_at
    ])
    |> Map.merge(%{
      party_name: party_name,
      public_url: if(d.published_version, do: Publishing.url(d)),
      facts_changed: facts_changed,
      created_at: d.inserted_at
    })
  end

  @doc false
  def document_example(over \\ %{}) do
    Map.merge(
      %{
        id: @ids.document,
        project_id: @ids.project,
        env_id: @ids.env,
        number: "DPA-2026-0001",
        type: "dpa",
        audience: "customer",
        title: "Data Processing Agreement",
        status: "ready",
        template_id: @ids.template,
        template_version: 1,
        party_id: @ids.party,
        party_name: "Example GmbH",
        locale: "en",
        vars: %{services: "the Example service"},
        tags: ["2026"],
        current_version: 1,
        effective_at: "2026-12-10",
        expires_at: nil,
        renewal_days: nil,
        slug: nil,
        published_version: nil,
        published_at: nil,
        public_url: nil,
        facts_changed: nil,
        void_reason: nil,
        created_by: @ids.member,
        created_at: @now,
        updated_at: @now
      },
      over
    )
  end

  @doc false
  # a published privacy policy
  def policy_example(over \\ %{}) do
    %{
      number: "PRIV-2026-0001",
      type: "privacy_policy",
      audience: "public",
      title: "Privacy Policy",
      status: "published",
      party_id: nil,
      party_name: nil,
      vars: %{},
      tags: [],
      effective_at: nil,
      slug: "privacy",
      published_version: 1,
      published_at: @now,
      public_url: "https://ket.example.com/p/v1/legal/acme/app/privacy"
    }
    |> Map.merge(over)
    |> document_example()
  end

  @doc false
  # what a plain publish of the current version would leave customers without
  def unannounced(%{type: "subprocessors"} = d) do
    with %{} = old <- Notices.before(d),
         {:ok, %{notice: nil} = v} <- Documents.version(d, nil),
         [_ | _] = changes <- Notices.changes(old.facts, v.facts) do
      "#{length(changes)} sub-processor change#{if length(changes) > 1, do: "s are", else: " is"} public now, and no " <>
        "customer was told: send the notice with subprocessors.publish_notice"
    else
      _ -> nil
    end
  end

  def unannounced(_d), do: nil

  def version_properties do
    %{
      id: string("`ldv_` id"),
      version: number(""),
      source: string("", %{enum: ~w(rendered uploaded)}),
      template_version: %Schema{type: :integer, nullable: true},
      locale: nullable(""),
      sha256: string("SHA-256 of the PDF, lower-case hex"),
      bytes: number("size of the PDF"),
      pages: %Schema{type: :integer, nullable: true, description: "null for an uploaded PDF"},
      note: nullable("what changed"),
      published_at: at_or_null("when it first went public"),
      notice: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description:
          "the sub-processor notice sent with it: changes, effective_at, note, recipients, sent_at"
      },
      created_by: nullable(""),
      created_at: at("")
    }
  end

  @doc false
  def version(nil), do: nil

  def version(v) do
    v
    |> Map.take(
      ~w(id version source template_version locale sha256 bytes pages note published_at notice
      created_by)a
    )
    |> Map.put(:created_at, v.inserted_at)
  end

  @doc false
  def version_example(over \\ %{}) do
    Map.merge(
      %{
        id: @ids.version,
        version: 1,
        source: "rendered",
        template_version: 1,
        locale: "en",
        sha256: "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
        bytes: 184_320,
        pages: 9,
        note: nil,
        published_at: nil,
        notice: nil,
        created_by: @ids.member,
        created_at: @now
      },
      over
    )
  end

  # --- facts and settings -------------------------------------------------------------------------------------------

  def facts_schema do
    %Schema{
      type: :object,
      additionalProperties: true,
      description: "the snapshot templates read as generated.*: " <> Enum.join(Facts.keys(), ", ")
    }
  end

  def settings_properties do
    %{
      company: %Schema{
        type: :object,
        description: "the owner's company facts templates read as owner.*",
        properties: company(),
        additionalProperties: false
      },
      default_locale: locale(),
      paper: string("paper of rendered PDFs", %{enum: ~w(a4 letter)}),
      cookies: %Schema{
        type: :array,
        maxItems: 500,
        description:
          "cookies and storage of your sites, for the cookie policy (an update replaces the list). What the Ket SDK " <>
            "stores is listed by itself; an entry with the same name replaces it, with hidden: true it goes",
        items: %Schema{
          type: :object,
          properties: %{
            name: string("", %{minLength: 1, maxLength: 200}),
            provider: nullable("default: you", %{maxLength: 200}),
            purpose: string("", %{minLength: 1, maxLength: 500}),
            lifetime: nullable("e.g. 30 days", %{maxLength: 100}),
            type:
              string("default cookie", %{
                enum: ~w(cookie localStorage sessionStorage IndexedDB pixel other)
              }),
            necessary: %Schema{
              type: :boolean,
              description: "works without consent (default false)"
            },
            hidden: %Schema{type: :boolean, description: "leave the SDK entry of this name out"}
          },
          required: [:name, :purpose],
          additionalProperties: false
        }
      },
      legal_bases: %Schema{
        type: :object,
        additionalProperties: %Schema{
          type: :string,
          nullable: true,
          enum: Settings.legal_bases() ++ [nil]
        },
        description:
          "the legal basis (GDPR Art 6) of a consent purpose (#{Enum.join(Banner.purposes(), ", ")}) or processing " <>
            "activity (#{Enum.join(Ropa.keys(), ", ")}); merged, null removes one"
      },
      notice_days:
        number(
          "days between a sub-processor notice and its effective date; keep it equal to your DPA",
          %{minimum: 1, maximum: 365}
        ),
      page: page(),
      esign_provider:
        string(
          "who collects signatures when an envelope names no provider: ket, or an integration that provides esign (id or name)",
          %{maxLength: 100}
        ),
      signing: %Schema{
        type: :object,
        description: "the built-in e-signature; null puts an option back to its default",
        properties: signing(),
        additionalProperties: false
      },
      signing_authorities: %Schema{
        type: :array,
        maxItems: 50,
        items: %Schema{type: :string},
        description: "members (`mem_...`) who may sign for the owner"
      }
    }
  end

  @doc false
  def theme,
    do: %Schema{
      type: :object,
      nullable: true,
      description: "every color of the pages comes from accent, background and contrast",
      properties: %{
        accent: string("e.g. #1d4ed8"),
        background: string("e.g. #ffffff"),
        contrast: number("0..100, default 30", %{minimum: 0, maximum: 100}),
        radius: number("corner radius in px", %{minimum: 0, maximum: 24}),
        font: string("font names", %{maxLength: 200}),
        scheme: string("default auto: as the visitor's device", %{enum: ~w(auto light dark)}),
        logo: string("an uploaded icon (/api/v1/icons/…)", %{maxLength: 200}),
        logo_data:
          string("a new logo: base64 PNG, WebP or SVG, at most 256 KB; stored as `logo`", %{
            writeOnly: true,
            maxLength: div(Ket.Icons.max_bytes() * 4, 3) + 100
          })
      },
      additionalProperties: false
    }

  defp page,
    do: %Schema{
      type: :object,
      description:
        "the public pages and notice mails; the given keys replace the stored ones, null removes one",
      properties: %{
        theme: theme(),
        texts: %Schema{
          type: :object,
          nullable: true,
          description:
            "locale → text key → text, in place of the built-in text (en, de, fr, es; other languages read English). Keys: " <>
              Enum.join(Copy.keys(), ", "),
          additionalProperties: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :string}
          }
        },
        allowed_origins: %Schema{
          type: :array,
          nullable: true,
          maxItems: 50,
          items: %Schema{type: :string},
          description:
            "sites that may show a document in a frame, e.g. https://example.com; empty: any"
        },
        subscriptions: %Schema{
          type: :boolean,
          nullable: true,
          description: "anybody can sign up for change notices (default true)"
        },
        confirmations_per_hour: %Schema{
          type: :integer,
          nullable: true,
          minimum: 1,
          maximum: 10_000,
          description: "most confirmation mails per hour (default 100)"
        },
        confirmations_per_address: %Schema{
          type: :integer,
          nullable: true,
          minimum: 1,
          maximum: 20,
          description:
            "most confirmation mails to one address until it is confirmed or deleted (default 3)"
        },
        confirmation_resend_minutes: %Schema{
          type: :integer,
          nullable: true,
          minimum: 1,
          maximum: 1440,
          description: "minutes before an address can get another confirmation mail (default 10)"
        },
        confirmation_days: %Schema{
          type: :integer,
          nullable: true,
          minimum: 1,
          maximum: 30,
          description: "days until an unconfirmed address is deleted (default 7)"
        }
      },
      additionalProperties: false
    }

  @doc false
  # what only `legal_settings.get` and the answers show
  def settings_facts do
    %{
      seal: %Schema{
        type: :object,
        nullable: true,
        description: "the certificate that seals signed PDFs; null: they are not sealed",
        properties: %{
          subject: string("who it names"),
          issuer: string("who signed the certificate"),
          not_after: at("signed PDFs are not sealed after this"),
          sha256: string("fingerprint of the certificate"),
          self_signed: %Schema{
            type: :boolean,
            description:
              "PDF readers show an unknown issuer until the certificate is trusted there"
          }
        }
      },
      stored_signatures: %Schema{
        type: :array,
        description: "members with a stored signature (legal_settings.set_signature)",
        items: %Schema{
          type: :object,
          properties: %{
            member_id: string("whose (`mem_...`)"),
            kind: string("typed or drawn", %{enum: ~w(typed drawn)}),
            auto_countersign: %Schema{
              type: :boolean,
              description: "it may be used without them (signers with auto: true)"
            }
          }
        }
      },
      page_texts: %Schema{
        type: :object,
        additionalProperties: string(""),
        description:
          "the English texts of the public pages and notice mails, by the keys page.texts replaces"
      }
    }
  end

  @signing %{
    expiry_days: "days a signer has",
    reminder_days: "days between reminders; 0: none",
    reminder_max: "most reminders per signer",
    verification:
      "how signers by email prove who they are: a link and an emailed code, or the link alone",
    code_ttl_min: "minutes an emailed code works",
    code_attempts: "wrong codes until a new one is needed",
    codes_max: "most codes mailed to one signer",
    access_attempts: "wrong access codes until a member sends a reminder",
    session_hours: "hours a signer stays verified in their browser",
    max_signers: "most signers of an envelope",
    attach_max_mb: "largest signed PDF attached to emails; a larger one is a link",
    retention_days: "days voided, declined and expired envelopes are kept",
    contact:
      "who signers ask for a paper copy, an email address or URL (default: the privacy contact)",
    accent: "color of the buttons of the signing page, e.g. #1d4ed8",
    background: "background color of the signing page",
    contrast: "how much stronger lines and muted text are",
    scheme: "colors of the signing page; auto follows the signer's device",
    disclosure: "your own consent text by locale, Markdown; {contact} is filled in"
  }

  defp signing do
    Map.new(@signing, fn {k, what} ->
      extra =
        case Settings.signing_range(Atom.to_string(k)) do
          %Range{first: a, last: b} ->
            %{type: :integer, minimum: a, maximum: b}

          l when is_list(l) ->
            %{enum: l ++ [nil]}

          :map ->
            %{type: :object, additionalProperties: %Schema{type: :string, maxLength: 10_000}}

          :color ->
            %{pattern: "^#[0-9a-fA-F]{6}$"}

          :text ->
            %{maxLength: 300}
        end

      {k, nullable(what, extra)}
    end)
  end

  @doc false
  # signatures live in the sealed part of the row
  def settings_detail(s) do
    with {:ok, sealed} <- Sealed.open(s) do
      stored =
        for {id, sig} <- Enum.sort(sealed["signatures"] || %{}),
            do: %{member_id: id, kind: sig["kind"], auto_countersign: sig["auto"] == true}

      {:ok,
       s
       |> settings()
       |> Map.merge(%{
         esign_provider: s.esign_provider,
         signing: Settings.signing(s),
         signing_authorities: s.signing_authorities,
         seal: s.seal,
         stored_signatures: stored,
         page_texts: Copy.default()
       })}
    end
  end

  defp company,
    do:
      Map.new(Settings.company(), fn {k, what} ->
        {k, nullable(what, %{maxLength: 1000})}
      end)

  @doc false
  def settings(s),
    do: %{
      company: Map.merge(Map.new(Settings.keys(), &{&1, nil}), s.company),
      default_locale: s.default_locale,
      paper: s.paper,
      cookies: s.cookies,
      legal_bases: s.legal_bases,
      notice_days: s.notice_days,
      page: s.page
    }

  @doc false
  def settings_example do
    %{
      company:
        Settings.company()
        |> Map.new(fn {k, _} -> {k, nil} end)
        |> Map.merge(%{
          legal_name: "Acme Ltd",
          address: "1 Main Street, Dublin 1, Ireland",
          country: "Ireland",
          privacy_email: "privacy@acme.example",
          governing_law: "the law of Ireland",
          jurisdiction: "the courts of Dublin"
        }),
      default_locale: "en",
      paper: "a4",
      cookies: [
        %{
          name: "session_id",
          purpose: "keeps you signed in",
          lifetime: "30 days",
          type: "cookie",
          necessary: true
        }
      ],
      legal_bases: %{analytics: "legitimate_interests"},
      notice_days: 30,
      page: %{theme: %{accent: "#1d4ed8"}},
      esign_provider: "ket",
      signing: %Settings{} |> Settings.signing() |> Map.put("expiry_days", 14),
      signing_authorities: [@ids.member],
      seal: %{
        subject: "Acme Ltd",
        issuer: "Acme Ltd",
        not_after: "2031-12-10T09:00:00Z",
        sha256: "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
        self_signed: true
      },
      stored_signatures: [%{member_id: @ids.member, kind: "drawn", auto_countersign: true}],
      page_texts: Map.take(Copy.default(), ~w(subscribe subscribe_button))
    }
  end

  @doc false
  # the title of the row an Op answers with, read once per page
  def party_names(project_id, documents) do
    ids = documents |> Enum.map(& &1.party_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    Parties.legal_names(project_id, ids)
  end

  @doc false
  def document_view(d),
    do: document(d, party_names(d.project_id, [d])[d.party_id])
end
