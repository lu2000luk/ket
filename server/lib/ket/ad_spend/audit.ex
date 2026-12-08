defmodule Ket.AdSpend.Audit do
  @moduledoc """
  The UTM audit (`ad_spend.audit`, 22 §10.6, R-41b, #544): typed issues of a range, from the spend rows and session
  touches of `Ket.AdSpend.Report.context/3` and the mapping of `Ket.AdSpend.Mapping`. Each issue has a `count`, its
  `spend` or `sessions`, up to #{10} `samples` and its `fixes` (`Ket.AdSpend.Fixes`):

    * `not_linked`: a spend campaign with spend whose own identity no touch has (its spend fell back to the
      platform's `(other)` row or is Unattributed); fixes: the maps `ad_campaign_maps.suggest` proposes;
    * `name_collision`: spend campaigns whose normalized names are equal, so name matching cannot tell them apart;
      fixes (across platforms only): a map per campaign from the touches of that name on its own platform;
    * `missing_source`: tagged sessions with `utm_campaign` and no `utm_source` (hint: the tracking template of
      the platform whose campaign the name matches);
    * `unknown_source`: a `utm_source` with a paid `utm_medium`, no click id and no alias; fix: add it to the aliases
      of the platform whose campaigns its `utm_campaign` values match;
    * `source_mismatch`: a `utm_campaign` matching a campaign of one platform while its `utm_source` aliases to
      another; fix: a map from that source and campaign to the campaign;
    * `untagged_spend`: a platform with spend and no session of it (no click id, no aliased source).

  Plus the two lists of the map picker: `spend_campaigns` (platform, campaign, spend, `linked`) and `utm_campaigns`
  (value, sessions, top sources, `matched` by a map, id or name), at most #{200} each, and the range's `coverage`.
  """
  alias Ket.AdSpend.{Fixes, Mapping, Settings}

  @types ~w(not_linked name_collision missing_source unknown_source source_mismatch untagged_spend)
  @samples 10
  @list 200
  @micros 1_000_000
  @alias_value ~r/\A[a-z0-9][a-z0-9._\-]{0,79}\z/

  @doc "The issue types."
  def types, do: @types

  @doc """
  The audit of one range. `env`: `%{env_id, settings}`; `c`: `Ket.AdSpend.Report.context/3` output (`index`,
  `touches`, `linked_rows`). Spend in major units of the reporting currency.
  """
  @spec run(map, map) :: map
  def run(env, c) do
    ix = c.index
    linked = linked(ix, c.touches)
    campaigns = spend_campaigns(ix, linked)
    touched = Enum.filter(c.touches, fn {t, _} -> t.campaign != "" or t.source != "" end)

    issues =
      [
        not_linked(env, c, campaigns, linked),
        name_collision(env, ix, campaigns, touched),
        missing_source(ix, touched),
        unknown_source(env, ix, touched),
        source_mismatch(env, ix, touched),
        untagged_spend(ix, c.touches)
      ]
      |> Enum.reject(&is_nil/1)

    %{
      issues: issues,
      counts: Map.new(@types, fn t -> {t, count(issues, t)} end),
      spend_campaigns: campaigns |> Enum.take(@list) |> Enum.map(&Map.delete(&1, :identity)),
      utm_campaigns: utm_campaigns(ix, touched),
      coverage: coverage(c.linked_rows),
      platforms: platform_coverage(c.linked_rows)
    }
  end

  defp count(issues, type) do
    case Enum.find(issues, &(&1.type == type)) do
      nil -> 0
      i -> i.count
    end
  end

  @doc "The identities some touch of `touches` has (a `MapSet`)."
  def linked(ix, touches),
    do:
      for(
        {t, _} <- touches,
        {id, _} <- [Mapping.touch_identity(ix, t)],
        into: MapSet.new(),
        do: id
      )

  @doc "Mapped spend / spend of linked spend rows (nil without spend)."
  def coverage(rows) do
    total = Enum.sum_by(rows, & &1.spend)
    mapped = rows |> Enum.reject(&(&1.identity == :unattributed)) |> Enum.sum_by(& &1.spend)
    if total > 0, do: mapped / total
  end

  @doc "Spend, mapped spend and coverage per platform, most spend first."
  def platform_coverage(rows) do
    rows
    |> Enum.group_by(& &1.platform)
    |> Enum.map(fn {p, rs} ->
      %{
        platform: p,
        spend: Enum.sum_by(rs, & &1.spend) / @micros,
        mapped:
          (rs |> Enum.reject(&(&1.identity == :unattributed)) |> Enum.sum_by(& &1.spend)) /
            @micros,
        coverage: coverage(rs)
      }
    end)
    |> Enum.sort_by(&{-&1.spend, &1.platform})
  end

  # --- lists ----------------------------------------------------------------------------------------------------

  defp spend_campaigns(ix, linked) do
    ix.rows
    |> Enum.group_by(&{&1.platform, Mapping.campaign_key(&1)})
    |> Enum.map(fn {{p, key}, rows} ->
      %{
        platform: p,
        campaign_id: id_of(key),
        campaign_name:
          Enum.find_value(rows, "", &(&1.campaign_name not in [nil, ""] && &1.campaign_name)),
        spend: Enum.sum_by(rows, & &1.spend) / @micros,
        linked: Enum.any?(rows, &MapSet.member?(linked, &1.identity)),
        identity: hd(rows).identity
      }
    end)
    |> Enum.sort_by(&{-&1.spend, &1.campaign_name})
  end

  defp id_of("name:" <> _), do: nil
  defp id_of(key), do: key

  defp utm_campaigns(ix, touched) do
    touched
    |> Enum.filter(fn {t, _} -> t.campaign != "" end)
    |> Enum.group_by(fn {t, _} -> t.campaign end)
    |> Enum.map(fn {cmp, list} ->
      ident = Enum.find_value(list, fn {t, _} -> matched(ix, t) end)

      %{
        utm_campaign: cmp,
        sessions: Enum.sum_by(list, &elem(&1, 1)),
        sources: top_sources(list),
        matched: ident != nil,
        platform: ident && Mapping.identity_platform(ix, ident)
      }
    end)
    |> Enum.sort_by(&{-&1.sessions, &1.utm_campaign})
    |> Enum.take(@list)
  end

  # the identity of a touch by a map, id or name (not the platform fallback)
  defp matched(ix, t) do
    case Mapping.touch_identity(ix, t) do
      {id, rule} when rule != :platform -> id
      _ -> nil
    end
  end

  defp top_sources(list) do
    list
    |> Enum.reject(fn {t, _} -> t.source == "" end)
    |> Enum.group_by(fn {t, _} -> t.source end, &elem(&1, 1))
    |> Enum.map(fn {s, ns} -> {s, Enum.sum(ns)} end)
    |> Enum.sort_by(fn {s, n} -> {-n, s} end)
    |> Enum.take(3)
    |> Enum.map(&elem(&1, 0))
  end

  # --- issues ---------------------------------------------------------------------------------------------------

  defp issue(type, samples, extra, fixes) do
    Map.merge(
      %{
        type: type,
        count: length(samples),
        spend: nil,
        sessions: nil,
        samples: Enum.take(samples, @samples),
        fixes: Enum.take(fixes, @samples)
      },
      extra
    )
  end

  defp spend_of(list), do: Float.round(Enum.sum_by(list, & &1.spend) * 1.0, 2)
  defp sessions_of(list), do: Enum.sum_by(list, & &1.sessions)

  defp not_linked(env, c, campaigns, linked) do
    case Enum.filter(campaigns, &(not &1.linked and &1.spend > 0)) do
      [] ->
        nil

      list ->
        rows =
          for r <- c.index.rows,
              not MapSet.member?(linked, r.identity),
              do: %{r | identity: :unattributed}

        fixes =
          c.index
          |> Mapping.suggest(c.touches, rows, @samples)
          |> Enum.map(&Fixes.map_from_suggestion(env.env_id, &1))

        samples = Enum.map(list, &Map.delete(&1, :identity))
        issue("not_linked", samples, %{spend: spend_of(list)}, fixes)
    end
  end

  defp name_collision(env, ix, campaigns, touched) do
    groups =
      campaigns
      |> Enum.reject(&(Mapping.normalize(&1.campaign_name) == ""))
      |> Enum.group_by(&Mapping.normalize(&1.campaign_name))
      |> Enum.filter(fn {_, l} -> length(l) > 1 end)
      |> Enum.sort_by(fn {n, l} -> {-Enum.sum_by(l, & &1.spend), n} end)

    if groups != [] do
      samples =
        for {n, l} <- groups,
            do: %{name: n, spend: spend_of(l), campaigns: Enum.map(l, &Map.delete(&1, :identity))}

      fixes = Enum.flat_map(groups, fn {n, l} -> collision_fixes(env, ix, n, l, touched) end)

      issue(
        "name_collision",
        samples,
        %{spend: spend_of(Enum.flat_map(groups, &elem(&1, 1)))},
        fixes
      )
    end
  end

  # across platforms the touch's own source tells the campaigns apart: one map each from that name and source
  defp collision_fixes(env, ix, norm, list, touched) do
    if length(Enum.uniq_by(list, & &1.platform)) > 1 do
      for c <- list,
          c.campaign_id,
          {t, _} <- [best_touch(ix, touched, norm, c.platform)],
          do:
            Fixes.add_campaign_map(env.env_id, %{
              name: "#{c.campaign_name} (#{c.platform})",
              platform: c.platform,
              campaign_id: c.campaign_id,
              utm_source: t.source,
              utm_campaign: t.campaign
            })
    else
      []
    end
  end

  defp best_touch(ix, touched, norm, platform) do
    touched
    |> Enum.filter(fn {t, _} ->
      t.source != "" and Mapping.normalize(t.campaign) == norm and
        Mapping.platform(t, ix.aliases) == platform
    end)
    |> Enum.max_by(&elem(&1, 1), fn -> nil end)
  end

  defp missing_source(ix, touched) do
    list =
      touched
      |> Enum.filter(fn {t, _} -> t.campaign != "" and t.source == "" end)
      |> Enum.group_by(fn {t, _} -> t.campaign end, &elem(&1, 1))
      |> Enum.map(fn {cmp, ns} ->
        %{
          utm_campaign: cmp,
          sessions: Enum.sum(ns),
          platform: name_platform(ix, cmp),
          hint: "tracking_template"
        }
      end)
      |> Enum.sort_by(&{-&1.sessions, &1.utm_campaign})

    if list != [], do: issue("missing_source", list, %{sessions: sessions_of(list)}, [])
  end

  # the platform of the spend campaign a utm_campaign matches by name (most spend first), or nil
  defp name_platform(ix, cmp) do
    case ix.by_name[Mapping.normalize(cmp)] do
      [{p, _} | _] -> p
      _ -> nil
    end
  end

  defp unknown_source(env, ix, touched) do
    list =
      touched
      |> Enum.filter(fn {t, _} -> unknown?(ix, t) end)
      |> Enum.group_by(fn {t, _} -> String.downcase(t.source) end)
      |> Enum.map(fn {src, l} ->
        %{
          utm_source: src,
          sessions: Enum.sum_by(l, &elem(&1, 1)),
          utm_campaigns: top_campaigns(l),
          platform: guess_platform(ix, l)
        }
      end)
      |> Enum.sort_by(&{-&1.sessions, &1.utm_source})

    if list != [] do
      fixes =
        for s <- list,
            s.platform,
            s.utm_source =~ @alias_value,
            do: Fixes.add_source_alias(env.env_id, env.settings, s.platform, s.utm_source)

      issue("unknown_source", list, %{sessions: sessions_of(list)}, fixes)
    end
  end

  defp unknown?(ix, t),
    do:
      t.source != "" and Mapping.paid_medium?(t.medium) and
        is_nil(ix.aliases[String.downcase(t.source)]) and
        is_nil(Mapping.click_platforms()[t.click])

  defp top_campaigns(l) do
    l
    |> Enum.reject(fn {t, _} -> t.campaign == "" end)
    |> Enum.group_by(fn {t, _} -> t.campaign end, &elem(&1, 1))
    |> Enum.sort_by(fn {c, ns} -> {-Enum.sum(ns), c} end)
    |> Enum.take(3)
    |> Enum.map(&elem(&1, 0))
  end

  defp guess_platform(ix, l) do
    l
    |> Enum.sort_by(&(-elem(&1, 1)))
    |> Enum.find_value(fn {t, _} -> name_platform(ix, t.campaign) end)
  end

  defp source_mismatch(env, ix, touched) do
    list =
      touched
      |> Enum.flat_map(fn {t, n} -> mismatch(ix, t, n) end)
      |> Enum.group_by(&{&1.utm_source, &1.utm_campaign})
      |> Enum.map(fn {_, [m | _] = ms} -> %{m | sessions: Enum.sum_by(ms, & &1.sessions)} end)
      |> Enum.sort_by(&{-&1.sessions, &1.utm_campaign})

    if list != [] do
      fixes = for m <- list, f <- [mismatch_fix(env, ix, m)], f, do: f
      samples = Enum.map(list, &Map.delete(&1, :identity))
      issue("source_mismatch", samples, %{sessions: sessions_of(list)}, fixes)
    end
  end

  defp mismatch(_ix, %{campaign: ""}, _n), do: []

  defp mismatch(ix, t, n) do
    src = ix.aliases[String.downcase(t.source)]
    cands = ix.by_name[Mapping.normalize(t.campaign)] || []

    case cands do
      [{p, id} | _] when src != nil ->
        if same_platform?(cands, src),
          do: [],
          else: [mismatch_row(ix, t, n, src, p, id)]

      _ ->
        []
    end
  end

  defp same_platform?(cands, src), do: Enum.any?(cands, fn {cp, _} -> cp == src end)

  defp mismatch_row(ix, t, n, src, p, id) do
    %{
      utm_source: t.source,
      utm_campaign: t.campaign,
      source_platform: src,
      campaign_platform: p,
      campaign: Mapping.label(ix, id),
      sessions: n,
      identity: id
    }
  end

  defp mismatch_fix(env, _ix, %{identity: {:campaign, p, key}} = m) do
    target =
      case id_of(key) do
        nil -> %{campaign_pattern: String.replace_prefix(key, "name:", "")}
        id -> %{campaign_id: id}
      end

    Fixes.add_campaign_map(
      env.env_id,
      Map.merge(target, %{
        name: "#{m.campaign} (#{m.utm_source})",
        platform: p,
        utm_source: m.utm_source,
        utm_campaign: m.utm_campaign
      })
    )
  end

  defp mismatch_fix(_env, _ix, _m), do: nil

  defp untagged_spend(ix, touches) do
    seen = for {t, _} <- touches, p = Mapping.platform(t, ix.aliases), into: MapSet.new(), do: p

    list =
      ix.rows
      |> Enum.reject(&MapSet.member?(seen, &1.platform))
      |> Enum.group_by(& &1.platform)
      |> Enum.map(fn {p, rows} ->
        %{
          platform: p,
          spend: Enum.sum_by(rows, & &1.spend) / @micros,
          campaigns: rows |> Enum.map(&Mapping.campaign_key/1) |> Enum.uniq() |> length(),
          hint: "tracking_template"
        }
      end)
      |> Enum.filter(&(&1.spend > 0))
      |> Enum.sort_by(&{-&1.spend, &1.platform})

    if list != [], do: issue("untagged_spend", list, %{spend: spend_of(list)}, [])
  end

  # --- detection ------------------------------------------------------------------------------------------------

  @doc """
  Platform detection (22 §10.6): paid sessions (a click id of the platform, `fbclid` only with a paid medium, or an
  aliased `utm_source` with a paid medium) of platforms no source covers (`covered`, a `MapSet`), most sessions
  first, each with a `connect_source` fix. `touches` are the last 7 days' `{touch, sessions}`.
  """
  @spec detect([{map, integer}], map, MapSet.t()) :: [map]
  def detect(touches, settings, covered) do
    aliases = Mapping.alias_index(Settings.aliases(settings))

    touches
    |> Enum.flat_map(fn {t, n} -> detected(t, n, aliases, covered) end)
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.map(fn {p, l} ->
      sessions = Enum.sum_by(l, &elem(&1, 1))
      kind = if p in Fixes.api_platforms(), do: "integration", else: "template"

      %{
        platform: p,
        sessions: sessions,
        click_sessions: Enum.sum_by(l, &elem(&1, 2)),
        kind: kind,
        fix: Fixes.connect_source(p, kind, sessions)
      }
    end)
    |> Enum.sort_by(&{-&1.sessions, &1.platform})
  end

  # a paid touch of an uncovered platform; fbclid alone is not paid (Meta adds it to organic links too)
  defp detected(t, n, aliases, covered) do
    p = Mapping.platform(t, aliases)
    click? = t.click != "" and Mapping.click_platforms()[t.click] == p

    if p && not MapSet.member?(covered, p) &&
         (Mapping.paid_medium?(t.medium) or (click? and t.click != "fbclid")),
       do: [{p, n, if(click?, do: n, else: 0)}],
       else: []
  end
end
