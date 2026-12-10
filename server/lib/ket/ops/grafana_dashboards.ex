defmodule Ket.Ops.GrafanaDashboards.View do
  @moduledoc false
  # the shapes shared by the grafana_dashboards.* Ops (26 §17)
  require OpenApiSpex
  alias Ket.Grafana
  alias Ket.Grafana.Dashboard
  alias Ket.Integrations
  alias OpenApiSpex.Schema

  @env "env_01h455vb4pex5vsknk084sn02q"
  @int "int_01h455vb4pex5vsknk084sn02q"
  @gfd "gfd_01h455vb4pex5vsknk084sn02q"

  OpenApiSpex.schema(%{
    title: "GrafanaDashboard",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`gfd_` id"},
      integration_id: %Schema{type: :string},
      env_id: %Schema{type: :string},
      key: %Schema{
        type: :string,
        description:
          "fleet, node, containers, gpus, runtime-<name>, requests, logs, ai, scripts, ket-self"
      },
      title: %Schema{type: :string},
      uid: %Schema{type: :string, description: "where Ket pushes it (<uid>-ket after a copy)"},
      folder_uid: %Schema{type: :string, nullable: true},
      url: %Schema{type: :string, nullable: true, description: "the path in Grafana"},
      state: %Schema{type: :string, enum: Dashboard.states()},
      policy: %Schema{type: :string, enum: Dashboard.policies()},
      last_pushed_version: %Schema{type: :integer, nullable: true},
      grafana_version: %Schema{type: :integer, nullable: true},
      last_pushed_at: %Schema{type: :string, format: :"date-time", nullable: true},
      checked_at: %Schema{type: :string, format: :"date-time", nullable: true},
      drift: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description:
          "the last drift: detected_at, pushed_version, grafana_version, resolution (overwritten, kept, copied), original_uid, changes [{path, ket, grafana}]"
      },
      last_error: %Schema{type: :string, nullable: true},
      created_by: %Schema{type: :string, nullable: true},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def render(%Dashboard{} = d),
    do:
      d
      |> Map.from_struct()
      |> Map.take(
        ~w(id integration_id env_id key title uid folder_uid url state policy last_pushed_version
        grafana_version last_pushed_at checked_at drift last_error created_by inserted_at updated_at)a
      )

  @doc false
  def example(overrides \\ %{}),
    do:
      Map.merge(
        %{
          id: @gfd,
          integration_id: @int,
          env_id: @env,
          key: "fleet",
          title: "Ket · Nodes: fleet",
          uid: "ket-3f2a9c1d0e-fleet",
          folder_uid: "ket",
          url: "/d/ket-3f2a9c1d0e-fleet/ket-nodes-fleet",
          state: "synced",
          policy: "overwrite",
          last_pushed_version: 3,
          grafana_version: 3,
          last_pushed_at: "2026-12-10T10:00:00Z",
          checked_at: "2026-12-10T11:11:00Z",
          drift: nil,
          last_error: nil,
          created_by: "member:mem_01h455vb4pex5vsknk084sn02q",
          inserted_at: "2026-12-09T10:00:00Z",
          updated_at: "2026-12-10T11:11:00Z"
        },
        overrides
      )

  @doc false
  def ids, do: %{env_id: @env, id: @gfd}

  @doc false
  def integration,
    do: %Schema{
      type: :string,
      description: "the grafana install (name or `int_` id) with the dashboard_sink capability"
    }

  @doc false
  def env_id, do: %Schema{type: :string, description: "Environment id (`env_...`)"}

  @doc false
  def result_schema,
    do: %Schema{
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        key: %Schema{type: :string},
        uid: %Schema{type: :string},
        state: %Schema{type: :string},
        action: %Schema{
          type: :string,
          enum: ~w(pushed copied unchanged throttled detached skipped error),
          description: "what the sync did"
        },
        error: %Schema{type: :string, nullable: true}
      }
    }

  @doc false
  def result_example(overrides \\ %{}),
    do:
      Map.merge(
        %{
          id: @gfd,
          key: "fleet",
          uid: "ket-3f2a9c1d0e-fleet",
          state: "synced",
          action: "pushed",
          error: nil
        },
        overrides
      )

  @doc false
  def created_by(%Ket.Actor{kind: kind, id: id}), do: "#{kind}:#{id}"

  @doc false
  # the install of a dashboard row, resolved for its env; nil when it is gone
  def install_of(target, %Dashboard{integration_id: id}) do
    case Integrations.get(target, id) do
      {:ok, _} -> Grafana.install(target, id)
      error -> error
    end
  end
end

defmodule Ket.Ops.GrafanaDashboards.List do
  @moduledoc "Op `grafana_dashboards.list` (26 §17.3): an environment's generated Grafana dashboards."

  alias Ket.Grafana
  alias Ket.Grafana.Dashboard
  alias Ket.Ops.GrafanaDashboards.View
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.GrafanaDashboards.View

    OpenApiSpex.schema(%{
      title: "GrafanaDashboardsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: View.env_id(),
          integration: %Schema{
            type: :string,
            description: "only this install's (name or `int_` id)"
          },
          state: %Schema{type: :string, enum: Dashboard.states()}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.GrafanaDashboards.View

    OpenApiSpex.schema(%{
      title: "GrafanaDashboardsListOutput",
      type: :object,
      properties: %{dashboards: %Schema{type: :array, items: View}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "grafana_dashboards.list",
    summary: "List the generated Grafana dashboards",
    description: """
    Lists the Grafana dashboards Ket generated for this environment and keeps in sync, by key, paged with
    limit/after, optionally of one grafana install or in one state: synced, drifted (edited in Grafana; with the
    copy policy Ket now pushes to <uid>-ket), detached (no more pushes), pending or error (last_error). drift holds
    the changed paths of the last edit found in Grafana.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/grafana_dashboards"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{env_id: View.ids().env_id},
        output: %{dashboards: [View.example()], next: nil},
        note: "one dashboard"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, int_id} <- integration_id(target, input.integration),
         {:ok, {rows, next}} <-
           Grafana.list(
             target.env_id,
             Page.opts(input) ++ [integration_id: int_id, state: input.state]
           ) do
      {:ok, %{dashboards: Enum.map(rows, &View.render/1), next: next}}
    end
  end

  defp integration_id(_target, nil), do: {:ok, nil}

  defp integration_id(target, ref) do
    with {:ok, i} <- Ket.Integrations.get(target, ref), do: {:ok, i.id}
  end
end

defmodule Ket.Ops.GrafanaDashboards.Get do
  @moduledoc "Op `grafana_dashboards.get` (26 §17.3)."

  alias Ket.Grafana
  alias Ket.Ops.GrafanaDashboards.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.GrafanaDashboards.View

    OpenApiSpex.schema(%{
      title: "GrafanaDashboardsGetInput",
      type: :object,
      properties: %{env_id: View.env_id(), id: %Schema{type: :string, description: "`gfd_` id"}},
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "grafana_dashboards.get",
    summary: "Get a generated Grafana dashboard",
    description: """
    One generated Grafana dashboard of this environment: key, uid, folder, state, drift policy, the versions Ket
    pushed and Grafana last had, and the last drift with its changed paths (path, ket, grafana).
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: View,
    http: {:get, "/api/v1/environments/:env_id/grafana_dashboards/:id"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: View.ids(),
        output:
          View.example(%{
            state: "drifted",
            policy: "copy",
            uid: "ket-3f2a9c1d0e-fleet-ket",
            drift: %{
              "detected_at" => "2026-12-10T11:11:00Z",
              "pushed_version" => 3,
              "grafana_version" => 4,
              "resolution" => "copied",
              "original_uid" => "ket-3f2a9c1d0e-fleet",
              "changes" => [%{"path" => "refresh", "ket" => "10s", "grafana" => "1m"}]
            }
          }),
        note: "edited in Grafana; Ket pushes to a copy"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Grafana.get(opts[:target].env_id, input.id), do: {:ok, View.render(d)}
  end
end

defmodule Ket.Ops.GrafanaDashboards.Preview do
  @moduledoc "Op `grafana_dashboards.preview` (26 §17.2)."

  alias Ket.Grafana
  alias Ket.Ops.GrafanaDashboards.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.GrafanaDashboards.View

    OpenApiSpex.schema(%{
      title: "GrafanaDashboardsPreviewInput",
      type: :object,
      properties: %{env_id: View.env_id(), integration: View.integration()},
      required: [:env_id, :integration],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GrafanaDashboardsPreviewOutput",
      type: :object,
      properties: %{
        dashboards: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              key: %Schema{type: :string},
              title: %Schema{type: :string},
              uid: %Schema{type: :string},
              exists: %Schema{type: :boolean},
              state: %Schema{type: :string, nullable: true}
            }
          }
        },
        product_metrics: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              name: %Schema{type: :string},
              source: %Schema{type: :string},
              measure: %Schema{type: :string},
              labels: %Schema{type: :array, items: %Schema{type: :string}},
              interval_s: %Schema{type: :integer},
              max_series: %Schema{type: :integer},
              store: %Schema{type: :boolean},
              description: %Schema{type: :string},
              family: %Schema{type: :string},
              exists: %Schema{type: :boolean},
              estimate: %Schema{type: :integer, description: "series it may export at most"}
            }
          }
        },
        env_series: %Schema{
          type: :integer,
          description: "series the enabled product metrics may export now"
        },
        env_cap: %Schema{type: :integer, description: "the env cap (obs_api product_series)"}
      }
    })
  end

  use Ket.Op,
    name: "grafana_dashboards.preview",
    summary: "Preview the Grafana dashboards Ket would generate",
    description: """
    Lists the Grafana dashboards grafana_dashboards.generate creates for this environment on a grafana install
    (fleet, node, containers, gpus, one per language runtime in use, requests, logs, ai, scripts, ket-self) with
    their uids and whether they exist, and the product metrics the ai and scripts dashboards read: each with its
    exported family, whether it exists and its series estimate, against the env's product series cap.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/grafana_dashboards/preview"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{env_id: View.ids().env_id, integration: "grafana"},
        output: %{
          dashboards: [
            %{
              key: "fleet",
              title: "Ket · Nodes: fleet",
              uid: "ket-3f2a9c1d0e-fleet",
              exists: false,
              state: nil
            }
          ],
          product_metrics: [
            %{
              name: "ai_requests",
              source: "ai",
              measure: "requests",
              labels: ["model", "provider", "alias", "status_class"],
              interval_s: 60,
              max_series: 200,
              store: true,
              description: "For the Ket Grafana dashboards",
              family: "ket_ai_requests",
              exists: false,
              estimate: 201
            }
          ],
          env_series: 0,
          env_cap: 20_000
        },
        note: "before the first generate"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, inst} <- Grafana.install(target, input.integration),
         do: {:ok, Grafana.preview(inst, target.env)}
  end
end

defmodule Ket.Ops.GrafanaDashboards.Generate do
  @moduledoc "Op `grafana_dashboards.generate` (26 §17.2)."

  alias Ket.Grafana
  alias Ket.Ops.GrafanaDashboards.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.GrafanaDashboards.View

    OpenApiSpex.schema(%{
      title: "GrafanaDashboardsGenerateInput",
      type: :object,
      properties: %{
        env_id: View.env_id(),
        integration: View.integration(),
        keys: %Schema{
          type: :array,
          items: %Schema{type: :string},
          maxItems: 50,
          description: "only these dashboards (keys from grafana_dashboards.preview); default all"
        },
        create_metrics: %Schema{
          type: :boolean,
          description:
            "also create the missing product metrics the ai and scripts dashboards read"
        }
      },
      required: [:env_id, :integration],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.GrafanaDashboards.View

    OpenApiSpex.schema(%{
      title: "GrafanaDashboardsGenerateOutput",
      type: :object,
      properties: %{
        created: %Schema{type: :integer, description: "dashboards added"},
        metrics_created: %Schema{type: :array, items: %Schema{type: :string}},
        results: %Schema{type: :array, items: View.result_schema()}
      }
    })
  end

  use Ket.Op,
    name: "grafana_dashboards.generate",
    summary: "Generate Grafana dashboards and push them",
    description: """
    Adds the generated Grafana dashboards of this environment to a grafana install (all, or keys) and pushes them
    into the install's folder (created when missing): fleet, node, containers, gpus, runtimes in use, requests,
    logs, ai, scripts, ket-self, over the Ket data sources (run grafana_dashboards.provision_datasources first).
    With create_metrics the missing product metrics of the ai and scripts dashboards are created, within the
    env's series cap. Existing dashboards are synced. At most 50 per install.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/grafana_dashboards/generate"},
    risk: :write,
    toolset: :integrations,
    examples: [
      %{
        input: %{env_id: View.ids().env_id, integration: "grafana", create_metrics: true},
        output: %{
          created: 10,
          metrics_created: ["ai_requests", "script_invocations"],
          results: [View.result_example()]
        },
        note: "the first generate"
      }
    ]

  @impl true
  # Grafana is called outside the transaction; run/3 reports it
  def prepare(actor, input, opts) do
    with {:ok, r} <- generate(actor, input, opts), do: {:ok, Keyword.put(opts, :done, r)}
  end

  @impl true
  def run(actor, input, opts) do
    case opts[:done] do
      nil -> generate(actor, input, opts)
      r -> {:ok, r}
    end
  end

  defp generate(actor, input, opts) do
    target = opts[:target]

    with {:ok, inst} <- Grafana.install(target, input.integration) do
      Grafana.generate(
        inst,
        target.env,
        %{keys: input.keys, create_metrics: input.create_metrics},
        View.created_by(actor)
      )
    end
  end
end

defmodule Ket.Ops.GrafanaDashboards.Sync do
  @moduledoc "Op `grafana_dashboards.sync` (26 §17.3)."

  alias Ket.Grafana
  alias Ket.Ops.GrafanaDashboards.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.GrafanaDashboards.View

    OpenApiSpex.schema(%{
      title: "GrafanaDashboardsSyncInput",
      type: :object,
      properties: %{
        env_id: View.env_id(),
        integration: View.integration(),
        id: %Schema{
          type: :string,
          description: "only this dashboard (`gfd_`); also re-attaches a detached one"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.GrafanaDashboards.View

    OpenApiSpex.schema(%{
      title: "GrafanaDashboardsSyncOutput",
      type: :object,
      properties: %{results: %Schema{type: :array, items: View.result_schema()}}
    })
  end

  use Ket.Op,
    name: "grafana_dashboards.sync",
    summary: "Sync the generated Grafana dashboards now",
    description: """
    Regenerates the environment's Grafana dashboards of a grafana install (integration) or one dashboard (id)
    and pushes those that changed, as the hourly sync does. A dashboard edited in Grafana since Ket's last push is
    handled by its policy: overwrite pushes, keep_theirs detaches, copy pushes to <uid>-ket. Syncing one detached
    dashboard by id attaches it again. Each result says what happened (pushed, copied, unchanged, detached,
    skipped, error).
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/grafana_dashboards/sync"},
    risk: :write,
    toolset: :integrations,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: View.ids().env_id, integration: "grafana"},
        output: %{results: [View.result_example(%{action: "unchanged"})]},
        note: "nothing changed"
      }
    ]

  @impl true
  # Grafana is called outside the transaction; run/3 reports it
  def prepare(_actor, input, opts) do
    with {:ok, r} <- sync(input, opts), do: {:ok, Keyword.put(opts, :done, r)}
  end

  @impl true
  def run(_actor, input, opts) do
    case opts[:done] do
      nil -> sync(input, opts)
      r -> {:ok, r}
    end
  end

  defp sync(input, opts) do
    target = opts[:target]

    with {:ok, inst, only} <- what(target, input),
         {:ok, results} <-
           Grafana.sync(inst, target.env, force: true, only: only) do
      {:ok, %{results: results}}
    end
  end

  defp what(target, %{id: id}) when is_binary(id) do
    with {:ok, d} <- Grafana.get(target.env_id, id),
         {:ok, inst} <- View.install_of(target, d),
         {:ok, _} <- reattach(d),
         do: {:ok, inst, d.id}
  end

  defp what(target, %{integration: ref}) when is_binary(ref) do
    with {:ok, inst} <- Grafana.install(target, ref), do: {:ok, inst, nil}
  end

  defp what(_target, _input),
    do: {:error, Ket.Error.new(:invalid_input, "give integration or id")}

  defp reattach(%{state: "detached"} = d), do: Grafana.update(d, %{policy: attach_policy(d)})
  defp reattach(d), do: {:ok, d}

  defp attach_policy(%{policy: "keep_theirs"}), do: "overwrite"
  defp attach_policy(%{policy: p}), do: p
end

defmodule Ket.Ops.GrafanaDashboards.Update do
  @moduledoc "Op `grafana_dashboards.update` (26 §17.3)."

  alias Ket.Grafana
  alias Ket.Grafana.Dashboard
  alias Ket.Ops.GrafanaDashboards.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Grafana.Dashboard
    alias Ket.Ops.GrafanaDashboards.View

    OpenApiSpex.schema(%{
      title: "GrafanaDashboardsUpdateInput",
      type: :object,
      properties: %{
        env_id: View.env_id(),
        id: %Schema{type: :string, description: "`gfd_` id"},
        policy: %Schema{type: :string, enum: Dashboard.policies()}
      },
      required: [:env_id, :id, :policy],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "grafana_dashboards.update",
    summary: "Set a generated Grafana dashboard's drift policy",
    description: """
    Sets what happens when a generated Grafana dashboard was edited in Grafana: overwrite (push Ket's version;
    Grafana's history keeps the edit), keep_theirs (detach it) or copy (push Ket's version to <uid>-ket and leave
    theirs). Setting overwrite or copy on a detached dashboard attaches it again for the next sync.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: View,
    http: {:patch, "/api/v1/environments/:env_id/grafana_dashboards/:id"},
    risk: :write,
    toolset: :integrations,
    idempotent: true,
    examples: [
      %{
        input: Map.put(View.ids(), :policy, "copy"),
        output: View.example(%{policy: "copy"}),
        note: "keep edits made in Grafana"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, %Dashboard{} = d} <- Grafana.get(opts[:target].env_id, input.id),
         {:ok, u} <- Grafana.update(d, %{policy: input.policy}) do
      {:ok, View.render(u), %{policy: [d.policy, u.policy]}}
    end
  end
end

defmodule Ket.Ops.GrafanaDashboards.Detach do
  @moduledoc "Op `grafana_dashboards.detach` (26 §17.3)."

  alias Ket.Grafana
  alias Ket.Ops.GrafanaDashboards.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.GrafanaDashboards.View

    OpenApiSpex.schema(%{
      title: "GrafanaDashboardsDetachInput",
      type: :object,
      properties: %{env_id: View.env_id(), id: %Schema{type: :string, description: "`gfd_` id"}},
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "grafana_dashboards.detach",
    summary: "Stop syncing a generated Grafana dashboard",
    description: """
    Detaches a generated Grafana dashboard: Ket stops pushing it and the copy in Grafana stays as it is. Attach it
    again with grafana_dashboards.sync (id) or by setting its policy to overwrite or copy.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: View,
    http: {:post, "/api/v1/environments/:env_id/grafana_dashboards/:id/detach"},
    risk: :write,
    toolset: :integrations,
    idempotent: true,
    examples: [
      %{
        input: View.ids(),
        output: View.example(%{state: "detached"}),
        note: "hand it over to Grafana"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, d} <- Grafana.get(opts[:target].env_id, input.id),
         {:ok, u} <- Grafana.detach(d) do
      {:ok, View.render(u), %{state: [d.state, u.state]}}
    end
  end
end

defmodule Ket.Ops.GrafanaDashboards.Delete do
  @moduledoc "Op `grafana_dashboards.delete` (26 §17.3)."

  alias Ket.Grafana
  alias Ket.Ops.GrafanaDashboards.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.GrafanaDashboards.View

    OpenApiSpex.schema(%{
      title: "GrafanaDashboardsDeleteInput",
      type: :object,
      properties: %{
        env_id: View.env_id(),
        id: %Schema{type: :string, description: "`gfd_` id"},
        keep_in_grafana: %Schema{
          type: :boolean,
          description: "true: only forget it in Ket and leave the dashboard in Grafana"
        }
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "grafana_dashboards.delete",
    summary: "Delete a generated Grafana dashboard",
    description: """
    Removes a generated Grafana dashboard: from Grafana (already gone is fine) and from Ket, or with
    keep_in_grafana only from Ket. A later grafana_dashboards.generate adds it again.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: View,
    http: {:delete, "/api/v1/environments/:env_id/grafana_dashboards/:id"},
    risk: :destructive,
    toolset: :integrations,
    examples: [%{input: View.ids(), output: View.example(), note: "removed from Grafana and Ket"}]

  @impl true
  # Grafana is called outside the transaction; run/3 reports it
  def prepare(_actor, input, opts) do
    with {:ok, d} <- delete(input, opts), do: {:ok, Keyword.put(opts, :done, d)}
  end

  @impl true
  def run(_actor, input, opts) do
    case opts[:done] do
      nil -> delete(input, opts)
      d -> {:ok, d}
    end
  end

  defp delete(input, opts) do
    target = opts[:target]

    with {:ok, d} <- Grafana.get(target.env_id, input.id) do
      inst =
        case View.install_of(target, d) do
          {:ok, inst} -> inst
          _ -> nil
        end

      with {:ok, gone} <- Grafana.delete(inst, d, input.keep_in_grafana == true),
           do: {:ok, View.render(gone)}
    end
  end
end

defmodule Ket.Ops.GrafanaDashboards.ProvisionDatasources do
  @moduledoc "Op `grafana_dashboards.provision_datasources` (26 §17.1)."

  alias Ket.Grafana
  alias Ket.Ops.GrafanaDashboards.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.GrafanaDashboards.View

    OpenApiSpex.schema(%{
      title: "GrafanaDashboardsProvisionInput",
      type: :object,
      properties: %{env_id: View.env_id(), integration: View.integration()},
      required: [:env_id, :integration],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "GrafanaDashboardsProvisionOutput",
      type: :object,
      properties: %{
        datasources: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              uid: %Schema{type: :string},
              name: %Schema{type: :string},
              type: %Schema{type: :string},
              action: %Schema{type: :string, enum: ["created", "updated"]}
            }
          }
        },
        key_id: %Schema{type: :string, description: "the read key minted for them (never shown)"},
        url: %Schema{type: :string, description: "Ket's query API base the data sources use"}
      }
    })
  end

  use Ket.Op,
    name: "grafana_dashboards.provision_datasources",
    summary: "Create Ket's data sources in Grafana",
    description: """
    Creates or updates, through the Grafana API of a grafana install, the environment's Ket Prometheus, Ket Loki
    and Ket Tempo data sources (uids ket-prom-<env>, ket-loki-<env>, ket-tempo-<env>) pointing at Ket's query
    APIs, linked trace to logs and trace to metrics, with a newly minted read key (a service account token with
    analytics:read on the env and the obs surface only) that only Grafana sees; the install's previous key for the
    env is revoked. The Grafana token needs Admin.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/grafana_dashboards/datasources"},
    risk: :write,
    toolset: :integrations,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: View.ids().env_id, integration: "grafana"},
        output: %{
          datasources: [
            %{
              uid: "ket-prom-env_01h455vb4pex5vsknk084sn02q",
              name: "Ket Prometheus app/prod",
              type: "prometheus",
              action: "created"
            }
          ],
          key_id: "key_01h455vb4pex5vsknk084sn02q",
          url: "https://ket.example.com/obs/v1/e/env_01h455vb4pex5vsknk084sn02q"
        },
        note: "first provisioning"
      }
    ]

  @impl true
  # Grafana is called outside the transaction; run/3 reports it
  def prepare(actor, input, opts) do
    with {:ok, r} <- provision(actor, input, opts), do: {:ok, Keyword.put(opts, :done, r)}
  end

  @impl true
  def run(actor, input, opts) do
    case opts[:done] do
      nil -> provision(actor, input, opts)
      r -> {:ok, r}
    end
  end

  defp provision(actor, input, opts) do
    target = opts[:target]

    # the minted key reads analytics: the caller must hold it and may mint keys (the keys.create ceiling)
    with :ok <- may_mint(actor, target),
         {:ok, inst} <- Grafana.install(target, input.integration),
         do: Grafana.provision_datasources(inst, target.env, View.created_by(actor))
  end

  defp may_mint(actor, target) do
    case Enum.reject(~w(analytics:read keys:write), &Ket.Authz.can?(actor, &1, target)) do
      [] -> :ok
      missing -> {:error, Ket.Error.new(:forbidden, "missing #{Enum.join(missing, ", ")}")}
    end
  end
end
