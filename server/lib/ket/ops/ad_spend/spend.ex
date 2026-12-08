defmodule Ket.Ops.AdSpend.Upload do
  @moduledoc "Op `ad_spend.upload` (22 §9.3)."
  alias Ket.AdSpend
  alias Ket.Ops.AdSpend.{RunView, Schemas}
  alias OpenApiSpex.Schema

  @max 50 * 1_048_576

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendUploadInput",
      type: :object,
      properties:
        Schemas.env()
        |> Map.merge(%{
          source: Schemas.id(),
          content: %Schema{
            type: :string,
            maxLength: 70_000_000,
            description: "the CSV or XLSX file, base64 (at most 50 MiB decoded)"
          },
          column_map: Schemas.map("this upload's column map (default: the source's)"),
          replace_dates: %Schema{
            type: :boolean,
            description:
              "replace the source's rows of the file's dates (default true); false adds and replaces by key"
          }
        }),
      required: [:env_id, :source, :content],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ad_spend.upload",
    summary: "Upload an ad spend file",
    description: """
    Imports a CSV or XLSX file (base64 content, at most 50 MiB) into a spend source with its column map or the one
    given (a platform preset such as google_ads, meta_ads, linkedin_ads, tiktok_ads, microsoft_ads, reddit_ads,
    or fields mapping date, spend, currency, campaign, ad group, ad, impressions, clicks, conversions, UTMs).
    Spend converts to the reporting currency with the env's FX table. Rows replace the source's rows of the
    file's dates unless replace_dates is false. Returns an upload run whose stats hold rows written and the
    rejected rows with file line and reason.
    """,
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: RunView,
    http: {:post, "/api/v1/environments/:env_id/ad-spend/upload"},
    risk: :write,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          source: "manual",
          content: Base.encode64("Day,Campaign,Cost,Currency code\n2026-12-01,Brand,12.50,USD\n"),
          column_map: %{"preset" => "google_ads"}
        },
        output:
          Schemas.run_example(%{
            kind: "upload",
            params: %{"format" => "csv"},
            stats: %{
              "rows_read" => 1,
              "written" => 1,
              "rejected" => 0,
              "errors" => [],
              "from" => "2026-12-01",
              "to" => "2026-12-01",
              "bytes" => 62
            },
            job_id: nil,
            created_by: "member:mem_01h455vb4pex5vsknk084sn02q"
          }),
        note: "a Google Ads report export"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, bin} <- decode(input.content) do
      opts_map = %{
        "column_map" => input.column_map && Schemas.strings(input.column_map),
        "replace_dates" => input.replace_dates
      }

      with {:ok, run} <-
             AdSpend.upload(opts[:target], input.source, bin, opts_map, Schemas.created_by(actor)),
           do: {:ok, Schemas.run(run), %{run_id: [nil, run.id], source: [nil, input.source]}}
    end
  end

  defp decode(content) do
    case Base.decode64(content, ignore: :whitespace) do
      {:ok, bin} when byte_size(bin) <= @max -> {:ok, bin}
      {:ok, _} -> {:error, Ket.Error.new(:payload_too_large, "the file is over 50 MiB")}
      :error -> {:error, Ket.Error.new(:invalid_input, "content must be base64")}
    end
  end
end

defmodule Ket.Ops.AdSpend.Upsert do
  @moduledoc "Op `ad_spend.upsert` (22 §9.4)."
  alias Ket.AdSpend
  alias Ket.Ops.AdSpend.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendUpsertInput",
      type: :object,
      properties:
        Schemas.env()
        |> Map.merge(%{
          source: Schemas.id(),
          rows: %Schema{type: :array, items: Schemas.upsert_row(), maxItems: 10_000},
          replace_dates: %Schema{
            type: :boolean,
            description: "also delete the source's other rows of the dates sent (default false)"
          }
        }),
      required: [:env_id, :source, :rows],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendUpsertOutput",
      type: :object,
      properties: %{
        written: %Schema{type: :integer},
        rejected: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{index: %Schema{type: :integer}, reason: %Schema{type: :string}}
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ad_spend.upsert",
    summary: "Write ad spend rows",
    description: """
    Writes up to 10 000 daily spend rows to a source (scripts: utils.adSpend.upsert): date, spend in major units
    of currency (default the source's), campaign id or name, optional ad group, ad, impressions, clicks,
    platform_conversions and platform_conversion_value, UTMs. Rows replace earlier rows of the same (date,
    campaign_id, ad_group_id, ad_id); a key with only a name uses name:<name>. replace_dates also removes the
    source's other rows of those dates. Spend converts to the reporting currency; invalid rows are returned in
    rejected with their index and reason.
    """,
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ad-spend/upsert"},
    risk: :write,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          source: "tiktok",
          rows: [
            %{
              date: "2026-12-04",
              spend: 120.5,
              currency: "USD",
              campaign_id: "1801",
              campaign_name: "Winter"
            },
            %{date: "2026-12-04", spend: 3.0, currency: "XXQ"}
          ]
        },
        output: %{
          written: 1,
          rejected: [%{index: 1, reason: "campaign_id or campaign_name is required"}]
        },
        note: "a script's daily rows"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    rows = Enum.map(input.rows, &Schemas.strings/1)

    with {:ok, r} <-
           AdSpend.upsert(opts[:target], input.source, rows, input.replace_dates == true),
         do: {:ok, r, %{source: [nil, input.source], written: [nil, r.written]}}
  end
end

defmodule Ket.Ops.AdSpend.Query do
  @moduledoc "Op `ad_spend.query` (22 §11)."
  alias Ket.AdSpend
  alias Ket.AdSpend.Store
  alias Ket.Ops.AdSpend.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendQueryInput",
      type: :object,
      properties:
        Schemas.env()
        |> Map.merge(%{
          from: Schemas.date("first day"),
          to: Schemas.date("last day (at most 1100 days after from)"),
          group_by: %Schema{type: :array, items: %Schema{type: :string, enum: Store.dims()}},
          sources: %Schema{
            type: :array,
            items: %Schema{type: :string},
            maxItems: 100,
            description: "ids or names"
          }
        }),
      required: [:env_id, :from, :to],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendQueryOutput",
      type: :object,
      properties: %{
        rows: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true},
          description:
            "one per group: the group_by columns, spend and platform_conversion_value (reporting currency, " <>
              "major units and *_reporting_micros), impressions, clicks, platform_conversions"
        }
      }
    })
  end

  use Ket.Op,
    name: "ad_spend.query",
    summary: "Query ad spend",
    description: """
    Raw ad spend aggregates of the environment from `from` to `to` (inclusive, platform reporting days) by
    group_by: platform, source, campaign, ad_group, ad, date (none: one total). Each row has spend and the
    platform-reported conversion value in the env's reporting currency, impressions, clicks and platform
    conversions; sources narrows to some sources. At most 10 000 groups. For ROAS with Ket's own attribution use
    ad_spend.report (#423).
    """,
    permission: "ad_spend:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ad-spend/query"},
    risk: :read,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          from: "2026-11-01",
          to: "2026-11-30",
          group_by: ["platform"]
        },
        output: %{
          rows: [
            %{
              "platform" => "google_ads",
              "spend" => 1520.25,
              "spend_reporting_micros" => 1_520_250_000,
              "impressions" => 182_000,
              "clicks" => 4100,
              "platform_conversions" => 96.0,
              "platform_conversion_value" => 4800.0,
              "platform_conversion_value_reporting_micros" => 4_800_000_000
            }
          ]
        },
        note: "spend per platform in November"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    q = %{
      from: input.from,
      to: input.to,
      group_by: input.group_by || [],
      sources: input.sources || []
    }

    with {:ok, rows} <- AdSpend.query(opts[:target], q), do: {:ok, %{rows: rows}}
  end
end

defmodule Ket.Ops.AdSpend.DeleteRange do
  @moduledoc "Op `ad_spend.delete_range` (22 §11)."
  alias Ket.AdSpend
  alias Ket.Ops.AdSpend.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendDeleteRangeInput",
      type: :object,
      properties:
        Schemas.env()
        |> Map.merge(%{
          source: Schemas.id(),
          from: Schemas.date("first day"),
          to: Schemas.date("last day")
        }),
      required: [:env_id, :source, :from, :to],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendDeleteRangeOutput",
      type: :object,
      properties: %{
        source_id: %Schema{type: :string},
        from: %Schema{type: :string},
        to: %Schema{type: :string}
      }
    })
  end

  use Ket.Op,
    name: "ad_spend.delete_range",
    summary: "Delete a source's ad spend for a date range",
    description:
      "Removes a source's spend rows from `from` to `to` (inclusive, at most 1100 days), e.g. a wrong upload. " <>
        "Audited; the next sync of an API source writes its restatement window again.",
    permission: "ad_spend:delete",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ad-spend/delete-range"},
    risk: :destructive,
    confirm: :destructive,
    undo: :irreversible,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          source: "manual",
          from: "2026-11-01",
          to: "2026-11-30"
        },
        output: %{source_id: Schemas.ids().id, from: "2026-11-01", to: "2026-11-30"},
        note: "drop November"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- AdSpend.delete_range(opts[:target], input.source, input.from, input.to),
         do: {:ok, %{source_id: s.id, from: input.from, to: input.to}}
  end
end

defmodule Ket.Ops.AdSpend.RecomputeFx do
  @moduledoc "Op `ad_spend.recompute_fx` (22 §9.5)."
  alias Ket.AdSpend
  alias Ket.Ops.AdSpend.{RunView, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendRecomputeFxInput",
      type: :object,
      properties:
        Map.put(Schemas.env(), :source, %Schema{
          type: :string,
          description: "one source (default all)"
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendRecomputeFxOutput",
      type: :object,
      properties: %{runs: %Schema{type: :array, items: RunView}}
    })
  end

  use Ket.Op,
    name: "ad_spend.recompute_fx",
    summary: "Recompute ad spend in the reporting currency",
    description:
      "After the env's FX table or reporting currency changed (revenue_settings.update): rewrites the " <>
        "reporting-currency spend and conversion value of every row (all sources, or one) from the account " <>
        "currency amounts. One recompute_fx run per source with rows rewritten and skipped (no rate).",
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ad-spend/recompute-fx"},
    risk: :write,
    toolset: :ad_spend,
    long_running: true,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{
          runs: [
            Schemas.run_example(%{
              kind: "recompute_fx",
              stats: %{"rows" => 310, "rewritten" => 310, "skipped" => 0, "reporting" => "EUR"},
              job_id: nil,
              created_by: "member:mem_01h455vb4pex5vsknk084sn02q"
            })
          ]
        },
        note: "every source"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, runs} <-
           AdSpend.recompute_fx(opts[:target], input.source, Schemas.created_by(actor)),
         do: {:ok, %{runs: Enum.map(runs, &Schemas.run/1)}, %{runs: [nil, length(runs)]}}
  end
end
