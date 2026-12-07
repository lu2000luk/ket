defmodule Ket.Repo.Migrations.CreateAdCampaignMaps do
  use Ecto.Migration
  import Ket.Migration

  # 22 §10.2, §10.7 (R-41, R-41b, #423) `Ket.AdSpend`: manual campaign maps (`acm_`, env level; spend selector ->
  # touch selector, first match wins by insertion) and the env's ad spend settings (source aliases per platform,
  # default goals, KPI strip, coverage target, test-account filter). `source_aliases` null means the defaults.
  def change do
    create table(:ad_campaign_maps) do
      add :org_id, references(:orgs), null: false
      add :project_id, references(:projects), null: false
      add :env_id, references(:environments), null: false
      add :name, :text
      id(:source_id)
      add :platform, :text
      add :campaign_id, :text
      add :campaign_pattern, :text
      add :utm_source, :text
      add :utm_medium, :text
      add :utm_campaign, :text
      add :utm_id, :text
      add :enabled, :boolean, null: false, default: true
      add :created_by, :text, null: false
      timestamps()
    end

    create index(:ad_campaign_maps, [:env_id, :inserted_at])

    create table(:ad_spend_settings) do
      add :env_id, references(:environments), null: false
      add :source_aliases, :map
      add :goals, :map, null: false, default: fragment("'[]'")
      add :kpis, :map
      add :match_coverage_target, :integer, null: false, default: 80
      add :filter_test_accounts, :boolean, null: false, default: true
      add :test_account_filters, :map, null: false, default: fragment("'[]'")
      timestamps()
    end

    create unique_index(:ad_spend_settings, [:env_id])
  end
end
