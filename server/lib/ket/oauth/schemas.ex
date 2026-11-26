defmodule Ket.OAuth.Client do
  @moduledoc """
  An OAuth client (`oauth_clients`, `oac_`, 07 §4.10): `client_id` is the CIMD URL, a random DCR id or a built-in
  pre-registered name (`ket-cli`). `host` is what the consent screen shows: the client_id URL's host for CIMD, else
  the first redirect URI's host.
  """
  use Ket.ID.Schema, prefix: "oac"

  @type t :: %__MODULE__{}

  @derive {Inspect, except: [:secret_hash]}

  schema "oauth_clients" do
    field :client_id, :string
    field :kind, Ecto.Enum, values: [:cimd, :dcr, :preregistered]
    field :name, :string
    field :host, :string
    field :redirect_uris, Ket.Types.JSON
    field :application_type, :string, default: "native"
    field :token_endpoint_auth_method, :string, default: "none"
    field :secret_hash, :binary
    field :metadata, Ket.Types.JSON, default: %{}
    field :metadata_fetched_at, :utc_datetime_usec
    field :last_used_at, :utc_datetime_usec
    field :disabled_at, :utc_datetime_usec
    timestamps()
  end
end

defmodule Ket.OAuth.Code do
  @moduledoc """
  An authorization code (`oauth_codes`, 07 §4.10): stored as SHA-256 only, 60 s, single use, bound to the client,
  redirect URI, PKCE challenge, resource, member and the consent's restrictions. `family_id` is the grant it was
  exchanged for, revoked when the code is presented again.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key {:code_hash, :binary, autogenerate: false}
  @derive {Inspect, except: [:code_hash]}

  schema "oauth_codes" do
    field :client_id, Ket.ID.Type, prefix: "oac"
    field :member_id, Ket.ID.Type, prefix: "mem"
    field :org_id, Ket.ID.Type, prefix: "org"
    field :redirect_uri, :string
    field :code_challenge, :string
    field :scopes, Ket.Types.JSON
    field :restrictions, Ket.Types.JSON, default: %{}
    field :resource, :string
    field :family_id, Ket.ID.Type, prefix: "aut"
    field :expires_at, :utc_datetime_usec
    field :used_at, :utc_datetime_usec
    field :inserted_at, :utc_datetime_usec
  end
end

defmodule Ket.OAuth.Grant do
  @moduledoc """
  One refresh-token generation of an OAuth grant (`oauth_grants`, `aut_`, 07 §4.10). Every refresh revokes its row
  and inserts the next one in the same `family_id`; the family is the grant a member sees in Connected apps, and
  its id is the first row's. A rotated (revoked) row's refresh token presented again revokes the whole family.
  `restrictions`: `%{"project_ids" => [...], "env_ids" => [...], "read_only" => bool}` from the consent screen.
  """
  use Ket.ID.Schema, prefix: "aut"

  @type t :: %__MODULE__{}

  @derive {Inspect, except: [:refresh_hash]}

  schema "oauth_grants" do
    field :client_id, Ket.ID.Type, prefix: "oac"
    field :member_id, Ket.ID.Type, prefix: "mem"
    field :org_id, Ket.ID.Type, prefix: "org"
    field :scopes, Ket.Types.JSON
    field :restrictions, Ket.Types.JSON, default: %{}
    field :resource, :string
    field :refresh_hash, :binary
    field :family_id, Ket.ID.Type, prefix: "aut"
    field :expires_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    field :last_used_at, :utc_datetime_usec
    belongs_to :client, Ket.OAuth.Client, define_field: false
    timestamps()
  end
end
