defmodule Ket.Accounts.Session do
  @moduledoc "A dashboard session (01 §4.4): one row per signed-in browser, deleted on logout or revoke."
  use Ket.ID.Schema, prefix: "mss"

  @type t :: %__MODULE__{}

  @derive {Inspect, except: [:token_hash]}
  schema "member_sessions" do
    field :member_id, Ket.ID.Type, prefix: "mem"
    field :token_hash, :string
    field :ip, :string
    field :user_agent, :string
    field :sudo_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    # how it signed in: nil/"password" or "sso" (enforced SSO ends password sessions, 08 §9.3)
    field :auth_method, :string
    # the org whose SSO connection signed an "sso" session in: only that org counts it as SSO
    field :sso_org_id, Ket.ID.Type, prefix: "org"
    timestamps(updated_at: false)
  end
end
