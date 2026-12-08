defmodule Ket.AdSpend.Roas do
  @moduledoc """
  The ROAS side of ad spend (22 §10, #423): the env setting `ad_spend` (`Ket.AdSpend.Settings`), manual campaign
  maps (`Ket.AdSpend.CampaignMap`) with suggestions and previews, `ad_spend.report` (`Ket.AdSpend.Report`) and
  the spend columns of `campaigns.report`; the UTM audit and `ad_spend.diagnose` (#544, `Ket.AdSpend.Audit`,
  `Ket.AdSpend.Diagnose`).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.AdSpend.{Audit, CampaignMap, Diagnose, Mapping, Report, Settings, Source}
  alias Ket.{Error, Repo}
  alias Ket.Repo.Page

  @max_maps 500

  # --- settings -------------------------------------------------------------------------------------------------

  @doc "The env's ad spend settings (defaults when none are saved)."
  @spec settings(String.t()) :: Settings.t()
  def settings(env_id), do: Repo.get_by(Settings, env_id: env_id) || %Settings{env_id: env_id}

  @doc "Updates the settings (the fields given; `source_aliases: nil` restores the defaults). `{:ok, {old, new}}`."
  @spec update_settings(String.t(), map()) ::
          {:ok, {Settings.t(), Settings.t()}} | {:error, Error.t()}
  def update_settings(env_id, attrs) do
    old = settings(env_id)

    old
    |> Settings.changeset(attrs)
    |> Repo.insert_or_update()
    |> case do
      {:ok, new} -> {:ok, {old, new}}
      {:error, cs} -> {:error, Error.from_changeset(cs)}
    end
  end

  @doc """
  Folds the patch inputs of `ad_spend_settings.update` into `attrs` against the settings stored now, so fixes made
  from one snapshot do not overwrite each other: `add_source_aliases` / `remove_source_aliases`
  (`%{platform => [value]}`; aliases equal to the defaults are stored as nil) and `goal_flags`
  (`[%{key, flag, value}]`).
  """
  @spec patch_settings(String.t(), map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def patch_settings(env_id, attrs, patches) do
    s = settings(env_id)
    add = patches[:add_source_aliases]
    remove = patches[:remove_source_aliases]
    flags = patches[:goal_flags]

    attrs =
      if add || remove,
        do: Map.put(attrs, "source_aliases", patch_aliases(Settings.aliases(s), add, remove)),
        else: attrs

    if flags,
      do: patch_goals(attrs, attrs["goals"] || s.goals || [], flags),
      else: {:ok, attrs}
  end

  defp patch_aliases(aliases, add, remove) do
    added =
      Enum.reduce(add || %{}, aliases, fn {p, vals}, acc ->
        Map.update(acc, to_string(p), vals, &(&1 ++ vals))
      end)

    removed =
      Enum.reduce(remove || %{}, added, fn {p, vals}, acc ->
        p = to_string(p)
        vals = Enum.map(vals, &String.downcase(String.trim(&1)))

        case Map.get(acc, p) do
          nil -> acc
          list -> drop_empty(acc, p, list -- vals, Mapping.default_aliases())
        end
      end)

    if removed == Mapping.default_aliases(), do: nil, else: removed
  end

  # a platform emptied by a removal goes away unless the defaults list it
  defp drop_empty(acc, p, [], defaults) when not is_map_key(defaults, p), do: Map.delete(acc, p)
  defp drop_empty(acc, p, list, _), do: Map.put(acc, p, list)

  defp patch_goals(attrs, goals, flags) do
    Enum.reduce_while(flags, {:ok, goals}, fn f, {:ok, acc} ->
      case Enum.find_index(acc, &(&1["key"] == f.key)) do
        nil -> {:halt, {:error, Error.new(:invalid_input, "no default goal #{inspect(f.key)}")}}
        i -> {:cont, {:ok, List.update_at(acc, i, &Map.put(&1, f.flag, f.value))}}
      end
    end)
    |> case do
      {:ok, goals} -> {:ok, Map.put(attrs, "goals", goals)}
      err -> err
    end
  end

  # --- campaign maps --------------------------------------------------------------------------------------------

  @doc "A page of the env's maps, oldest first (the order they match in)."
  def page_maps(target, opts) do
    q = from(m in CampaignMap, where: m.env_id == ^target.env_id)
    Page.query(q, [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])
  end

  @doc "One map by `acm_` id."
  def get_map(target, id) do
    case Repo.get_by(CampaignMap, id: id, env_id: target.env_id) do
      nil -> {:error, Error.new(:not_found, "no campaign map #{inspect(id)}")}
      m -> {:ok, m}
    end
  end

  @doc "Creates a map (`Ket.AdSpend.CampaignMap.fields/0`)."
  def create_map(target, attrs, created_by) do
    count = Repo.aggregate(from(m in CampaignMap, where: m.env_id == ^target.env_id), :count)

    if count >= @max_maps do
      {:error, Error.new(:conflict, "at most #{@max_maps} campaign maps per environment")}
    else
      %CampaignMap{
        org_id: target.org_id,
        project_id: target.project_id,
        env_id: target.env_id,
        created_by: created_by
      }
      |> CampaignMap.changeset(attrs)
      |> Repo.insert()
      |> changeset_error()
    end
  end

  @doc "Updates a map: `{:ok, {old, new}}`."
  def update_map(target, id, attrs) do
    with {:ok, old} <- get_map(target, id),
         {:ok, new} <- old |> CampaignMap.changeset(attrs) |> Repo.update() |> changeset_error(),
         do: {:ok, {old, new}}
  end

  @doc "Deletes a map."
  def delete_map(target, id) do
    with {:ok, m} <- get_map(target, id), do: m |> Repo.delete() |> changeset_error()
  end

  defp changeset_error({:error, %Ecto.Changeset{} = cs}), do: {:error, Error.from_changeset(cs)}
  defp changeset_error(other), do: other

  # --- report ---------------------------------------------------------------------------------------------------

  @doc """
  The env's inputs of a report: settings, enabled maps (with `source_uuid`), reporting currency and FX rates.
  `extra_maps` (unsaved maps, for previews) come first.
  """
  def env(env_id, extra_maps \\ []) do
    fx = Ket.Revenue.settings(env_id)

    maps =
      from(m in CampaignMap,
        where: m.env_id == ^env_id and m.enabled,
        order_by: [asc: m.inserted_at, asc: m.id]
      )
      |> Repo.all()

    %{
      settings: settings(env_id),
      maps: Enum.map(extra_maps ++ maps, &with_uuid/1),
      reporting_currency: fx.reporting_currency || "USD",
      fx_rates: fx.fx_rates || %{}
    }
  end

  defp with_uuid(%{source_id: nil} = m), do: Map.put(m, :source_uuid, nil)

  defp with_uuid(%{source_id: id} = m) do
    case Ket.ID.decode(id, "ads") do
      {:ok, bin} -> Map.put(m, :source_uuid, Ecto.UUID.cast!(bin))
      :error -> Map.put(m, :source_uuid, nil)
    end
  end

  @doc "`ad_spend.report` for the target env (`Ket.AdSpend.Report.run/3`)."
  def report(target, input, opts), do: Report.run(env(target.env_id), input, opts)

  @doc """
  Map suggestions for the range's unattributed spend (`Ket.AdSpend.Mapping.suggest/4`): at most `limit` (default 20).
  """
  def suggest(target, input, opts) do
    env = env(target.env_id)

    with {:ok, c} <- Report.context(env, input, opts) do
      {:ok, Mapping.suggest(c.index, c.touches, c.linked_rows, input[:limit] || 20),
       env.reporting_currency}
    end
  end

  @doc """
  What a map (saved or not) matches in the range: its spend campaigns (by spend) and its touches (by sessions), the
  top 50 of each, with totals.
  """
  def preview(target, map, input, opts) do
    map = Map.merge(%{id: "acm_preview", name: map[:name]}, map)
    [compiled] = Mapping.compile_maps([with_uuid(map)])

    env = env(target.env_id)

    with {:ok, c} <- Report.context(env, input, opts) do
      campaigns =
        c.index.rows
        |> Enum.filter(&Mapping.spend_match?(compiled, &1))
        |> Enum.group_by(&{&1.platform, Mapping.campaign_key(&1)})
        |> Enum.map(fn {{p, _}, rows} ->
          r = hd(rows)

          %{
            platform: p,
            campaign_id: blank(r.campaign_id),
            campaign_name: r.campaign_name,
            spend: Enum.sum_by(rows, & &1.spend) / 1_000_000
          }
        end)
        |> Enum.sort_by(&{-&1.spend, &1.campaign_name})

      touches =
        c.touches
        |> Enum.filter(fn {t, _} -> Mapping.touch_match?(compiled, t) end)
        |> Enum.map(fn {t, n} ->
          %{
            utm_source: t.source,
            utm_medium: t.medium,
            utm_campaign: t.campaign,
            utm_id: blank(t.utm_id),
            sessions: n
          }
        end)
        |> Enum.sort_by(&{-&1.sessions, &1.utm_campaign})

      {:ok,
       %{
         currency: env.reporting_currency,
         spend: Enum.sum_by(campaigns, & &1.spend),
         sessions: Enum.sum_by(touches, & &1.sessions),
         campaigns: Enum.take(campaigns, 50),
         touches: Enum.take(touches, 50)
       }}
    end
  end

  defp blank(""), do: nil
  defp blank(v), do: v

  @doc """
  Spend per normalized campaign name in the range (`campaigns.report`): `%{normalized => spend}` (reporting
  currency, major units), from the spend rows' campaign names and their own `utm_campaign`. Empty when the env has
  no spend in the range.
  """
  def campaign_spend(target, input, opts) do
    with {:ok, c} <- Report.context(env(target.env_id), input, opts) do
      {:ok,
       Enum.reduce(c.index.rows, %{}, fn r, acc ->
         key =
           Mapping.normalize(if(r.utm_campaign != "", do: r.utm_campaign, else: r.campaign_name))

         if key == "",
           do: acc,
           else: Map.update(acc, key, r.spend / 1_000_000, &(&1 + r.spend / 1_000_000))
       end)}
    end
  end

  # --- audit and diagnose (#544) --------------------------------------------------------------------------------

  @doc "`ad_spend.audit`: the UTM audit of the range (`Ket.AdSpend.Audit.run/2`) with the reporting `currency`."
  def audit(target, input, opts) do
    env = Map.put(env(target.env_id), :env_id, target.env_id)

    with {:ok, c} <- Report.context(env, input, opts),
         do: {:ok, Map.put(Audit.run(env, c), :currency, env.reporting_currency)}
  end

  @doc """
  `ad_spend.diagnose` (`Ket.AdSpend.Diagnose.build/1`): readiness, source health, coverage, the audit's counts,
  platforms detected in the last 7 days and the fixes. An analytics error leaves the app-DB parts and names it in
  `analytics_error`.
  """
  def diagnose(target, input, opts) do
    env = Map.put(env(target.env_id), :env_id, target.env_id)

    sources =
      Repo.all(
        from(s in Source,
          where: s.env_id == ^target.env_id,
          order_by: [asc: s.inserted_at, asc: s.id]
        )
      )

    base = %{
      env_id: target.env_id,
      settings: env.settings,
      sources: sources,
      currency: env.reporting_currency,
      now: Keyword.get(opts, :now) || DateTime.utc_now()
    }

    analytics =
      case analytics(env, input, opts) do
        {:ok, a} -> Map.put(a, :analytics_error, nil)
        {:error, e} -> %{audit: nil, recent: [], revenue_events: [], analytics_error: e.message}
      end

    {:ok, Diagnose.build(Map.merge(base, analytics))}
  end

  defp analytics(env, input, opts) do
    goals = env.settings.goals || []
    revenue? = Enum.any?(goals, &(&1["revenue"] == true))

    with {:ok, c} <- Report.context(env, input, opts),
         {:ok, recent} <- Report.context(env, %{date_range: %{from: "-7d"}}, opts),
         {:ok, events} <-
           if(revenue?,
             do: {:ok, []},
             else: Report.revenue_events(%{date_range: %{from: "-30d"}}, opts)
           ) do
      {:ok, %{audit: Audit.run(env, c), recent: recent.touches, revenue_events: events}}
    end
  end
end
