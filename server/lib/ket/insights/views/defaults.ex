defmodule Ket.Insights.Views.Defaults do
  @moduledoc """
  The layouts Ket ships for its views (15 §5.2), each with a `version`: a view row records the version it was
  copied from (`base_version`), and a newer shipped version shows "Review new default" (`update_available`). Bump
  `version` whenever a layout changes; `Ket.Ops.DashboardViewsTest` checks every tile on every build.

  `shape` is `page` (the whole page) or `band` (at most two rows of tiles above an area's list, 15 §5.2).

  As built (#283): every view of 15 §5.2. The time heatmap tiles (Overview, `web`, `ai`) join when the
  `time_heatmap` kind (#280) exists, with a version bump.
  """

  alias Ket.Error
  alias Ket.Insights.Widgets

  # a function, not an attribute: the layouts use the helpers below
  defp views,
    do: %{
      "overview" => %{
        version: 1,
        name: "Overview",
        shape: "page",
        variables: %{"range" => "7d"},
        tiles: [
          %{
            "id" => "kpis",
            "type" => "widget",
            "widget" => "kpi_strip",
            "config" => %{"metrics" => ["events", "ai_requests", "ai_spend"]},
            "w" => 12,
            "h" => 5
          },
          %{
            "id" => "top_events",
            "type" => "widget",
            "widget" => "events.top",
            "config" => %{"limit" => 10},
            "w" => 6,
            "h" => 4
          },
          %{
            "id" => "top_issues",
            "type" => "widget",
            "widget" => "issues.top_unresolved",
            "config" => %{"limit" => 5},
            "w" => 6,
            "h" => 4
          },
          %{
            "id" => "activity",
            "type" => "widget",
            "widget" => "audit.recent",
            "config" => %{"limit" => 6},
            "w" => 12,
            "h" => 3
          }
        ]
      },
      "web" => %{
        version: 2,
        name: "Web analytics",
        shape: "page",
        variables: %{"range" => "7d"},
        tiles: [
          w("kpis", "kpi_strip", %{
            "metrics" => ~w(visitors pageviews sessions bounce_rate session_duration)
          }),
          w("live", "web.live"),
          w("pages", "web.pages", %{"limit" => 10}),
          w("entry", "web.entry_exit", %{"by" => "entry", "limit" => 10}),
          w("sources", "web.sources", %{"by" => "referrers", "limit" => 10}),
          w("devices", "web.devices", %{"by" => "device", "limit" => 10}),
          w("locations", "web.locations", %{"by" => "country", "limit" => 10}),
          w("vitals", "web.vitals"),
          # left out where no `cap` integration is installed (`ViewShape.content/2`, 12 §8)
          w("cap", "cap.overview"),
          w("goals", "web.goals", %{"limit" => 10})
        ]
      },
      "ai" => %{
        version: 1,
        name: "AI",
        shape: "page",
        variables: %{"range" => "7d"},
        tiles: [
          w("kpis", "kpi_strip", %{
            "metrics" =>
              ~w(ai_spend ai_requests ai_tokens ai_cache_hit ai_latency_p95 ai_error_rate)
          }),
          w("spend_by_model", "ai.spend_by", %{"by" => "model", "limit" => 10}),
          w("errors", "ai.errors_by_provider", %{"limit" => 10}),
          w("latency", "ai.latency"),
          w("top_models", "ai.top_models", %{"limit" => 10})
        ]
      },
      "ai_spend" => %{
        version: 1,
        name: "AI spend",
        shape: "page",
        variables: %{"range" => "30d"},
        tiles:
          [w("windows", "ai.spend_windows")] ++
            for(
              by <- ~w(alias model provider key user app),
              do: w("by_" <> by, "ai.spend_by", %{"by" => by, "limit" => 10})
            )
      },
      "revenue" => %{
        version: 1,
        name: "Revenue",
        shape: "page",
        variables: %{"range" => "90d"},
        tiles: [
          w("kpis", "kpi_strip", %{"metrics" => ~w(mrr arr churn)}),
          w("movements", "revenue.movements", %{"limit" => 20})
        ]
      },
      "reliability" => %{
        version: 1,
        name: "Reliability",
        shape: "band",
        variables: %{"range" => "7d"},
        tiles: kpis(~w(crash_free_users crash_free_sessions new_issues regressions))
      },
      "releases" => %{
        version: 1,
        name: "Releases",
        shape: "band",
        variables: %{"range" => "7d"},
        tiles: [w("health", "releases.health", %{"limit" => 5})]
      },
      "feedback" => %{
        version: 1,
        name: "Feedback",
        shape: "band",
        variables: %{"range" => "30d"},
        tiles: kpis(~w(feedback_count feedback_score)) ++ [w("sentiment", "feedback.sentiment")]
      },
      "experiments" => %{
        version: 1,
        name: "Experiments",
        shape: "band",
        variables: %{"range" => "30d"},
        tiles:
          [w("running", "experiments.running", %{"limit" => 5})] ++
            kpis(~w(experiments_significant guardrail_breaches))
      },
      "flags" => %{
        version: 1,
        name: "Flags",
        shape: "band",
        variables: %{"range" => "7d"},
        tiles: [
          w("recent", "flags.recent_changes", %{"limit" => 5}),
          w("stale", "flags.stale", %{"limit" => 5})
        ]
      }
    }

  @doc "Every view key."
  @spec keys() :: [String.t()]
  def keys, do: views() |> Map.keys() |> Enum.sort()

  @doc "The shipped layout of view `key`: `version`, `name`, `shape`, `tiles`, `variables`."
  @spec fetch(term) :: {:ok, map} | {:error, Error.t()}
  def fetch(key) do
    case views()[key] do
      nil -> {:error, Error.new(:not_found, "view_key is one of #{Enum.join(keys(), ", ")}")}
      v -> {:ok, v}
    end
  end

  # a widget tile at the catalog's default size
  defp w(id, widget, config \\ %{}) do
    %{w: w, h: h} = Enum.find(Widgets.all(), &(&1.key == widget))
    tile = %{"id" => id, "type" => "widget", "widget" => widget, "w" => w, "h" => h}
    if config == %{}, do: tile, else: Map.put(tile, "config", config)
  end

  defp kpis(metrics), do: Enum.map(metrics, &w(&1, "kpi", %{"metric" => &1}))
end
