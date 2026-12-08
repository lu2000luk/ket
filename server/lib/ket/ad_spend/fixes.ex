defmodule Ket.AdSpend.Fixes do
  @moduledoc """
  Typed fixes of the ad spend audit and readiness checklist (22 §10.6, #544): `%{id, kind, safe, title, op, input,
  preview, undo, page, params}`.

    * Safe kinds are an ordinary Op call (`op`, `input`) with its inverse in `undo` (`%{op, input, from_result}`:
      the undo input takes the `from_result` keys of the applied call's output, such as a new map's `id`; nil when
      nothing needs undoing): `add_source_alias`, `add_campaign_map`, `set_revenue_goal`, `set_customer_goal`,
      `add_goal` (`ad_spend_settings.update` and `ad_campaign_maps.create`), `repin_version`
      (`ad_spend_sources.repin`) and `retry_sync` (`ad_spend_sources.sync`, no undo).
    * Unsafe kinds open the page that does it (`page`: `sources`, `integrations`; `params`): `connect_source`,
      `reconnect_install` and `edit_column_map`; `op` is nil.

  `preview` is the diff, `[%{path, before, after}]`. `id` is stable for the same kind and input, so the dashboard
  and the agent can refer to a fix across calls. Applying runs through `Ket.Ops.run/4` like any call, so it is
  checked and audited the same way.
  """
  alias Ket.AdSpend.Settings

  @safe ~w(add_source_alias add_campaign_map set_revenue_goal set_customer_goal add_goal repin_version retry_sync)
  @unsafe ~w(connect_source reconnect_install edit_column_map)
  @api ~w(google_ads meta_ads linkedin_ads)

  @doc "The safe kinds."
  def safe_kinds, do: @safe
  @doc "Every kind."
  def kinds, do: @safe ++ @unsafe
  @doc "The platforms with an API kind (the others connect through a script template)."
  def api_platforms, do: @api

  defp fix(kind, title, fields) do
    base = %{
      kind: kind,
      safe: kind in @safe,
      title: title,
      op: nil,
      input: nil,
      preview: [],
      undo: nil,
      page: nil,
      params: nil
    }

    f = Map.merge(base, fields)

    Map.put(
      f,
      :id,
      "#{kind}:" <> Integer.to_string(:erlang.phash2({kind, f.input, f.params}), 36)
    )
  end

  @doc "A manual map (`ad_campaign_maps.create`) from the map fields; undo deletes the new map."
  def add_campaign_map(env_id, fields) do
    fields = fields |> Enum.reject(fn {_, v} -> v in [nil, ""] end) |> Map.new()
    spend = fields[:campaign_id] || fields[:campaign_pattern] || fields[:platform]
    touch = fields[:utm_campaign] || fields[:utm_id] || fields[:utm_source]

    fix("add_campaign_map", "Map #{spend} to #{touch}", %{
      op: "ad_campaign_maps.create",
      input: Map.put(fields, :env_id, env_id),
      preview: [%{path: "ad_campaign_maps", before: nil, after: fields}],
      undo: %{op: "ad_campaign_maps.delete", input: %{env_id: env_id}, from_result: ["id"]}
    })
  end

  @doc "A map from an `ad_campaign_maps.suggest` suggestion (`Ket.AdSpend.Mapping.suggest/4`)."
  def map_from_suggestion(env_id, s) do
    target =
      if s.campaign_id,
        do: %{campaign_id: s.campaign_id},
        else: %{campaign_pattern: s.campaign_name}

    add_campaign_map(
      env_id,
      Map.merge(target, %{
        name: if(s.campaign_name != "", do: s.campaign_name, else: s.utm_campaign),
        platform: s.platform,
        utm_campaign: s.utm_campaign
      })
    )
  end

  @doc """
  Adds `value` to `platform`'s source aliases as a patch (`add_source_aliases`), so several alias fixes of one
  diagnosis add up; undo removes it again (back to nil when the rest equals the defaults).
  """
  def add_source_alias(env_id, %Settings{} = settings, platform, value) do
    before = Map.get(Settings.aliases(settings), platform, [])
    patch = %{platform => [value]}

    fix("add_source_alias", "Count utm_source #{value} as #{platform}", %{
      op: "ad_spend_settings.update",
      input: %{env_id: env_id, add_source_aliases: patch},
      preview: [%{path: "source_aliases.#{platform}", before: before, after: before ++ [value]}],
      undo: %{
        op: "ad_spend_settings.update",
        input: %{env_id: env_id, remove_source_aliases: patch},
        from_result: []
      }
    })
  end

  @doc """
  Sets `field` (`revenue` or `customer`) on goal `i` of `goals` as a patch (`goal_flags`), so the revenue and the
  customer fix of one diagnosis add up; undo clears the flag again.
  """
  def goal_flag(kind, title, env_id, goals, i, field) do
    key = Enum.at(goals, i)["key"]
    flag = &%{env_id: env_id, goal_flags: [%{key: key, flag: field, value: &1}]}

    fix(kind, title, %{
      op: "ad_spend_settings.update",
      input: flag.(true),
      preview: [
        %{
          path: "goals",
          before: goals,
          after: List.update_at(goals, i, &Map.put(&1, field, true))
        }
      ],
      undo: %{op: "ad_spend_settings.update", input: flag.(false), from_result: []}
    })
  end

  @doc "Replaces the default goals (`add_goal`, offered only when there are none); undo restores the old ones."
  def goals(kind, title, env_id, old, new) do
    fix(kind, title, %{
      op: "ad_spend_settings.update",
      input: %{env_id: env_id, goals: new},
      preview: [%{path: "goals", before: old, after: new}],
      undo: %{
        op: "ad_spend_settings.update",
        input: %{env_id: env_id, goals: old},
        from_result: []
      }
    })
  end

  @doc "Repins an integration source to `version`; undo pins the old one again."
  def repin_version(env_id, source, version) do
    fix("repin_version", "Move #{source.name} to API version #{version}", %{
      op: "ad_spend_sources.repin",
      input: %{env_id: env_id, id: source.id, api_version: version},
      preview: [
        %{path: "sources.#{source.name}.api_version", before: source.api_version, after: version}
      ],
      undo: %{
        op: "ad_spend_sources.repin",
        input: %{env_id: env_id, id: source.id, api_version: source.api_version},
        from_result: []
      }
    })
  end

  @doc "Syncs a source now (nothing to undo)."
  def retry_sync(env_id, source) do
    fix("retry_sync", "Sync #{source.name} now", %{
      op: "ad_spend_sources.sync",
      input: %{env_id: env_id, id: source.id},
      preview: [%{path: "sources.#{source.name}", before: source.status, after: "sync"}]
    })
  end

  @doc "Connect a spend source for `platform` (its API kind or a script template)."
  def connect_source(platform, kind, sessions \\ nil) do
    title =
      if sessions,
        do: "Connect #{platform}: #{sessions} paid sessions in the last 7 days",
        else: "Connect a spend source"

    fix("connect_source", title, %{page: "sources", params: %{platform: platform, kind: kind}})
  end

  @doc "Reconnect the install of an integration source."
  def reconnect_install(source),
    do:
      fix("reconnect_install", "Reconnect #{source.name}", %{
        page: "integrations",
        params: %{integration_id: source.integration_id, source_id: source.id}
      })

  @doc "Edit the column map of a file or table source."
  def edit_column_map(source),
    do:
      fix("edit_column_map", "Check the column map of #{source.name}", %{
        page: "sources",
        params: %{source_id: source.id}
      })
end
