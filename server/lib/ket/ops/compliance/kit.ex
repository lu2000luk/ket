defmodule Ket.Ops.Compliance.EvidenceExport do
  @moduledoc """
  Op `compliance.evidence_export` (06 §5.12): the evidence pack zip of the org (`Ket.Compliance.Evidence`). A
  sensitive read (member e-mails, audit IPs), audited.
  """
  alias Ket.Compliance.Evidence
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ComplianceEvidenceExportInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        days: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 366,
          default: 90,
          description: "the window of the audit, deployment, job and DSR files"
        }
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ComplianceEvidenceExportOutput",
      type: :object,
      properties: %{
        url: %Schema{type: :string, description: "the zip, valid 15 minutes"},
        expires_at: %Schema{type: :string, format: :"date-time"},
        generated_at: %Schema{type: :string, format: :"date-time"},
        files: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "the files in the zip"
        }
      }
    })
  end

  use Ket.Op,
    name: "compliance.evidence_export",
    summary: "Download the compliance evidence pack",
    description: """
    Builds the org's evidence pack for a SOC 2 / ISO 27001 audit and returns a link (valid 15 minutes) to the zip:
    the control catalog, installed version, redacted boot config, members with roles and 2FA status, API key
    inventory (never tokens), encryption keys (kids and dates, never key bytes), the window's audit entries as
    canonical JSON with the daily checkpoint roots, script deployments, compliance job runs, data subject
    requests with deadlines (never subject values), retention and consent settings per environment and the
    subprocessor list. days (default 90, at most 366) sets the window. docs/admin/compliance/control-mapping.md maps
    each file to the controls it evidences.
    """,
    permission: "compliance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/compliance/evidence"},
    risk: :read,
    toolset: :compliance,
    audit_read: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", days: 90},
        output: %{
          url: "https://ket.example.com/api/v1/objects/eyJrIjoiLi4uIn0.c2ln",
          expires_at: "2026-11-24T10:15:00Z",
          generated_at: "2026-11-24T10:00:00Z",
          files: ["README.md", "controls.json", "members.json", "keys.json", "audit.jsonl"]
        },
        note: "the pack for the last quarter"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: Evidence.export(opts[:target].org_id, input.days || 90)
end

defmodule Ket.Ops.Compliance.Subprocessors do
  @moduledoc "Op `compliance.subprocessors` (06 §5.13): `Ket.Compliance.Subprocessors.list/1` and its markdown."
  alias Ket.Compliance.Subprocessors
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ComplianceSubprocessorsInput",
      type: :object,
      properties: %{org_id: %Schema{type: :string, description: "Org id (`org_...`)"}},
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    entry = %Schema{
      type: :object,
      properties: %{
        category: %Schema{
          type: :string,
          description:
            "infrastructure, key_management, email, ai_provider, ai_search, integration, messaging, crm, webhook, " <>
              "export_destination or audit_sink"
        },
        name: %Schema{type: :string},
        host: %Schema{type: :string, nullable: true, description: "nil: inside the install"},
        region: %Schema{type: :string, nullable: true},
        purpose: %Schema{type: :string},
        data: %Schema{type: :string, description: "the personal data that reaches it"},
        scope: %Schema{
          type: :string,
          description: "org, or the prj_/env_ ids it is configured in"
        },
        count: %Schema{type: :integer, description: "configured items merged into this entry"},
        country: %Schema{
          type: :string,
          nullable: true,
          description: "ISO 3166-1 code of the vendor's country, when Ket knows the vendor"
        },
        mechanism: %Schema{
          type: :string,
          nullable: true,
          description:
            "what usually covers a transfer to it: adequacy, sccs, dpf, bcr, derogation"
        },
        dpa_url: %Schema{type: :string, nullable: true, description: "the vendor's DPA"},
        since: %Schema{type: :string, format: :date, nullable: true},
        personal: %Schema{
          type: :boolean,
          description: "false: no personal data of end users reaches it"
        }
      }
    }

    OpenApiSpex.schema(%{
      title: "ComplianceSubprocessorsOutput",
      type: :object,
      properties: %{
        items: %Schema{type: :array, items: entry},
        markdown: %Schema{type: :string, description: "the list as a markdown page"}
      }
    })
  end

  use Ket.Op,
    name: "compliance.subprocessors",
    summary: "List the install's subprocessors",
    description: """
    Generates the subprocessor list from the install's configuration, so it cannot drift: the app database,
    ClickHouse, Valkey and object storage hosts, the KMS, the mail server, AI and web search providers,
    integrations, message channels, CRMs, webhook endpoints, export destinations and audit sinks of the org. Each entry has its host (never a credential or
    path), region when configured, purpose, the personal data that reaches it and where it is configured;
    entries with the same category, name and host are merged. markdown is the same list as a page for your own
    notice or DPA annex. Hosts you run yourself are infrastructure, not subprocessors.
    """,
    permission: "compliance:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/compliance/subprocessors"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          items: [
            %{
              category: "ai_provider",
              name: "Anthropic",
              host: "api.anthropic.com",
              region: "us",
              purpose: "AI features",
              data: "prompts, answers and files of AI features",
              scope: "org",
              count: 1,
              country: "US",
              mechanism: "sccs",
              dpa_url: "https://www.anthropic.com/legal/data-processing-addendum",
              since: "2026-03-01",
              personal: true
            }
          ],
          markdown: "# Subprocessors\n\n| Category | Name | Host | ..."
        },
        note: "an install with one AI provider"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    org_id = opts[:target].org_id
    items = Subprocessors.list(org_id)
    {:ok, %{items: items, markdown: Subprocessors.markdown(items)}}
  end
end

defmodule Ket.Ops.Compliance.PrivacyNotice do
  @moduledoc "Op `compliance.privacy_notice` (06 §5.13 [added]): `Ket.Compliance.PrivacyNotice.markdown/2`."
  alias Ket.Compliance.PrivacyNotice
  alias Ket.Error
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CompliancePrivacyNoticeInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CompliancePrivacyNoticeOutput",
      type: :object,
      properties: %{markdown: %Schema{type: :string, description: "the notice snippet"}}
    })
  end

  use Ket.Op,
    name: "compliance.privacy_notice",
    summary: "Generate a privacy-notice snippet",
    description: """
    Generates a markdown snippet for the privacy notice of the app this environment serves: the data kinds it
    keeps with their retention periods, the consent mode, the service providers that receive its data (the
    subprocessor list, without your own infrastructure) and the data subject rights with their deadlines. It is
    a template for your counsel to review, not legal advice.
    """,
    permission: "compliance:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/compliance/privacy-notice"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{markdown: "## Analytics and product data\n\nWe collect the following data ..."},
        note: "the snippet of the production environment"
      }
    ]

  @impl true
  def run(_actor, _input, opts) do
    t = opts[:target]

    case Ket.Tenancy.get_environment(t.env_id) do
      nil -> {:error, Error.new(:not_found, "no such environment")}
      env -> {:ok, %{markdown: PrivacyNotice.markdown(env, t.org_id)}}
    end
  end
end

defmodule Ket.Ops.Compliance.Controls do
  @moduledoc "Op `compliance.controls` (06 §5.12, added Milestone E): the control catalog `Ket.Compliance.Controls.index/0`."
  alias Ket.Compliance.Controls
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ComplianceControlsInput",
      type: :object,
      properties: %{org_id: %Schema{type: :string, description: "Org id (`org_...`)"}},
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    control = %Schema{
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        tsc: %Schema{type: :string, description: "SOC 2 Trust Services Criteria"},
        iso: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "ISO 27001 Annex A"
        },
        area: %Schema{type: :string},
        control: %Schema{type: :string, description: "what Ket provides"},
        status: %Schema{type: :string, description: "built, planned or planned (roadmap #n)"},
        evidence: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "files of the evidence pack"
        }
      }
    }

    OpenApiSpex.schema(%{
      title: "ComplianceControlsOutput",
      type: :object,
      properties: %{controls: %Schema{type: :array, items: control}}
    })
  end

  use Ket.Op,
    name: "compliance.controls",
    summary: "List the audit-readiness control catalog",
    description: """
    The SOC 2 / ISO 27001 control catalog of the install: per control its id, Trust Services Criteria, ISO/IEC
    27001:2022 Annex A references, area, what Ket provides, whether it is built or planned, and the evidence pack
    files (compliance.evidence_export) that evidence it. The same catalog as docs/admin/compliance/control-mapping.md
    and the pack's controls.json.
    """,
    permission: "compliance:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/compliance/controls"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          controls: [
            %{
              id: "access",
              tsc: "CC6.1",
              iso: ["A.5.15", "A.8.5"],
              area: "Logical access",
              control: "RBAC, Argon2id passwords, TOTP 2FA",
              status: "built",
              evidence: ["members.json", "keys.json"]
            }
          ]
        },
        note: "the catalog"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, %{controls: Controls.index()}}
end
