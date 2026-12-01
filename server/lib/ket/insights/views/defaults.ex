defmodule Ket.Insights.Views.Defaults do
  @moduledoc """
  The layouts Ket ships for its views (15 §5.2), each with a `version`: a view row records the version it was
  copied from (`base_version`), and a newer shipped version shows "Review new default" (`update_available`). Bump
  `version` whenever a layout changes; `Ket.Insights.ViewsTest` checks every tile on every build.

  As built (owner item 3o): the Overview (`overview`). The area views of 15 §5.2 join with their widgets.
  """

  alias Ket.Error

  @views %{
    "overview" => %{
      version: 1,
      name: "Overview",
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
    }
  }

  @doc "Every view key."
  @spec keys() :: [String.t()]
  def keys, do: @views |> Map.keys() |> Enum.sort()

  @doc "The shipped layout of view `key`: `version`, `name`, `tiles`, `variables`."
  @spec fetch(term) :: {:ok, map} | {:error, Error.t()}
  def fetch(key) do
    case @views[key] do
      nil -> {:error, Error.new(:not_found, "view_key is one of #{Enum.join(keys(), ", ")}")}
      v -> {:ok, v}
    end
  end
end
