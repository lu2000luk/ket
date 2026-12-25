defmodule Ket.Ops.Legal.FactsGet do
  @moduledoc "Op `legal_facts.get` (22 §18)."

  alias Ket.Legal.Facts
  alias Ket.Ops.Legal.Common

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalFactsGetInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        env_id: Common.env("the environment to read; default: the first production one")
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalFacts",
      type: :object,
      properties: %{facts: Common.facts_schema()}
    })
  end

  use Ket.Op,
    name: "legal_facts.get",
    summary: "Show the facts legal documents are filled from",
    description:
      "Returns what the install does in one environment, as legal templates read it (generated.*): subprocessors, " <>
        "infrastructure, transfers outside the EEA, processing activities, technical and organisational measures (toms), " <>
        "processing, retention, purposes, consent, cookies, the data request form. Each " <>
        "document version stores the snapshot it was rendered from.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/facts"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project},
        output: %{
          facts: %{
            "env" => %{"id" => Common.ids().env, "name" => "Production", "slug" => "production"},
            "retention" => [
              %{"kind" => "events", "label" => "product usage events and sessions", "days" => 365}
            ],
            "consent" => %{"mode" => "auto", "description" => "by region"}
          }
        },
        note: "the production environment (shortened)"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, env} <- Common.env_for(actor, opts[:target].project_id, input.env_id),
         do: {:ok, %{facts: Facts.snapshot(opts[:target].org_id, env)}}
  end
end

defmodule Ket.Ops.Legal.FactsDiff do
  @moduledoc "Op `legal_facts.diff` (22 §18)."

  alias Ket.Error
  alias Ket.Legal.{Documents, Facts}
  alias Ket.Ops.Legal.{Common, FactChange}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalFactsDiffInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        document_id: Common.document_id(),
        version: Common.number("a version of it (default: the current one)")
      },
      required: [:project_id, :document_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, FactChange}
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalFactsDiff",
      type: :object,
      properties: %{
        version: Common.number("the version compared with today"),
        changes: %Schema{type: :array, items: FactChange}
      }
    })
  end

  use Ket.Op,
    name: "legal_facts.diff",
    summary: "Show what changed since a legal document was rendered",
    description:
      "Compares the facts a legal document version was rendered from with the install today: a subprocessor added or " <>
        "gone, a retention period or purpose changed. An empty list means its generated parts are still right.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/facts/diff"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, document_id: "DPA-2026-0001"},
        output: %{version: 1, changes: [FactChange.example()]},
        note: "a provider was added since"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, d} <- Documents.get(target.project_id, input.document_id),
         {:ok, v} <- Documents.version(d, input.version),
         :ok <- has_facts(d, v),
         {:ok, env} <- Facts.env(d.project_id, d.env_id) do
      {:ok,
       %{version: v.version, changes: Facts.diff(v.facts, Facts.snapshot(target.org_id, env))}}
    end
  end

  defp has_facts(d, %{facts: nil}),
    do:
      {:error, Error.new(:conflict, "#{d.number} is an uploaded PDF: Ket filled nothing into it")}

  defp has_facts(_d, _v), do: :ok
end

defmodule Ket.Ops.Legal.SettingsItem do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Legal.Common

  OpenApiSpex.schema(%{
    title: "LegalSettings",
    type: :object,
    properties: Map.merge(Common.settings_properties(), Common.settings_facts())
  })
end

defmodule Ket.Ops.Legal.SettingsGet do
  @moduledoc "Op `legal_settings.get` (22 §18)."

  alias Ket.Legal
  alias Ket.Ops.Legal.{Common, SettingsItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalSettingsGetInput",
      type: :object,
      properties: %{project_id: Common.project()},
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_settings.get",
    summary: "Get the project's legal settings",
    description:
      "Returns the owner's company facts that legal templates print as owner.* (legal name, address, privacy contact, " <>
        "signatory, governing law…; null when not set), the default locale and paper of documents, the cookies and legal " <>
        "bases policies name, the days of notice of a sub-processor change, the look of the public pages, the options of " <>
        "the built-in e-signature (defaults filled in), who may sign for the owner and the seal's certificate.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: SettingsItem,
    http: {:get, "/api/v1/projects/:project_id/legal/settings"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project},
        output: Common.settings_example(),
        note: "the company facts"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: opts[:target].project_id |> Legal.settings() |> Common.settings_detail()
end

defmodule Ket.Ops.Legal.SettingsUpdate do
  @moduledoc "Op `legal_settings.update` (22 §18)."

  alias Ket.{Legal, Op}
  alias Ket.Ops.DsrForms.Schemas
  alias Ket.Ops.Legal.{Common, SettingsItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalSettingsUpdateInput",
      type: :object,
      properties: Map.put(Common.settings_properties(), :project_id, Common.project()),
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_settings.update",
    summary: "Change the project's legal settings",
    description:
      "Changes the owner's company facts (merged; null or an empty text removes one), default locale, paper, cookies (the " <>
        "whole list), legal bases, notice days, the public pages (theme, texts, origins; merged), esign_provider (ket or an e-signature integration), e-signature options " <>
        "(signing, merged; null: the default) or signing_authorities (all of them). Documents already rendered keep " <>
        "their text and sent envelopes their dates; the next render uses the new facts, the pages change at once. The " <>
        "seal has legal_settings.set_seal.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: SettingsItem,
    http: {:patch, "/api/v1/projects/:project_id/legal/settings"},
    risk: :write,
    toolset: :legal,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          company: %{legal_name: "Acme Ltd", privacy_email: "privacy@acme.example"}
        },
        output: Common.settings_example(),
        note: "name and privacy contact"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    keys =
      ~w(company default_locale paper cookies legal_bases notice_days page esign_provider signing signing_authorities)a

    given = input |> Op.params() |> Map.take(keys)

    with {:ok, given} <- store_logo(given),
         attrs = Map.new(given, fn {k, v} -> {k, attr(k, v)} end),
         {:ok, {old, new}} <- Legal.update_settings(opts[:target].project_id, attrs),
         {:ok, view} <- Common.settings_detail(new) do
      changes =
        for k <- keys,
            Map.get(old, k) != Map.get(new, k),
            into: %{},
            do: {k, [Map.get(old, k), Map.get(new, k)]}

      {:ok, view, changes}
    end
  end

  defp store_logo(%{page: %{} = page} = given),
    do: with({:ok, page} <- Schemas.store_logo(page), do: {:ok, %{given | page: page}})

  defp store_logo(given), do: {:ok, given}

  # `company`, `page` and `signing` keep an explicit null: it removes the key
  defp attr(:cookies, v), do: Common.json(v)
  defp attr(_, v), do: strings(v)

  # a cast object has atom keys; a null in it is one the caller wrote and removes the key
  defp strings(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), strings(v)} end)
  defp strings(v), do: v
end

defmodule Ket.Ops.Legal.SettingsSetSignature do
  @moduledoc "Op `legal_settings.set_signature` (22 §14.1, §18): member sessions with step-up only."

  alias Ket.{Error, Legal}
  alias Ket.Legal.{Authorities, Signature}
  alias Ket.Ops.Legal.{Common, EnvelopeView, SettingsItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, EnvelopeView}
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalSettingsSetSignatureInput",
      type: :object,
      properties:
        Map.merge(EnvelopeView.signature(), %{
          project_id: Common.project(),
          auto_countersign: %Schema{
            type: :boolean,
            description:
              "let envelopes with auto: true sign in your name without asking you (default false)"
          }
        }),
      required: [:project_id, :kind, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_settings.set_signature",
    summary: "Store your own signature",
    description:
      "Stores the signature you, a signing authority of the project, use to countersign, encrypted. With " <>
        "auto_countersign, envelopes a member prepared with auto: true are signed with it after everybody else. Only for " <>
        "a signed-in member who confirmed their password, for themselves; API keys, agents and MCP clients are refused.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: SettingsItem,
    http: {:put, "/api/v1/projects/:project_id/legal/settings/signature"},
    risk: :write,
    toolset: :legal,
    exposure: [:rest],
    sensitive: true,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          kind: "typed",
          name: "Jo Doe",
          hand: "ink",
          auto_countersign: true
        },
        output: Common.settings_example(),
        note: "typed, and used by itself"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    pid = opts[:target].project_id

    params =
      input
      |> Ket.Op.params()
      |> Map.take(~w(kind name hand strokes initials)a)
      |> Map.new(fn {k, v} -> {to_string(k), v} end)

    with :ok <- EnvelopeView.member(actor),
         :ok <- authority(Legal.settings(pid), actor.id),
         {:ok, sig} <- Signature.build(params),
         sig = Map.put(sig, "auto", input.auto_countersign == true),
         :ok <- Authorities.put_signature(pid, actor.id, sig),
         {:ok, view} <- Common.settings_detail(Legal.settings(pid)) do
      {:ok, view, %{signature: [nil, input.kind], auto_countersign: [nil, sig["auto"]]}}
    else
      {:error, {field, key}} -> EnvelopeView.invalid(%{field => key})
      error -> error
    end
  end

  defp authority(settings, id) do
    if Authorities.member?(settings, id),
      do: :ok,
      else:
        {:error,
         Error.new(
           :forbidden,
           "you are not a signing authority of this project with access to it: add yourself with legal_settings.update " <>
             "signing_authorities"
         )}
  end
end

defmodule Ket.Ops.Legal.SettingsDeleteSignature do
  @moduledoc "Op `legal_settings.delete_signature` (22 §18)."

  alias Ket.Legal
  alias Ket.Legal.Authorities
  alias Ket.Ops.Legal.{Common, SettingsItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalSettingsDeleteSignatureInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        member_id: Common.string("whose (`mem_...`)")
      },
      required: [:project_id, :member_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_settings.delete_signature",
    summary: "Remove a stored signature",
    description:
      "Removes a member's stored signature. Envelopes that would have used it by itself ask the member instead. " <>
        "Documents it is on already keep it.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: SettingsItem,
    http: {:delete, "/api/v1/projects/:project_id/legal/settings/signature/:member_id"},
    risk: :destructive,
    toolset: :legal,
    confirm: :destructive,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project, member_id: Common.ids().member},
        output: Map.put(Common.settings_example(), :stored_signatures, []),
        note: "they left the company"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    pid = opts[:target].project_id

    with :ok <- Authorities.put_signature(pid, input.member_id, nil),
         {:ok, view} <- Common.settings_detail(Legal.settings(pid)),
         do: {:ok, view, %{signature: [input.member_id, nil]}}
  end
end

defmodule Ket.Ops.Legal.SettingsSetSeal do
  @moduledoc "Op `legal_settings.set_seal` (22 §14.5, §18)."

  alias Ket.{Error, Legal}
  alias Ket.Legal.{Authorities, Envelopes, Seal}
  alias Ket.Ops.Legal.{Common, SettingsItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalSettingsSetSealInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        p12:
          Common.string("a P12 (PFX) file, base64: your own certificate with its key", %{
            maxLength: 1_000_000
          }),
        password: Common.string("of the P12 file", %{maxLength: 1000}),
        name:
          Common.string("without p12: who the new certificate names (default: the legal name)", %{
            minLength: 1,
            maxLength: 64
          }),
        years:
          Common.number("without p12: how long it is valid (default 5)", %{
            minimum: 1,
            maximum: 20
          })
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_settings.set_seal",
    summary: "Set the seal of signed PDFs",
    description: """
    Gives the project a seal: from then on every signed PDF gets a PAdES signature with its key, so PDF readers show
    later changes. Without p12 Ket makes a key with a self-signed certificate (readers name an unknown issuer); with p12
    and password it uses your own. The key is stored encrypted, which needs KET_ENCRYPTION_KEYS or a KMS, and is
    never shown again. Replaces the seal before it; PDFs already sealed stay as they are.
    """,
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: SettingsItem,
    http: {:put, "/api/v1/projects/:project_id/legal/settings/seal"},
    risk: :write,
    toolset: :legal,
    exposure: [:rest],
    sensitive: true,
    sensitive_inputs: [:p12, :password],
    examples: [
      %{
        input: %{project_id: Common.ids().project, name: "Acme Ltd", years: 5},
        output: Common.settings_example(),
        note: "a new self-signed certificate"
      }
    ]

  @impl true
  # making or opening a key takes seconds: not in the write transaction
  def prepare(_actor, input, opts) do
    with {:ok, secret, public} <- key(input, opts[:target].project_id),
         do: {:ok, Keyword.put(opts, :seal, {secret, public})}
  end

  @impl true
  def run(_actor, input, opts) do
    pid = opts[:target].project_id
    old = Legal.settings(pid).seal

    with {:ok, {secret, public}} <- made(input, opts),
         :ok <- Authorities.put_seal(pid, secret, public),
         {:ok, view} <- Common.settings_detail(Legal.settings(pid)),
         do: {:ok, view, %{seal: [old && old["sha256"], public["sha256"]]}}
  end

  defp made(input, opts) do
    if opts[:seal] do
      {:ok, opts[:seal]}
    else
      with {:ok, secret, public} <- key(input, opts[:target].project_id),
           do: {:ok, {secret, public}}
    end
  end

  defp key(%{p12: nil, password: nil} = input, pid),
    do:
      Seal.generate(
        input.name || pid |> Legal.settings() |> Envelopes.company() |> String.slice(0, 64),
        input.years || 5
      )

  defp key(%{p12: nil}, _pid),
    do: {:error, Error.new(:invalid_input, "password is for a P12 file: send it with p12")}

  defp key(input, _pid) do
    case Base.decode64(input.p12, ignore: :whitespace) do
      {:ok, bin} -> Seal.import(bin, input.password || "")
      :error -> {:error, Error.new(:invalid_input, "p12 is not base64")}
    end
  end
end

defmodule Ket.Ops.Legal.SettingsDeleteSeal do
  @moduledoc "Op `legal_settings.delete_seal` (22 §18)."

  alias Ket.Legal
  alias Ket.Legal.Authorities
  alias Ket.Ops.Legal.{Common, SettingsItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalSettingsDeleteSealInput",
      type: :object,
      properties: %{project_id: Common.project()},
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_settings.delete_seal",
    summary: "Remove the seal of signed PDFs",
    description:
      "Deletes the project's seal key: PDFs signed from now on are not sealed, their hash and the signing trail stay the " <>
        "evidence. PDFs already sealed keep their seal. The key cannot be brought back.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: SettingsItem,
    http: {:delete, "/api/v1/projects/:project_id/legal/settings/seal"},
    risk: :destructive,
    toolset: :legal,
    confirm: :destructive,
    idempotent: true,
    examples: [
      %{
        input: %{project_id: Common.ids().project},
        output: Map.put(Common.settings_example(), :seal, nil),
        note: "no seal any more"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    pid = opts[:target].project_id
    old = Legal.settings(pid).seal

    with :ok <- if(old, do: Authorities.put_seal(pid, nil, nil), else: :ok),
         {:ok, view} <- Common.settings_detail(Legal.settings(pid)),
         do: {:ok, view, %{seal: [old && old["sha256"], nil]}}
  end
end

defmodule Ket.Ops.Legal.VerifyHash do
  @moduledoc "Op `legal.verify_hash` (22 §14.5, §18): public, `KetWeb.OpsRouter` counts its calls by address."

  alias Ket.Legal.Envelopes
  alias Ket.Ops.Legal.{Common, EnvelopeView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalVerifyHashInput",
      type: :object,
      properties: %{
        sha256: Common.string("SHA-256 of the PDF file, hex", %{pattern: "^[0-9a-fA-F]{64}$"})
      },
      required: [:sha256],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalHashVerification",
      type: :object,
      properties: %{
        found: %Schema{type: :boolean, description: "this instance issued exactly this file"},
        kind:
          Common.nullable("signed: completed by everybody; original: as sent for signature", %{
            enum: ~w(signed original)
          }),
        number: Common.nullable("the document's number"),
        title: Common.nullable("title of the document"),
        version: %Schema{type: :integer, nullable: true, description: "its version"},
        date: Common.at_or_null("when it was completed or sent")
      }
    })
  end

  use Ket.Op,
    name: "legal.verify_hash",
    summary: "Check whether a PDF was issued here",
    description:
      "Public, no credentials: says whether this instance issued the exact file with this SHA-256, as a signed PDF or as " <>
        "the original that was sent for signature, and which document it is. Nothing about its signers. The page " <>
        "/p/v1/legal/verify does the same for people.",
    permission: "legal:read",
    scope: :instance,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/legal/verify/:sha256"},
    risk: :read,
    toolset: :legal,
    exposure: [:rest],
    examples: [
      %{
        input: %{sha256: EnvelopeView.sha()},
        output: %{
          found: true,
          kind: "signed",
          number: "DPA-2026-0001",
          title: "Data Processing Agreement",
          version: 1,
          date: Common.now()
        },
        note: "a signed copy"
      }
    ]

  @none %{found: false, kind: nil, number: nil, title: nil, version: nil, date: nil}

  @impl true
  def run(_actor, input, _opts) do
    case Envelopes.verify_hash(String.downcase(input.sha256)) do
      {:ok, found} -> {:ok, Map.put(found, :found, true)}
      :error -> {:ok, @none}
    end
  end
end
