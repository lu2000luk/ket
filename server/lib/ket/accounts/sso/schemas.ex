defmodule Ket.Accounts.SSO.Connection do
  @moduledoc "An org's SSO connection (`sso_connections`, `sso_`, 08 §9.3). OIDC only; SAML is later."
  use Ket.ID.Schema, prefix: "sso"

  @type t :: %__MODULE__{}

  @derive {Inspect, except: [:secret_enc]}
  schema "sso_connections" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :name, :string
    field :protocol, Ecto.Enum, values: [:oidc, :saml], default: :oidc
    # issuer, client_id, scopes, token_auth, email_claim, name_claim, groups_claim, role_map,
    # require_email_verified, allowed_domains
    field :config, Ket.Types.JSON, default: %{}
    # Ket.Vault envelope of the client secret (AAD "ket-sso:<id>")
    field :secret_enc, :binary, redact: true
    field :secret_kid, :string
    field :jit_enabled, :boolean, default: true
    field :default_role, :string, default: "member"
    field :enforced, :boolean, default: false
    field :enabled, :boolean, default: true
    field :last_login_at, :utc_datetime_usec
    timestamps()
  end
end

defmodule Ket.Accounts.SSO.Domain do
  @moduledoc "A domain an org claims (`verified_domains`, `dom_`, 08 §9.3): verified by a DNS TXT record."
  use Ket.ID.Schema, prefix: "dom"

  @type t :: %__MODULE__{}

  schema "verified_domains" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :domain, :string
    field :token, :string
    field :verified_at, :utc_datetime_usec
    field :checked_at, :utc_datetime_usec
    timestamps(updated_at: false)
  end
end
