defmodule Ket.Ops.AdSpend.RoasSchemas do
  @moduledoc false
  # shared inputs, views and execution options of ad_spend.report, ad_spend_settings.* and ad_campaign_maps.*
  # (22 §10-§11, #423)
  alias Ket.AdSpend.{Goals, Mapping, Report, Settings}
  alias Ket.Groups
  alias Ket.Ops.AdSpend.Schemas
  alias Ket.Ops.Insights.Query
  alias Ket.Query.Ast
  alias Ket.Tenancy
  alias OpenApiSpex.Schema

  def goal,
    do: %Schema{
      type: :object,
      additionalProperties: true,
      description:
        "{key?, name?, kind: event|saved|table, revenue?, customer?}; event: event, filters (insight filters), " <>
          "count (total|unique), value_property, currency_property, currency; saved: key of a default goal; " <>
          "table: table, columns {timestamp, user_id|distinct_id, utm_source, utm_medium, utm_campaign, " <>
          "utm_content, utm_term, value, currency}, where [{column, op (eq neq gt gte lt lte in nin), value}]"
    }

  def goals, do: %Schema{type: :array, items: goal(), maxItems: Goals.max()}

  def range(description),
    do: %{Ast.DateRange.schema() | description: description}

  def map_fields,
    do: %{
      name: %Schema{type: :string, maxLength: 120},
      source: %Schema{
        type: :string,
        description: "spend selector: a spend source (`ads_` id or name)"
      },
      platform: %Schema{
        type: :string,
        maxLength: 40,
        description: "spend selector: platform, e.g. google_ads"
      },
      campaign_id: %Schema{
        type: :string,
        maxLength: 200,
        description: "spend selector: campaign id"
      },
      campaign_pattern: %Schema{
        type: :string,
        maxLength: 200,
        description: "spend selector: campaign name glob (`*`)"
      },
      utm_source: %Schema{type: :string, maxLength: 200, description: "touch selector: glob"},
      utm_medium: %Schema{type: :string, maxLength: 200, description: "touch selector: glob"},
      utm_campaign: %Schema{type: :string, maxLength: 200, description: "touch selector: glob"},
      utm_id: %Schema{type: :string, maxLength: 200, description: "touch selector: exact utm_id"},
      enabled: %Schema{type: :boolean}
    }

  defmodule MapView do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdCampaignMap",
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        name: %Schema{type: :string, nullable: true},
        source_id: %Schema{type: :string, nullable: true},
        platform: %Schema{type: :string, nullable: true},
        campaign_id: %Schema{type: :string, nullable: true},
        campaign_pattern: %Schema{type: :string, nullable: true},
        utm_source: %Schema{type: :string, nullable: true},
        utm_medium: %Schema{type: :string, nullable: true},
        utm_campaign: %Schema{type: :string, nullable: true},
        utm_id: %Schema{type: :string, nullable: true},
        enabled: %Schema{type: :boolean},
        created_by: %Schema{type: :string},
        inserted_at: %Schema{type: :string, format: :"date-time"},
        updated_at: %Schema{type: :string, format: :"date-time"}
      },
      required: [:id, :enabled]
    })
  end

  @map_keys ~w(id name source_id platform campaign_id campaign_pattern utm_source utm_medium utm_campaign utm_id
    enabled created_by inserted_at updated_at)a

  def map_view(m), do: Map.take(m, @map_keys)

  def map_example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "acm_01h455vb4pex5vsknk084sn02q",
          name: "Brand search",
          source_id: nil,
          platform: "google_ads",
          campaign_id: "1234567890",
          campaign_pattern: nil,
          utm_source: "google",
          utm_medium: nil,
          utm_campaign: "brand*",
          utm_id: nil,
          enabled: true,
          created_by: "member:mem_01h455vb4pex5vsknk084sn02q",
          inserted_at: "2026-12-01T10:00:00Z",
          updated_at: "2026-12-01T10:00:00Z"
        },
        over
      )

  defmodule SettingsView do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSettings",
      type: :object,
      properties: %{
        source_aliases: %Schema{
          type: :object,
          additionalProperties: true,
          description: "in effect"
        },
        default_aliases: %Schema{type: :object, additionalProperties: true},
        aliases_customized: %Schema{type: :boolean},
        goals: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}},
        kpis: %Schema{type: :array, items: %Schema{type: :string}},
        match_coverage_target: %Schema{type: :integer},
        filter_test_accounts: %Schema{type: :boolean},
        test_account_filters: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true}
        }
      },
      required: [:source_aliases, :goals, :kpis]
    })
  end

  def settings_view(%Settings{} = s),
    do: %{
      source_aliases: Settings.aliases(s),
      default_aliases: Mapping.default_aliases(),
      aliases_customized: not is_nil(s.source_aliases),
      goals: s.goals || [],
      kpis: Settings.kpis(s),
      match_coverage_target: s.match_coverage_target,
      filter_test_accounts: s.filter_test_accounts,
      test_account_filters: s.test_account_filters || []
    }

  def settings_example(over \\ %{}),
    do:
      Map.merge(
        %{
          source_aliases: Mapping.default_aliases(),
          default_aliases: Mapping.default_aliases(),
          aliases_customized: false,
          goals: [
            %{
              "key" => "purchase",
              "name" => "Purchase",
              "kind" => "event",
              "event" => "purchase",
              "revenue" => true
            }
          ],
          kpis: [
            "spend",
            "conversions:purchase",
            "cost_per_conversion:purchase",
            "revenue",
            "roas"
          ],
          match_coverage_target: 80,
          filter_test_accounts: true,
          test_account_filters: []
        },
        over
      )

  @doc false
  # Ket.Query context and executor options of the env's reports (tests pass `conn`, `canon_fn`, `database`)
  def exec(actor, input, opts) do
    target = opts[:target]

    Keyword.merge(
      [
        cache: if(Map.get(input, :refresh) == true, do: :refresh, else: true),
        config_version: target.env.config_version,
        env_id: target.env_id,
        timezone: Tenancy.get_project(target.project_id).timezone,
        database: Query.database(),
        group_types: Groups.type_indexes(target.project_id),
        request_id: actor.request_id
      ],
      Keyword.take(opts, [:conn, :canon_fn, :database])
    )
  end

  def env, do: Schemas.env()

  def report_models, do: Report.models()
end

defmodule Ket.Ops.AdSpend.Report do
  @moduledoc "Op `ad_spend.report` (22 §10.1-§10.4)."
  alias Ket.AdSpend.{Report, Roas}
  alias Ket.{Authz, Error}
  alias Ket.Ops.AdSpend.{RoasSchemas, Schemas}
  alias Ket.Query.{Ast, Attribution}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendReportInput",
      type: :object,
      properties:
        Map.merge(RoasSchemas.env(), %{
          date_range: Ast.DateRange.schema(),
          compare: %Schema{
            type: :string,
            enum: ~w(none previous custom),
            description: "default none"
          },
          compare_range: RoasSchemas.range("compare custom: the other period"),
          model: %Schema{
            type: :string,
            enum: Report.models(),
            description: "default last_non_direct"
          },
          lookback_days: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 180,
            description: "default 30"
          },
          half_life_days: Attribution.half_life_schema(),
          goals: RoasSchemas.goals(),
          group_by: %Schema{
            type: :string,
            enum: Report.group_bys(),
            description: "default campaign"
          },
          split_by: %Schema{
            type: :string,
            enum: Report.splits(),
            description: "series split, default none"
          },
          interval: %Schema{
            type: :string,
            enum: ~w(day week),
            description: "series bucket, default day"
          },
          filter_test_accounts: %Schema{
            type: :boolean,
            description: "default the ad spend setting (on)"
          },
          include_unpaid: %Schema{type: :boolean, description: "default true"},
          filters: %Schema{
            type: :array,
            items: Ast.Filter.schema(),
            description: "on the conversions"
          },
          limit: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 1000,
            description: "rows, default 100"
          },
          refresh: %Schema{type: :boolean, description: "skip the result cache"}
        }),
      required: [:env_id, :date_range],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendReportOutput",
      type: :object,
      properties: %{
        model: %Schema{type: :string},
        group_by: %Schema{type: :string},
        split_by: %Schema{type: :string},
        interval: %Schema{type: :string},
        lookback_days: %Schema{type: :integer},
        half_life_days: %Schema{type: :integer},
        timezone: %Schema{type: :string},
        currency: %Schema{type: :string},
        goals: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}},
        kpis: %Schema{type: :array, items: %Schema{type: :string}},
        rows: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true},
          description:
            "key, label, the group_by fields, spend, impressions, clicks, goals {key: {conversions, value, " <>
              "cost_per_conversion}}, revenue, roas, cost_per_customer, reported_conversions, reported_value, " <>
              "reported_roas, reported_cost_per_conversion; with compare also previous and change"
        },
        unattributed: %Schema{type: :object, additionalProperties: true, nullable: true},
        unpaid: %Schema{type: :object, additionalProperties: true, nullable: true},
        totals: %Schema{type: :object, additionalProperties: true},
        series: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}},
        coverage: %Schema{
          type: :number,
          nullable: true,
          description: "share of spend mapped to touchpoints"
        },
        coverage_target: %Schema{type: :number},
        truncated: %Schema{type: :boolean},
        truncated_counts: %Schema{
          type: :object,
          properties: %{
            conversions: %Schema{type: :integer},
            touchpoints: %Schema{type: :integer}
          },
          description: "conversions and touchpoints over the caps of 500 per user, left out"
        },
        meta: %Schema{type: :object, additionalProperties: true}
      },
      required: [:rows, :totals, :series, :goals]
    })
  end

  @example_row %{
    key: "campaign:google_ads:1234567890",
    label: "Winter sale",
    platform: "google_ads",
    campaign_id: "1234567890",
    campaign: "Winter sale",
    spend: 1520.25,
    impressions: 182_000,
    clicks: 4100,
    goals: %{"purchase" => %{conversions: 96.0, value: 6080.0, cost_per_conversion: 15.84}},
    revenue: 6080.0,
    roas: 4.0,
    cost_per_customer: nil,
    reported_conversions: 104.0,
    reported_value: 6400.0,
    reported_roas: 4.21,
    reported_cost_per_conversion: 14.62
  }

  use Ket.Op,
    name: "ad_spend.report",
    summary: "ROAS and cost per conversion",
    description: """
    Ad spend joined with Ket's attribution. Each goal (1-10; default the ad spend settings' goals; kinds event,
    saved, table) gives conversions and cost per conversion; the goal with revenue: true gives revenue and ROAS,
    customer: true cost per customer. Conversions are credited by model (first_touch, last_touch,
    last_non_direct, linear, time_decay with half_life_days (default 7), position_based 40/20/40) to the user's
    sessions within lookback_days (newest 500 touchpoints and conversions per user; truncated_counts). Spend maps to touchpoints by manual maps
    (ad_campaign_maps), utm_id = campaign id, normalized utm_campaign = campaign name, then platform (click ids,
    source aliases). Rows by group_by (channel, channel_source, platform, source, campaign, ad_group, ad,
    utm_medium, utm_content, utm_term; null where a side has no key) with the platforms' reported numbers,
    plus unattributed spend, unpaid conversions, totals, series by interval split by platform or campaign, and
    with compare previous/custom each value's previous and change. Needs insights:read too.
    """,
    permission: "ad_spend:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ad-spend/report"},
    risk: :read,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          date_range: %{from: "-30d"},
          goals: [%{name: "Purchase", event: "purchase", revenue: true}]
        },
        output: %{
          model: "last_non_direct",
          group_by: "campaign",
          split_by: "none",
          interval: "day",
          lookback_days: 30,
          half_life_days: 7,
          timezone: "UTC",
          currency: "USD",
          goals: [
            %{key: "purchase", name: "Purchase", kind: "event", revenue: true, customer: false}
          ],
          kpis: [
            "spend",
            "conversions:purchase",
            "cost_per_conversion:purchase",
            "revenue",
            "roas"
          ],
          rows: [@example_row],
          unattributed: nil,
          unpaid: nil,
          totals: Map.drop(@example_row, [:key, :label, :platform, :campaign_id, :campaign]),
          series: [
            %{
              date: "2026-11-30",
              split: nil,
              spend: 50.5,
              goals: %{"purchase" => %{conversions: 3.0, cost_per_conversion: 16.83}},
              revenue: 210.0,
              roas: 4.16,
              cost_per_customer: nil
            }
          ],
          coverage: 1.0,
          coverage_target: 0.8,
          truncated: false,
          truncated_counts: %{conversions: 0, touchpoints: 0},
          meta: %{query_ms: 40}
        },
        note: "purchases of the last 30 days by campaign"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    if Authz.can?(actor, "insights:read", target) do
      Roas.report(target, Map.from_struct(input), RoasSchemas.exec(actor, input, opts))
    else
      {:error, Error.new(:forbidden, "ad_spend.report needs insights:read too")}
    end
  end
end

defmodule Ket.Ops.AdSpendSettings.Get do
  @moduledoc "Op `ad_spend_settings.get` (22 §10.7)."
  alias Ket.AdSpend.Roas
  alias Ket.Ops.AdSpend.{RoasSchemas, Schemas}
  alias Ket.Ops.AdSpend.RoasSchemas.SettingsView

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSettingsGetInput",
      type: :object,
      properties: RoasSchemas.env(),
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ad_spend_settings.get",
    summary: "Get the ad spend settings",
    description:
      "The environment's ad spend settings: utm_source aliases per platform (defaults marked by " <>
        "aliases_customized), the default report goals, the KPI strip, the mapping coverage target (percent) and " <>
        "the test-account filter.",
    permission: "ad_spend:read",
    scope: :environment,
    input: Input,
    output: SettingsView,
    http: {:get, "/api/v1/environments/:env_id/ad-spend/settings"},
    risk: :read,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: RoasSchemas.settings_example(),
        note: "defaults plus one goal"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, RoasSchemas.settings_view(Roas.settings(opts[:target].env_id))}
end

defmodule Ket.Ops.AdSpendSettings.Update do
  @moduledoc "Op `ad_spend_settings.update` (22 §10.7)."
  alias Ket.AdSpend.Roas
  alias Ket.Ops.AdSpend.{RoasSchemas, Schemas}
  alias Ket.Ops.AdSpend.RoasSchemas.SettingsView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendSettingsUpdateInput",
      type: :object,
      properties:
        Map.merge(RoasSchemas.env(), %{
          source_aliases: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :array, items: %Schema{type: :string}},
            description:
              "{platform: [utm_source]} replacing the aliases (a value belongs to one platform)"
          },
          reset_aliases: %Schema{type: :boolean, description: "back to the default aliases"},
          add_source_aliases: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :array, items: %Schema{type: :string}},
            description: "{platform: [utm_source]} added to the aliases in effect"
          },
          remove_source_aliases: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :array, items: %Schema{type: :string}},
            description: "{platform: [utm_source]} removed from the aliases in effect"
          },
          goal_flags: %Schema{
            type: :array,
            maxItems: 10,
            items: %Schema{
              type: :object,
              properties: %{
                key: %Schema{type: :string},
                flag: %Schema{type: :string, enum: ["revenue", "customer"]},
                value: %Schema{type: :boolean}
              },
              required: [:key, :flag, :value],
              additionalProperties: false
            },
            description: "sets revenue or customer on default goals by key, keeping the rest"
          },
          goals: %{RoasSchemas.goals() | description: "default goals (not saved goals)"},
          kpis: %Schema{
            type: :array,
            items: %Schema{type: :string},
            minItems: 1,
            maxItems: 6,
            description:
              "spend, revenue, roas, cost_per_customer, conversions:<goal>, cost_per_conversion:<goal>, " <>
                "reported_conversions, reported_value, reported_roas, reported_cost_per_conversion, impressions, clicks"
          },
          match_coverage_target: %Schema{type: :integer, minimum: 0, maximum: 100},
          filter_test_accounts: %Schema{type: :boolean},
          test_account_filters: %Schema{
            type: :array,
            items: %Schema{type: :object, additionalProperties: true},
            maxItems: 20,
            description: "insight filters that define the test accounts"
          }
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ad_spend_settings.update",
    summary: "Update the ad spend settings",
    description:
      "Changes the environment's ad spend settings (fields given): source_aliases replaces the aliases " <>
        "(lowercased; a value listed for two platforms is refused), reset_aliases restores the defaults, goals " <>
        "(the default report goals, at most one revenue and one customer goal), kpis (1-6), " <>
        "match_coverage_target, filter_test_accounts and test_account_filters. add_source_aliases, " <>
        "remove_source_aliases and goal_flags patch the current aliases and goals instead of replacing them.",
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: SettingsView,
    http: {:patch, "/api/v1/environments/:env_id/ad-spend/settings"},
    risk: :write,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          source_aliases: %{"meta_ads" => ["facebook", "ig"]}
        },
        output:
          RoasSchemas.settings_example(%{
            source_aliases: %{"meta_ads" => ["facebook", "ig"]},
            aliases_customized: true
          }),
        note: "Meta's aliases only"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    patches = [:add_source_aliases, :remove_source_aliases, :goal_flags]
    attrs = Schemas.params(input, [:env_id, :reset_aliases | patches])
    attrs = if input.reset_aliases == true, do: Map.put(attrs, "source_aliases", nil), else: attrs
    env_id = opts[:target].env_id

    with {:ok, attrs} <- Roas.patch_settings(env_id, attrs, Map.take(input, patches)),
         {:ok, {old, new}} <- Roas.update_settings(env_id, attrs) do
      changes =
        for f <-
              ~w(source_aliases goals kpis match_coverage_target filter_test_accounts test_account_filters)a,
            Map.get(old, f) != Map.get(new, f),
            into: %{},
            do: {f, [Map.get(old, f), Map.get(new, f)]}

      {:ok, RoasSchemas.settings_view(new), changes}
    end
  end
end

defmodule Ket.Ops.AdCampaignMaps.List do
  @moduledoc "Op `ad_campaign_maps.list` (22 §10.2)."
  alias Ket.AdSpend.Roas
  alias Ket.Ops.AdSpend.{RoasSchemas, Schemas}
  alias Ket.Ops.AdSpend.RoasSchemas.MapView
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdCampaignMapsListInput",
      type: :object,
      properties: Map.merge(RoasSchemas.env(), Page.input()),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdCampaignMapsListOutput",
      type: :object,
      properties: %{maps: %Schema{type: :array, items: MapView}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "ad_campaign_maps.list",
    summary: "List campaign maps",
    description:
      "The environment's manual campaign maps in match order (oldest first; the first match wins): a spend " <>
        "selector (source, platform, campaign_id, campaign_pattern) and a touch selector (utm_source, utm_medium, " <>
        "utm_campaign globs, utm_id). Paged with limit/after.",
    permission: "ad_spend:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/ad-spend/maps"},
    risk: :read,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{maps: [RoasSchemas.map_example()], next: nil},
        note: "every map"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <- Roas.page_maps(opts[:target], Page.opts(input)),
         do: {:ok, %{maps: Enum.map(rows, &RoasSchemas.map_view/1), next: next}}
  end
end

defmodule Ket.Ops.AdCampaignMaps.Fields do
  @moduledoc false
  # the source selector names a spend source by id or name: stored as its id
  alias Ket.AdSpend
  alias Ket.Ops.AdSpend.Schemas

  def attrs(target, input) do
    attrs = Schemas.params(input, [:env_id, :id, :source])

    case Map.get(input, :source) do
      nil ->
        {:ok, attrs}

      "" ->
        {:ok, Map.put(attrs, "source_id", nil)}

      ref ->
        with {:ok, s} <- AdSpend.get(target, ref), do: {:ok, Map.put(attrs, "source_id", s.id)}
    end
  end
end

defmodule Ket.Ops.AdCampaignMaps.Create do
  @moduledoc "Op `ad_campaign_maps.create` (22 §10.2)."
  alias Ket.AdSpend.Roas
  alias Ket.Ops.AdCampaignMaps.Fields
  alias Ket.Ops.AdSpend.{RoasSchemas, Schemas}
  alias Ket.Ops.AdSpend.RoasSchemas.MapView

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdCampaignMapsCreateInput",
      type: :object,
      properties: Map.merge(RoasSchemas.env(), RoasSchemas.map_fields()),
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ad_campaign_maps.create",
    summary: "Create a campaign map",
    description:
      "Maps spend to touchpoints by hand (rule 1 of the ad spend mapping, before utm_id, name and platform): " <>
        "spend rows matching the spend selector (source, platform, campaign_id, campaign_pattern; at least one) " <>
        "meet sessions matching the touch selector (utm_source, utm_medium, utm_campaign globs with *, utm_id; at " <>
        "least one). Applies at query time to all history. ad_campaign_maps.preview shows the matches first.",
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: MapView,
    http: {:post, "/api/v1/environments/:env_id/ad-spend/maps"},
    risk: :write,
    undo: {:inverse, "ad_campaign_maps.delete"},
    toolset: :ad_spend,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          name: "Brand search",
          platform: "google_ads",
          campaign_id: "1234567890",
          utm_source: "google",
          utm_campaign: "brand*"
        },
        output: RoasSchemas.map_example(),
        note: "a Google campaign to its brand UTM campaigns"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, attrs} <- Fields.attrs(opts[:target], input),
         {:ok, m} <- Roas.create_map(opts[:target], attrs, Schemas.created_by(actor)),
         do: {:ok, RoasSchemas.map_view(m)}
  end
end

defmodule Ket.Ops.AdCampaignMaps.Update do
  @moduledoc "Op `ad_campaign_maps.update` (22 §10.2)."
  alias Ket.AdSpend.{CampaignMap, Roas}
  alias Ket.Ops.AdCampaignMaps.Fields
  alias Ket.Ops.AdSpend.{RoasSchemas, Schemas}
  alias Ket.Ops.AdSpend.RoasSchemas.MapView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdCampaignMapsUpdateInput",
      type: :object,
      properties:
        RoasSchemas.env()
        |> Map.merge(RoasSchemas.map_fields())
        |> Map.put(:id, %Schema{type: :string, description: "`acm_` id"}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ad_campaign_maps.update",
    summary: "Update a campaign map",
    description:
      "Changes a campaign map's selectors, name or enabled flag (fields given; an empty string clears a " <>
        "selector field). Each selector keeps at least one field.",
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: MapView,
    http: {:patch, "/api/v1/environments/:env_id/ad-spend/maps/:id"},
    risk: :write,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          id: "acm_01h455vb4pex5vsknk084sn02q",
          enabled: false
        },
        output: RoasSchemas.map_example(%{enabled: false}),
        note: "pause a map"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, attrs} <- Fields.attrs(opts[:target], input),
         {:ok, {old, new}} <- Roas.update_map(opts[:target], input.id, attrs) do
      changes =
        for f <- CampaignMap.fields(),
            Map.get(old, f) != Map.get(new, f),
            into: %{},
            do: {f, [Map.get(old, f), Map.get(new, f)]}

      {:ok, RoasSchemas.map_view(new), changes}
    end
  end
end

defmodule Ket.Ops.AdCampaignMaps.Delete do
  @moduledoc "Op `ad_campaign_maps.delete` (22 §10.2)."
  alias Ket.AdSpend.Roas
  alias Ket.Ops.AdSpend.{RoasSchemas, Schemas}
  alias Ket.Ops.AdSpend.RoasSchemas.MapView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdCampaignMapsDeleteInput",
      type: :object,
      properties:
        Map.put(RoasSchemas.env(), :id, %Schema{type: :string, description: "`acm_` id"}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "ad_campaign_maps.delete",
    summary: "Delete a campaign map",
    description:
      "Deletes a campaign map; reports map its spend by the other rules again (at query time, all history).",
    permission: "ad_spend:write",
    scope: :environment,
    input: Input,
    output: MapView,
    http: {:delete, "/api/v1/environments/:env_id/ad-spend/maps/:id"},
    risk: :write,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, id: "acm_01h455vb4pex5vsknk084sn02q"},
        output: RoasSchemas.map_example(),
        note: "remove a map"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, m} <- Roas.delete_map(opts[:target], input.id),
         do: {:ok, RoasSchemas.map_view(m), %{id: [m.id, nil]}}
  end
end

defmodule Ket.Ops.AdCampaignMaps.Suggest do
  @moduledoc "Op `ad_campaign_maps.suggest` (22 §10.2)."
  alias Ket.AdSpend.Roas
  alias Ket.Ops.AdSpend.{RoasSchemas, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdCampaignMapsSuggestInput",
      type: :object,
      properties:
        Map.merge(RoasSchemas.env(), %{
          date_range: RoasSchemas.range("default the last 30 days"),
          limit: %Schema{type: :integer, minimum: 1, maximum: 100, description: "default 20"}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdCampaignMapsSuggestOutput",
      type: :object,
      properties: %{
        currency: %Schema{type: :string, description: "the reporting currency of spend"},
        suggestions: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true},
          description:
            "platform, campaign_id, campaign_name, spend (unattributed), utm_campaign, sessions, score (0..1)"
        }
      }
    })
  end

  use Ket.Op,
    name: "ad_campaign_maps.suggest",
    summary: "Suggest campaign maps",
    description:
      "For spend in date_range that maps to no touchpoint (Unattributed), proposes the unmatched utm_campaign " <>
        "of the sessions most similar to each campaign's name (Jaro similarity ≥ 0.6 on normalized names), best " <>
        "first. Create one with ad_campaign_maps.create (campaign_id or platform + utm_campaign).",
    permission: "ad_spend:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ad-spend/maps/suggest"},
    risk: :read,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{
          currency: "USD",
          suggestions: [
            %{
              platform: "meta_ads",
              campaign_id: "23850000000",
              campaign_name: "Winter Retargeting",
              spend: 812.4,
              utm_campaign: "winter_retarget",
              sessions: 1240,
              score: 0.912
            }
          ]
        },
        note: "unmapped Meta spend"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    params = %{date_range: input.date_range || %{from: "-30d"}, limit: input.limit}

    with {:ok, list, currency} <-
           Roas.suggest(opts[:target], params, RoasSchemas.exec(actor, input, opts)) do
      {:ok,
       %{
         currency: currency,
         suggestions:
           Enum.map(list, fn s ->
             s |> Map.delete(:spend_micros) |> Map.put(:spend, s.spend_micros / 1_000_000)
           end)
       }}
    end
  end
end

defmodule Ket.Ops.AdCampaignMaps.Preview do
  @moduledoc "Op `ad_campaign_maps.preview` (22 §10.2)."
  alias Ket.AdSpend.{CampaignMap, Roas}
  alias Ket.Ops.AdCampaignMaps.Fields
  alias Ket.Ops.AdSpend.{RoasSchemas, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdCampaignMapsPreviewInput",
      type: :object,
      properties:
        RoasSchemas.env()
        |> Map.merge(RoasSchemas.map_fields())
        |> Map.put(:date_range, RoasSchemas.range("default the last 30 days")),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdCampaignMapsPreviewOutput",
      type: :object,
      properties: %{
        currency: %Schema{type: :string, description: "the reporting currency of spend"},
        spend: %Schema{type: :number},
        sessions: %Schema{type: :integer},
        campaigns: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true}
        },
        touches: %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}}
      }
    })
  end

  use Ket.Op,
    name: "ad_campaign_maps.preview",
    summary: "Preview a campaign map",
    description:
      "What a campaign map (its fields, not saved) matches in date_range: the spend campaigns its spend selector " <>
        "takes (platform, campaign_id, campaign_name, spend) and the session touches its touch selector takes " <>
        "(utm_source, utm_medium, utm_campaign, utm_id, sessions), top 50 of each, with totals.",
    permission: "ad_spend:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ad-spend/maps/preview"},
    risk: :read,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, platform: "google_ads", utm_campaign: "brand*"},
        output: %{
          currency: "USD",
          spend: 410.0,
          sessions: 920,
          campaigns: [
            %{
              platform: "google_ads",
              campaign_id: "1234567890",
              campaign_name: "Brand",
              spend: 410.0
            }
          ],
          touches: [
            %{
              utm_source: "google",
              utm_medium: "cpc",
              utm_campaign: "brand_exact",
              utm_id: nil,
              sessions: 920
            }
          ]
        },
        note: "a map before saving it"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, attrs} <- Fields.attrs(opts[:target], input) do
      map =
        CampaignMap.fields()
        |> Map.new(&{&1, attrs[Atom.to_string(&1)]})
        |> Map.merge(%{source_uuid: nil, enabled: true})

      Roas.preview(
        opts[:target],
        map,
        %{date_range: input.date_range || %{from: "-30d"}},
        RoasSchemas.exec(actor, input, opts)
      )
    end
  end
end

defmodule Ket.Ops.AdSpend.AuditSchemas do
  @moduledoc false
  # shared parts of ad_spend.audit and ad_spend.diagnose (22 §10.6, #544)
  alias Ket.AdSpend.{Audit, Fixes}
  alias Ket.{Authz, Error}
  alias Ket.Ops.AdSpend.{RoasSchemas, Schemas}
  alias OpenApiSpex.Schema

  def input(title),
    do: %{
      title: title,
      type: :object,
      properties:
        Map.merge(RoasSchemas.env(), %{
          date_range: RoasSchemas.range("default the last 30 days"),
          refresh: %Schema{type: :boolean, description: "skip the result cache"}
        }),
      required: [:env_id],
      additionalProperties: false
    }

  def objects(description),
    do: %Schema{
      type: :array,
      items: %Schema{type: :object, additionalProperties: true},
      description: description
    }

  def fix_schema,
    do: %Schema{
      type: :array,
      items: %Schema{type: :object, additionalProperties: true},
      description:
        "{id, kind (#{Enum.join(Fixes.kinds(), ", ")}), safe, title, op, input, preview [{path, before, " <>
          "after}], undo {op, input, from_result: keys of the applied call's output to add}, page, params}"
    }

  def fix_example,
    do: %{
      id: "add_source_alias:1x2y3z",
      kind: "add_source_alias",
      safe: true,
      title: "Count utm_source bingads as microsoft_ads",
      op: "ad_spend_settings.update",
      input: %{
        env_id: Schemas.ids().env_id,
        source_aliases: %{"microsoft_ads" => ["bing", "microsoft", "msads", "bingads"]}
      },
      preview: [
        %{
          path: "source_aliases.microsoft_ads",
          before: ["bing", "microsoft", "msads"],
          after: ["bing", "microsoft", "msads", "bingads"]
        }
      ],
      undo: %{
        op: "ad_spend_settings.update",
        input: %{env_id: Schemas.ids().env_id, reset_aliases: true},
        from_result: []
      },
      page: nil,
      params: nil
    }

  def counts(over \\ %{}), do: Map.merge(Map.new(Audit.types(), &{&1, 0}), over)

  def params(input), do: %{date_range: input.date_range || %{from: "-30d"}}

  def allowed(actor, target, name) do
    if Authz.can?(actor, "insights:read", target),
      do: :ok,
      else: {:error, Error.new(:forbidden, "#{name} needs insights:read too")}
  end
end

defmodule Ket.Ops.AdSpend.Audit do
  @moduledoc "Op `ad_spend.audit` (22 §10.6)."
  alias Ket.AdSpend.Roas
  alias Ket.Ops.AdSpend.{AuditSchemas, RoasSchemas, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(AuditSchemas.input("AdSpendAuditInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendAuditOutput",
      type: :object,
      properties: %{
        currency: %Schema{type: :string},
        issues:
          AuditSchemas.objects(
            "type, count, spend (reporting currency) or sessions, samples (≤ 10), fixes (as diagnose)"
          ),
        counts: %Schema{type: :object, additionalProperties: %Schema{type: :integer}},
        spend_campaigns:
          AuditSchemas.objects("platform, campaign_id, campaign_name, spend, linked (≤ 200)"),
        utm_campaigns:
          AuditSchemas.objects("utm_campaign, sessions, sources, matched, platform (≤ 200)"),
        coverage: %Schema{type: :number, nullable: true},
        platforms: AuditSchemas.objects("platform, spend, mapped, coverage")
      },
      required: [:issues, :counts, :spend_campaigns, :utm_campaigns]
    })
  end

  use Ket.Op,
    name: "ad_spend.audit",
    summary: "Audit UTM tagging against ad spend",
    description: """
    Typed issues of how sessions' UTM tags meet ad spend in date_range (default 30 days): not_linked (a campaign
    with spend no session maps to), name_collision (campaigns whose normalized names are equal), missing_source
    (utm_campaign without utm_source), unknown_source (a paid-medium utm_source no alias knows), source_mismatch
    (utm_campaign of one platform's campaign with another platform's source) and untagged_spend (a platform with
    spend and no sessions). Each issue has counts, samples and typed fixes (an Op call with its undo). Also the two
    lists of the map picker (spend campaigns, utm_campaign values with sessions) and coverage per platform.
    Needs insights:read too.
    """,
    permission: "ad_spend:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ad-spend/audit"},
    risk: :read,
    toolset: :ad_spend,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{
          currency: "USD",
          issues: [
            %{
              type: "unknown_source",
              count: 1,
              spend: nil,
              sessions: 412,
              samples: [
                %{
                  utm_source: "bingads",
                  sessions: 412,
                  utm_campaigns: ["brand_exact"],
                  platform: "microsoft_ads"
                }
              ],
              fixes: [AuditSchemas.fix_example()]
            }
          ],
          counts: AuditSchemas.counts(%{"unknown_source" => 1}),
          spend_campaigns: [
            %{
              platform: "microsoft_ads",
              campaign_id: "9001",
              campaign_name: "Brand Exact",
              spend: 310.0,
              linked: false
            }
          ],
          utm_campaigns: [
            %{
              utm_campaign: "brand_exact",
              sessions: 412,
              sources: ["bingads"],
              matched: true,
              platform: "microsoft_ads"
            }
          ],
          coverage: 0.0,
          platforms: [
            %{platform: "microsoft_ads", spend: 310.0, mapped: 0.0, coverage: 0.0}
          ]
        },
        note: "a Microsoft Ads source no alias knows"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with :ok <- AuditSchemas.allowed(actor, target, "ad_spend.audit"),
         do: Roas.audit(target, AuditSchemas.params(input), RoasSchemas.exec(actor, input, opts))
  end
end

defmodule Ket.Ops.AdSpend.Diagnose do
  @moduledoc "Op `ad_spend.diagnose` (22 §10.6)."
  alias Ket.AdSpend.Roas
  alias Ket.Ops.AdSpend.{AuditSchemas, RoasSchemas, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(AuditSchemas.input("AdSpendDiagnoseInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AdSpendDiagnoseOutput",
      type: :object,
      properties: %{
        ready: %Schema{type: :integer},
        total: %Schema{type: :integer},
        readiness:
          AuditSchemas.objects(
            "key (spend_connected, goal, revenue_goal, customer_goal, coverage, versions), ok, detail, fixes"
          ),
        sources:
          AuditSchemas.objects(
            "id, name, kind, platform, enabled, status, status_reason, last_error, last_success_at, " <>
              "freshness_hours, stale, api_version, sunset, sunsetting"
          ),
        coverage: %Schema{
          type: :object,
          additionalProperties: true,
          description: "value (mapped share of spend), target, platforms"
        },
        issues: %Schema{type: :object, additionalProperties: %Schema{type: :integer}},
        detected:
          AuditSchemas.objects(
            "platform, sessions, click_sessions, kind (integration or template): paid traffic of the last 7 " <>
              "days without a source"
          ),
        fixes: AuditSchemas.fix_schema(),
        currency: %Schema{type: :string},
        analytics_error: %Schema{type: :string, nullable: true}
      },
      required: [:ready, :total, :readiness, :sources, :issues, :detected, :fixes]
    })
  end

  use Ket.Op,
    name: "ad_spend.diagnose",
    summary: "Diagnose ad spend and ROAS",
    description: """
    One call that explains why ROAS or cost per conversion is empty or wrong: the readiness checklist (ready of 6:
    spend_connected, goal, revenue_goal, customer_goal, coverage of mapped spend vs the target, versions near
    sunset), each source's health (status, freshness, stale, last error, API version and sunset), coverage per
    platform, the UTM audit's issue counts, platforms with paid sessions in the last 7 days but no spend source,
    and typed fixes. A safe fix is an Op call (op, input) with its undo; apply it with that Op (it is audited),
    then call diagnose again. Unsafe fixes name the page to open. Needs insights:read too.
    """,
    permission: "ad_spend:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/ad-spend/diagnose"},
    risk: :read,
    toolset: :insights,
    core: true,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{
          ready: 4,
          total: 6,
          readiness: [
            %{key: "spend_connected", ok: true, detail: %{sources: 1, stale: []}, fixes: []},
            %{key: "goal", ok: true, detail: %{goals: 1}, fixes: []},
            %{key: "revenue_goal", ok: true, detail: nil, fixes: []},
            %{key: "customer_goal", ok: false, detail: nil, fixes: []},
            %{
              key: "coverage",
              ok: false,
              detail: %{value: 0.62, target: 0.8},
              fixes: [AuditSchemas.fix_example()]
            },
            %{key: "versions", ok: true, detail: %{due: []}, fixes: []}
          ],
          sources: [
            %{
              id: Schemas.ids().id,
              name: "google-main",
              kind: "integration",
              platform: "google_ads",
              enabled: true,
              status: "ok",
              freshness_hours: 3.2,
              stale: false,
              api_version: "v23",
              sunset: "2027-02-01",
              sunsetting: false
            }
          ],
          coverage: %{
            value: 0.62,
            target: 0.8,
            platforms: [
              %{platform: "google_ads", spend: 1520.25, mapped: 942.0, coverage: 0.62}
            ]
          },
          issues: AuditSchemas.counts(%{"not_linked" => 2, "unknown_source" => 1}),
          detected: [
            %{
              platform: "microsoft_ads",
              sessions: 1240,
              click_sessions: 1240,
              kind: "template"
            }
          ],
          fixes: [AuditSchemas.fix_example()],
          currency: "USD",
          analytics_error: nil
        },
        note: "coverage below the target and an unknown utm_source"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with :ok <- AuditSchemas.allowed(actor, target, "ad_spend.diagnose"),
         do:
           Roas.diagnose(
             target,
             AuditSchemas.params(input),
             RoasSchemas.exec(actor, input, opts)
           )
  end
end
