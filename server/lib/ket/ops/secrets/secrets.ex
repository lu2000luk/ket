defmodule Ket.Ops.Secrets.Schemas do
  @moduledoc false
  alias OpenApiSpex.Schema

  @ts "2026-03-01T10:00:00.000Z"
  @prj "prj_01h455vb4pex5vsknk084sn02q"
  @env "env_01h455vb4pex5vsknk084sn02q"
  @sec "sec_01h455vb4pex5vsknk084sn02q"

  def project_id, do: %Schema{type: :string, description: "Project id (`prj_...`)"}
  def env_id, do: %Schema{type: :string, description: "Environment id (`env_...`) of the value"}

  def name,
    do: %Schema{
      type: :string,
      description:
        "the secret's name, `[A-Za-z_][A-Za-z0-9_-]{0,63}` (or its `sec_` id); scripts use `secrets.ref(name)`"
    }

  def value,
    do: %Schema{
      type: :string,
      minLength: 1,
      maxLength: 65_536,
      description: "the plaintext (write-only)"
    }

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @sec,
          project_id: @prj,
          name: "DISCORD_WEBHOOK",
          description: "alerts channel",
          values: [
            %{
              env_id: @env,
              version: 1,
              fingerprint: "9f86d081",
              kid: "k1",
              created_by: "member:mem_01h455vb4pex5vsknk084sn02q",
              updated_at: @ts
            }
          ],
          created_at: @ts,
          updated_at: @ts
        },
        extra
      )

  def ids, do: %{project_id: @prj, env_id: @env}

  @doc false
  def view(s, versions) do
    %{
      id: s.id,
      project_id: s.project_id,
      name: s.name,
      description: s.description,
      values: Map.get(versions, s.id, []),
      created_at: s.inserted_at,
      updated_at: s.updated_at
    }
  end

  @doc false
  def created_by(%Ket.Actor{kind: kind, id: id}), do: "#{kind}:#{id}"
end

defmodule Ket.Ops.Secrets.Secret do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Secret",
    type: :object,
    description: "a project secret's metadata; the value is never part of it",
    properties: %{
      id: %Schema{type: :string, description: "`sec_` id"},
      project_id: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      values: %Schema{
        type: :array,
        description: "the current version of each environment's value",
        items: %Schema{
          type: :object,
          properties: %{
            env_id: %Schema{type: :string},
            version: %Schema{type: :integer},
            fingerprint: %Schema{
              type: :string,
              description: "first 8 hex chars of sha256(value): shows a change, never the value"
            },
            kid: %Schema{type: :string, description: "the keyring key that wraps it"},
            created_by: %Schema{type: :string},
            updated_at: %Schema{type: :string, format: :"date-time"}
          }
        }
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end

defmodule Ket.Ops.Secrets.Create do
  @moduledoc "Op `secrets.create` (03 §11, §18)."
  alias Ket.Ops.Secrets.{Schemas, Secret}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SecretsCreateInput",
      type: :object,
      properties: %{
        project_id: Schemas.project_id(),
        name: %Schema{type: :string, maxLength: 64, description: "`[A-Za-z_][A-Za-z0-9_-]{0,63}`"},
        description: %Schema{type: :string, maxLength: 1000},
        values: %Schema{
          type: :object,
          additionalProperties: Schemas.value(),
          description:
            "initial values: `{env_id: value}` (write-only; set more later with secrets.rotate)"
        }
      },
      required: [:project_id, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "secrets.create",
    summary: "Create a project secret",
    description: """
    Creates a named secret of the project, optionally with a value per environment (`values: {env_id: value}`).
    Values are encrypted at rest (Ket.Vault) and per environment, so staging scripts only ever see staging values.
    Scripts use it as `secrets.ref("NAME")` (substituted by net.fetch at egress, the plaintext never enters JS) or
    `secrets.get("NAME")`. The value is never returned; the result lists versions and fingerprints. Needs a keyring
    (KET_ENCRYPTION_KEYS), else unavailable. A model cannot pass values (sensitive input).
    """,
    permission: "secrets:write",
    scope: :project,
    input: Input,
    output: Secret,
    http: {:post, "/api/v1/projects/:project_id/secrets"},
    risk: :write,
    toolset: :scripts,
    confirm: :production,
    undo: {:inverse, "secrets.delete"},
    sensitive_inputs: [:values],
    examples: [
      %{
        input: %{project_id: Schemas.ids().project_id, name: "DISCORD_WEBHOOK"},
        output: Schemas.example(%{values: []}),
        note: "a secret without values yet"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, s} <- Ket.Secrets.create(t, Ket.Op.params(input), Schemas.created_by(actor)) do
      {:ok, Schemas.view(s, Ket.Secrets.versions([s.id])),
       %{name: [nil, s.name], envs: [nil, Map.keys(input.values || %{})]}}
    end
  end
end

defmodule Ket.Ops.Secrets.List do
  @moduledoc "Op `secrets.list` (07 §3.7)."
  alias Ket.Ops.Page
  alias Ket.Ops.Secrets.{Schemas, Secret}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SecretsListInput",
      type: :object,
      properties: Map.merge(%{project_id: Schemas.project_id()}, Page.input()),
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SecretsListOutput",
      type: :object,
      properties: %{secrets: %Schema{type: :array, items: Secret}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "secrets.list",
    summary: "List project secrets",
    description: """
    Lists the project's secrets by name, `limit` per page (default 50; pass `next` as `after`), each with the
    current version, fingerprint and keyring kid of its value in every environment. Values are never returned
    (secrets.reveal, human-only).
    """,
    permission: "secrets:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/secrets"},
    risk: :read,
    toolset: :scripts,
    examples: [
      %{
        input: %{project_id: Schemas.ids().project_id},
        output: %{secrets: [Schemas.example()], next: nil},
        note: "every secret of the project"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {secrets, next}} <- Ket.Secrets.page(opts[:target].project_id, Page.opts(input)) do
      versions = Ket.Secrets.versions(Enum.map(secrets, & &1.id))
      {:ok, %{secrets: Enum.map(secrets, &Schemas.view(&1, versions)), next: next}}
    end
  end
end

defmodule Ket.Ops.Secrets.Rotate do
  @moduledoc "Op `secrets.rotate` (03 §11, §18)."
  alias Ket.Ops.Secrets.{Schemas, Secret}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SecretsRotateInput",
      type: :object,
      properties: %{
        project_id: Schemas.project_id(),
        name: Schemas.name(),
        env_id: Schemas.env_id(),
        value: Schemas.value(),
        revoke_previous: %OpenApiSpex.Schema{
          type: :boolean,
          description:
            "revoke the replaced version at once instead of after 24 h (a leaked value)"
        }
      },
      required: [:project_id, :name, :env_id, :value],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "secrets.rotate",
    summary: "Set a new value of a secret in an environment",
    description: """
    Stores a new value of the secret for one environment as the next version (the first value is version 1). Every
    reader gets the new value at once: script caches on every node are cleared after commit. The replaced version
    stays revealable for 24 h for in-flight work, then it is revoked and erased (`revoke_previous: true` revokes
    it at once, for a leaked value). The value is write-only; the result shows the new version and fingerprint. A
    model cannot pass the value (sensitive input).
    """,
    permission: "secrets:write",
    scope: :project,
    input: Input,
    output: Secret,
    http: {:post, "/api/v1/projects/:project_id/secrets/:name/rotate"},
    risk: :write,
    toolset: :scripts,
    confirm: :production,
    undo: :irreversible,
    sensitive_inputs: [:value],
    examples: [
      %{
        input:
          Map.merge(Schemas.ids(), %{
            name: "DISCORD_WEBHOOK",
            value: "https://discord.com/api/webhooks/1/x"
          }),
        output: Schemas.example(),
        note: "set the production webhook URL"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, s, info} <-
           Ket.Secrets.rotate(
             t.project_id,
             input.name,
             input.env_id,
             input.value,
             Schemas.created_by(actor),
             revoke_previous: input.revoke_previous == true
           ) do
      {:ok, Schemas.view(s, Ket.Secrets.versions([s.id])),
       %{
         env_id: [nil, info.env_id],
         version: [info.previous_version, info.version],
         fingerprint: [nil, info.fingerprint]
       }}
    end
  end
end

defmodule Ket.Ops.Secrets.Delete do
  @moduledoc "Op `secrets.delete` (03 §11, §18)."
  alias Ket.Ops.Secrets.{Schemas, Secret}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SecretsDeleteInput",
      type: :object,
      properties: %{project_id: Schemas.project_id(), name: Schemas.name()},
      required: [:project_id, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "secrets.delete",
    summary: "Delete a project secret",
    description: """
    Deletes the secret and erases every value of it in every environment; scripts referencing it get not_found
    from then on (net.fetch with its ref, secrets.get). The name can be created again. Cannot be undone.
    """,
    permission: "secrets:write",
    scope: :project,
    input: Input,
    output: Secret,
    http: {:delete, "/api/v1/projects/:project_id/secrets/:name"},
    risk: :destructive,
    toolset: :scripts,
    confirm: :production,
    undo: :irreversible,
    examples: [
      %{
        input: %{project_id: Schemas.ids().project_id, name: "DISCORD_WEBHOOK"},
        output: Schemas.example(%{values: []}),
        note: "retire a webhook URL"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Ket.Secrets.delete(opts[:target].project_id, input.name),
         do: {:ok, Schemas.view(s, %{}), %{name: [s.name, nil]}}
  end
end

defmodule Ket.Ops.Secrets.Reveal do
  @moduledoc "Op `secrets.reveal` (03 §5.4 #14, §11, §18): the app-API form of the bridge op `secrets.get`."
  alias Ket.Ops.Secrets.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SecretsRevealInput",
      type: :object,
      properties: %{
        project_id: Schemas.project_id(),
        name: Schemas.name(),
        env_id: Schemas.env_id(),
        version: %Schema{
          type: :integer,
          minimum: 1,
          description: "a replaced version within its 24 h grace; default the current one"
        }
      },
      required: [:project_id, :name, :env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SecretsRevealOutput",
      type: :object,
      properties: %{
        id: %Schema{type: :string, description: "`sec_` id"},
        name: %Schema{type: :string},
        env_id: %Schema{type: :string},
        version: %Schema{type: :integer},
        value: %Schema{type: :string}
      }
    })
  end

  use Ket.Op,
    name: "secrets.reveal",
    summary: "Reveal a secret's value",
    description: """
    Returns the plaintext of the secret in one environment (the current version, or `version` while it is within its
    24 h grace). Needs secrets:reveal; every reveal is audited (the audit row never holds the value). Human-only:
    never available to the agent or MCP.
    """,
    permission: "secrets:reveal",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/secrets/:name/reveal"},
    # audited like a write (read Ops are not audited)
    risk: :write,
    toolset: :scripts,
    confirm: :always,
    exposure: [:rest],
    secret_output: true,
    sensitive: true,
    examples: [
      %{
        input: Map.merge(Schemas.ids(), %{name: "DISCORD_WEBHOOK"}),
        output: %{
          id: "sec_01h455vb4pex5vsknk084sn02q",
          name: "DISCORD_WEBHOOK",
          env_id: Schemas.ids().env_id,
          version: 1,
          value: "https://discord.com/api/webhooks/1/x"
        },
        note: "read the production value"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    pid = opts[:target].project_id

    with {:ok, s} <- Ket.Secrets.get(pid, input.name),
         {:ok, value, version} <- Ket.Secrets.reveal(pid, s.id, input.env_id, input.version) do
      {:ok, %{id: s.id, name: s.name, env_id: input.env_id, version: version, value: value},
       %{env_id: [nil, input.env_id], version: [nil, version]}}
    end
  end
end
