defmodule Ket.Ops.Reports.Report do
  @moduledoc false
  # the scheduled report (`rpt_`), its runs (`rpr_`) and the shared schemas of `reports.*` (02 §10.9, §15)
  require OpenApiSpex
  alias Ket.Insights.{ReportRun, Reports}
  alias Ket.Ops.Dashboards.Dashboard
  alias Ket.Ops.Reports.Runner
  alias Ket.Tenancy
  alias OpenApiSpex.Schema

  @doc false
  def env_schema, do: %Schema{type: :string, description: "Environment id (`env_...`)"}
  @doc false
  def id_schema, do: %Schema{type: :string, description: "`rpt_` id"}
  @doc false
  def run_id_schema, do: %Schema{type: :string, description: "`rpr_` id"}

  @doc false
  def source_schema,
    do: %Schema{
      type: :object,
      additionalProperties: true,
      description:
        ~s|what the report freezes: {"dashboard": "dsh_…"} or {"insights": ["ins_…", …]} (≤ 24)|
    }

  @doc false
  def schedule_schema,
    do: %Schema{
      type: :object,
      additionalProperties: true,
      description:
        ~s(cron in a timezone: {"cron": "0 8 * * 1", "timezone"?: IANA name, default the project's})
    }

  @doc false
  def params_schema,
    do: %Schema{
      type: :object,
      additionalProperties: true,
      description: """
      frozen variables: "range" (1h, 24h, 7d, 30d, 90d, ending at the run) or "window" (day, week, month, year:
      the previous complete one in the timezone), "interval", "filters" (list), "params" (SQL params by name)
      """
    }

  @doc false
  def delivery_schema,
    do: %Schema{
      type: :array,
      maxItems: 10,
      items: %Schema{type: :object, additionalProperties: true},
      description: """
      where each run is sent: {"kind": "email", "to": ["mem_…" | address]}, {"kind": "slack", "secret": name,
      "channel"?} (the secret holds an incoming-webhook URL, or a bot token with channel), {"kind": "webhook",
      "whk": "whk_…"} or {"kind": "webhook", "url_secret": name, "signing_secret"?: name}
      """
    }

  @doc false
  def attachments_schema,
    do: %Schema{
      type: :object,
      nullable: true,
      additionalProperties: false,
      properties: %{
        inline_charts: %Schema{
          type: :boolean,
          description: "chart images in the message (default on)"
        },
        xlsx: %Schema{type: :boolean, description: "an XLSX file, a sheet per tile"},
        csv: %Schema{type: :boolean, description: "a zip of per-tile CSV files"},
        pdf: %Schema{type: :boolean, description: "a PDF (not available on this server yet)"}
      },
      description:
        "what each run sends beyond the text (email attaches, Slack with a bot token uploads, webhooks link); null = inline charts only"
    }

  @run_props %{
    id: %Schema{type: :string, description: "`rpr_` id"},
    report_id: %Schema{type: :string},
    env_id: %Schema{type: :string},
    trigger: %Schema{type: :string, enum: ["schedule", "manual"]},
    status: %Schema{type: :string, enum: ["running", "delivered", "failed"]},
    ran_at: %Schema{type: :string, format: :"date-time"},
    finished_at: %Schema{type: :string, format: :"date-time", nullable: true},
    window_from: %Schema{type: :string, format: :"date-time", nullable: true},
    window_to: %Schema{type: :string, format: :"date-time", nullable: true},
    summary: %Schema{type: :object, additionalProperties: true},
    narrative: %Schema{type: :string, nullable: true},
    narrative_status: %Schema{
      type: :string,
      nullable: true,
      enum: ["validated", "fallback", "unavailable", nil]
    },
    deliveries: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}},
    error: %Schema{type: :object, nullable: true, additionalProperties: true},
    shared: %Schema{type: :boolean, description: "a public link is live"},
    share_expires_at: %Schema{type: :string, format: :"date-time", nullable: true}
  }

  @doc false
  def run_props, do: @run_props

  @doc false
  def run_schema,
    do: %Schema{title: "ReportRun", type: :object, properties: @run_props}

  OpenApiSpex.schema(%{
    title: "Report",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`rpt_` id"},
      project_id: %Schema{type: :string},
      env_id: %Schema{type: :string},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      source: %Schema{type: :object, additionalProperties: true},
      schedule: %Schema{type: :object, additionalProperties: true},
      params: %Schema{type: :object, additionalProperties: true},
      delivery: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}},
      narrative: %Schema{type: :boolean},
      attachments: %Schema{type: :object, nullable: true, additionalProperties: true},
      enabled: %Schema{type: :boolean},
      created_by: %Schema{type: :string},
      next_run_at: %Schema{type: :string, format: :"date-time", nullable: true},
      last_run_at: %Schema{type: :string, format: :"date-time", nullable: true},
      last_run: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description: "the latest run (list and get)"
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @fields [
    :id,
    :project_id,
    :env_id,
    :name,
    :description,
    :source,
    :schedule,
    :params,
    :delivery,
    :narrative,
    :attachments,
    :enabled,
    :created_by,
    :next_run_at,
    :last_run_at
  ]

  @doc false
  def render(%Reports{} = r, last \\ nil),
    do:
      r
      |> Map.take(@fields)
      |> Map.merge(%{
        created_at: r.inserted_at,
        updated_at: r.updated_at,
        last_run: last && render_run(last)
      })

  @run_fields [
    :id,
    :report_id,
    :env_id,
    :trigger,
    :status,
    :ran_at,
    :finished_at,
    :window_from,
    :window_to,
    :summary,
    :narrative,
    :narrative_status,
    :deliveries,
    :error,
    :share_expires_at
  ]

  @doc false
  def render_run(%ReportRun{} = run) do
    live? =
      run.share_token_hash != nil and run.share_expires_at != nil and
        DateTime.compare(run.share_expires_at, DateTime.utc_now()) == :gt

    run |> Map.take(@run_fields) |> Map.put(:shared, live?)
  end

  @doc false
  def example(overrides \\ %{}),
    do:
      Map.merge(
        %{
          id: "rpt_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          name: "Weekly growth",
          description: "Monday review",
          source: %{"dashboard" => "dsh_01h455vb4pex5vsknk084sn02q"},
          schedule: %{"cron" => "0 8 * * 1", "timezone" => "Europe/Rome"},
          params: %{"window" => "week"},
          delivery: [%{"kind" => "email", "to" => ["mem_01h455vb4pex5vsknk084sn02q"]}],
          narrative: true,
          attachments: %{"inline_charts" => true, "xlsx" => true},
          enabled: true,
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          next_run_at: "2026-03-09T07:00:00.000000Z",
          last_run_at: "2026-03-02T07:00:00.000000Z",
          last_run: nil,
          created_at: "2026-03-01T10:00:00.000000Z",
          updated_at: "2026-03-01T10:00:00.000000Z"
        },
        overrides
      )

  @doc false
  def run_example(overrides \\ %{}),
    do:
      Map.merge(
        %{
          id: "rpr_01h455vb4pex5vsknk084sn02q",
          report_id: "rpt_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          trigger: "schedule",
          status: "delivered",
          ran_at: "2026-03-02T07:00:00.000000Z",
          finished_at: "2026-03-02T07:00:04.000000Z",
          window_from: "2026-02-22T23:00:00.000000Z",
          window_to: "2026-03-01T23:00:00.000000Z",
          summary: %{"tiles" => 4, "tile_errors" => 0, "facts" => 9},
          narrative: "Signups rose 12.5% to 1,240.",
          narrative_status: "validated",
          deliveries: [%{"kind" => "email", "target" => "mem_…", "status" => "sent"}],
          error: nil,
          shared: false,
          share_expires_at: nil
        },
        overrides
      )

  @doc false
  # a report of another member's private dashboard would mail it out (15 §5.1)
  def dashboard_reachable(actor, t, %{source: %{} = source}) do
    case source["dashboard"] || source[:dashboard] do
      id when is_binary(id) ->
        case Dashboard.fetch(actor, t.project_id, id) do
          {:ok, _} ->
            :ok

          _ ->
            {:error,
             Ket.Error.new(:invalid_input, "dashboard #{id} is not a dashboard of this project")}
        end

      _ ->
        :ok
    end
  end

  def dashboard_reachable(_actor, _t, _attrs), do: :ok

  @doc false
  # the schedule check and the next occurrence, in the project's timezone by default
  def scheduled(attrs, target, now \\ DateTime.utc_now()) do
    case attrs do
      %{schedule: s} ->
        tz = Tenancy.get_project(target.project_id).timezone || "UTC"

        with {:ok, s, next} <- Runner.schedule(s, tz, now),
             do: {:ok, %{attrs | schedule: s} |> Map.put(:next_run_at, next)}

      _ ->
        {:ok, attrs}
    end
  end
end

defmodule Ket.Ops.Reports.IdInput do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Reports.Report

  OpenApiSpex.schema(%{
    title: "ReportsIdInput",
    type: :object,
    properties: %{env_id: Report.env_schema(), id: Report.id_schema()},
    required: [:env_id, :id],
    additionalProperties: false
  })
end

defmodule Ket.Ops.Reports.RunIdInput do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Reports.Report

  OpenApiSpex.schema(%{
    title: "ReportsRunIdInput",
    type: :object,
    properties: %{
      env_id: Report.env_schema(),
      id: Report.id_schema(),
      run_id: Report.run_id_schema()
    },
    required: [:env_id, :id, :run_id],
    additionalProperties: false
  })
end

defmodule Ket.Ops.Reports.RunOutput do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Reports.Report
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ReportRun",
    type: :object,
    properties:
      Map.put(Report.run_props(), :frozen, %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description:
          "report_runs.get: the frozen document (report, window, timezone, tiles with their results, facts)"
      })
  })
end

defmodule Ket.Ops.Reports.Create do
  @moduledoc "Op `reports.create` (02 §15)."

  alias Ket.Insights.Reports
  alias Ket.Ops.Reports.Report
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Reports.Report

    OpenApiSpex.schema(%{
      title: "ReportsCreateInput",
      type: :object,
      properties: %{
        env_id: Report.env_schema(),
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 1000},
        source: Report.source_schema(),
        schedule: Report.schedule_schema(),
        params: Report.params_schema(),
        delivery: Report.delivery_schema(),
        narrative: %Schema{type: :boolean, description: "add an AI summary (numbers validated)"},
        attachments: Report.attachments_schema(),
        enabled: %Schema{type: :boolean}
      },
      required: [:env_id, :name, :source, :schedule],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "reports.create",
    summary: "Create a scheduled report",
    description: """
    Creates a scheduled report in this environment: a dashboard or a list of saved insights frozen on a cron
    schedule (in the project timezone unless `schedule.timezone` is set), for a relative `range` or the previous
    complete calendar `window` (day, week, month, year). Each run freezes every tile's result (viewable and
    shareable), then sends a text summary to the `delivery` list: email to members or addresses, Slack through
    a secret, or a webhook endpoint. `attachments` adds chart images (default) and XLSX/CSV files: inline in
    email, uploaded with a Slack bot token, signed links for webhooks. Results are masked unless the creator and
    every recipient are members with pii:read. `narrative: true` adds an AI summary whose numbers are checked.
    """,
    permission: "insights:write",
    scope: :environment,
    input: Input,
    output: Report,
    http: {:post, "/api/v1/environments/:env_id/reports"},
    # a report sends its results to its delivery list on its own: data egress
    risk: :egress,
    toolset: :insights,
    undo: {:inverse, "reports.delete"},
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          name: "Weekly growth",
          source: %{dashboard: "dsh_01h455vb4pex5vsknk084sn02q"},
          schedule: %{cron: "0 8 * * 1"},
          params: %{window: "week"},
          delivery: [%{kind: "email", to: ["mem_01h455vb4pex5vsknk084sn02q"]}],
          narrative: true
        },
        output: Report.example(),
        note: "every Monday at 08:00, last week's dashboard by email"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    attrs = input |> Ket.Op.params() |> Map.delete(:env_id)

    with :ok <- Report.dashboard_reachable(actor, t, attrs),
         {:ok, attrs} <- Report.scheduled(attrs, t),
         {:ok, r} <- Reports.create(t.project_id, t.env_id, attrs, actor.id) do
      {:ok, Report.render(r), %{name: [nil, r.name]}}
    end
  end
end

defmodule Ket.Ops.Reports.Update do
  @moduledoc "Op `reports.update` (02 §15)."

  alias Ket.Insights.Reports
  alias Ket.Ops.Reports.{Report, Runner}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Reports.Report

    OpenApiSpex.schema(%{
      title: "ReportsUpdateInput",
      type: :object,
      properties: %{
        env_id: Report.env_schema(),
        id: Report.id_schema(),
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 1000, nullable: true},
        source: Report.source_schema(),
        schedule: Report.schedule_schema(),
        params: Report.params_schema(),
        delivery: Report.delivery_schema(),
        narrative: %Schema{type: :boolean},
        attachments: Report.attachments_schema(),
        enabled: %Schema{
          type: :boolean,
          description: "pause (false) or resume (true) the schedule"
        }
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "reports.update",
    summary: "Update a scheduled report",
    description: """
    Changes a report's name, description, source, schedule, params, delivery, attachments, narrative or enabled;
    fields not passed are kept. A changed schedule, or resuming a paused report, moves the next run to the next
    occurrence after now (missed occurrences are not caught up).
    """,
    permission: "insights:write",
    scope: :environment,
    input: Input,
    output: Report,
    http: {:patch, "/api/v1/environments/:env_id/reports/:id"},
    # a report sends its results to its delivery list on its own: data egress
    risk: :egress,
    toolset: :insights,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "rpt_01h455vb4pex5vsknk084sn02q",
          enabled: false
        },
        output: Report.example(%{enabled: false}),
        note: "pause"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    attrs =
      input
      |> Ket.Op.params()
      |> Map.drop([:env_id, :id])
      |> Map.merge(Ket.Op.nulls(opts, [:description, :attachments]))

    with :ok <- Report.dashboard_reachable(actor, t, attrs),
         {:ok, old} <- Reports.get(t.env_id, input.id),
         {:ok, attrs} <- Report.scheduled(attrs, t),
         attrs = resumed(attrs, old),
         {:ok, r} <- Reports.update(t.env_id, input.id, attrs) do
      changes =
        Map.new(Map.keys(attrs) -- [:next_run_at], &{&1, [Map.get(old, &1), Map.get(r, &1)]})

      {:ok, Report.render(r), changes}
    end
  end

  # resuming a paused report starts from the next occurrence after now
  defp resumed(%{enabled: true} = attrs, %{enabled: false} = old)
       when not is_map_key(attrs, :next_run_at),
       do: Map.put(attrs, :next_run_at, Runner.next_run(old, DateTime.utc_now()))

  defp resumed(attrs, _old), do: attrs
end

defmodule Ket.Ops.Reports.Delete do
  @moduledoc "Op `reports.delete` (02 §15)."

  alias Ket.Insights.Reports
  alias Ket.Ops.Reports.{IdInput, Report}

  use Ket.Op,
    name: "reports.delete",
    summary: "Delete a scheduled report",
    description:
      "Deletes a report: it stops running. Its past runs and their frozen results stay readable by id and share link.",
    permission: "insights:write",
    scope: :environment,
    input: IdInput,
    output: Report,
    http: {:delete, "/api/v1/environments/:env_id/reports/:id"},
    risk: :destructive,
    toolset: :insights,
    undo: :soft_delete,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "rpt_01h455vb4pex5vsknk084sn02q"},
        output: Report.example(),
        note: "delete"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Reports.delete(opts[:target].env_id, input.id),
         do: {:ok, Report.render(r), %{deleted_at: [nil, r.deleted_at]}}
  end
end

defmodule Ket.Ops.Reports.Get do
  @moduledoc "Op `reports.get` (02 §15)."

  alias Ket.Insights.{ReportRun, Reports}
  alias Ket.Ops.Reports.{IdInput, Report}

  use Ket.Op,
    name: "reports.get",
    summary: "Get a scheduled report",
    description:
      "Returns one report with its source, schedule, params, delivery, next run and latest run; report_runs.list pages its runs.",
    permission: "insights:read",
    scope: :environment,
    input: IdInput,
    output: Report,
    http: {:get, "/api/v1/environments/:env_id/reports/:id"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "rpt_01h455vb4pex5vsknk084sn02q"},
        output: Report.example(),
        note: "one report"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, r} <- Reports.get(env_id, input.id),
         do: {:ok, Report.render(r, ReportRun.latest(env_id, [r.id])[r.id])}
  end
end

defmodule Ket.Ops.Reports.List do
  @moduledoc "Op `reports.list` (02 §15)."

  alias Ket.Insights.{ReportRun, Reports}
  alias Ket.Ops.Page
  alias Ket.Ops.Reports.Report
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias Ket.Ops.Reports.Report

    OpenApiSpex.schema(%{
      title: "ReportsListInput",
      type: :object,
      properties: Map.put(Page.search_input("name or description"), :env_id, Report.env_schema()),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias Ket.Ops.Reports.Report

    OpenApiSpex.schema(%{
      title: "ReportsListOutput",
      type: :object,
      properties: %{
        reports: %Schema{type: :array, items: Report},
        next: Page.next(),
        total: Page.total()
      }
    })
  end

  use Ket.Op,
    name: "reports.list",
    summary: "List scheduled reports",
    description: """
    Lists the environment's scheduled reports with their next run and latest run, newest first, `limit` per
    page (default 50); pass `next` as `after` for the following page. `q` searches name and description; `total`
    counts the matches.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/reports"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{reports: [Report.example()], next: nil, total: 1},
        note: "the environment's reports"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, {rows, next, total}} <- Reports.page(t.env_id, Page.opts(input)) do
      last = ReportRun.latest(t.env_id, Enum.map(rows, & &1.id))

      {:ok, %{reports: Enum.map(rows, &Report.render(&1, last[&1.id])), next: next, total: total}}
    end
  end
end

defmodule Ket.Ops.Reports.RunNow do
  @moduledoc "Op `reports.run_now` (02 §15)."

  alias Ket.Insights.Reports
  alias Ket.Ops.Reports.{IdInput, Report, Runner, RunOutput}

  use Ket.Op,
    name: "reports.run_now",
    summary: "Run a scheduled report now",
    description: """
    Starts a run of the report now, outside its schedule (the schedule is unchanged): it freezes every tile and
    sends the summary to the report's delivery list, like a scheduled run. Returns the run (status running);
    poll report_runs.get for the outcome.
    """,
    permission: "insights:write",
    scope: :environment,
    input: IdInput,
    output: RunOutput,
    http: {:post, "/api/v1/environments/:env_id/reports/:id/run"},
    risk: :egress,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "rpt_01h455vb4pex5vsknk084sn02q"},
        output: Report.run_example(%{trigger: "manual", status: "running"}),
        note: "run and deliver now"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Reports.get(opts[:target].env_id, input.id),
         {:ok, run} <- Runner.start(r, "manual") do
      {:ok, Report.render_run(run), %{run_id: [nil, run.id]}}
    end
  end
end

defmodule Ket.Ops.Reports.Runs.List do
  @moduledoc "Op `report_runs.list` (02 §15)."

  alias Ket.Insights.{ReportRun, Reports}
  alias Ket.Ops.Page
  alias Ket.Ops.Reports.Report
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias Ket.Ops.Reports.Report

    OpenApiSpex.schema(%{
      title: "ReportsRunsListInput",
      type: :object,
      properties: Map.merge(Page.input(), %{env_id: Report.env_schema(), id: Report.id_schema()}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page
    alias Ket.Ops.Reports.Report

    OpenApiSpex.schema(%{
      title: "ReportsRunsListOutput",
      type: :object,
      properties: %{runs: %Schema{type: :array, items: Report.run_schema()}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "report_runs.list",
    summary: "List a report's runs",
    description:
      "Lists the runs of a report, newest first, with status, window, narrative and per-delivery outcomes; paged with limit/after.",
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/reports/:id/runs"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "rpt_01h455vb4pex5vsknk084sn02q"},
        output: %{runs: [Report.run_example()], next: nil},
        note: "the report's runs"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, _} <- Reports.get(env_id, input.id),
         {:ok, {rows, next}} <- ReportRun.page(env_id, input.id, Page.opts(input)),
         do: {:ok, %{runs: Enum.map(rows, &Report.render_run/1), next: next}}
  end
end

defmodule Ket.Ops.Reports.Runs.Get do
  @moduledoc "Op `report_runs.get` (02 §15)."

  alias Ket.Insights.ReportRun
  alias Ket.Ops.Reports.{Report, RunIdInput, Runner, RunOutput}

  use Ket.Op,
    name: "report_runs.get",
    summary: "Get a report run with its frozen results",
    description: """
    Returns one run of a report with its frozen document: the window, the timezone, every tile with the result
    it had at run time (or its error), the fact sheet and the narrative. Frozen results never re-query, so the
    page shows what was delivered.
    """,
    permission: "insights:read",
    scope: :environment,
    input: RunIdInput,
    output: RunOutput,
    http: {:get, "/api/v1/environments/:env_id/reports/:id/runs/:run_id"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "rpt_01h455vb4pex5vsknk084sn02q",
          run_id: "rpr_01h455vb4pex5vsknk084sn02q"
        },
        output: Report.run_example(%{frozen: %{"tiles" => [], "facts" => []}}),
        note: "one run"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, run} <- ReportRun.get(opts[:target].env_id, input.id, input.run_id),
         {:ok, doc} <- Runner.frozen(run),
         do: {:ok, run |> Report.render_run() |> Map.put(:frozen, doc)}
  end
end

defmodule Ket.Ops.Reports.Runs.Share do
  @moduledoc "Op `report_runs.share` (02 §15, 08 §2.14)."

  alias Ket.Insights.ReportRun
  alias Ket.Ops.Reports.Report
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Reports.Report

    OpenApiSpex.schema(%{
      title: "ReportsRunsShareInput",
      type: :object,
      properties: %{
        env_id: Report.env_schema(),
        id: Report.id_schema(),
        run_id: Report.run_id_schema(),
        days: %Schema{type: :integer, minimum: 1, maximum: 365, description: "default 30"}
      },
      required: [:env_id, :id, :run_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReportsRunsShareOutput",
      type: :object,
      properties: %{
        token: %Schema{type: :string, description: "shown once"},
        path: %Schema{
          type: :string,
          description: "the read-only page: /s/report/<env_id>/<token>"
        },
        url: %Schema{type: :string},
        expires_at: %Schema{type: :string, format: :"date-time"}
      }
    })
  end

  use Ket.Op,
    name: "report_runs.share",
    summary: "Create a public link to a report run",
    description: """
    Creates (or replaces) a read-only public link to one frozen report run, for people without a Ket account:
    the token is shown once and the link lasts `days` (default 30, at most 365). The page shows the frozen
    results only; it never runs a query. report_runs.unshare revokes it.
    """,
    permission: "insights:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/reports/:id/runs/:run_id/share"},
    risk: :egress,
    toolset: :insights,
    secret_output: true,
    exposure: [:rest],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "rpt_01h455vb4pex5vsknk084sn02q",
          run_id: "rpr_01h455vb4pex5vsknk084sn02q",
          days: 7
        },
        output: %{
          token: "kQ2…",
          path: "/s/report/env_01h455vb4pex5vsknk084sn02q/kQ2…",
          url: "https://ket.example.com/s/report/env_01h455vb4pex5vsknk084sn02q/kQ2…",
          expires_at: "2026-03-09T07:00:00.000000Z"
        },
        note: "a week-long link"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, run} <- ReportRun.get(env_id, input.id, input.run_id),
         {:ok, run, token} <- ReportRun.share(run, input.days || 30) do
      path = "/s/report/#{env_id}/#{token}"

      base =
        (Application.get_env(:ket, :boot, [])[:public_url] || "") |> String.trim_trailing("/")

      {:ok, %{token: token, path: path, url: base <> path, expires_at: run.share_expires_at},
       %{share_expires_at: [nil, run.share_expires_at]}}
    end
  end
end

defmodule Ket.Ops.Reports.Runs.Unshare do
  @moduledoc "Op `report_runs.unshare` (02 §15, 08 §2.14)."

  alias Ket.Insights.ReportRun
  alias Ket.Ops.Reports.{Report, RunIdInput, RunOutput}

  use Ket.Op,
    name: "report_runs.unshare",
    summary: "Revoke a report run's public link",
    description:
      "Revokes the public link of a report run: the link answers not found from now on.",
    permission: "insights:write",
    scope: :environment,
    input: RunIdInput,
    output: RunOutput,
    http: {:delete, "/api/v1/environments/:env_id/reports/:id/runs/:run_id/share"},
    risk: :write,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "rpt_01h455vb4pex5vsknk084sn02q",
          run_id: "rpr_01h455vb4pex5vsknk084sn02q"
        },
        output: Report.run_example(),
        note: "revoke"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, run} <- ReportRun.get(opts[:target].env_id, input.id, input.run_id),
         {:ok, run} <- ReportRun.unshare(run),
         do: {:ok, Report.render_run(run), %{shared: [true, false]}}
  end
end

defmodule Ket.Ops.Reports.Runs.Shared do
  @moduledoc """
  Op `report_runs.view` (08 §2.14): the public read of a shared report run. `KetWeb.OpsRouter` serves it
  without credentials (the token in the path is the credential, rate-limited per client IP) as a system actor;
  the Op answers only for a live token of this environment. Unknown, expired and revoked tokens are all
  `not_found`. Deliveries, recipients and the report's settings are never part of the answer.
  """

  alias Ket.Insights.ReportRun
  alias Ket.Ops.Reports.Runner
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Reports.Report

    OpenApiSpex.schema(%{
      title: "ReportsRunsSharedInput",
      type: :object,
      properties: %{
        env_id: Report.env_schema(),
        token: %Schema{type: :string, maxLength: 128, description: "the share token"}
      },
      required: [:env_id, :token],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReportsRunsSharedOutput",
      type: :object,
      properties: %{
        run: %Schema{
          type: :object,
          additionalProperties: true,
          description: "id, status, ran_at, window, narrative"
        },
        frozen: %Schema{type: :object, nullable: true, additionalProperties: true}
      }
    })
  end

  use Ket.Op,
    name: "report_runs.view",
    summary: "Read a shared report run (public)",
    description: """
    The public, read-only view of one frozen report run behind a share link: no credentials, the token is the
    credential. Returns the run's window, narrative and frozen tiles; unknown, expired and revoked tokens are
    not_found.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/shared/report-runs/:token"},
    risk: :read,
    toolset: :insights,
    exposure: [:rest],
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", token: "kQ2…"},
        output: %{run: %{id: "rpr_01h455vb4pex5vsknk084sn02q", status: "delivered"}, frozen: %{}},
        note: "the page behind a share link"
      }
    ]

  @run_fields [:id, :status, :ran_at, :window_from, :window_to, :narrative, :narrative_status]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, run} <- shared(opts[:target].env_id, input.token),
         {:ok, doc} <- Runner.frozen(run),
         do: {:ok, %{run: Map.take(run, @run_fields), frozen: public(doc)}}
  end

  @doc false
  # the public answer names no source ids and no raw tile errors (query text, table and column names)
  def public(nil), do: nil

  def public(doc) do
    tiles =
      for t <- doc["tiles"] || [], t = Map.delete(t, "insight_id") do
        if t["error"],
          do: Map.put(t, "error", %{"code" => "failed", "message" => "this tile failed to run"}),
          else: t
      end

    doc |> Map.delete("source") |> Map.put("tiles", tiles)
  end

  defp shared(env_id, token) do
    case ReportRun.shared(env_id, token) do
      {:ok, run} -> {:ok, run}
      :error -> {:error, Ket.Error.new(:not_found, "not found")}
    end
  end
end
