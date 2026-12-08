defmodule Ket.AdSpend.Mapping do
  @moduledoc """
  Spend to touchpoints (22 §10.2, R-41b §10.7), evaluated at query time over the rows of `Ket.Query.AdSpend`.

  **Platform of a touch**: its click id (`gclid`/`gbraid`/`wbraid` Google Ads, `msclkid` Microsoft Ads, `ttclid`
  TikTok Ads, `li_fat_id` LinkedIn Ads, `twclid` X Ads, `fbclid` Meta Ads only with a paid `utm_medium`, since Meta
  adds it to organic links too), else its `utm_source` through the env's source aliases (case-insensitive).

  **Identity**: a spend row and a touch meet on an identity, `{:map, acm_id}`, `{:campaign, platform, key}` (key =
  campaign id, or `name:<name>` without one) or `{:other, platform}`. A spend row's identity is the first manual map
  whose spend selector matches it, else its campaign. A touch's is the first match of:

    1. a manual map whose touch selector matches it (`ad_campaign_maps`, oldest first);
    2. its `utm_id` equal to a spend campaign id (a LinkedIn campaign id maps to its campaign group);
    3. its normalized `utm_campaign` equal to a spend campaign's normalized name (or the row's own `utm_campaign`);
    4. its platform equal to a spend platform: `{:other, platform}`.

  A spend row keeps its identity when some touch has it (`link/2`), else falls back to `{:other, platform}` when a
  touch fell back to that platform, else it is Unattributed. Selectors take `*` globs, case-insensitive.
  """

  alias Ket.Query.AdSpend, as: Q

  @click %{
    "gclid" => "google_ads",
    "gbraid" => "google_ads",
    "wbraid" => "google_ads",
    "msclkid" => "microsoft_ads",
    "ttclid" => "tiktok_ads",
    "li_fat_id" => "linkedin_ads",
    "twclid" => "x_ads",
    "fbclid" => "meta_ads"
  }
  @paid ~r/\A(.*cp.*|ppc|retargeting|paid.*)\z/
  @aliases %{
    "google_ads" => ~w(google adwords youtube display gmail google_maps google_discover),
    "meta_ads" => ~w(facebook fb instagram ig messenger whatsapp audience_network threads),
    "linkedin_ads" => ~w(linkedin li),
    "microsoft_ads" => ~w(bing microsoft msads),
    "tiktok_ads" => ~w(tiktok),
    "reddit_ads" => ~w(reddit),
    "snapchat_ads" => ~w(snapchat snap),
    "pinterest_ads" => ~w(pinterest),
    "x_ads" => ~w(x twitter)
  }
  @channels %{
    "google_ads" => "Paid Search",
    "microsoft_ads" => "Paid Search",
    "meta_ads" => "Paid Social",
    "linkedin_ads" => "Paid Social",
    "tiktok_ads" => "Paid Social",
    "reddit_ads" => "Paid Social",
    "snapchat_ads" => "Paid Social",
    "pinterest_ads" => "Paid Social",
    "x_ads" => "Paid Social"
  }

  @type touch :: %{
          channel: String.t(),
          campaign: String.t(),
          source: String.t(),
          medium: String.t(),
          content: String.t(),
          term: String.t(),
          click: String.t(),
          utm_id: String.t()
        }
  @type identity ::
          {:map, String.t()} | {:campaign, String.t(), String.t()} | {:other, String.t()}

  @doc "The default source aliases per platform."
  def default_aliases, do: @aliases

  @doc "The click ids and their platforms."
  def click_platforms, do: @click

  @doc "The channel spend of `platform` counts as (Paid Other for platforms without one)."
  def channel(platform), do: Map.get(@channels, platform, "Paid Other")

  @doc "True for a paid `utm_medium` (the `Ket.Query.Channels` rule)."
  def paid_medium?(m) when is_binary(m), do: Regex.match?(@paid, String.downcase(m))
  def paid_medium?(_), do: false

  @doc "Lowercased, trimmed, runs of spaces, underscores and dashes folded to one `-`."
  def normalize(nil), do: ""

  def normalize(s) when is_binary(s),
    do: s |> String.downcase() |> String.trim() |> String.replace(~r/[\s_\-]+/u, "-")

  @doc "A touch value (`Ket.Query.AdSpend.touch/0` fields joined by tabs, or `Direct`) as a map."
  @spec parse(String.t()) :: touch
  def parse(tv) when is_binary(tv) do
    vals = tv |> String.split("\t") |> Enum.concat(List.duplicate("", 8)) |> Enum.take(8)
    Q.touch() |> Enum.zip(vals) |> Map.new()
  end

  @doc "The alias lookup `%{utm_source => platform}` of `aliases` (`%{platform => [values]}`)."
  def alias_index(aliases),
    do:
      for(
        {p, vals} <- aliases,
        v <- vals,
        into: %{},
        do: {String.downcase(v), p}
      )

  @doc "The platform of a touch (`alias_index/1` of the env's aliases), or nil."
  @spec platform(touch, map) :: String.t() | nil
  def platform(t, aliases) do
    case @click[t.click] do
      "meta_ads" -> if paid_medium?(t.medium), do: "meta_ads", else: alias_platform(t, aliases)
      nil -> alias_platform(t, aliases)
      p -> p
    end
  end

  defp alias_platform(%{source: ""}, _), do: nil
  defp alias_platform(t, aliases), do: aliases[String.downcase(t.source)]

  @doc "The campaign key of a spend row: its id, or `name:<name>` without one."
  def campaign_key(%{campaign_id: id}) when id not in [nil, ""], do: id
  def campaign_key(r), do: "name:" <> (r.campaign_name || "")

  # --- manual maps ----------------------------------------------------------------------------------------------

  @doc """
  Compiles manual maps (`Ket.AdSpend.CampaignMap` structs or maps with the same fields, in order) for matching:
  `source` holds the spend source's UUID string.
  """
  def compile_maps(maps) do
    Enum.map(maps, fn m ->
      %{
        id: m.id,
        name: m.name,
        platform: blank(m.platform),
        spend: [
          {:source, blank(Map.get(m, :source_uuid))},
          {:platform, blank(m.platform)},
          {:campaign_id, blank(m.campaign_id)},
          {:campaign_name, glob(m.campaign_pattern)}
        ],
        touch: [
          {:source, glob(m.utm_source)},
          {:medium, glob(m.utm_medium)},
          {:campaign, glob(m.utm_campaign)},
          {:utm_id, blank(m.utm_id)}
        ]
      }
    end)
  end

  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v), do: v

  @doc "A `*` glob as an anchored, case-insensitive regex (nil for nil or empty)."
  def glob(p) when p in [nil, ""], do: nil

  # every part is Regex.escape'd and maps cap patterns at 200 characters: only `.*` runs are dynamic
  # sobelow_skip ["DOS.Regex"]
  def glob(p),
    do:
      p
      |> String.split("*")
      |> Enum.map_join(".*", &Regex.escape/1)
      |> then(&Regex.compile!("\\A" <> &1 <> "\\z", "iu"))

  @doc "True when a compiled map's spend selector matches a spend row (every set field)."
  def spend_match?(m, row), do: selector?(m.spend, &spend_field(row, &1))

  @doc "True when a compiled map's touch selector matches a touch (every set field)."
  def touch_match?(m, t), do: selector?(m.touch, &Map.fetch!(t, &1))

  defp selector?(sel, get) do
    set = Enum.reject(sel, fn {_, v} -> is_nil(v) end)
    set != [] and Enum.all?(set, fn {k, v} -> field?(v, get.(k) || "") end)
  end

  defp field?(%Regex{} = re, value), do: Regex.match?(re, value)
  defp field?(v, value), do: String.downcase(v) == String.downcase(value)

  defp spend_field(row, :source), do: row.source
  defp spend_field(row, :platform), do: row.platform
  defp spend_field(row, :campaign_id), do: row.campaign_id
  defp spend_field(row, :campaign_name), do: row.campaign_name

  # --- index ----------------------------------------------------------------------------------------------------

  @doc """
  The lookup over one report's spend rows: their identities and the id, name, ad group and ad indexes. `maps` are
  `compile_maps/1` output; `aliases` the `alias_index/1`.
  """
  def index(rows, maps, aliases) do
    rows = Enum.map(rows, &Map.put(&1, :identity, spend_identity(&1, maps)))
    by_spend = Enum.sort_by(rows, &(-&1.spend))

    %{
      maps: maps,
      aliases: aliases,
      rows: rows,
      platforms: rows |> Enum.map(& &1.platform) |> MapSet.new(),
      by_id: group_first(by_spend, &[&1.campaign_id]),
      by_group:
        group_first(Enum.filter(by_spend, &(&1.platform == "linkedin_ads")), &[&1.ad_group_id]),
      by_name: group_first(by_spend, &[normalize(&1.campaign_name), normalize(&1.utm_campaign)]),
      ad_groups:
        for(r <- rows, r.ad_group_id != "", into: MapSet.new(), do: {r.platform, r.ad_group_id}),
      ads: for(r <- rows, r.ad_id != "", into: MapSet.new(), do: {r.platform, r.ad_id}),
      names: names(rows),
      map_platform: map_platforms(by_spend, maps)
    }
  end

  defp spend_identity(row, maps) do
    case Enum.find(maps, &spend_match?(&1, row)) do
      nil -> {:campaign, row.platform, campaign_key(row)}
      m -> {:map, m.id}
    end
  end

  # key => [{platform, identity}] in spend order, empty keys left out
  defp group_first(rows, keys) do
    Enum.reduce(rows, %{}, fn r, acc ->
      keys.(r)
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.uniq()
      |> Enum.reduce(acc, fn k, acc ->
        Map.update(acc, k, [{r.platform, r.identity}], &(&1 ++ [{r.platform, r.identity}]))
      end)
    end)
  end

  defp names(rows) do
    Enum.reduce(rows, %{}, fn r, acc ->
      Map.update(
        acc,
        r.identity,
        r.campaign_name,
        &if(&1 in [nil, ""], do: r.campaign_name, else: &1)
      )
    end)
  end

  defp map_platforms(by_spend, maps) do
    from_rows =
      Enum.reduce(by_spend, %{}, fn
        %{identity: {:map, id}, platform: p}, acc -> Map.put_new(acc, id, p)
        _, acc -> acc
      end)

    Map.new(maps, &{&1.id, from_rows[&1.id] || &1.platform || "other"})
  end

  @doc """
  The identity of a touch and the rule that gave it (`:map`, `:id`, `:name`, `:platform`), or `nil`.
  """
  @spec touch_identity(map, touch) :: {identity, atom} | nil
  def touch_identity(ix, t) do
    p = platform(t, ix.aliases)

    with nil <- manual(ix, t),
         nil <- by_utm_id(ix, t, p),
         nil <- by_name(ix, t, p) do
      if p && MapSet.member?(ix.platforms, p), do: {{:other, p}, :platform}
    end
  end

  defp manual(ix, t) do
    case Enum.find(ix.maps, &touch_match?(&1, t)) do
      nil -> nil
      m -> {{:map, m.id}, :map}
    end
  end

  defp by_utm_id(_ix, %{utm_id: ""}, _p), do: nil

  defp by_utm_id(ix, t, p) do
    case pick(ix.by_id[t.utm_id], p) || pick(ix.by_group[t.utm_id], p) do
      nil -> nil
      id -> {id, :id}
    end
  end

  defp by_name(_ix, %{campaign: ""}, _p), do: nil

  defp by_name(ix, t, p) do
    case pick(ix.by_name[normalize(t.campaign)], p) do
      nil -> nil
      id -> {id, :name}
    end
  end

  # the candidate on the touch's platform, else the one with the most spend
  defp pick(nil, _p), do: nil

  defp pick([{_, first} | _] = cands, p) do
    case Enum.find(cands, fn {cp, _} -> cp == p end) do
      {_, id} -> id
      nil -> first
    end
  end

  @doc "The platform of an identity."
  def identity_platform(_ix, {:campaign, p, _}), do: p
  def identity_platform(_ix, {:other, p}), do: p
  def identity_platform(ix, {:map, id}), do: ix.map_platform[id] || "other"

  @doc """
  The spend rows with their final identity (`:identity`, or `:unattributed`), given the identities `linked` by
  touches (a `MapSet`).
  """
  def link(ix, linked) do
    Enum.map(ix.rows, fn r ->
      id =
        cond do
          MapSet.member?(linked, r.identity) -> r.identity
          MapSet.member?(linked, {:other, r.platform}) -> {:other, r.platform}
          true -> :unattributed
        end

      %{r | identity: id}
    end)
  end

  @doc "The ad group (id match through `utm_term`) a touch of `platform` points at, or nil."
  def ad_group(ix, platform, t),
    do: if(t.term != "" and MapSet.member?(ix.ad_groups, {platform, t.term}), do: t.term)

  @doc "The ad (id match through `utm_content`) a touch of `platform` points at, or nil."
  def ad(ix, platform, t),
    do: if(t.content != "" and MapSet.member?(ix.ads, {platform, t.content}), do: t.content)

  @doc "The label of a campaign-level identity (the spend campaign's name, the map's name, `(other)`)."
  def label(ix, {:campaign, _, key} = id),
    do: (ix.names[id] not in [nil, ""] && ix.names[id]) || String.replace_prefix(key, "name:", "")

  def label(ix, {:map, id}),
    do: Enum.find_value(ix.maps, id, &(&1.id == id && (&1.name || &1.id)))

  def label(_ix, {:other, _}), do: "(other)"

  # --- suggestions ----------------------------------------------------------------------------------------------

  @doc """
  Map suggestions for unattributed spend (22 §10.2): each unlinked spend campaign paired with the most similar
  unmatched `utm_campaign` of the sessions (`touches` = `[{touch, sessions}]`), similarity ≥ 0.6 (Jaro on the
  normalized names), best first, at most `limit`.
  """
  def suggest(ix, touches, linked_rows, limit) do
    unmatched =
      touches
      |> Enum.filter(fn {t, _} -> t.campaign != "" and unmatched?(ix, t) end)
      |> Enum.reduce(%{}, fn {t, n}, acc -> Map.update(acc, t.campaign, n, &(&1 + n)) end)

    linked_rows
    |> Enum.filter(&(&1.identity == :unattributed))
    |> Enum.group_by(&{&1.platform, campaign_key(&1)})
    |> Enum.flat_map(fn {{p, key}, rows} ->
      name = Enum.find_value(rows, "", &(&1.campaign_name != "" && &1.campaign_name))
      spend = Enum.sum_by(rows, & &1.spend)

      case best(normalize(name), unmatched) do
        nil ->
          []

        {cmp, sessions, score} ->
          [
            %{
              platform: p,
              campaign_id: if(String.starts_with?(key, "name:"), do: nil, else: key),
              campaign_name: name,
              spend_micros: spend,
              utm_campaign: cmp,
              sessions: sessions,
              score: Float.round(score, 3)
            }
          ]
      end
    end)
    |> Enum.sort_by(&{-&1.score, -&1.spend_micros})
    |> Enum.take(limit)
  end

  defp unmatched?(ix, t) do
    case touch_identity(ix, t) do
      nil -> true
      {_, :platform} -> true
      _ -> false
    end
  end

  defp best("", _), do: nil

  defp best(name, unmatched) do
    unmatched
    |> Enum.map(fn {cmp, n} -> {cmp, n, String.jaro_distance(name, normalize(cmp))} end)
    |> Enum.filter(fn {_, _, s} -> s >= 0.6 end)
    |> Enum.max_by(fn {_, n, s} -> {s, n} end, fn -> nil end)
  end
end
