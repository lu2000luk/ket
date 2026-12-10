defmodule Ket.Repo.Migrations.SessionSsoOrg do
  use Ecto.Migration
  import Ket.Migration

  # 08 §9.3 (#126 review): the org whose SSO connection signed a session in; other orgs treat that session as a
  # password one (their enforced SSO and required 2FA still apply).
  def change do
    alter table(:member_sessions) do
      id(:sso_org_id)
    end
  end
end
