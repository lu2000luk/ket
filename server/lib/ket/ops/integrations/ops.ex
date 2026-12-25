defmodule Ket.Ops.Integrations.Kinds do
  @moduledoc "Op `integrations.kinds` (12 §2.4)."
  alias Ket.Ops.Integrations.{KindView, Schemas}
  alias Ket.Repo.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsKindsInput",
      type: :object,
      properties: %{
        org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
        capability: %Schema{type: :string, description: "only kinds that can provide it"},
        q: %Schema{type: :string, maxLength: 200, description: "search: kind key or title"}
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsKindsOutput",
      type: :object,
      properties: %{kinds: %Schema{type: :array, items: KindView}}
    })
  end

  use Ket.Op,
    name: "integrations.kinds",
    summary: "List integration kinds",
    description: """
    The catalog of integration kinds Ket ships (notification channels, alert sources, script sources, data
    sources, importers, backup targets ...): each with its title, category, capabilities, the JSON Schema of its
    settings (writeOnly properties are credentials, sent in `credentials`), whether it has an inbound endpoint
    (and its verification scheme), import runs or queries. Use it to build integrations.create input.
    """,
    permission: "integrations:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/kinds"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, capability: "notification_channel", q: "slack"},
        output: %{
          kinds: [
            %{
              kind: "slack",
              title: "Slack",
              category: "notifications",
              description:
                "Messages to a Slack channel through an incoming webhook or a bot token.",
              capabilities: ["notification_channel"],
              config_schema: %{
                "type" => "object",
                "properties" => %{
                  "url" => %{"type" => "string", "format" => "uri", "writeOnly" => true}
                }
              },
              inbound: nil,
              testable: true,
              syncs: false,
              queries: false,
              matrix: nil,
              vendor: %{
                name: "Slack Technologies, LLC",
                purpose: "alert notifications",
                data: "alert titles, details and links, which can name a person",
                country: "US",
                location: nil,
                mechanism: "sccs",
                dpa_url: "https://slack.com/terms-of-service/data-processing",
                hosts: [],
                personal: true
              },
              docs: "docs/admin/integrations/README.md"
            }
          ]
        },
        note: "kinds that send notifications"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    kinds =
      for k <- Ket.Integrations.kinds(),
          input.capability in [nil | k.capabilities],
          Page.matches?(input.q, [k.kind, k.title]),
          do: k

    {:ok, %{kinds: kinds}}
  end
end

defmodule Ket.Ops.Integrations.List do
  @moduledoc "Op `integrations.list` (12 §2.4)."
  alias Ket.Integrations
  alias Ket.Ops.Integrations.{Schemas, View}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsListInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(Page.search_input("name or kind"))
        |> Map.merge(%{
          kind: %Schema{type: :string, description: "only this kind"},
          capability: %Schema{type: :string, description: "only installs that provide it"}
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsListOutput",
      type: :object,
      properties: %{integrations: %Schema{type: :array, items: View}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "integrations.list",
    summary: "List integrations",
    description: """
    Lists the integration installs visible from a scope, by name: org scope (org_id only) the org's; project scope
    (project_id) the project's and the inherited org ones; with env_id also that environment's own. Each has its
    status (unknown, ok, degraded, failing, disabled), last check and error, last run, the credential keys that are
    set (never values), overridden_by (a narrower install of the same name wins) and the env overrides seen from
    the scope. Paged with limit/after; q searches name and kind.
    """,
    permission: "integrations:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, project_id: Schemas.ids().project_id},
        output: %{integrations: [Schemas.example()], next: nil},
        note: "a project's integrations"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    page_opts = Page.opts(input) ++ [kind: input.kind, capability: input.capability]

    with {:ok, {entries, next}} <- Integrations.page(opts[:target], page_opts) do
      last = entries |> Enum.map(& &1.row.id) |> Integrations.last_runs()

      {:ok,
       %{
         integrations: Enum.map(entries, &Schemas.view(Map.put(&1, :last_run, last[&1.row.id]))),
         next: next
       }}
    end
  end
end

defmodule Ket.Ops.Integrations.Get do
  @moduledoc "Op `integrations.get` (12 §2.4)."
  alias Ket.Integrations
  alias Ket.Ops.Integrations.{Schemas, View}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsGetInput",
      type: :object,
      properties: Map.put(Schemas.scope_properties(), :id, Schemas.id()),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "integrations.get",
    summary: "Get an integration",
    description: """
    Reads one install (int_ id, or a name: the narrowest visible install of that name) with its settings, the
    credential keys that are set (never values), status, last run, env overrides seen from the scope, and its
    inbound endpoint (URL, verification scheme, the last 10 requests) for kinds that receive.
    """,
    permission: "integrations:read",
    scope: :org,
    input: Input,
    output: View,
    http: {:get, "/api/v1/orgs/:org_id/integrations/:id"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          project_id: Schemas.ids().project_id,
          id: "ops-slack"
        },
        output: Schemas.example(),
        note: "by name"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, e} <- Integrations.entry(opts[:target], input.id) do
      last = Integrations.last_runs([e.row.id])[e.row.id]
      view = Schemas.view(Map.put(e, :last_run, last))
      deliveries = Integrations.inbound_deliveries(e.row, 10)

      inbound =
        view.inbound &&
          Schemas.inbound_view(Integrations.inbound(e.row), deliveries)

      {:ok, %{view | inbound: inbound}}
    end
  end
end

defmodule Ket.Ops.Integrations.Create do
  @moduledoc "Op `integrations.create` (12 §2.4)."
  alias Ket.Integrations
  alias Ket.Ops.Integrations.{Schemas, View}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsCreateInput",
      type: :object,
      properties:
        Map.merge(Schemas.scope_properties(), %{
          kind: %Schema{type: :string, description: "a key of integrations.kinds"},
          name: %Schema{
            type: :string,
            maxLength: 63,
            description:
              "a-z or 0-9 first, then a-z 0-9 _ -; unique per scope; scripts and alert rules use it"
          },
          provides: %Schema{
            type: :array,
            items: %Schema{type: :string},
            description: "the kind's capabilities to turn on (default: all)"
          },
          config: Schemas.config_input(),
          credentials: Schemas.credentials_input(),
          enabled: %Schema{type: :boolean, description: "default true"}
        }),
      required: [:org_id, :kind, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "integrations.create",
    summary: "Create an integration",
    description: """
    Installs an integration of a kind (integrations.kinds) at the scope's level: org (org_id only; needs
    integrations:admin at org scope, usable by every project), project (project_id) or one environment (env_id).
    config and credentials follow the kind's config_schema (writeOnly properties go in credentials, stored in the
    vault, never returned). A kind that receives gets an inbound endpoint: its URL is in `inbound` and its signing
    secret in `inbound_secret`, returned only here. Check it with integrations.test. A model cannot pass
    credentials.
    """,
    permission: "integrations:write",
    scope: :org,
    input: Input,
    output: View,
    http: {:post, "/api/v1/orgs/:org_id/integrations"},
    risk: :write,
    toolset: :integrations,
    confirm: :production,
    undo: {:inverse, "integrations.delete"},
    sensitive_inputs: [:credentials],
    secret_output: true,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          project_id: Schemas.ids().project_id,
          kind: "slack",
          name: "ops-slack",
          config: %{"channel" => "C0123456789"}
        },
        output: Schemas.example(%{inbound_secret: nil, status: "unknown"}),
        note: "a project Slack channel; a human enters the bot token"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    attrs =
      Map.take(Map.from_struct(input), [:kind, :name, :provides, :config, :credentials, :enabled])

    with :ok <- Schemas.org_admin(actor, target),
         :ok <- Schemas.secret_refs(actor, input.credentials, target),
         {:ok, i, secret} <- Integrations.create(target, attrs, Schemas.created_by(actor)) do
      {:ok, Schemas.view(%{row: i}, %{inbound_secret: secret}),
       %{
         kind: [nil, i.kind],
         name: [nil, i.name],
         provides: [nil, i.provides],
         config: [nil, i.config]
       }}
    end
  end
end

defmodule Ket.Ops.Integrations.Update do
  @moduledoc "Op `integrations.update` (12 §2.4)."
  alias Ket.Integrations
  alias Ket.Ops.Integrations.{Schemas, View}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsUpdateInput",
      type: :object,
      properties:
        Map.merge(Schemas.scope_properties(), %{
          id: Schemas.id(),
          name: %Schema{type: :string, maxLength: 63},
          provides: %Schema{type: :array, items: %Schema{type: :string}},
          config: Schemas.config_input(),
          credentials: Schemas.credentials_input(),
          enabled: %Schema{type: :boolean},
          disabled: %Schema{
            type: :boolean,
            description:
              "an override: turn the install off in env_id (or, for an org install under a project scope, in every " <>
                "environment of the project)"
          },
          reset_override: %Schema{
            type: :boolean,
            description: "drop env_id's override of a project install"
          }
        }),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "integrations.update",
    summary: "Update an integration",
    description: """
    Changes an install: name, provides, enabled, config and credentials (merged into the stored ones; a null value
    removes a key; omit credentials to keep them). With env_id on a project install it writes that environment's
    override instead (config, credentials, disabled; reset_override drops it). Under a project scope an org install
    only takes disabled (the project turns it off for itself); edit it at org scope, which needs
    integrations:admin. A model cannot pass credentials.
    """,
    permission: "integrations:write",
    scope: :org,
    input: Input,
    output: View,
    http: {:patch, "/api/v1/orgs/:org_id/integrations/:id"},
    risk: :write,
    toolset: :integrations,
    confirm: :production,
    undo: :none,
    sensitive_inputs: [:credentials],
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          project_id: Schemas.ids().project_id,
          id: "ops-slack",
          config: %{"channel" => "C0987654321"}
        },
        output: Schemas.example(%{config: %{"channel" => "C0987654321"}}),
        note: "post to another channel"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    attrs =
      input
      |> Map.from_struct()
      |> Map.take([:name, :provides, :config, :credentials, :enabled, :disabled, :reset_override])
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    with :ok <- Schemas.org_admin(actor, target),
         :ok <- Schemas.secret_refs(actor, input.credentials, target),
         {:ok, _i, changes} <- Integrations.update(target, input.id, attrs),
         {:ok, e} <- Integrations.entry(target, input.id) do
      {:ok, Schemas.view(e), changes}
    end
  end
end

defmodule Ket.Ops.Integrations.Delete do
  @moduledoc "Op `integrations.delete` (12 §2.4)."
  alias Ket.Integrations
  alias Ket.Ops.Integrations.{Schemas, View}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsDeleteInput",
      type: :object,
      properties: Map.put(Schemas.scope_properties(), :id, Schemas.id()),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "integrations.delete",
    summary: "Delete an integration",
    description: """
    Deletes an install: its env overrides and running imports stop, its inbound endpoint answers 401 from then
    on, and rules or scripts that name it stop resolving to it (an org install of the same name takes over). An org
    install is deleted only at org scope (integrations:admin); a project disables it with integrations.update.
    Cannot be undone.
    """,
    permission: "integrations:delete",
    scope: :org,
    input: Input,
    output: View,
    http: {:delete, "/api/v1/orgs/:org_id/integrations/:id"},
    risk: :destructive,
    toolset: :integrations,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          project_id: Schemas.ids().project_id,
          id: "ops-slack"
        },
        output: Schemas.example(),
        note: "remove a channel"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with :ok <- Schemas.org_admin(actor, target),
         {:ok, i} <- Integrations.delete(target, input.id) do
      {:ok, Schemas.view(%{row: %{i | whk_id: nil}}), %{deleted: [nil, i.id]}}
    end
  end
end

defmodule Ket.Ops.Integrations.Test do
  @moduledoc "Op `integrations.test` (12 §2.4)."
  alias Ket.Integrations
  alias Ket.Ops.Integrations.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsTestInput",
      type: :object,
      properties:
        Map.merge(Schemas.scope_properties(), %{
          id: %Schema{
            type: :string,
            description:
              "a saved install (int_ id or name); config/credentials then override it for this test"
          },
          kind: %Schema{type: :string, description: "an unsaved install's kind (without id)"},
          name: %Schema{type: :string, maxLength: 63},
          config: Schemas.config_input(),
          credentials: Schemas.credentials_input()
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsTestOutput",
      type: :object,
      properties: %{
        ok: %Schema{type: :boolean},
        latency_ms: %Schema{type: :integer},
        details: %Schema{type: :object, additionalProperties: true},
        error: %Schema{type: :string, nullable: true},
        run_id: %Schema{
          type: :string,
          nullable: true,
          description: "the `test` run of a saved install"
        }
      }
    })
  end

  use Ket.Op,
    name: "integrations.test",
    summary: "Test an integration",
    description: """
    Runs the kind's check once: sends a test notification, queries the other tool, lists one page or verifies a
    round-trip, with the egress guard of real calls. Either a saved install (id, in env_id when given; unsaved
    config/credentials merge over it) or an unsaved one (kind, config, credentials) before integrations.create. A
    failed test is still a successful call with ok false and the error (credentials masked). A saved install's test
    is recorded as a run.
    """,
    permission: "integrations:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/test"},
    # :read so the outbound call runs outside a write transaction; models still need an approval
    risk: :read,
    confirm: :always,
    toolset: :integrations,
    sensitive_inputs: [:credentials],
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          project_id: Schemas.ids().project_id,
          id: "ops-slack"
        },
        output: %{
          ok: true,
          latency_ms: 182,
          details: %{"sent" => true},
          error: nil,
          run_id: Schemas.ids().run_id
        },
        note: "send a test message"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    attrs = Map.take(Map.from_struct(input), [:id, :kind, :name, :config, :credentials])

    with :ok <- Schemas.secret_refs(actor, input.credentials, target),
         :ok <- need_kind(attrs) do
      Integrations.test(target, attrs, Schemas.created_by(actor))
    end
  end

  defp need_kind(%{id: nil, kind: nil}),
    do:
      {:error,
       Ket.Error.new(:invalid_input, "pass id (a saved install) or kind (an unsaved one)")}

  defp need_kind(_), do: :ok
end

defmodule Ket.Ops.Integrations.Health do
  @moduledoc "Op `integrations.health` (12 §2.4)."
  alias Ket.Integrations
  alias Ket.Integrations.Integration
  alias Ket.Ops.Integrations.Schemas
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsHealthInput",
      type: :object,
      properties: Map.merge(Schemas.scope_properties(), Page.input()),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsHealthOutput",
      type: :object,
      properties: %{
        integrations: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string},
              name: %Schema{type: :string},
              kind: %Schema{type: :string},
              scope: %Schema{type: :string, enum: ["org", "project", "environment"]},
              status: %Schema{
                type: :string,
                enum: ["unknown", "ok", "degraded", "failing", "disabled"]
              },
              failures: %Schema{type: :integer},
              last_check_at: %Schema{type: :string, format: :"date-time", nullable: true},
              last_error: %Schema{type: :string, nullable: true}
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "integrations.health",
    summary: "Integration health",
    description: """
    The last health check of every install visible from the scope: status, failures in a row, last check time and
    error. Installs are checked every 5 minutes; three failures in a row make one failing (webhook event
    integration.failing), the next success ok again (integration.recovered). integrations.check_now runs a check
    at once. Paged with limit/after.
    """,
    permission: "integrations:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/health"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id},
        output: %{
          integrations: [
            %{
              id: Schemas.ids().id,
              name: "ops-slack",
              kind: "slack",
              scope: "org",
              status: "failing",
              failures: 3,
              last_check_at: "2026-12-01T10:05:00Z",
              last_error: "HTTP 404"
            }
          ],
          next: nil
        },
        note: "what is failing"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {entries, next}} <- Integrations.page(opts[:target], Page.opts(input)) do
      rows =
        for %{row: i} <- entries,
            do: %{
              id: i.id,
              name: i.name,
              kind: i.kind,
              scope: to_string(Integration.level(i)),
              status: to_string(i.status),
              failures: i.failures,
              last_check_at: i.last_check_at,
              last_error: i.last_error
            }

      {:ok, %{integrations: rows, next: next}}
    end
  end
end

defmodule Ket.Ops.Integrations.CheckNow do
  @moduledoc "Op `integrations.check_now` (12 §2.4)."
  alias Ket.Integrations
  alias Ket.Ops.Integrations.{Schemas, View}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsCheckNowInput",
      type: :object,
      properties: Map.put(Schemas.scope_properties(), :id, Schemas.id()),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "integrations.check_now",
    summary: "Check an integration's health now",
    description: """
    Runs the install's health check now (the same check the 5-minute job runs) and returns the install with its
    new status, last check and error. Kinds without a cheap check only update the check time.
    """,
    permission: "integrations:write",
    scope: :org,
    input: Input,
    output: View,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/check"},
    # :read so the outbound call runs outside a write transaction
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, id: "ops-slack"},
        output: Schemas.example(),
        note: "re-check after fixing the URL"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, i} <- Integrations.get(opts[:target], input.id) do
      Integrations.check(i)
      with {:ok, e} <- Integrations.entry(opts[:target], i.id), do: {:ok, Schemas.view(e)}
    end
  end
end

defmodule Ket.Ops.Integrations.SyncNow do
  @moduledoc "Op `integrations.sync_now` (12 §2.4)."
  alias Ket.Integrations
  alias Ket.Ops.Integrations.{RunView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsSyncNowInput",
      type: :object,
      properties: Map.put(Schemas.scope_properties(), :id, Schemas.id()),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "integrations.sync_now",
    summary: "Run an integration import now",
    description: """
    Starts an import run of an install whose kind imports data (integrations.kinds `syncs`), from its saved cursor,
    in env_id when given. Returns the running run; follow it with integration_runs.list. One import run per
    install at a time (conflict otherwise).
    """,
    permission: "integrations:write",
    scope: :org,
    input: Input,
    output: RunView,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/sync"},
    risk: :write,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          project_id: Schemas.ids().project_id,
          id: "posthog"
        },
        output: Schemas.run_example(%{status: "running", stats: %{}, finished_at: nil}),
        note: "pull what is new"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, run} <-
           Integrations.start_run(opts[:target], input.id, :sync, %{}, Schemas.created_by(actor)),
         do: {:ok, Schemas.run(run), %{run: [nil, run.id]}}
  end
end

defmodule Ket.Ops.Integrations.Backfill do
  @moduledoc "Op `integrations.backfill` (12 §2.4)."
  alias Ket.Integrations
  alias Ket.Ops.Integrations.{RunView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsBackfillInput",
      type: :object,
      properties:
        Map.merge(Schemas.scope_properties(), %{
          id: Schemas.id(),
          from: %Schema{
            type: :string,
            format: :"date-time",
            description: "start of the history to import"
          },
          to: %Schema{type: :string, format: :"date-time", description: "end (default: now)"},
          signals: %Schema{
            type: :array,
            items: %Schema{type: :string, enum: ~w(events users traces logs metrics)},
            description:
              "observability kinds and Ket peers: the signals to backfill (default: every signal the kind backfills)"
          }
        }),
      required: [:org_id, :id, :from],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "integrations.backfill",
    summary: "Backfill an integration's history",
    description: """
    Starts a backfill run of an install whose kind imports data: the history between from and to (default now),
    independent of the saved cursor; imported rows dedupe against what is already stored. One backfill per
    install at a time (conflict otherwise; for PostHog no sync either); live polls go on meanwhile. The same from/to
    resumes an unfinished backfill; cancel it with integrations.cancel_run.
    """,
    permission: "integrations:write",
    scope: :org,
    input: Input,
    output: RunView,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/backfill"},
    risk: :write,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          project_id: Schemas.ids().project_id,
          id: "posthog",
          from: "2026-09-01T00:00:00Z"
        },
        output:
          Schemas.run_example(%{
            kind: "backfill",
            status: "running",
            params: %{"from" => "2026-09-01T00:00:00Z", "to" => nil},
            stats: %{},
            finished_at: nil
          }),
        note: "import three months"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    params = %{
      "from" => input.from && DateTime.to_iso8601(input.from),
      "to" => input.to && DateTime.to_iso8601(input.to)
    }

    params = if input.signals, do: Map.put(params, "signals", input.signals), else: params

    with :ok <- order(input.from, input.to),
         {:ok, run} <-
           Integrations.start_run(
             opts[:target],
             input.id,
             :backfill,
             params,
             Schemas.created_by(actor)
           ),
         do: {:ok, Schemas.run(run), %{run: [nil, run.id]}}
  end

  defp order(from, to) when not is_nil(from) and not is_nil(to) do
    if DateTime.compare(from, to) == :lt,
      do: :ok,
      else: {:error, Ket.Error.new(:invalid_input, "from must be before to")}
  end

  defp order(_from, _to), do: :ok
end

defmodule Ket.Ops.Integrations.CancelRun do
  @moduledoc "Op `integrations.cancel_run` (12 §2.4)."
  alias Ket.Integrations
  alias Ket.Ops.Integrations.{RunView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsCancelRunInput",
      type: :object,
      properties:
        Map.put(Schemas.scope_properties(), :run_id, %Schema{
          type: :string,
          description: "`isr_...`"
        }),
      required: [:org_id, :run_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "integrations.cancel_run",
    summary: "Cancel an integration run",
    description: """
    Cancels a running sync or backfill run: its job stops and the run is marked cancelled; rows already imported
    stay. A run that already finished is a conflict.
    """,
    permission: "integrations:write",
    scope: :org,
    input: Input,
    output: RunView,
    http: {:post, "/api/v1/orgs/:org_id/integrations/runs/:run_id/cancel"},
    risk: :write,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, run_id: Schemas.ids().run_id},
        output: Schemas.run_example(%{status: "cancelled"}),
        note: "stop a backfill"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, run} <- Integrations.cancel_run(opts[:target], input.run_id),
         do: {:ok, Schemas.run(run), %{status: ["running", "cancelled"]}}
  end
end

defmodule Ket.Ops.Integrations.Runs do
  @moduledoc "Op `integration_runs.list` (12 §2.4)."
  alias Ket.Integrations
  alias Ket.Ops.Integrations.{RunView, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationRunsListInput",
      type: :object,
      properties:
        Schemas.scope_properties()
        |> Map.merge(Page.input())
        |> Map.merge(%{
          id: Schemas.id(),
          kind: %Schema{type: :string, enum: ["health", "sync", "backfill", "test"]}
        }),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationRunsListOutput",
      type: :object,
      properties: %{runs: %Schema{type: :array, items: RunView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "integration_runs.list",
    summary: "List an integration's runs",
    description: """
    The runs of one install, newest first: health checks, tests, sync and backfill imports, with status (running,
    ok, partial, error, cancelled), stats (rows read, written, deduped, skipped, pages, rate-limit waits) and the
    error. Filter by kind; paged with limit/after. Health runs and scheduled polls are kept 2 days, the others 30.
    """,
    permission: "integrations:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/:id/runs"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          project_id: Schemas.ids().project_id,
          id: "posthog",
          kind: "sync"
        },
        output: %{runs: [Schemas.run_example()], next: nil},
        note: "recent imports"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    kind = input.kind && String.to_existing_atom(input.kind)

    with {:ok, {runs, next}} <-
           Integrations.runs(opts[:target], input.id, Page.opts(input) ++ [kind: kind]),
         do: {:ok, %{runs: Enum.map(runs, &Schemas.run/1), next: next}}
  end
end

defmodule Ket.Ops.Integrations.Query do
  @moduledoc "Op `integrations.query` (12 §2.4, §7.2)."
  alias Ket.Integrations
  alias Ket.Ops.Integrations.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsQueryInput",
      type: :object,
      properties:
        Map.merge(Schemas.scope_properties(), %{
          id: Schemas.id(),
          query: %Schema{
            type: :object,
            additionalProperties: true,
            description:
              "the kind's query shape, e.g. {op: \"query_range\", query, start, end, step}, or a normalized query of an observability kind: {shape: trace_get | trace_search | log_search | metric_range | labels, ...}"
          }
        }),
      required: [:org_id, :id, :query],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsQueryOutput",
      type: :object,
      properties: %{result: %Schema{type: :object, additionalProperties: true}}
    })
  end

  use Ket.Op,
    name: "integrations.query",
    summary: "Query an integration data source",
    description: """
    Runs a query through an install whose kind is a data source (integrations.kinds `queries`), in env_id when
    given, with the kind's limits (rows, lines, traces) and the egress guard. The result is the kind's own shape.
    Observability kinds (jaeger, zipkin, tempo, loki, prometheus, openobserve, signoz, uptrace, hyperdx,
    otel_clickhouse, elastic_apm, datadog, honeycomb, newrelic, axiom, grafana_cloud, dynatrace, betterstack) also answer normalized queries: `shape` plus its
    fields (trace_get: trace_id; trace_search: service, span_name, status, min/max_duration_ms, attributes;
    log_search: contains, regex, min_severity, trace_id, services; metric_range: name, aggregation, matchers, by,
    step_s; labels: signal, name; from_ms/to_ms default the last hour).
    Upstream failures are connector_error with the upstream message (credentials masked).
    """,
    permission: "integrations:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/query"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          project_id: Schemas.ids().project_id,
          id: "prometheus",
          query: %{"op" => "query", "query" => "up"}
        },
        output: %{
          result: %{
            "result_type" => "vector",
            "series" => [%{"labels" => %{"job" => "api"}, "points" => [[1_767_225_600, 1.0]]}],
            "truncated" => false,
            "warnings" => []
          }
        },
        note: "an instant query"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, result} <- Integrations.query(opts[:target], input.id, input.query),
         do: {:ok, %{result: result}}
  end
end

defmodule Ket.Ops.Integrations.RotateInboundSecret do
  @moduledoc "Op `integrations.rotate_inbound_secret` (12 §2.4)."
  alias Ket.Integrations
  alias Ket.Ops.Integrations.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsRotateInboundSecretInput",
      type: :object,
      properties:
        Map.merge(Schemas.scope_properties(), %{
          id: Schemas.id(),
          secret: %Schema{
            type: :string,
            minLength: 16,
            maxLength: 512,
            description:
              "the new secret when the other tool generates it (default: a new random one)"
          }
        }),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsRotateInboundSecretOutput",
      type: :object,
      properties: %{
        url: %Schema{type: :string},
        scheme: %Schema{type: :string},
        secret: %Schema{type: :string, description: "the new signing secret, shown once"},
        previous_expires_at: %Schema{
          type: :string,
          format: :"date-time",
          description: "the old secret is accepted until then"
        }
      }
    })
  end

  use Ket.Op,
    name: "integrations.rotate_inbound_secret",
    summary: "Rotate an integration's inbound secret",
    description: """
    Gives the install's inbound endpoint a new signing secret (or bearer token) and returns it once; the previous
    one is still accepted for 24 hours, so the other tool can be updated without dropping requests. Only for kinds
    that receive.
    """,
    permission: "integrations:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/inbound/rotate"},
    risk: :write,
    toolset: :integrations,
    confirm: :always,
    sensitive_inputs: [:secret],
    secret_output: true,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org_id, id: "grafana-alerts"},
        output: %{
          url: "https://ket.example.com/i/v1/hooks/whk_01h455vb4pex5vsknk084sn02q",
          scheme: "grafana",
          secret: "whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw",
          previous_expires_at: "2026-12-02T10:00:00Z"
        },
        note: "after a leak"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with :ok <- Schemas.org_admin(actor, target),
         {:ok, e} <- Integrations.rotate_inbound_secret(target, input.id, input.secret) do
      {:ok,
       %{
         url: Ket.Webhooks.incoming_url(e),
         scheme: to_string(e.scheme),
         secret: e.secret,
         previous_expires_at: e.previous_expires_at
       }, %{inbound_secret: [nil, "rotated"]}}
    end
  end
end

defmodule Ket.Ops.Integrations.Notify do
  @moduledoc "Op `integrations.notify` (12 §2.5): the REST twin of the scripts' `utils.notify`."
  alias Ket.Integrations
  alias Ket.Ops.Integrations.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsNotifyInput",
      type: :object,
      properties:
        Map.merge(Schemas.scope_properties(), %{
          id: Schemas.id(),
          title: %Schema{type: :string, minLength: 1, maxLength: 500},
          text: %Schema{type: :string, maxLength: 16_000},
          severity: %Schema{
            type: :string,
            enum: ["critical", "error", "warning", "info"],
            description: "default info"
          },
          url: %Schema{type: :string, maxLength: 2048, description: "a link the message carries"},
          dedup_key: %Schema{
            type: :string,
            maxLength: 255,
            description: "groups repeats where the channel supports it"
          }
        }),
      required: [:org_id, :id, :title, :text],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "IntegrationsNotifyOutput",
      type: :object,
      properties: %{
        ok: %Schema{type: :boolean},
        error: %Schema{type: :string, nullable: true}
      }
    })
  end

  use Ket.Op,
    name: "integrations.notify",
    summary: "Send a notification",
    description: """
    Sends one message (title, text, severity, optional link and dedup key) through a notification_channel
    integration visible from the scope (Discord, Slack, Teams, email, webhook, PagerDuty, ntfy, Gotify, Matrix,
    Mattermost, Telegram, Grafana IRM, Alertmanager, a script job), as scripts do with utils.notify. A failed send is a
    successful call with ok false and the error (credentials masked).
    """,
    permission: "integrations:write",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/notify"},
    risk: :egress,
    toolset: :integrations,
    examples: [
      %{
        input: %{
          org_id: Schemas.ids().org_id,
          project_id: Schemas.ids().project_id,
          id: "ops-slack",
          title: "Deploy finished",
          text: "checkout v42 is live",
          severity: "info"
        },
        output: %{ok: true, error: nil},
        note: "tell the team"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    msg = %{
      title: input.title,
      text: input.text,
      severity: input.severity || "info",
      url: input.url,
      dedup_key: input.dedup_key,
      action: :trigger,
      data: %{"type" => "notify", "title" => input.title, "text" => input.text}
    }

    case Integrations.deliver(opts[:target], input.id, msg) do
      :ok ->
        {:ok, %{ok: true, error: nil}, %{notified: [nil, input.id]}}

      {:error, %Ket.Error{code: c} = e} when c in [:not_found, :forbidden, :invalid_input] ->
        {:error, e}

      {:error, %Ket.Error{message: m}} ->
        {:ok, %{ok: false, error: m}, %{notified: [nil, input.id]}}
    end
  end
end
