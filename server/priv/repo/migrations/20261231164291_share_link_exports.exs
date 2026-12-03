defmodule Ket.Repo.Migrations.ShareLinkExports do
  use Ecto.Migration

  # 15 §6.9 (#291): a share link may let its viewers download files (`shares.export`); off by default
  def change do
    alter table(:share_links) do
      add :allow_export, :boolean, null: false, default: false
      add :export_formats, :map, null: false, default: fragment(~s('["csv","png"]'))
    end
  end
end
