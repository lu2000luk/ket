defmodule Ket.Compliance.Controls do
  @moduledoc """
  The audit-readiness control catalog (06 §5.12) and the technical and organisational measures (TOMs, 06 §5.13):
  one source for `docs/admin/compliance/control-mapping.md`, `docs/admin/compliance/toms.md` (both written by
  `mix ket.gen.compliance`; `Ket.Compliance.KitTest` fails when the committed files are stale) and the
  `controls.json` index of the evidence pack (`Ket.Compliance.Evidence`), so docs and evidence cannot drift from
  each other.

  Each control: `id`, `tsc` (SOC 2 Trust Services Criteria), `iso` (ISO/IEC 27001:2022 Annex A), `area`, `control`
  (what Ket provides), `status` (`:built`, `:planned` or `{:planned, roadmap row}`) and `evidence` (files of the pack).
  """

  @controls [
    %{
      id: "access",
      tsc: "CC6.1",
      iso: ["A.5.15", "A.5.17", "A.5.18", "A.8.2", "A.8.5"],
      area: "Logical access",
      control:
        "RBAC (org and project roles, per-key grants), Argon2id passwords, TOTP 2FA with per-org enforcement " <>
          "(`require_2fa`), sessions bound to the member, PAT/MCP/agent keys with a maximum lifetime of 1 year",
      status: :built,
      evidence: ["members.json", "keys.json"]
    },
    %{
      id: "sso",
      tsc: "CC6.1",
      iso: ["A.5.16", "A.8.5"],
      area: "Single sign-on",
      control: "OIDC SSO with per-org enforcement (`require_sso`)",
      status: {:planned, 126},
      evidence: ["members.json"]
    },
    %{
      id: "provisioning",
      tsc: "CC6.2, CC6.3",
      iso: ["A.5.16", "A.5.18"],
      area: "Provisioning and access review",
      control:
        "invitations and role changes are audited Ops; the member, role, 2FA and key inventory of the pack is " <>
          "the input of a periodic access review (sign-off recorded by the self-hoster)",
      status: :built,
      evidence: ["members.json", "keys.json", "audit.jsonl"]
    },
    %{
      id: "boundary",
      tsc: "CC6.6",
      iso: ["A.8.20", "A.8.22", "A.8.26"],
      area: "Boundary protection",
      control:
        "separate edge, app and admin listeners (admin loopback only), SSRF guard (`Ket.Egress`) on every " <>
          "outbound request to a configured or user-supplied URL",
      status: :built,
      evidence: ["config.json"]
    },
    %{
      id: "transit",
      tsc: "CC6.7",
      iso: ["A.5.14", "A.8.24"],
      area: "Transmission",
      control:
        "TLS on public listeners (Bandit or the ingress); TLS to the app DB, ClickHouse and S3 follows the " <>
          "operator's URLs (`sslmode=require`, `https://`, visible in `config.json`), not enforced by Ket",
      status: :built,
      evidence: ["config.json"]
    },
    %{
      id: "at_rest",
      tsc: "CC6.1",
      iso: ["A.8.24", "A.8.11"],
      area: "Encryption at rest",
      control:
        "`Ket.Vault` envelopes for secrets, per-environment AES-256 data keys sealing personal-data objects " <>
          "(`Ket.Storage.Encrypted`), keyring or KMS key-encryption key, crypto-shredding on environment deletion",
      status: :built,
      evidence: ["encryption.json"]
    },
    %{
      id: "monitoring",
      tsc: "CC7.2",
      iso: ["A.8.15", "A.8.16"],
      area: "Monitoring",
      control:
        "audit log of every Op mutation and sensitive read, daily hash-chain checkpoints (`audit.verify`), " <>
          "streaming to a SIEM (webhook, syslog, S3 sinks)",
      status: :built,
      evidence: ["audit.jsonl", "audit_checkpoints.json"]
    },
    %{
      id: "anomalies",
      tsc: "CC7.2",
      iso: ["A.8.16"],
      area: "Audit anomaly alerts",
      control: "alerts on mass exports and key creation by new members",
      status: :planned,
      evidence: ["audit.jsonl"]
    },
    %{
      id: "change",
      tsc: "CC8.1",
      iso: ["A.8.25", "A.8.32"],
      area: "Change management",
      control:
        "script versions, deployments, canaries and rollback; production approvals (`require_approval`); every " <>
          "deploy audited",
      status: :built,
      evidence: ["deployments.json"]
    },
    %{
      id: "incident",
      tsc: "CC7.4",
      iso: ["A.5.24", "A.5.26"],
      area: "Incident response",
      control:
        "operations runbook (`docs/hosting/operations.md`), status of DSR and retention jobs, health endpoints",
      status: :built,
      evidence: ["jobs.json"]
    },
    %{
      id: "vendor",
      tsc: "CC9.2",
      iso: ["A.5.19", "A.5.21", "A.8.8"],
      area: "Vendor and patch management",
      control:
        "no support or patch SLA from the Ket project: the self-hoster tracks releases; the generated " <>
          "subprocessor list names every configured third party",
      status: :built,
      evidence: ["version.json", "subprocessors.json", "subprocessors.md"]
    },
    %{
      id: "availability",
      tsc: "A1.2",
      iso: ["A.5.30", "A.8.13", "A.8.14"],
      area: "Availability",
      control:
        "health and readiness endpoints, WAL buffering of ingest, backup and restore guidance with " <>
          "`compliance.reapply_erasures` after every restore",
      status: :built,
      evidence: ["config.json", "dsr.json"]
    },
    %{
      id: "disposal",
      tsc: "C1.2, P4.2",
      iso: ["A.8.10"],
      area: "Disposal",
      control:
        "retention policies per data kind with TTL and purge jobs, DSR erasure across every store with " <>
          "completion reports, crypto-shredding",
      status: :built,
      evidence: ["retention.json", "dsr.json", "jobs.json"]
    },
    %{
      id: "privacy",
      tsc: "P-series",
      iso: ["A.5.34"],
      area: "Privacy",
      control:
        "consent modes and purposes enforced at the edge (GPC honoured), DSAR access and erasure with SLA " <>
          "deadlines (GDPR 30 d, CCPA 45 d, LGPD 15 d), edge suppression of erased subjects",
      status: :built,
      evidence: ["consent.json", "dsr.json"]
    }
  ]

  # GDPR Art 32 categories; `controls` name the catalog entries above, so the TOMs follow the controls
  @measures [
    %{
      title: "Pseudonymisation and data minimisation",
      gdpr: "Art 25, Art 32(1)(a)",
      technical: [
        "person ids are derived server-side; cookieless mode uses daily-rotating salted ids",
        "consent purposes gate identifiers and content at the edge, before anything is written",
        "secrets in event properties are redacted at ingest; reads of PII are masked without `pii:read`"
      ],
      controls: ["privacy"]
    },
    %{
      title: "Encryption",
      gdpr: "Art 32(1)(a)",
      technical: [
        "TLS on public listeners; TLS between components where the operator configures TLS URLs",
        "secrets and personal-data objects encrypted at rest under a keyring or KMS key-encryption key"
      ],
      controls: ["transit", "at_rest"]
    },
    %{
      title: "Confidentiality (access control)",
      gdpr: "Art 32(1)(b)",
      technical: [
        "role-based access, per-key grants and environment restrictions on every API key",
        "2FA enforcement per organisation; key lifetimes capped",
        "the admin listener is reachable from loopback only"
      ],
      controls: ["access", "sso", "provisioning", "boundary"]
    },
    %{
      title: "Integrity",
      gdpr: "Art 32(1)(b)",
      technical: [
        "every change made through the API, dashboard, scripts or agents is an audited Op",
        "daily hash-chain checkpoints make audit tampering detectable (`audit.verify`)"
      ],
      controls: ["monitoring", "change"]
    },
    %{
      title: "Availability and resilience",
      gdpr: "Art 32(1)(b), 32(1)(c)",
      technical: [
        "ingest is written to a local WAL first and survives ClickHouse outages",
        "health endpoints per role; roles restart independently",
        "erasures are re-applied after a backup restore (`compliance.reapply_erasures`)"
      ],
      controls: ["availability", "incident"]
    },
    %{
      title: "Regular testing and evaluation",
      gdpr: "Art 32(1)(d)",
      technical: [
        "the evidence pack (`compliance.evidence_export`) can be generated at any time for a review",
        "audit chain verification and DSR completion reports"
      ],
      controls: ["monitoring", "vendor"]
    },
    %{
      title: "Storage limitation and deletion",
      gdpr: "Art 5(1)(e), Art 17",
      technical: [
        "retention per data kind and environment, enforced by TTLs and daily purge jobs",
        "DSAR erasure across every registered store, with suppression at the edge"
      ],
      controls: ["disposal", "privacy"]
    }
  ]

  @doc "The control catalog."
  @spec controls() :: [map()]
  def controls, do: @controls

  @doc "The technical measures by GDPR Art 32 category."
  @spec measures() :: [map()]
  def measures, do: @measures

  @doc "The catalog as JSON-ready maps (the evidence pack's `controls.json`)."
  @spec index() :: [map()]
  def index, do: Enum.map(@controls, &%{&1 | status: status_text(&1.status)})

  @doc "`docs/admin/compliance/control-mapping.md`."
  @spec mapping_md() :: String.t()
  def mapping_md do
    rows =
      for c <- @controls do
        "| #{c.tsc} | #{Enum.join(c.iso, ", ")} | #{c.area} | #{c.control} | #{status_text(c.status)} | " <>
          "#{files(c.evidence)} |"
      end

    """
    <!-- generated by `mix ket.gen.compliance` from Ket.Compliance.Controls: do not edit -->
    # Control mapping: SOC 2 and ISO 27001

    Ket holds no certifications. This table maps the controls an install provides to SOC 2 Trust Services
    Criteria and ISO/IEC 27001:2022 Annex A, so you can cite them in your own audit. The evidence files come from
    the evidence pack (Op `compliance.evidence_export`, `POST /api/v1/orgs/<org>/compliance/evidence`). Not legal
    or audit advice: your auditor decides what a control covers.

    | SOC 2 TSC | ISO 27001 Annex A | Area | Control in Ket | Status | Evidence |
    |---|---|---|---|---|---|
    #{Enum.join(rows, "\n")}

    Controls Ket does not cover (yours to document): HR security, physical security, hosting and network
    controls below Ket, backup execution and restore drills, endpoint security, vendor contracts and the access
    review sign-off itself.
    """
  end

  @doc "`docs/admin/compliance/toms.md`."
  @spec toms_md() :: String.t()
  def toms_md do
    by_id = Map.new(@controls, &{&1.id, &1})

    sections =
      for m <- @measures do
        refs =
          m.controls
          |> Enum.map(&by_id[&1])
          |> Enum.map_join(", ", &"#{&1.area} (#{&1.tsc}; #{status_text(&1.status)})")

        """
        ## #{m.title} (GDPR #{m.gdpr})

        Technical measures provided by Ket:

        #{Enum.map_join(m.technical, "\n", &"- #{&1}")}

        Controls: #{refs}.

        Organisational measures (fill in): _who is responsible, how often it is reviewed, where it is recorded._
        """
      end

    """
    <!-- generated by `mix ket.gen.compliance` from Ket.Compliance.Controls: do not edit -->
    # Technical and organisational measures (TOMs)

    **Template, not legal advice.** A starting point for the TOMs annex of your DPA or your Art 30 records. The
    technical measures below are what an install of Ket provides and are generated from the same catalog as the
    control mapping (`control-mapping.md`), so they follow the code. Add the measures of your hosting, your team
    and your processes, and have your counsel review the result.

    Organisation: _name_ · Install: _URL_ · Reviewed on: _date_ by _name_

    #{Enum.join(sections, "\n")}
    ## Measures outside Ket (fill in)

    - Hosting: provider, region, physical security, network controls.
    - Backups: schedule, location, encryption, restore drills (re-run erasures after each restore).
    - People: confidentiality agreements, onboarding and offboarding, security training.
    - Incident response: contacts, notification deadlines (GDPR Art 33: 72 hours).
    """
  end

  defp status_text(:built), do: "built"
  defp status_text(:planned), do: "planned"
  defp status_text({:planned, row}), do: "planned (roadmap ##{row})"

  defp files(names), do: Enum.map_join(names, ", ", &"`#{&1}`")
end
