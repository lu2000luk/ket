defmodule Ket.Repo.Migrations.AddLegalEsign do
  use Ecto.Migration

  # 22 §15 (#427) envelopes signed at an e-sign vendor: the project's default provider (`ket` or an integration), what
  # the vendor calls each signer, and whether the customer's app shows the vendor's signing page itself.
  def change do
    alter table(:legal_settings) do
      add :esign_provider, :text, null: false, default: "ket"
    end

    alter table(:legal_envelopes) do
      add :embedded, :boolean, null: false, default: false
      add :return_url, :text
    end

    alter table(:legal_signers) do
      add :external_id, :text
    end

    create index(:legal_envelopes, [:provider, :external_id], where: "external_id IS NOT NULL")
  end
end
