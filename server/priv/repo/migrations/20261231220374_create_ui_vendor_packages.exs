defmodule Ket.Repo.Migrations.CreateUiVendorPackages do
  use Ecto.Migration

  # 19 §5 (R-38, roadmap #374): npm packages an instance admin vendored for UI Kit items (ui_kit.vendor_add), beside
  # the allow-list the image bundles. Instance-wide and pinned for good: a new version is a new row; the tarball
  # lives in Ket.Storage under its sha256.
  def change do
    create table(:ui_vendor_packages, primary_key: false) do
      add :name, :text, null: false, primary_key: true
      add :version, :text, null: false, primary_key: true
      add :license, :text
      add :integrity, :text, null: false
      add :sha256, :text, null: false
      add :bytes, :bigint, null: false
      add :files, :integer, null: false
      add :dependencies, :map, null: false, default: fragment("'{}'")
      add :added_by, :text
      add :inserted_at, :utc_datetime_usec, null: false
    end
  end
end
