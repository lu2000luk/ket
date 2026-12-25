defmodule Ket.Ops.Integrations.Schemas do
  @moduledoc false
  # shared input properties, views and checks of the `integrations.*` Ops (12 §2.4)
  alias Ket.Integrations
  alias Ket.Integrations.{EnvOverride, Integration, Run}
  alias OpenApiSpex.Schema

  @ids %{
    org_id: "org_01h455vb4pex5vsknk084sn02q",
    project_id: "prj_01h455vb4pex5vsknk084sn02q",
    env_id: "env_01h455vb4pex5vsknk084sn02q",
    id: "int_01h455vb4pex5vsknk084sn02q",
    run_id: "isr_01h455vb4pex5vsknk084sn02q"
  }

  def ids, do: @ids

  def scope_properties,
    do: %{
      org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
      project_id: %Schema{
        type: :string,
        description:
          "Project id (`prj_...`): project scope (the project's installs plus the org's); absent = org scope"
      },
      env_id: %Schema{
        type: :string,
        description:
          "an environment (`env_...`) of the project (implies project scope): its own installs, and the env's " <>
            "override when updating a project install"
      }
    }

  def id, do: %Schema{type: :string, description: "integration id (`int_...`) or name"}

  def map(description),
    do: %Schema{type: :object, additionalProperties: true, description: description}

  def config_input,
    do:
      map(
        "non-secret settings of the kind's config_schema (merged on update; a null value removes a key)"
      )

  def credentials_input,
    do:
      map(
        "the kind's writeOnly settings, stored in the vault and never returned (merged on update; null removes a " <>
          "key). A value may be a secret ref https://ket-secret.invalid/<NAME>"
      )

  # -- views ----------------------------------------------------------------------------------------------------------

  def view(%{row: %Integration{} = i} = e, extra \\ %{}) do
    inbound = Integrations.inbound(i)

    Map.merge(
      %{
        id: i.id,
        kind: i.kind,
        name: i.name,
        scope: to_string(Integration.level(i)),
        org_id: i.org_id,
        project_id: i.project_id,
        env_id: i.env_id,
        provides: i.provides,
        config: i.config,
        credential_keys: Integrations.credential_keys(i),
        status: to_string(i.status),
        failures: i.failures,
        last_check_at: i.last_check_at,
        last_error: i.last_error,
        enabled: i.enabled,
        overridden_by: e[:overridden_by],
        env_overrides: Enum.map(e[:overrides] || [], &override/1),
        inbound: inbound && inbound_view(inbound),
        last_run: e[:last_run] && run(e[:last_run]),
        created_by: i.created_by,
        inserted_at: i.inserted_at,
        updated_at: i.updated_at
      },
      extra
    )
  end

  defp override(%EnvOverride{} = o),
    do: %{
      env_id: o.env_id,
      config: o.config,
      credential_keys: Integrations.credential_keys(o),
      disabled: o.disabled,
      updated_at: o.updated_at
    }

  def inbound_view(e, deliveries \\ []),
    do: %{
      whk_id: e.id,
      url: Ket.Webhooks.incoming_url(e),
      scheme: to_string(e.scheme),
      signature_header: e.signature_header,
      timestamp_header: e.timestamp_header,
      previous_expires_at: e.previous_expires_at,
      deliveries: Enum.map(deliveries, &delivery/1)
    }

  defp delivery(d),
    do: %{
      status: to_string(d.status),
      reason: d.reason,
      ip: d.ip,
      body_bytes: d.body_bytes,
      inserted_at: d.inserted_at
    }

  def run(%Run{} = r),
    do: %{
      id: r.id,
      integration_id: r.integration_id,
      env_id: r.env_id,
      kind: to_string(r.kind),
      status: to_string(r.status),
      params: r.params,
      stats: r.stats || %{},
      error: r.error,
      created_by: r.created_by,
      started_at: r.started_at,
      finished_at: r.finished_at
    }

  # -- checks ---------------------------------------------------------------------------------------------------------

  @doc false
  # org-level installs need integrations:admin granted at org scope (12 §2.4)
  def org_admin(actor, %{project_id: nil} = target) do
    if Ket.Authz.can?(actor, "integrations:admin", target),
      do: :ok,
      else:
        {:error,
         Ket.Error.new(:forbidden, "org integrations need integrations:admin at org scope", %{
           permission: "integrations:admin"
         })}
  end

  def org_admin(_actor, _target), do: :ok

  @doc false
  # a secret ref sends the secret's plaintext to the integration's target: only for who may reveal it, never models
  def secret_refs(actor, creds, target) do
    refs? = is_map(creds) and Regex.match?(~r"https://ket-secret\.invalid/", Jason.encode!(creds))

    if not refs? or
         (not Ket.Actor.model?(actor) and Ket.Authz.can?(actor, "secrets:reveal", target)),
       do: :ok,
       else:
         {:error,
          Ket.Error.new(:forbidden, "secret refs in credentials need secrets:reveal", %{
            reason: "secret_refs"
          })}
  end

  def created_by(%Ket.Actor{kind: kind, id: id}), do: "#{kind}:#{id}"

  # -- examples -------------------------------------------------------------------------------------------------------

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @ids.id,
          kind: "slack",
          name: "ops-slack",
          scope: "project",
          org_id: @ids.org_id,
          project_id: @ids.project_id,
          env_id: nil,
          provides: ["notification_channel"],
          config: %{"channel" => "C0123456789"},
          credential_keys: ["token"],
          status: "ok",
          failures: 0,
          last_check_at: "2026-12-01T10:05:00Z",
          last_error: nil,
          enabled: true,
          overridden_by: nil,
          env_overrides: [],
          inbound: nil,
          last_run: nil,
          created_by: "member:mem_01h455vb4pex5vsknk084sn02q",
          inserted_at: "2026-12-01T10:00:00Z",
          updated_at: "2026-12-01T10:00:00Z"
        },
        extra
      )

  def run_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @ids.run_id,
          integration_id: @ids.id,
          env_id: @ids.env_id,
          kind: "sync",
          status: "ok",
          params: nil,
          stats: %{"rows_read" => 1200, "rows_written" => 1180, "rows_deduped" => 20},
          error: nil,
          created_by: "member:mem_01h455vb4pex5vsknk084sn02q",
          started_at: "2026-12-01T10:00:00Z",
          finished_at: "2026-12-01T10:00:42Z"
        },
        extra
      )
end

defmodule Ket.Ops.Integrations.RunView do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "IntegrationRun",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`isr_...`"},
      integration_id: %Schema{type: :string},
      env_id: %Schema{type: :string, nullable: true},
      kind: %Schema{type: :string, enum: ["health", "sync", "backfill", "test"]},
      status: %Schema{type: :string, enum: ["running", "ok", "partial", "error", "cancelled"]},
      params: %Schema{type: :object, additionalProperties: true, nullable: true},
      stats: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "rows read/written/deduped/skipped/filtered, pages, rate-limit waits, latency_ms; filtered_out: the signals of which pull_filter kept nothing"
      },
      error: %Schema{type: :string, nullable: true},
      created_by: %Schema{type: :string, nullable: true},
      started_at: %Schema{type: :string, format: :"date-time"},
      finished_at: %Schema{type: :string, format: :"date-time", nullable: true}
    }
  })
end

defmodule Ket.Ops.Integrations.View do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Integrations.RunView
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Integration",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`int_...`"},
      kind: %Schema{type: :string, description: "catalog key (integrations.kinds)"},
      name: %Schema{type: :string},
      scope: %Schema{type: :string, enum: ["org", "project", "environment"]},
      org_id: %Schema{type: :string},
      project_id: %Schema{type: :string, nullable: true},
      env_id: %Schema{type: :string, nullable: true},
      provides: %Schema{type: :array, items: %Schema{type: :string}},
      config: %Schema{type: :object, additionalProperties: true},
      credential_keys: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "the credential settings that are set; values are never returned"
      },
      status: %Schema{
        type: :string,
        enum: ["unknown", "ok", "degraded", "failing", "disabled"]
      },
      failures: %Schema{type: :integer, description: "failed health checks in a row"},
      last_check_at: %Schema{type: :string, format: :"date-time", nullable: true},
      last_error: %Schema{type: :string, nullable: true},
      enabled: %Schema{type: :boolean},
      overridden_by: %Schema{
        type: :string,
        nullable: true,
        description: "a narrower install of the same name that wins in this scope"
      },
      env_overrides: %Schema{
        type: :array,
        description: "per-environment differences seen from this scope",
        items: %Schema{
          type: :object,
          properties: %{
            env_id: %Schema{type: :string},
            config: %Schema{type: :object, additionalProperties: true},
            credential_keys: %Schema{type: :array, items: %Schema{type: :string}},
            disabled: %Schema{type: :boolean},
            updated_at: %Schema{type: :string, format: :"date-time"}
          }
        }
      },
      inbound: %Schema{
        type: :object,
        nullable: true,
        description: "the endpoint the other tool calls, for kinds that receive",
        properties: %{
          whk_id: %Schema{type: :string},
          url: %Schema{type: :string},
          scheme: %Schema{type: :string},
          signature_header: %Schema{type: :string, nullable: true},
          timestamp_header: %Schema{type: :string, nullable: true},
          previous_expires_at: %Schema{type: :string, format: :"date-time", nullable: true},
          deliveries: %Schema{
            type: :array,
            description: "the last requests (integrations.get only)",
            items: %Schema{
              type: :object,
              properties: %{
                status: %Schema{type: :string, enum: ["received", "duplicate", "rejected"]},
                reason: %Schema{type: :string, nullable: true},
                ip: %Schema{type: :string, nullable: true},
                body_bytes: %Schema{type: :integer, nullable: true},
                inserted_at: %Schema{type: :string, format: :"date-time"}
              }
            }
          }
        }
      },
      inbound_secret: %Schema{
        type: :string,
        nullable: true,
        description: "the inbound endpoint's signing secret, returned once by integrations.create"
      },
      last_run: %Schema{allOf: [RunView], nullable: true},
      created_by: %Schema{type: :string},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end

defmodule Ket.Ops.Integrations.KindView do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "IntegrationKind",
    type: :object,
    properties: %{
      kind: %Schema{type: :string},
      title: %Schema{type: :string},
      category: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      capabilities: %Schema{type: :array, items: %Schema{type: :string}},
      config_schema: %Schema{
        type: :object,
        additionalProperties: true,
        description: "JSON Schema of the settings; writeOnly properties are credentials"
      },
      inbound: %Schema{
        type: :string,
        nullable: true,
        description: "the verification scheme of the inbound endpoint, when the kind receives"
      },
      testable: %Schema{type: :boolean},
      syncs: %Schema{type: :boolean, description: "has import runs (sync_now, backfill)"},
      queries: %Schema{type: :boolean, description: "answers integrations.query"},
      matrix: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description:
          "observability kinds (21 §3.2): per direction (push, pull, backfill, federated, export) the signals and limits"
      },
      vendor: %Schema{
        type: :object,
        nullable: true,
        description: "the company an install sends data to, as the sub-processor list names it",
        properties: %{
          name: %Schema{type: :string},
          purpose: %Schema{type: :string},
          data: %Schema{type: :string, description: "the personal data that reaches it"},
          country: %Schema{type: :string, nullable: true, description: "ISO 3166-1"},
          location: %Schema{type: :string, nullable: true},
          mechanism: %Schema{
            type: :string,
            nullable: true,
            description: "what usually covers a transfer to it, e.g. sccs"
          },
          dpa_url: %Schema{type: :string, nullable: true},
          hosts: %Schema{
            type: :array,
            items: %Schema{type: :string},
            description: "only installs at these domains are this vendor's; empty: all"
          },
          personal: %Schema{type: :boolean, description: "false: no end-user data reaches it"}
        }
      },
      docs: %Schema{type: :string, nullable: true}
    }
  })
end
