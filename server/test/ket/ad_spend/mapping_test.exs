defmodule Ket.AdSpend.MappingTest do
  # spend to touchpoints (22 §10.2, R-41b §10.7, #423): each rule in order, aliases, fbclid, suggestions
  use ExUnit.Case, async: true

  alias Ket.AdSpend.Mapping, as: M

  @src "0190f1a2-0000-7000-8000-000000000001"

  defp row(over) do
    Map.merge(
      %{
        date: ~D[2026-12-01],
        source: @src,
        platform: "google_ads",
        campaign_id: "",
        campaign_name: "",
        ad_group_id: "",
        ad_group_name: "",
        ad_id: "",
        utm_source: "",
        utm_medium: "",
        utm_campaign: "",
        utm_content: "",
        utm_term: "",
        spend: 1_000_000,
        impressions: 0,
        clicks: 0,
        reported_conversions: 0.0,
        reported_value: 0
      },
      over
    )
  end

  defp touch(over),
    do:
      Map.merge(
        %{
          channel: "",
          campaign: "",
          source: "",
          medium: "",
          content: "",
          term: "",
          click: "",
          utm_id: ""
        },
        over
      )

  defp acm(over),
    do:
      Map.merge(
        %{
          id: "acm_1",
          name: "Brand",
          source_uuid: nil,
          platform: nil,
          campaign_id: nil,
          campaign_pattern: nil,
          utm_source: nil,
          utm_medium: nil,
          utm_campaign: nil,
          utm_id: nil
        },
        over
      )

  defp ix(rows, maps \\ [], aliases \\ M.default_aliases()),
    do: M.index(rows, M.compile_maps(maps), M.alias_index(aliases))

  test "parse splits the touch value into the touch fields" do
    assert M.parse("Paid Search\tspring\tgoogle\tcpc\tad1\tkw\tgclid\t42") ==
             %{
               channel: "Paid Search",
               campaign: "spring",
               source: "google",
               medium: "cpc",
               content: "ad1",
               term: "kw",
               click: "gclid",
               utm_id: "42"
             }

    assert %{channel: "Direct", campaign: ""} = M.parse("Direct")
  end

  test "normalize folds case, spaces, underscores and dashes" do
    assert M.normalize("  Winter_Sale - 2026 ") == "winter-sale-2026"
    assert M.normalize(nil) == ""
  end

  describe "platform of a touch" do
    test "click ids win over utm_source" do
      a = M.alias_index(M.default_aliases())
      assert M.platform(touch(%{click: "gclid", source: "facebook"}), a) == "google_ads"
      assert M.platform(touch(%{click: "msclkid"}), a) == "microsoft_ads"
      assert M.platform(touch(%{click: "ttclid"}), a) == "tiktok_ads"
      assert M.platform(touch(%{click: "li_fat_id"}), a) == "linkedin_ads"
      assert M.platform(touch(%{click: "twclid"}), a) == "x_ads"
    end

    test "fbclid counts as Meta only with a paid utm_medium" do
      a = M.alias_index(M.default_aliases())
      assert M.platform(touch(%{click: "fbclid", medium: "cpc"}), a) == "meta_ads"
      assert M.platform(touch(%{click: "fbclid", medium: "Paid_Social"}), a) == "meta_ads"
      assert M.platform(touch(%{click: "fbclid", medium: "social"}), a) == nil
      # organic fbclid falls back to the aliases
      assert M.platform(touch(%{click: "fbclid", source: "IG"}), a) == "meta_ads"
    end

    test "aliases are case-insensitive and custom aliases replace the defaults" do
      assert M.platform(touch(%{source: "YouTube"}), M.alias_index(M.default_aliases())) ==
               "google_ads"

      custom = M.alias_index(%{"meta_ads" => ["fbads"]})
      assert M.platform(touch(%{source: "fbads"}), custom) == "meta_ads"
      assert M.platform(touch(%{source: "facebook"}), custom) == nil
      assert M.platform(touch(%{}), custom) == nil
    end
  end

  describe "touch identity, rules in order" do
    setup do
      rows = [
        row(%{campaign_id: "111", campaign_name: "Winter Sale", spend: 5_000_000}),
        row(%{
          platform: "meta_ads",
          campaign_id: "222",
          campaign_name: "winter_sale",
          spend: 1_000_000
        }),
        row(%{
          platform: "linkedin_ads",
          campaign_id: "333",
          ad_group_id: "900",
          campaign_name: "LI"
        }),
        row(%{platform: "tiktok_ads", campaign_name: "No Id", utm_campaign: "tt_launch"})
      ]

      %{rows: rows}
    end

    test "1. a manual map beats utm_id and name", %{rows: rows} do
      ix = ix(rows, [acm(%{campaign_id: "111", utm_campaign: "brand*"})])
      t = touch(%{campaign: "Brand_Exact", utm_id: "222", source: "google"})
      assert M.touch_identity(ix, t) == {{:map, "acm_1"}, :map}
      # the spend side of the map
      assert Enum.find(ix.rows, &(&1.campaign_id == "111")).identity == {:map, "acm_1"}
      assert M.identity_platform(ix, {:map, "acm_1"}) == "google_ads"
      assert M.label(ix, {:map, "acm_1"}) == "Brand"
    end

    test "map selectors: every set field, globs anchored and case-insensitive", %{rows: rows} do
      ix = ix(rows, [acm(%{utm_source: "goo*", utm_medium: "cpc"})])

      assert M.touch_identity(ix, touch(%{source: "Google", medium: "CPC"})) ==
               {{:map, "acm_1"}, :map}

      refute match?({_, :map}, M.touch_identity(ix, touch(%{source: "Google", medium: "email"})))
      refute match?({_, :map}, M.touch_identity(ix, touch(%{source: "xgoogle", medium: "cpc"})))

      ix = ix(rows, [acm(%{source_uuid: @src, campaign_pattern: "winter*", utm_id: "abc"})])
      assert Enum.count(ix.rows, &(&1.identity == {:map, "acm_1"})) == 2
    end

    test "2. utm_id equal to a campaign id (LinkedIn campaign group ids too)", %{rows: rows} do
      ix = ix(rows)

      assert M.touch_identity(ix, touch(%{utm_id: "222"})) ==
               {{:campaign, "meta_ads", "222"}, :id}

      assert M.touch_identity(ix, touch(%{utm_id: "900"})) ==
               {{:campaign, "linkedin_ads", "333"}, :id}
    end

    test "3. normalized utm_campaign equal to a campaign name, the touch's platform first", %{
      rows: rows
    } do
      ix = ix(rows)

      assert M.touch_identity(ix, touch(%{campaign: "WINTER SALE"})) ==
               {{:campaign, "google_ads", "111"}, :name}

      assert M.touch_identity(ix, touch(%{campaign: "winter-sale", source: "facebook"})) ==
               {{:campaign, "meta_ads", "222"}, :name}

      # the row's own utm_campaign, a campaign without id keys by name
      assert M.touch_identity(ix, touch(%{campaign: "TT Launch"})) ==
               {{:campaign, "tiktok_ads", "name:No Id"}, :name}
    end

    test "4. platform fallback by click id or source", %{rows: rows} do
      ix = ix(rows)

      assert M.touch_identity(ix, touch(%{campaign: "other", click: "gclid"})) ==
               {{:other, "google_ads"}, :platform}

      assert M.touch_identity(ix, touch(%{source: "fb", medium: "cpc"})) ==
               {{:other, "meta_ads"}, :platform}

      # a platform without spend, or no platform: nothing
      assert M.touch_identity(ix, touch(%{source: "reddit"})) == nil
      assert M.touch_identity(ix, touch(%{source: "newsletter"})) == nil
    end
  end

  test "link keeps linked identities, falls back to the platform, else unattributed" do
    rows = [
      row(%{campaign_id: "1"}),
      row(%{campaign_id: "2"}),
      row(%{platform: "meta_ads", campaign_id: "3"})
    ]

    ix = ix(rows)
    linked = MapSet.new([{:campaign, "google_ads", "1"}, {:other, "google_ads"}])

    assert Enum.map(M.link(ix, linked), & &1.identity) == [
             {:campaign, "google_ads", "1"},
             {:other, "google_ads"},
             :unattributed
           ]
  end

  test "ad group and ad id matches through utm_term and utm_content" do
    ix = ix([row(%{campaign_id: "1", ad_group_id: "g1", ad_id: "a1"})])
    assert M.ad_group(ix, "google_ads", touch(%{term: "g1"})) == "g1"
    assert M.ad_group(ix, "meta_ads", touch(%{term: "g1"})) == nil
    assert M.ad(ix, "google_ads", touch(%{content: "a1"})) == "a1"
    assert M.ad(ix, "google_ads", touch(%{content: "a2"})) == nil
  end

  test "labels and channels" do
    ix = ix([row(%{campaign_id: "1", campaign_name: "Spring"}), row(%{campaign_id: "2"})])
    assert M.label(ix, {:campaign, "google_ads", "1"}) == "Spring"
    assert M.label(ix, {:campaign, "google_ads", "2"}) == "2"
    assert M.label(ix, {:other, "google_ads"}) == "(other)"
    assert M.channel("google_ads") == "Paid Search"
    assert M.channel("meta_ads") == "Paid Social"
    assert M.channel("custom") == "Paid Other"
  end

  test "suggest pairs unattributed campaigns with similar unmatched utm_campaigns" do
    rows = [
      row(%{
        platform: "meta_ads",
        campaign_id: "9",
        campaign_name: "Winter Retargeting",
        spend: 7_000_000
      }),
      row(%{campaign_id: "1", campaign_name: "Brand", spend: 2_000_000})
    ]

    ix = ix(rows)

    touches = [
      {touch(%{campaign: "winter_retarget", source: "newsletter"}), 40},
      {touch(%{campaign: "brand"}), 10},
      {touch(%{campaign: "zzz"}), 5}
    ]

    linked = M.link(ix, MapSet.new([{:campaign, "google_ads", "1"}]))

    assert [s] = M.suggest(ix, touches, linked, 20)

    assert %{
             platform: "meta_ads",
             campaign_id: "9",
             utm_campaign: "winter_retarget",
             sessions: 40
           } = s

    assert s.spend_micros == 7_000_000 and s.score >= 0.6
    assert M.suggest(ix, touches, linked, 0) == []
  end
end
