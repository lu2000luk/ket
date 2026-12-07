defmodule Ket.Ops.AdSpendSources.List do
  @moduledoc "Op `ad_spend_sources.list` (22 §11)."
  alias Ket.AdSpend
  alias Ket.AdSpend.Source
  alias Ket.Ops.AdSpend.{Schemas, SourceView}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesListInput",
      type: :object,
      properties:
        Schemas.env()
        |> Map.merge(Page.search_input("name or platform"))
        |> Map.put(:kind, %Schema{type: :string, enum: Source.kinds()}),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesListOutput",
      type: :object,
      properties: %{sources: %Schema{type: :array, items: SourceView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ad_spend_sources.list",
    summary: "List ad spend sources",
    description: """
    Lists the environment's ad spend sources by name: API integrations (google_ads, meta_ads, linkedin_ads with
    their accounts and pinned api_version), uploads, sheet URLs and script sources, each with status (new, ok,
    degraded, failing), freshness_hours, last error and last run. Paged with limit/after; q searches name and
    platform.
    """,
    permission: "ad_spend:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ad-spend-sources"},
    risk: :read,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{sources: [Schemas.example()], next: nil},
        note: "every source"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           AdSpend.page(opts[:target], Page.opts(input) ++ [kind: input.kind]) do
      last = rows |> Enum.map(& &1.id) |> AdSpend.last_runs()
      {:ok, %{sources: Enum.map(rows, &Schemas.source(&1, last[&1.id])), next: next}}
    end
  end
end

defmodule Ket.Ops.AdSpendSources.Get do
  @moduledoc "Op `ad_spend_sources.get` (22 §11)."
  alias Ket.AdSpend
  alias Ket.Ops.AdSpend.{Schemas, SourceView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesGetInput",
      type: :object,
      properties: Map.put(Schemas.env(), :id, Schemas.id()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ad_spend_sources.get",
    summary: "Get an ad spend source",
    description:
      "One ad spend source (`ads_` id or name) with its settings, status, freshness, pinned API version and its " <>
        "known sunset, and last run. A script source's script_state is never returned (ad_spend_sources.get_state).",
    permission: "ad_spend:read",
    scope: :environment,
    input: Input,
    output: SourceView,
    http: {:get, "/api/v1/environments/:env_id/ad-spend-sources/:id"},
    risk: :read,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, id: "google-main"},
        output: Schemas.example(),
        note: "by name"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- AdSpend.get(opts[:target], input.id), do: {:ok, Schemas.with_last(s)}
  end
end

defmodule Ket.Ops.AdSpendSources.Create do
  @moduledoc "Op `ad_spend_sources.create` (22 §11)."
  alias Ket.AdSpend
  alias Ket.AdSpend.{Source, Templates}
  alias Ket.Ops.AdSpend.{Schemas, SourceView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesCreateInput",
      type: :object,
      properties:
        Schemas.env()
        |> Map.merge(Schemas.fields())
        |> Map.put(:kind, %Schema{
          type: :string,
          enum: Source.kinds(),
          description: "integration, upload, sheet or script (object_store and table: #542)"
        })
        |> Map.put(:template, %Schema{
          type: :string,
          enum: Templates.ids(),
          description:
            "a script template of the pack (ad_spend_sources.templates): kind, name, platform, script and job default to it"
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ad_spend_sources.create",
    summary: "Create an ad spend source",
    description: """
    Creates an ad spend source. kind integration: an install of google_ads, meta_ads or linkedin_ads (integration;
    capability ad_spend), optional accounts (default all), level, restatement_days (default 7, max 28),
    schedule_hours (default 6), api_version (default the kind's), conversions; it syncs right away and then on
    its schedule. kind upload: files through ad_spend.upload with column_map (a preset such as google_ads or
    tiktok_ads, or fields). kind sheet: an https CSV/XLSX url fetched on the schedule with column_map. kind
    script: script and job (a schedules.cron job) that write with utils.adSpend.upsert. platform labels non-API
    sources (e.g. tiktok_ads; default the column_map preset, else other); currency is the default for rows
    without one. template (tiktok_ads, microsoft_ads, ...): a script source of the pack, after its script is in
    the repo (ad_spend_sources.templates). name and kind are required unless template is given.
    """,
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: SourceView,
    http: {:post, "/api/v1/environments/:env_id/ad-spend-sources"},
    risk: :write,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          name: "google-main",
          kind: "integration",
          integration: "google-ads",
          accounts: ["1234567890"]
        },
        output: Schemas.example(%{status: "new", last_run: nil, last_synced_day: nil}),
        note: "a Google Ads account"
      },
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          name: "tiktok",
          kind: "script",
          platform: "tiktok_ads",
          script: "scripts/ad-spend/tiktok_ads.ts",
          job: "tiktokSpend"
        },
        output:
          Schemas.example(%{
            name: "tiktok",
            kind: "script",
            platform: "tiktok_ads",
            integration_id: nil,
            accounts: [],
            api_version: nil,
            conversions: %{},
            script: "scripts/ad-spend/tiktok_ads.ts",
            job: "tiktokSpend",
            status: "new",
            last_run: nil
          }),
        note: "a script source"
      },
      %{
        input: %{env_id: Schemas.ids().env_id, template: "tiktok_ads"},
        output:
          Schemas.example(%{
            name: "tiktok_ads",
            kind: "script",
            platform: "tiktok_ads",
            integration_id: nil,
            accounts: [],
            api_version: nil,
            conversions: %{},
            script: "ad-spend-tiktok",
            job: "adSpend",
            template: "tiktok_ads",
            status: "new",
            last_run: nil
          }),
        note: "from the TikTok template"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, s} <-
           AdSpend.create(opts[:target], Schemas.params(input), Schemas.created_by(actor)),
         do: {:ok, Schemas.source(s)}
  end
end

defmodule Ket.Ops.AdSpendSources.Update do
  @moduledoc "Op `ad_spend_sources.update` (22 §11)."
  alias Ket.AdSpend
  alias Ket.Ops.AdSpend.{Schemas, SourceView}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesUpdateInput",
      type: :object,
      properties: Schemas.env() |> Map.merge(Schemas.fields()) |> Map.put(:id, Schemas.id()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ad_spend_sources.update",
    summary: "Update an ad spend source",
    description:
      "Changes an ad spend source's settings (those given): accounts, level, restatement window, schedule, " <>
        "conversions, column map, URL, script job, enabled. api_version here pins without a test; " <>
        "ad_spend_sources.repin tests the new version first. The kind cannot change.",
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: SourceView,
    http: {:patch, "/api/v1/environments/:env_id/ad-spend-sources/:id"},
    risk: :write,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, id: "google-main", restatement_days: 14},
        output: Schemas.example(%{restatement_days: 14}),
        note: "a longer restatement window"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {old, new}} <- AdSpend.update(opts[:target], input.id, Schemas.params(input)) do
      changes =
        for f <- Map.keys(Ket.Op.params(input)),
            Map.has_key?(new, f),
            Map.get(old, f) != Map.get(new, f),
            into: %{},
            do: {f, [Map.get(old, f), Map.get(new, f)]}

      {:ok, Schemas.with_last(new), changes}
    end
  end
end

defmodule Ket.Ops.AdSpendSources.Delete do
  @moduledoc "Op `ad_spend_sources.delete` (22 §11)."
  alias Ket.AdSpend
  alias Ket.Ops.AdSpend.{Schemas, SourceView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesDeleteInput",
      type: :object,
      properties:
        Schemas.env()
        |> Map.put(:id, Schemas.id())
        |> Map.put(:purge, %Schema{
          type: :boolean,
          description: "also delete all its spend rows (default false)"
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ad_spend_sources.delete",
    summary: "Delete an ad spend source",
    description:
      "Deletes an ad spend source and its run log. Its spend rows stay in ad_spend (reports keep the history) " <>
        "unless purge is true. The integration install is not touched.",
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: SourceView,
    http: {:delete, "/api/v1/environments/:env_id/ad-spend-sources/:id"},
    risk: :destructive,
    confirm: :destructive,
    undo: :irreversible,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, id: "google-main"},
        output: Schemas.example(%{last_run: nil}),
        note: "keep its spend rows"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- AdSpend.delete(opts[:target], input.id, input.purge == true),
         do: {:ok, Schemas.source(s), %{id: [s.id, nil], purge: [nil, input.purge == true]}}
  end
end

defmodule Ket.Ops.AdSpendSources.Sync do
  @moduledoc "Op `ad_spend_sources.sync` (22 §11)."
  alias Ket.AdSpend
  alias Ket.Ops.AdSpend.{RunView, Schemas}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesSyncInput",
      type: :object,
      properties: Map.put(Schemas.env(), :id, Schemas.id()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ad_spend_sources.sync",
    summary: "Sync an ad spend source now",
    description: """
    Syncs a source now, outside its schedule. integration: a run over the restatement window
    [last_synced_day - restatement_days, today] for every account; restated days replace earlier rows and nothing
    is written unless every account answered. sheet: fetches the URL (skipped when unchanged). script: runs the
    script's cron job now. Returns the run (running; poll ad_spend_sources.runs). Conflict while one runs.
    """,
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: RunView,
    http: {:post, "/api/v1/environments/:env_id/ad-spend-sources/:id/sync"},
    risk: :egress,
    toolset: :ad_spend,
    long_running: true,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, id: "google-main"},
        output:
          Schemas.run_example(%{
            status: "running",
            stats: %{},
            finished_at: nil,
            created_by: "member:mem_1"
          }),
        note: "sync now"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, run} <- AdSpend.sync(opts[:target], input.id, Schemas.created_by(actor)),
         do: {:ok, Schemas.run(run), %{run_id: [nil, run.id]}}
  end
end

defmodule Ket.Ops.AdSpendSources.Backfill do
  @moduledoc "Op `ad_spend_sources.backfill` (22 §11)."
  alias Ket.AdSpend
  alias Ket.Ops.AdSpend.{RunView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesBackfillInput",
      type: :object,
      properties:
        Schemas.env()
        |> Map.merge(%{
          id: Schemas.id(),
          from: Schemas.date("first day (YYYY-MM-DD)"),
          to: Schemas.date("last day (default today)"),
          resume: %Schema{
            type: :string,
            description: "a failed backfill run (`isr_`) to resume from its cursor"
          }
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ad_spend_sources.backfill",
    summary: "Backfill an ad spend source",
    description: """
    Imports an integration source's history from `from` to `to` in month windows (Google and Meta keep 37 months,
    LinkedIn 24), each window replacing the source's rows of those days. The run's cursor holds the next window:
    a failed run is resumed with resume = its id. Returns the run (running). Conflict while a sync or backfill
    of the source runs.
    """,
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: RunView,
    http: {:post, "/api/v1/environments/:env_id/ad-spend-sources/:id/backfill"},
    risk: :egress,
    toolset: :ad_spend,
    long_running: true,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, id: "google-main", from: "2026-01-01"},
        output:
          Schemas.run_example(%{
            kind: "backfill",
            status: "running",
            params: %{"from" => "2026-01-01", "to" => "2026-12-05"},
            stats: %{},
            cursor: %{"next" => "2026-01-01"},
            finished_at: nil
          }),
        note: "this year"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, run} <-
           AdSpend.backfill(
             opts[:target],
             input.id,
             Schemas.params(input),
             Schemas.created_by(actor)
           ),
         do: {:ok, Schemas.run(run), %{run_id: [nil, run.id]}}
  end
end

defmodule Ket.Ops.AdSpendSources.Repin do
  @moduledoc "Op `ad_spend_sources.repin` (22 §9.9)."
  alias Ket.AdSpend
  alias Ket.Ops.AdSpend.{RunView, Schemas, SourceView}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesRepinInput",
      type: :object,
      properties:
        Schemas.env()
        |> Map.merge(%{
          id: Schemas.id(),
          api_version: %Schema{
            type: :string,
            description: "the version to pin (default: the kind's default)"
          }
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesRepinOutput",
      type: :object,
      properties: %{
        repinned: %Schema{
          type: :boolean,
          description: "false: the test failed and the old pin stays"
        },
        source: SourceView,
        run: RunView
      }
    })
  end

  use Ket.Op,
    name: "ad_spend_sources.repin",
    summary: "Repin an ad spend source's API version",
    description: """
    Moves an integration source to another pinned API version (default the kind's default, see
    ad_spend_sources.versions): the kind's test (the account list) runs on the new version first; when it fails
    the old pin stays and repinned is false with the error in the run. A repin clears the sunset warning and a
    degraded status it caused. Recorded as a repin run.
    """,
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ad-spend-sources/:id/repin"},
    risk: :egress,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, id: "google-main", api_version: "v25"},
        output: %{
          repinned: true,
          source: Schemas.example(%{last_run: nil}),
          run:
            Schemas.run_example(%{
              kind: "repin",
              params: %{"from" => "v23", "to" => "v25"},
              stats: %{"accounts" => 1}
            })
        },
        note: "to the default version"
      }
    ]

  @impl true
  # the vendor test runs outside the transaction; run/3 only reports it
  def prepare(actor, input, opts) do
    with {:ok, r} <-
           AdSpend.repin(opts[:target], input.id, input.api_version, Schemas.created_by(actor)),
         do: {:ok, Keyword.put(opts, :repin, r)}
  end

  @impl true
  def run(actor, input, opts) do
    r =
      case opts[:repin] do
        nil ->
          AdSpend.repin(opts[:target], input.id, input.api_version, Schemas.created_by(actor))

        r ->
          {:ok, r}
      end

    with {:ok, r} <- r do
      {:ok, %{repinned: r.repinned, source: Schemas.source(r.source), run: Schemas.run(r.run)},
       %{api_version: [r.run.params["from"], r.source.api_version]}}
    end
  end
end

defmodule Ket.Ops.AdSpendSources.Runs do
  @moduledoc "Op `ad_spend_sources.runs` (22 §11)."
  alias Ket.AdSpend
  alias Ket.Ops.AdSpend.{RunView, Schemas}
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesRunsInput",
      type: :object,
      properties: Schemas.env() |> Map.merge(Page.input()) |> Map.put(:id, Schemas.id()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesRunsOutput",
      type: :object,
      properties: %{runs: %Schema{type: :array, items: RunView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ad_spend_sources.runs",
    summary: "List an ad spend source's runs",
    description:
      "A source's runs, newest first: syncs, backfills (with their resume cursor), uploads (rows written and " <>
        "rejected with file lines), repins and FX recomputes, each with stats and error. Paged with limit/after; " <>
        "runs older than 90 days are pruned.",
    permission: "ad_spend:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ad-spend-sources/:id/runs"},
    risk: :read,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, id: "google-main", limit: 20},
        output: %{runs: [Schemas.run_example()], next: nil},
        note: "recent runs"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {runs, next}} <- AdSpend.runs(opts[:target], input.id, Page.opts(input)),
         do: {:ok, %{runs: Enum.map(runs, &Schemas.run/1), next: next}}
  end
end

defmodule Ket.Ops.AdSpendSources.GetState do
  @moduledoc "Op `ad_spend_sources.get_state` (22 §9.4)."
  alias Ket.AdSpend
  alias Ket.Ops.AdSpend.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesGetStateInput",
      type: :object,
      properties: Map.put(Schemas.env(), :id, Schemas.id()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesStateOutput",
      type: :object,
      properties: %{
        source_id: %Schema{type: :string},
        state: %Schema{nullable: true, description: "the JSON value, null when unset"}
      }
    })
  end

  use Ket.Op,
    name: "ad_spend_sources.get_state",
    summary: "Read a script source's state",
    description:
      "The script_state of a script source (utils.adSpend.state): the JSON its script keeps between runs, such " <>
        "as cursors and rotated refresh tokens; null when unset. Stored encrypted; reading it needs ad_spend:write.",
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ad-spend-sources/:id/state"},
    risk: :read,
    audit_read: true,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, id: "tiktok"},
        output: %{source_id: Schemas.ids().id, state: %{"cursor" => "2026-12-04"}},
        note: "a cursor"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- AdSpend.get(opts[:target], input.id),
         {:ok, state} <- AdSpend.get_state(opts[:target], s.id),
         do: {:ok, %{source_id: s.id, state: state}}
  end
end

defmodule Ket.Ops.AdSpendSources.SetState do
  @moduledoc "Op `ad_spend_sources.set_state` (22 §9.4)."
  alias Ket.AdSpend
  alias Ket.Ops.AdSpend.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesSetStateInput",
      type: :object,
      properties:
        Schemas.env()
        |> Map.merge(%{
          id: Schemas.id(),
          state: %Schema{
            nullable: true,
            description: "any JSON, at most 16 KiB encoded; null clears it"
          }
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesSetStateOutput",
      type: :object,
      properties: %{
        source_id: %Schema{type: :string},
        bytes: %Schema{type: :integer, description: "the stored JSON's size (0: cleared)"}
      }
    })
  end

  use Ket.Op,
    name: "ad_spend_sources.set_state",
    summary: "Set a script source's state",
    description:
      "Replaces the script_state of a script source (utils.adSpend.setState): any JSON up to 16 KiB, stored " <>
        "encrypted with the vault key and never returned by ad_spend_sources.get; null clears it.",
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:put, "/api/v1/environments/:env_id/ad-spend-sources/:id/state"},
    risk: :write,
    sensitive_inputs: [:state],
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, id: "tiktok", state: %{"cursor" => "2026-12-05"}},
        output: %{source_id: Schemas.ids().id, bytes: 23},
        note: "move the cursor"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    value = Schemas.strings(input.state)

    bytes = if value == nil, do: 0, else: byte_size(Jason.encode!(value))

    with {:ok, s} <- AdSpend.set_state(opts[:target], input.id, value),
         do: {:ok, %{source_id: s.id, bytes: bytes}, %{script_state: [nil, "(#{bytes} bytes)"]}}
  end
end

defmodule Ket.Ops.AdSpendSources.Versions do
  @moduledoc "Op `ad_spend_sources.versions` (22 §9.9)."
  alias Ket.Integrations.AdSpend.Versions
  alias Ket.Ops.AdSpend.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesVersionsInput",
      type: :object,
      properties: Schemas.env(),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    version = %Schema{
      type: :object,
      properties: %{
        version: %Schema{type: :string},
        sunset: %Schema{type: :string, nullable: true}
      }
    }

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesVersionsOutput",
      type: :object,
      properties: %{
        warn_days: %Schema{type: :integer},
        kinds: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              kind: %Schema{type: :string},
              default: %Schema{type: :string},
              versions: %Schema{type: :array, items: version}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ad_spend_sources.versions",
    summary: "List the pinned ad API versions",
    description:
      "The API versions this Ket build supports per ad spend kind (google_ads, meta_ads, linkedin_ads): each " <>
        "version with its known sunset date and the default a new source pins. A source turns degraded " <>
        "warn_days before its pin's sunset; ad_spend_sources.repin moves it.",
    permission: "ad_spend:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ad-spend-versions"},
    risk: :read,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{
          warn_days: 30,
          kinds: [
            %{
              kind: "google_ads",
              default: "v25",
              versions: [
                %{version: "v23", sunset: "2027-02-01"},
                %{version: "v24", sunset: nil},
                %{version: "v25", sunset: nil}
              ]
            }
          ]
        },
        note: "all kinds"
      }
    ]

  @impl true
  def run(_actor, _input, _opts) do
    kinds =
      for k <- Enum.sort(Versions.kinds()) do
        d = Versions.describe(k)

        %{
          d
          | versions:
              Enum.map(d.versions, &%{&1 | sunset: &1.sunset && Date.to_iso8601(&1.sunset)})
        }
      end

    {:ok, %{warn_days: Versions.warn_days(), kinds: kinds}}
  end
end

defmodule Ket.Ops.AdSpendSources.Presets do
  @moduledoc "Op `ad_spend_sources.presets` (22 §9.3)."
  alias Ket.AdSpend.Files
  alias Ket.Ops.AdSpend.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesPresetsInput",
      type: :object,
      properties: Schemas.env(),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSourcesPresetsOutput",
      type: :object,
      properties: %{
        fields: %Schema{type: :array, items: %Schema{type: :string}},
        date_formats: %Schema{type: :array, items: %Schema{type: :string}},
        presets: %Schema{
          type: :object,
          additionalProperties: true,
          description: "name -> column map"
        }
      }
    })
  end

  use Ket.Op,
    name: "ad_spend_sources.presets",
    summary: "List the ad spend upload presets",
    description:
      "The column maps for the ad platforms' own CSV/XLSX exports (google_ads, meta_ads, linkedin_ads, " <>
        "tiktok_ads, microsoft_ads, reddit_ads), the fields a column map can fill and the date formats; a " <>
        "source's column_map names a preset and overrides its fields.",
    permission: "ad_spend:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ad-spend-presets"},
    risk: :read,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{
          fields: ["date", "spend", "currency", "campaign_name"],
          date_formats: ["YYYY-MM-DD", "MM/DD/YYYY"],
          presets: %{
            "google_ads" => %{
              "fields" => %{"date" => %{"column" => "Day"}, "spend" => %{"column" => "Cost"}}
            }
          }
        },
        note: "all presets"
      }
    ]

  @impl true
  def run(_actor, _input, _opts),
    do:
      {:ok,
       %{fields: Files.fields(), date_formats: Files.date_formats(), presets: Files.presets()}}
end
