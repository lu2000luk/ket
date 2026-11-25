defmodule Ket.Repo.Migrations.ApiKeysDeprecatedCalls do
  use Ecto.Migration

  # 08 §3.2 (#106): who still calls deprecated Ops, shown on /settings/keys and /account/tokens
  def change do
    alter table(:api_keys) do
      add :last_deprecated_call_at, :utc_datetime_usec
      add :last_deprecated_op, :text
    end
  end
end
