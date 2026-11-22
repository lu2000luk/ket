defmodule Ket.Ops.AuditSinks.Sink do
  @moduledoc false
  require OpenApiSpex

  alias Ket.Ops.Audit.Schemas
  alias OpenApiSpex.Schema

  @nstr %Schema{type: :string, nullable: true}
  @ndt %Schema{type: :string, format: :"date-time", nullable: true}

  OpenApiSpex.schema(%{
    title: "AuditSink",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`asi_` id"},
      name: %Schema{type: :string},
      kind: %Schema{type: :string, enum: ["webhook", "syslog", "s3"]},
      config: %Schema{
        type: :object,
        description:
          "webhook: url; syslog: host, port, protocol (tcp|tls|udp), facility; s3: url, prefix, region, access_key_id"
      },
      has_secret: %Schema{type: :boolean, description: "a secret is stored (never returned)"},
      enabled: %Schema{type: :boolean},
      publish_checkpoints: %Schema{type: :boolean},
      cursor_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "the last delivered entry's time (null: from the start of the log)"
      },
      delivered_count: %Schema{type: :integer},
      last_delivered_at: @ndt,
      last_error: @nstr,
      failures: %Schema{type: :integer, description: "consecutive failed deliveries"},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  def org_id, do: Schemas.org_id()
  def id, do: %Schema{type: :string, description: "`asi_` id"}

  def config_schema,
    do: %Schema{
      type: :object,
      description:
        "webhook: {url}; syslog: {host, port (514), protocol tcp|tls|udp (tcp), facility 0..23 (13)}; " <>
          "s3: {url (bucket URL, path style), prefix (ket-audit), region (us-east-1), access_key_id}"
    }

  def secret_schema,
    do: %Schema{
      type: :string,
      minLength: 16,
      maxLength: 512,
      description: "webhook: the HMAC signing key; s3: the secret access key. Write-only."
    }

  def render(s),
    do: %{
      id: s.id,
      name: s.name,
      kind: to_string(s.kind),
      config: s.config,
      has_secret: s.secret != nil,
      enabled: s.enabled,
      publish_checkpoints: s.publish_checkpoints,
      cursor_at: s.cursor_at,
      delivered_count: s.delivered_count,
      last_delivered_at: s.last_delivered_at,
      last_error: s.last_error,
      failures: s.failures,
      created_at: s.inserted_at,
      updated_at: s.updated_at
    }

  def example,
    do: %{
      id: "asi_01h455vb4pex5vsknk084sn02q",
      name: "SIEM",
      kind: "webhook",
      config: %{"url" => "https://siem.example.com/ket"},
      has_secret: true,
      enabled: true,
      publish_checkpoints: true,
      cursor_at: "2026-03-01T10:00:00.000Z",
      delivered_count: 1200,
      last_delivered_at: "2026-03-01T10:01:00.000Z",
      last_error: nil,
      failures: 0,
      created_at: "2026-03-01T09:00:00.000Z",
      updated_at: "2026-03-01T10:01:00.000Z"
    }

  def org, do: Schemas.ids().org
end

defmodule Ket.Ops.AuditSinks.List do
  @moduledoc "Op `audit_sinks.list` (06 §5.9)."
  alias Ket.Audit.Sinks
  alias Ket.Ops.AuditSinks.Sink
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditSinksListInput",
      type: :object,
      properties: Map.merge(%{org_id: Sink.org_id()}, Page.input()),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditSinksListOutput",
      type: :object,
      properties: %{sinks: %Schema{type: :array, items: Sink}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "audit_sinks.list",
    summary: "List audit sinks",
    description:
      "The org's audit sinks (webhook, syslog, S3-compatible), oldest first, paged with limit/after, with delivery state (cursor, counts, last error). Secrets are never returned.",
    permission: "audit:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/audit_sinks"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{input: %{org_id: Sink.org()}, output: %{sinks: [Sink.example()], next: nil}, note: "all"}
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {sinks, next}} <-
           Sinks.list(opts[:target].org_id, input.limit, input.after),
         do: {:ok, %{sinks: Enum.map(sinks, &Sink.render/1), next: next}}
  end
end

defmodule Ket.Ops.AuditSinks.Get do
  @moduledoc "Op `audit_sinks.get` (06 §5.9)."
  alias Ket.Audit.Sinks
  alias Ket.Ops.AuditSinks.Sink

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditSinksGetInput",
      type: :object,
      properties: %{org_id: Sink.org_id(), id: Sink.id()},
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "audit_sinks.get",
    summary: "Get an audit sink",
    description: "One audit sink with its delivery state. The secret is never returned.",
    permission: "audit:read",
    scope: :org,
    input: Input,
    output: Sink,
    http: {:get, "/api/v1/orgs/:org_id/audit_sinks/:id"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{input: %{org_id: Sink.org(), id: Sink.example().id}, output: Sink.example(), note: "one"}
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Sinks.get(opts[:target].org_id, input.id),
         do: {:ok, Sink.render(s)}
  end
end

defmodule Ket.Ops.AuditSinks.Create do
  @moduledoc "Op `audit_sinks.create` (06 §5.9)."
  alias Ket.Audit.Sinks
  alias Ket.Ops.AuditSinks.Sink
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditSinksCreateInput",
      type: :object,
      properties: %{
        org_id: Sink.org_id(),
        name: %Schema{type: :string, minLength: 1, maxLength: 100},
        kind: %Schema{type: :string, enum: ["webhook", "syslog", "s3"]},
        config: Sink.config_schema(),
        secret: Sink.secret_schema(),
        enabled: %Schema{type: :boolean, description: "default true"},
        publish_checkpoints: %Schema{
          type: :boolean,
          description: "also send each daily checkpoint root (default false)"
        },
        backfill: %Schema{
          type: :boolean,
          description: "stream the whole existing log first (default false: entries from now on)"
        }
      },
      required: [:org_id, :name, :kind, :config],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "audit_sinks.create",
    summary: "Create an audit sink",
    description: """
    Streams the org's audit log to a SIEM or archive, every minute (entries a minute old, in order, never twice
    on success): webhook (POST of JSON batches, Standard Webhooks HMAC signature with `secret`), syslog (RFC 5424
    over tcp, tls or udp) or s3 (an S3-compatible bucket, one JSONL object per hour, SigV4 with access_key_id and
    `secret`). Entries are sent as their canonical JSON, so the receiver can recompute the audit.verify roots;
    publish_checkpoints also sends each daily root.
    """,
    permission: "compliance:admin",
    scope: :org,
    input: Input,
    output: Sink,
    http: {:post, "/api/v1/orgs/:org_id/audit_sinks"},
    risk: :write,
    sensitive_inputs: [:secret],
    confirm: :always,
    toolset: :compliance,
    examples: [
      %{
        input: %{
          org_id: Sink.org(),
          name: "SIEM",
          kind: "webhook",
          config: %{url: "https://siem.example.com/ket"},
          secret: "a-long-random-signing-key",
          publish_checkpoints: true
        },
        output: Sink.example(),
        note: "a signed webhook"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Map.from_struct() |> Map.drop([:org_id])

    with {:ok, s} <- Sinks.create(opts[:target].org_id, attrs),
         do: {:ok, Sink.render(s)}
  end
end

defmodule Ket.Ops.AuditSinks.Update do
  @moduledoc "Op `audit_sinks.update` (06 §5.9)."
  alias Ket.Audit.Sinks
  alias Ket.Ops.AuditSinks.Sink
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditSinksUpdateInput",
      type: :object,
      properties: %{
        org_id: Sink.org_id(),
        id: Sink.id(),
        name: %Schema{type: :string, minLength: 1, maxLength: 100},
        config: Sink.config_schema(),
        secret: Sink.secret_schema(),
        enabled: %Schema{type: :boolean, description: "re-enabling clears the failure count"},
        publish_checkpoints: %Schema{type: :boolean}
      },
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "audit_sinks.update",
    summary: "Update an audit sink",
    description:
      "Renames, reconfigures (config is replaced whole), rotates the secret, pauses (enabled false) or resumes an audit sink; delivery resumes from its cursor.",
    permission: "compliance:admin",
    scope: :org,
    input: Input,
    output: Sink,
    http: {:patch, "/api/v1/orgs/:org_id/audit_sinks/:id"},
    risk: :write,
    sensitive_inputs: [:secret],
    confirm: :always,
    toolset: :compliance,
    examples: [
      %{
        input: %{org_id: Sink.org(), id: Sink.example().id, enabled: false},
        output: %{Sink.example() | enabled: false},
        note: "pause"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Map.from_struct() |> Map.drop([:org_id, :id])

    with {:ok, {old, new}} <- Sinks.update(opts[:target].org_id, input.id, attrs) do
      changes =
        for f <- [:name, :config, :enabled, :publish_checkpoints],
            Map.get(old, f) != Map.get(new, f),
            into: %{},
            do: {f, [Map.get(old, f), Map.get(new, f)]}

      changes = if input.secret, do: Map.put(changes, :secret, [nil, "[redacted]"]), else: changes
      {:ok, Sink.render(new), changes}
    end
  end
end

defmodule Ket.Ops.AuditSinks.Delete do
  @moduledoc "Op `audit_sinks.delete` (06 §5.9)."
  alias Ket.Audit.Sinks
  alias Ket.Ops.AuditSinks.Sink

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditSinksDeleteInput",
      type: :object,
      properties: %{org_id: Sink.org_id(), id: Sink.id()},
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "audit_sinks.delete",
    summary: "Delete an audit sink",
    description:
      "Deletes an audit sink (soft delete): nothing more is sent to it. What it already received stays.",
    permission: "compliance:admin",
    scope: :org,
    input: Input,
    output: Sink,
    http: {:delete, "/api/v1/orgs/:org_id/audit_sinks/:id"},
    risk: :destructive,
    undo: :soft_delete,
    toolset: :compliance,
    examples: [
      %{
        input: %{org_id: Sink.org(), id: Sink.example().id},
        output: %{Sink.example() | enabled: false},
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Sinks.delete(opts[:target].org_id, input.id),
         do: {:ok, Sink.render(s), %{deleted: [false, true]}}
  end
end

defmodule Ket.Ops.AuditSinks.Test do
  @moduledoc "Op `audit_sinks.test` (06 §5.9): send a probe to a sink."
  alias Ket.Audit.Sinks
  alias Ket.Ops.AuditSinks.Sink
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditSinksTestInput",
      type: :object,
      properties: %{org_id: Sink.org_id(), id: Sink.id()},
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditSinksTestOutput",
      type: :object,
      properties: %{
        ok: %Schema{type: :boolean},
        error: %Schema{type: :string, nullable: true},
        latency_ms: %Schema{type: :integer}
      }
    })
  end

  use Ket.Op,
    name: "audit_sinks.test",
    summary: "Test an audit sink",
    description:
      "Sends one probe to the sink with its stored settings (webhook: a signed `audit.test` POST; syslog: a `test` message; s3: an object under <prefix>/<org>/_ket_probe/) and reports ok, the error (no secrets) and the latency. A failed probe is a successful call with ok false.",
    permission: "compliance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/audit_sinks/:id/test"},
    risk: :egress,
    confirm: :always,
    toolset: :compliance,
    examples: [
      %{
        input: %{org_id: Sink.org(), id: Sink.example().id},
        output: %{ok: true, error: nil, latency_ms: 85},
        note: "probe"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Sinks.get(opts[:target].org_id, input.id) do
      r = Sinks.test(s)
      {:ok, r, %{ok: [nil, r.ok]}}
    end
  end
end
