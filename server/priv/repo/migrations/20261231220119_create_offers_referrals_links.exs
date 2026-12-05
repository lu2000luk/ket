defmodule Ket.Repo.Migrations.CreateOffersReferralsLinks do
  use Ecto.Migration
  import Ket.Migration

  # 05 §2.3, §11.7, §14.1-§14.2 (R-28, roadmap #119): offer definitions (grants live in the User Store at
  # `$offer.<key>`), referral programs, their per-user codes and the conversions the referral job found (as built:
  # the dedupe and reward-cap ledger), and tracked short links (as built: an `lnk_` id with a unique `slug`).
  def change do
    create table(:offers) do
      add :project_id, references(:projects), null: false
      add :key, :text, null: false
      add :name, :text, null: false
      add :description, :text
      enum(:kind, [:percent_off, :amount_off_micros, :trial_days, :custom], null: false)
      add :constraints, :map, null: false, default: fragment("'{}'")
      add :client_visible, :boolean, null: false, default: false
      add :deleted_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:offers, [:project_id, :key])

    create table(:referral_programs) do
      add :env_id, references(:environments), null: false
      add :key, :text, null: false
      add :name, :text, null: false
      add :destination_url, :text, null: false
      add :conversion_event, :text, null: false
      add :rules, :map, null: false, default: fragment("'{}'")
      enum(:status, [:active, :paused], null: false, default: "active")
      # the referral job's cursor: conversion events up to here were checked
      add :checked_until, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:referral_programs, [:env_id, :key])

    create table(:referral_codes, primary_key: false) do
      add :code, :text, primary_key: true
      add :env_id, references(:environments), null: false
      add :program_id, references(:referral_programs, on_delete: :delete_all), null: false
      id(:user_id, null: false)
      add :app_user_id, :text
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:referral_codes, [:program_id, :user_id])
    create index(:referral_codes, [:env_id, :user_id])

    create table(:referral_conversions, primary_key: false) do
      add :program_id, references(:referral_programs, on_delete: :delete_all),
        null: false,
        primary_key: true

      id(:referred_user_id, null: false, primary_key: true)
      add :env_id, references(:environments), null: false
      add :code, :text, null: false
      id(:referrer_user_id, null: false)

      enum(:status, [:converted, :self_referral, :same_device, :capped, :expired],
        null: false
      )

      add :converted_at, :utc_datetime_usec, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:referral_conversions, [:program_id, :referrer_user_id, :status])
    create index(:referral_conversions, [:env_id, :referrer_user_id])

    create table(:tracked_links) do
      add :env_id, references(:environments), null: false
      add :slug, :text, null: false
      add :name, :text
      add :destination_url, :text, null: false
      add :utm, :map, null: false, default: fragment("'{}'")
      add :created_by, :text, null: false
      add :expires_at, :utc_datetime_usec
      add :archived_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:tracked_links, [:slug])
    create index(:tracked_links, [:env_id, :id])
  end
end
