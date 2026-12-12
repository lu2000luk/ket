defmodule Ket.Growth.Offer do
  @moduledoc """
  An offer definition (05 §11.7, `offers`, `ofr_`, project level): `key` unique per project, `kind`
  (`percent_off`, `amount_off_micros`, `trial_days`, `custom`), `constraints` (string keys: `min`, `max`,
  `default_ttl_ms`, `max_active_per_user`, `eligible` KEX) and `client_visible` (a public key reads its grants).
  Grants live in the User Store (`Ket.Growth.Offers`).
  """
  use Ecto.Schema

  @primary_key {:id, Ket.ID.Type, prefix: "ofr", autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]
  @type t :: %__MODULE__{}

  schema "offers" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :key, :string
    field :name, :string
    field :description, :string
    field :kind, :string
    field :constraints, Ket.Types.JSON, default: %{}
    field :client_visible, :boolean, default: false
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end
end

defmodule Ket.Growth.ReferralProgram do
  @moduledoc """
  A referral program (05 §14.1, `referral_programs`, `rfp_`, env level): share links `/r/<code>` redirect to
  `destination_url?ket_ref=<code>`; a referred user's `conversion_event` within `rules["window_days"]` (default 30)
  is a conversion. `rules`: `window_days`, `max_rewards_per_referrer` (nil: no cap), `block_same_device`
  (default true). `checked_until` is the referral job's cursor.
  """
  use Ecto.Schema

  @primary_key {:id, Ket.ID.Type, prefix: "rfp", autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]
  @type t :: %__MODULE__{}

  schema "referral_programs" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :key, :string
    field :name, :string
    field :destination_url, :string
    field :conversion_event, :string
    field :rules, Ket.Types.JSON, default: %{}
    field :status, :string, default: "active"
    field :checked_until, :utc_datetime_usec
    timestamps()
  end
end

defmodule Ket.Growth.ReferralCode do
  @moduledoc "A user's code in one referral program (`referral_codes`): 8 Crockford base32 chars, globally unique."
  use Ecto.Schema

  @primary_key {:code, :string, autogenerate: false}
  @type t :: %__MODULE__{}

  schema "referral_codes" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :program_id, Ket.ID.Type, prefix: "rfp"
    field :user_id, Ket.ID.Type, prefix: "usr"
    field :app_user_id, :string
    field :inserted_at, :utc_datetime_usec
  end
end

defmodule Ket.Growth.ReferralConversion do
  @moduledoc """
  One referred user's outcome in a program (`referral_conversions`): `converted` (a `$referral_converted` event
  was emitted), or held back by a fraud check (`self_referral`, `same_device`), the reward cap (`capped`) or the
  window (`expired`). One row per (program, referred user): a user converts once.
  """
  use Ecto.Schema

  @primary_key false
  @type t :: %__MODULE__{}

  schema "referral_conversions" do
    field :program_id, Ket.ID.Type, prefix: "rfp", primary_key: true
    field :referred_user_id, Ket.ID.Type, prefix: "usr", primary_key: true
    field :env_id, Ket.ID.Type, prefix: "env"
    field :code, :string
    field :referrer_user_id, Ket.ID.Type, prefix: "usr"
    field :status, :string
    field :converted_at, :utc_datetime_usec
    field :inserted_at, :utc_datetime_usec
  end
end

defmodule Ket.Growth.Link do
  @moduledoc """
  A tracked short link (05 §14.2, `tracked_links`, `lnk_`, env level): `/l/<slug>` (7 chars, globally unique)
  redirects to `destination_url` with `utm` appended (`source`, `medium`, `campaign`, `term`, `content`, `id`)
  until `expires_at` or archiving. `click_filters: false` counts every visit (the env's click filters are skipped).
  """
  use Ecto.Schema

  @primary_key {:id, Ket.ID.Type, prefix: "lnk", autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]
  @type t :: %__MODULE__{}

  schema "tracked_links" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :slug, :string
    field :name, :string
    field :destination_url, :string
    field :utm, Ket.Types.JSON, default: %{}
    field :click_filters, :boolean, default: true
    field :created_by, :string
    field :expires_at, :utc_datetime_usec
    field :archived_at, :utc_datetime_usec
    timestamps()
  end
end
