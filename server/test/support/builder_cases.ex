defmodule Ket.Test.BuilderCases do
  @moduledoc """
  Query builder states shared by the pure tests (canonical KetQL, goldens per dialect: test/ket/query/builder_test.exs)
  and the backend runs (test/ket/insights/sql_builder_test.exs, ClickHouse and DuckDB). Counts are over the fixture
  `events/0` writes: five events of users 1–3 (and one bot event the `events` view hides).
  """
  use Boundary, check: [in: false, out: false]

  alias Ket.QueryFixture, as: F

  @coh Ket.ID.encode("coh", <<1::128>>)

  @doc "The fixture events: `{id, user, event, ts, opts}` for `Ket.QueryFixture.events/2`."
  def events(env) do
    [
      {"b1", 1, "purchase", "2026-03-01 10:00:00",
       env: env, group0: "acme", props: %{"plan" => "pro", "amount" => 1250, "vip" => true}},
      {"b2", 2, "purchase", "2026-03-01 11:00:00",
       env: env, props: %{"plan" => "free", "amount" => 300}},
      {"b3", 1, "view", "2026-03-02 09:00:00", env: env, props: %{"plan" => "pro"}},
      {"b4", 3, "signup", "2026-03-02 12:00:00", env: env},
      {"b5", 2, "view", "2026-03-02 02:00:00", env: env},
      {"b6", 4, "purchase", "2026-03-01 10:30:00", env: env, bot: 1, props: %{"plan" => "pro"}}
    ]
  end

  @doc "The `usr_` id of fixture user `n`."
  def usr(n) do
    {:ok, bin} = Ecto.UUID.dump(F.uuid(n))
    Ket.ID.encode("usr", bin)
  end

  @doc "The KetQL variables the cases use (`in_range`, `dashboard_filters`)."
  def variables,
    do: %{date_from: "2026-03-01", date_to: "2026-03-02", interval: "day", filters: []}

  @doc "A `count()` over events filtered by one condition (or group)."
  def count_state(%{"all" => _} = g), do: count_state(g, "events")
  def count_state(%{"any" => _} = g), do: count_state(g, "events")
  def count_state(c), do: count_state(%{"all" => [c]}, "events")

  def count_state(g, source),
    do: %{
      "source" => source,
      "filters" => g,
      "summarize" => %{"measures" => [%{"fn" => "count"}]}
    }

  defp c(ref, op), do: %{"ref" => ref, "op" => op}
  defp c(ref, op, v), do: %{"ref" => ref, "op" => op, "value" => v}

  @doc "Every operator × type: `{name, condition, expected count | nil}` (nil: runs, count not pinned)."
  def conditions do
    [
      {"text eq", c("events.event", "eq", "purchase"), 2},
      {"text neq", c("events.event", "neq", "purchase"), 3},
      {"text contains", c("events.event", "contains", "URCH"), 2},
      {"text not_contains", c("events.event", "not_contains", "urch"), 3},
      {"text starts_with", c("events.event", "starts_with", "sign"), 1},
      {"text ends_with", c("events.event", "ends_with", "view"), 2},
      {"text regex", c("events.event", "regex", "^p.*e$"), 2},
      {"text in", c("events.event", "in", ["view", "signup"]), 3},
      {"text nin", c("events.event", "nin", ["view"]), 3},
      {"property is_set", c("events.properties.plan", "is_set"), 3},
      {"property is_not_set", c("events.properties.plan", "is_not_set"), 2},
      {"property text eq", c("events.properties.plan", "eq", "pro"), 2},
      {"property text in", c("events.properties.plan", "in", ["pro", "free"]), 3},
      {"property contains", c("events.properties.plan", "contains", "RO"), 2},
      {"number gt", c("events.properties.amount", "gt", 500), 1},
      {"number gte", c("events.properties.amount", "gte", 300), 2},
      {"number lt", c("events.properties.amount", "lt", 1000), 1},
      {"number lte", c("events.properties.amount", "lte", 300), 1},
      {"number eq", c("events.properties.amount", "eq", 300), 1},
      {"number neq", c("events.properties.amount", "neq", 300), 1},
      {"number between", c("events.properties.amount", "between", [100, 2000]), 2},
      {"number in", c("events.properties.amount", "in", [300, 1250]), 2},
      {"time in_last", c("events.timestamp", "in_last", %{"n" => 3650, "unit" => "day"}), 5},
      {"time in_last, nothing", c("events.timestamp", "in_last", %{"n" => 1, "unit" => "minute"}),
       0},
      {"time between", c("events.timestamp", "between", ["2026-03-01", "2026-03-01 23:59:59"]),
       2},
      {"time before", c("events.timestamp", "before", "2026-03-02"), 2},
      {"time after", c("events.timestamp", "after", "2026-03-02 05:00:00"), 2},
      {"time on", c("events.timestamp", "on", "2026-03-02"), 3},
      {"time on, in a zone",
       Map.put(c("events.timestamp", "on", "2026-03-02"), "tz", "America/New_York"), 2},
      {"time this day", c("events.timestamp", "this", "day"), 0},
      {"time this week, in a zone",
       Map.put(c("events.timestamp", "this", "week"), "tz", "Europe/Rome"), 0},
      {"time in_range", c("events.timestamp", "in_range"), nil},
      {"boolean column is_false", c("events.is_bot", "is_false"), 5},
      {"boolean column is_true", c("events.is_bot", "is_true"), 0},
      {"boolean property is_true", c("events.properties.vip", "is_true"), 1},
      {"id eq", c("events.user_id", "eq", usr(1)), 2},
      {"id in", c("events.user_id", "in", [usr(1), usr(2)]), 4},
      {"cohort", c("user", "in_cohort", @coh), 0},
      {"not in cohort", c("user", "not_in_cohort", @coh), 5},
      {"user property", c("user.properties.country", "eq", "IT"), 2},
      {"user kv", c("user.kv.tier", "eq", "gold"), 0},
      {"session column", c("session.duration", "gt", 0), 0},
      {"group property", c("groups.company.properties.name", "eq", "Acme"), 1},
      {"dashboard filters", %{"op" => "dashboard_filters"}, nil},
      {"nested groups",
       %{
         "any" => [
           c("events.event", "eq", "signup"),
           %{
             "all" => [
               c("events.event", "eq", "purchase"),
               c("events.properties.plan", "eq", "pro")
             ]
           }
         ]
       }, 2}
    ]
  end

  @doc "Summaries, buckets, relations and arrays: `{name, state}` (they run; values pinned in the backend test)."
  def states do
    measures = [
      %{"fn" => "count"},
      %{"fn" => "count_if", "where" => c("events.properties.amount", "gt", 500)},
      %{"fn" => "uniq", "ref" => "events.user_id", "as" => "Buyers"},
      %{"fn" => "sum", "ref" => "events.properties.amount"},
      %{"fn" => "avg", "ref" => "events.properties.amount"},
      %{"fn" => "min", "ref" => "events.properties.amount"},
      %{"fn" => "max", "ref" => "events.properties.amount"},
      %{"fn" => "median", "ref" => "events.properties.amount"},
      %{"fn" => "p75", "ref" => "events.properties.amount"},
      %{"fn" => "p90", "ref" => "events.properties.amount"},
      %{"fn" => "p95", "ref" => "events.properties.amount"},
      %{"fn" => "p99", "ref" => "events.properties.amount"}
    ]

    buckets =
      for {unit, tz} <- [
            {"minute", nil},
            {"hour", "Europe/Rome"},
            {"day", nil},
            {"week", "Asia/Kolkata"},
            {"month", "America/New_York"},
            {"year", nil}
          ] do
        bucket =
          Map.reject(%{"ref" => "events.timestamp", "unit" => unit, "tz" => tz}, fn {_, v} ->
            v == nil
          end)

        {"bucket #{unit}",
         %{
           "source" => "events",
           "summarize" => %{"bucket" => bucket, "measures" => [%{"fn" => "count"}]}
         }}
      end

    [
      {"every measure by day and country",
       %{
         "source" => "events",
         "joins" => [%{"relation" => "events.user"}],
         "summarize" => %{
           "bucket" => %{"ref" => "events.timestamp", "unit" => "day"},
           "group_by" => [%{"ref" => "user.properties.country", "as" => "Country"}],
           "measures" => measures,
           "having" => [%{"ref" => "count", "op" => "gt", "value" => 0}]
         },
         "sort" => [%{"ref" => "day", "dir" => "asc"}, %{"ref" => "Buyers", "dir" => "desc"}],
         "limit" => 100
       }},
      {"group by a formula",
       %{
         "source" => "events",
         "columns" => [%{"formula" => "upper(event)", "as" => "Event"}],
         "summarize" => %{"group_by" => [%{"ref" => "Event"}], "measures" => [%{"fn" => "count"}]},
         "sort" => [%{"ref" => "Event", "dir" => "asc"}]
       }},
      {"raw columns",
       %{
         "source" => "events",
         "columns" => [
           %{"ref" => "events.timestamp"},
           %{"ref" => "events.properties.plan", "as" => "Plan"},
           %{"formula" => "coalesce(session.duration, 0)", "as" => "Duration"},
           %{"ref" => "groups.company.properties.name"}
         ],
         "joins" => [
           %{"relation" => "events.session"},
           %{"relation" => "events.group", "type" => "company"}
         ],
         "sort" => [%{"ref" => "events.timestamp", "dir" => "desc"}],
         "limit" => 10
       }},
      {"users with their events",
       %{
         "source" => "users",
         "joins" => [
           %{
             "relation" => "users.events",
             "measures" => [
               %{"fn" => "count"},
               %{"fn" => "max", "ref" => "events.timestamp", "as" => "last_event"}
             ],
             "within" => %{"n" => 3650, "unit" => "day"}
           }
         ],
         "columns" => [%{"ref" => "users.user_id"}, %{"ref" => "their_events.count"}],
         "sort" => [
           %{"ref" => "their_events.count", "dir" => "desc"},
           %{"ref" => "users.user_id", "dir" => "asc"}
         ],
         "limit" => 10
       }},
      {"sessions with their events",
       %{
         "source" => "sessions",
         "joins" => [%{"relation" => "sessions.events", "as" => "evs"}],
         "columns" => [%{"ref" => "sessions.session_id"}, %{"ref" => "evs.count"}]
       }},
      {"users' crashes, feedback and AI requests",
       %{
         "source" => "users",
         "joins" => [
           %{"relation" => "users.crashes"},
           %{
             "relation" => "users.feedback",
             "measures" => [%{"fn" => "avg", "ref" => "feedback.rating"}]
           },
           %{
             "relation" => "users.ai_requests",
             "measures" => [%{"fn" => "sum", "ref" => "ai_requests.cost_micros"}]
           }
         ],
         "summarize" => %{
           "measures" => [
             %{"fn" => "sum", "ref" => "their_crashes.count"},
             %{"fn" => "avg", "ref" => "their_feedback.avg_rating"},
             %{"fn" => "sum", "ref" => "their_ai_requests.sum_cost_micros"}
           ]
         }
       }},
      {"the conversation",
       %{
         "source" => "ai_requests",
         "joins" => [%{"relation" => "ai_requests.conversation"}],
         "columns" => [
           %{"ref" => "ai_requests.conversation_id"},
           %{"ref" => "their_conversation.count"}
         ],
         "filters" => %{"all" => [c("their_conversation.count", "gt", 1)]}
       }},
      {"array has", count_state(%{"all" => [c("feedback.tags", "has", "bug")]}, "feedback")},
      {"array has_any",
       count_state(%{"all" => [c("feedback.tags", "has_any", ["bug", "ui"])]}, "feedback")}
    ] ++ buckets
  end

  @doc "Formula columns over the two purchases: `{formula, values sorted}` (`:any`: runs)."
  def formulas do
    [
      {"round(properties.amount / 100, 2)", [3, 12.5]},
      {"if(properties.amount > 500, 'big', 'small')", ["big", "small"]},
      {"lower(event)", ["purchase", "purchase"]},
      {"upper(trim(event))", ["PURCHASE", "PURCHASE"]},
      {"concat(event, '-x')", ["purchase-x", "purchase-x"]},
      {"substring(event, 1, 3)", ["pur", "pur"]},
      {"length(event)", [8, 8]},
      {"year(timestamp)", [2026, 2026]},
      {"month(timestamp, 'Europe/Rome')", [3, 3]},
      {"day(timestamp)", [1, 1]},
      {"weekday(timestamp)", [7, 7]},
      {"hour(timestamp)", [10, 11]},
      {"dateDiff('day', timestamp, toDate('2026-03-10'))", [9, 9]},
      {"extract(event, 'p(u)r')", ["u", "u"]},
      {"coalesce(properties.plan, 'none')", ["free", "pro"]},
      {"abs(properties.amount - 1000)", [250, 700]},
      {"floor(properties.amount / 1000)", [0, 1]},
      {"ceil(properties.amount / 1000)", [1, 2]},
      {"(properties.amount + 50) * 2", [700, 2600]},
      {"toDate(timestamp)", :any}
    ]
  end

  @doc "A raw query of one formula column over the purchases, sorted by it."
  def formula_state(f) do
    %{
      "source" => "events",
      "columns" => [%{"formula" => f, "as" => "v"}],
      "filters" => %{"all" => [c("events.event", "eq", "purchase")]},
      "sort" => [%{"ref" => "v", "dir" => "asc"}]
    }
  end
end
