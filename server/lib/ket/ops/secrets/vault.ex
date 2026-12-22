defmodule Ket.Ops.Vault.Schemas do
  @moduledoc false
  alias Ket.Legal.Sealed
  alias OpenApiSpex.Schema

  @org "org_01h455vb4pex5vsknk084sn02q"

  def org, do: @org

  def input(title),
    do: %{
      title: title,
      type: :object,
      properties: %{org_id: %Schema{type: :string, description: "Org id (`org_...`)"}},
      required: [:org_id],
      additionalProperties: false
    }

  def pending,
    do: %Schema{
      type: :integer,
      description:
        "values still wrapped by a non-active keyring key, plus connector credentials still unencrypted"
    }

  @doc "Secret values, connector credentials and legal personal data per kid, merged."
  def kids do
    (Ket.Secrets.kids() ++ Ket.Connectors.kids() ++ Sealed.kids())
    |> Enum.group_by(& &1.kid)
    |> Enum.map(fn {_kid, [k | _] = rows} ->
      %{k | values: rows |> Enum.map(& &1.values) |> Enum.sum()}
    end)
    |> Enum.sort_by(& &1.kid)
  end

  @doc "What `vault.rewrap` still has to move."
  def pending(kids),
    do:
      kids
      |> Enum.filter(&(&1.known and not &1.current))
      |> Enum.map(& &1.values)
      |> Enum.sum()
      |> Kernel.+(Ket.Connectors.unsealed_count())
end

defmodule Ket.Ops.Vault.Status do
  @moduledoc "Op `vault.status`: the key inventory of secrets at rest (01 §13, 06 CC6.1)."
  alias Ket.Ops.Vault.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.input("VaultStatusInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "VaultStatusOutput",
      type: :object,
      properties: %{
        backend: %Schema{
          type: :string,
          enum: ["keyring", "kms"],
          nullable: true,
          description:
            "what wraps new data keys (null: neither is configured, secrets cannot be stored)"
        },
        active_kid: %Schema{
          type: :string,
          nullable: true,
          description: "`kms` for the KMS backend"
        },
        keyring: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "KET_ENCRYPTION_KEYS kids, active first (never key bytes)"
        },
        kms: %Schema{
          type: :object,
          nullable: true,
          properties: %{
            provider: %Schema{type: :string, enum: ["aws", "gcp", "vault"]},
            key: %Schema{type: :string, description: "the key ARN, name or URI of KET_KMS_URI"}
          }
        },
        kids: %Schema{
          type: :array,
          description:
            "stored secret values, connector credentials and legal data (parties, document texts) per kid",
          items: %Schema{
            type: :object,
            properties: %{
              kid: %Schema{type: :string},
              values: %Schema{type: :integer},
              current: %Schema{type: :boolean, description: "wrapped by the active backend"},
              known: %Schema{
                type: :boolean,
                description: "false: no configured key can read these values"
              }
            }
          }
        },
        rewrap_pending: Schemas.pending(),
        unsealed: %Schema{
          type: :integer,
          description:
            "connector configs whose credentials are still stored unencrypted (from before the vault)"
        },
        unreadable: %Schema{
          type: :integer,
          description: "values whose kid no configured key unwraps"
        }
      }
    })
  end

  use Ket.Op,
    name: "vault.status",
    summary: "Show the encryption key inventory",
    description: """
    The key inventory of secrets at rest: the backend that wraps new data keys (keyring KET_ENCRYPTION_KEYS or
    KMS KET_KMS_URI), the active kid, the keyring's kids, and how many stored values (script secrets, connector
    credentials, legal parties and document texts) each kid wraps. rewrap_pending counts values still on an old keyring key plus unsealed connector
    credentials (vault.rewrap moves and seals them); an old key may be dropped from the keyring once it wraps
    nothing. unreadable counts values no configured key can open (a key was dropped too early).
    Never returns key material.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/vault"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{org_id: Schemas.org()},
        output: %{
          backend: "keyring",
          active_kid: "k2",
          keyring: ["k2", "k1"],
          kms: nil,
          kids: [
            %{kid: "k1", values: 3, current: false, known: true},
            %{kid: "k2", values: 40, current: true, known: true}
          ],
          rewrap_pending: 3,
          unsealed: 0,
          unreadable: 0
        },
        note: "mid-rotation: k1 still wraps three values"
      }
    ]

  @impl true
  def run(_actor, _input, _opts) do
    s = Ket.Vault.status()
    kids = Schemas.kids()

    {:ok,
     Map.merge(s, %{
       backend: s.backend && Atom.to_string(s.backend),
       kms: s.kms && %{s.kms | provider: Atom.to_string(s.kms.provider)},
       kids: kids,
       rewrap_pending: Schemas.pending(kids),
       unsealed: Ket.Connectors.unsealed_count(),
       unreadable: kids |> Enum.reject(& &1.known) |> Enum.map(& &1.values) |> Enum.sum()
     })}
  end
end

defmodule Ket.Ops.Vault.Rewrap do
  @moduledoc "Op `vault.rewrap`: queue the rewrap job now (01 §13)."
  alias Ket.Legal.Jobs.Daily
  alias Ket.Ops.Vault.Schemas
  alias Ket.Secrets.Jobs.Rewrap
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Schemas.input("VaultRewrapInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "VaultRewrapOutput",
      type: :object,
      properties: %{
        job_id: %Schema{
          type: :integer,
          description: "the secrets' Oban job (an already queued one is reused)"
        },
        connectors_job_id: %Schema{
          type: :integer,
          description: "the connector credentials' Oban job (an already queued one is reused)"
        },
        legal_job_id: %Schema{
          type: :integer,
          description:
            "the Oban job of the legal parties and document texts (an already queued one is reused)"
        },
        rewrap_pending: Schemas.pending()
      }
    })
  end

  use Ket.Op,
    name: "vault.rewrap",
    summary: "Re-wrap secrets under the active key",
    description: """
    Queues the vault.rewrap jobs at once (they also run daily): they erase revoked secret versions, seal connector
    credentials still stored unencrypted, then re-wrap the data key of every secret value, connector credential
    and legal text still on a non-active keyring key under the active backend (the new first key of KET_ENCRYPTION_KEYS, or
    KET_KMS_URI); payloads are untouched. Keyring rotation: prepend a new key, restart,
    call this, wait until vault.status shows rewrap_pending 0, then drop the old key. Only one job runs at a time.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/vault/rewrap"},
    risk: :write,
    toolset: :scripts,
    confirm: :always,
    idempotent: true,
    examples: [
      %{
        input: %{org_id: Schemas.org()},
        output: %{job_id: 4211, connectors_job_id: 4212, legal_job_id: 4213, rewrap_pending: 3},
        note: "after prepending k2 to the keyring"
      }
    ]

  @impl true
  def run(_actor, _input, _opts) do
    {:ok, job} = Oban.insert(Rewrap.new(%{}))
    {:ok, cjob} = Oban.insert(Ket.Connectors.Jobs.Rewrap.new(%{}))
    {:ok, ljob} = Oban.insert(Daily.new(%{}))

    {:ok,
     %{
       job_id: job.id,
       connectors_job_id: cjob.id,
       legal_job_id: ljob.id,
       rewrap_pending: Schemas.pending(Schemas.kids())
     }, %{job_id: [nil, job.id], connectors_job_id: [nil, cjob.id], legal_job_id: [nil, ljob.id]}}
  end
end
