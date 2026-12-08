defmodule Ket.AdSpend.Diagnose do
  @moduledoc """
  The readiness checklist and `ad_spend.diagnose` (22 §10.6, R-41b, #544), from the env's settings and sources and
  the analytics results `Ket.AdSpend.Roas.diagnose/3` gathers. "N of 6 ready":

    1. `spend_connected`: an enabled source, none `failing` and no scheduled one stale (no successful write for
       2 × `schedule_hours`, at least #{48} hours; uploads and scripts are not scheduled by Ket);
    2. `goal`: a default goal; 3. `revenue_goal`: one with `revenue: true`; 4. `customer_goal`: one with
       `customer: true`;
    5. `coverage`: mapped spend ≥ the `match_coverage_target` (no spend in the range fails it);
    6. `versions`: no integration source on an API version within 30 days of its sunset (or dropped).

  Each failing item carries its fixes (`Ket.AdSpend.Fixes`). `add_goal` proposes the event that carries a `revenue`
  property most often in the last 30 days.
  """
  alias Ket.AdSpend.{Audit, Fixes, Source}
  alias Ket.Integrations.AdSpend.Versions

  @items ~w(spend_connected goal revenue_goal customer_goal coverage versions)
  @stale_min_h 48
  @scheduled ~w(integration sheet object_store table)
  @files ~w(upload sheet object_store table)

  @doc "The readiness item keys, in order."
  def items, do: @items

  @doc """
  The diagnosis. `d`: `env_id`, `settings`, `sources` (`Ket.AdSpend.Source` structs), `currency`, `now`, and from
  the analytics side `audit` (`Ket.AdSpend.Audit.run/2`, nil on an error), `recent` (the last 7 days' touches),
  `revenue_events` (`[{event, count}]`) and `analytics_error` (a message or nil).
  """
  @spec build(map) :: map
  def build(d) do
    health = Enum.map(d.sources, &health(&1, d.now))
    readiness = readiness(d, health)
    covered = for s <- d.sources, s.enabled, into: MapSet.new(), do: s.platform
    detected = Audit.detect(d.recent || [], d.settings, covered)
    issue_fixes = if d.audit, do: Enum.flat_map(d.audit.issues, & &1.fixes), else: []

    fixes =
      (Enum.flat_map(readiness, & &1.fixes) ++ Enum.map(detected, & &1.fix) ++ issue_fixes)
      |> Enum.uniq_by(& &1.id)

    %{
      ready: Enum.count(readiness, & &1.ok),
      total: length(@items),
      readiness: readiness,
      sources: health,
      coverage: coverage(d),
      issues: if(d.audit, do: d.audit.counts, else: Map.new(Audit.types(), &{&1, 0})),
      detected: Enum.map(detected, &Map.delete(&1, :fix)),
      fixes: fixes,
      currency: d.currency,
      analytics_error: d.analytics_error
    }
  end

  defp coverage(d) do
    %{
      value: d.audit && d.audit.coverage,
      target: d.settings.match_coverage_target / 100,
      platforms: (d.audit && d.audit.platforms) || []
    }
  end

  @doc "A source's health: status, freshness, staleness, last error, API version and sunset."
  def health(%Source{} = s, now) do
    sunset = s.kind == "integration" && Versions.sunset(s.platform, s.api_version)
    age = DateTime.diff(now, s.last_success_at || s.inserted_at, :second) / 3600

    %{
      id: s.id,
      name: s.name,
      kind: s.kind,
      platform: s.platform,
      enabled: s.enabled,
      status: s.status,
      status_reason: s.status_reason,
      last_error: s.last_error,
      last_success_at: s.last_success_at,
      freshness_hours: Float.round(age * 1.0, 1),
      stale: s.enabled and s.kind in @scheduled and age > stale_after(s),
      api_version: s.api_version,
      sunset: if(sunset, do: Date.to_iso8601(sunset)),
      sunsetting: s.kind == "integration" and version_due?(s, DateTime.to_date(now))
    }
  end

  defp stale_after(s), do: max(@stale_min_h, 2 * (s.schedule_hours || 6))

  defp version_due?(s, today),
    do:
      Versions.get(s.platform) != nil and
        (not Versions.supported?(s.platform, s.api_version) or
           Versions.sunsetting?(s.platform, s.api_version, today))

  # --- readiness ------------------------------------------------------------------------------------------------

  defp readiness(d, health) do
    goals = d.settings.goals || []

    [
      spend_connected(d, health),
      item("goal", goals != [], %{goals: length(goals)}, add_goal(d, goals)),
      item(
        "revenue_goal",
        Enum.any?(goals, &(&1["revenue"] == true)),
        nil,
        revenue_goal(d, goals)
      ),
      item(
        "customer_goal",
        Enum.any?(goals, &(&1["customer"] == true)),
        nil,
        customer_goal(d, goals)
      ),
      coverage_item(d),
      versions(d, health)
    ]
  end

  defp item(key, ok, detail, fixes),
    do: %{key: key, ok: ok, detail: detail, fixes: if(ok, do: [], else: fixes)}

  defp spend_connected(d, health) do
    by_id = Map.new(d.sources, &{&1.id, &1})
    enabled = Enum.filter(health, & &1.enabled)
    bad = Enum.filter(enabled, &(&1.stale or &1.status == "failing"))

    fixes =
      if enabled == [],
        do: [Fixes.connect_source(nil, nil)],
        else: Enum.flat_map(bad, &source_fixes(d.env_id, by_id[&1.id]))

    detail = %{sources: length(enabled), stale: Enum.map(bad, & &1.name)}
    item("spend_connected", enabled != [] and bad == [], detail, fixes)
  end

  defp source_fixes(env_id, s) do
    reconnect =
      if s.kind == "integration" and s.integration_id, do: [Fixes.reconnect_install(s)], else: []

    columns = if s.kind in @files and s.last_error, do: [Fixes.edit_column_map(s)], else: []
    sync = if s.kind != "upload", do: [Fixes.retry_sync(env_id, s)], else: []
    sync ++ reconnect ++ columns
  end

  defp add_goal(d, []) do
    case d.revenue_events do
      [{event, _} | _] ->
        goal = %{"name" => humanize(event), "event" => event, "revenue" => true}
        [Fixes.goals("add_goal", "Add the goal #{goal["name"]}", d.env_id, [], [goal])]

      _ ->
        []
    end
  end

  defp add_goal(_d, _goals), do: []

  defp revenue_goal(_d, []), do: []

  defp revenue_goal(d, goals) do
    events = Enum.map(d.revenue_events || [], &elem(&1, 0))

    i =
      Enum.find_index(goals, &(&1["kind"] in [nil, "event"] and &1["event"] in events)) ||
        Enum.find_index(goals, &(&1["kind"] in [nil, "event"])) || 0

    flag(d, goals, i, "revenue", "set_revenue_goal", "Use #{name(goals, i)} for revenue and ROAS")
  end

  defp customer_goal(_d, []), do: []

  defp customer_goal(d, goals) do
    i = Enum.find_index(goals, &(&1["revenue"] != true)) || 0
    flag(d, goals, i, "customer", "set_customer_goal", "Count customers with #{name(goals, i)}")
  end

  defp flag(d, goals, i, field, kind, title),
    do: [
      Fixes.goals(
        kind,
        title,
        d.env_id,
        goals,
        List.update_at(goals, i, &Map.put(&1, field, true))
      )
    ]

  defp name(goals, i), do: Enum.at(goals, i)["name"] || Enum.at(goals, i)["key"]

  defp humanize(event),
    do:
      event |> String.trim_leading("$") |> String.replace(~r/[_\-.]+/, " ") |> String.capitalize()

  defp coverage_item(d) do
    target = d.settings.match_coverage_target / 100
    value = d.audit && d.audit.coverage
    ok = is_number(value) and value >= target

    fixes =
      if d.audit do
        d.audit.issues
        |> Enum.filter(&(&1.type == "not_linked"))
        |> Enum.flat_map(& &1.fixes)
        |> Enum.take(3)
      else
        []
      end

    item("coverage", ok, %{value: value, target: target}, fixes)
  end

  defp versions(d, health) do
    due = Enum.filter(health, &(&1.enabled and &1.sunsetting))
    by_id = Map.new(d.sources, &{&1.id, &1})

    fixes =
      for h <- due,
          s = by_id[h.id],
          default = Versions.default(s.platform),
          default != s.api_version,
          do: Fixes.repin_version(d.env_id, s, default)

    item("versions", due == [], %{due: Enum.map(due, & &1.name)}, fixes)
  end
end
