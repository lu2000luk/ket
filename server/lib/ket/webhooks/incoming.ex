defmodule Ket.Webhooks.Incoming do
  @moduledoc """
  An incoming webhook endpoint (`webhook_incoming`, 03 §6.2): `POST /i/v1/hooks/<id>` runs `webhooks.receive:<name>`
  of its environment after `Ket.Webhooks.Verify` accepts the request under `scheme`.

  `allowed_cidrs` (optional, at most 50 IPv4/IPv6 CIDRs or addresses): only requests from these client addresses
  are verified at all (others get the 401 of a bad signature). `handlers` (optional, at most 50 script slugs): only
  those scripts' `webhooks.receive:<name>` handlers run for this endpoint (two endpoints of one name, e.g. one per
  provider, can feed different scripts).

  `env_id` is nil only for the inbound endpoint of an org or project integration (`Ket.Integrations`, 12 §2.1): such
  an endpoint is in no environment's list and its requests go to the integration, not to scripts.
  `timestamp_header` (scheme `grafana`): the header Grafana sends the signing timestamp in, when configured there.
  """
  use Ket.ID.Schema, prefix: "whk"

  alias Ket.Webhooks.Verify

  @type t :: %__MODULE__{}

  @schemes [
    :standard_webhooks,
    :stripe,
    :github,
    :gitlab,
    :gitea,
    :slack,
    :shopify,
    :twilio,
    :jwt,
    :basic,
    :hmac,
    :none,
    :bearer,
    :grafana,
    :cap,
    :typeform,
    :tally,
    :surveymonkey,
    :url_secret,
    :docusign,
    :dropbox_sign,
    :documenso,
    :opensign
  ]

  @doc "The verification schemes."
  def schemes, do: @schemes

  @derive {Inspect, except: [:secret, :previous_secret]}
  schema "webhook_incoming" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :scheme, Ecto.Enum, values: @schemes
    field :secret, :string, redact: true
    field :previous_secret, :string, redact: true
    field :previous_expires_at, :utc_datetime_usec
    field :signature_header, :string
    field :timestamp_header, :string
    field :description, :string
    field :enabled, :boolean, default: true
    field :allowed_cidrs, Ket.Types.JSON
    field :handlers, Ket.Types.JSON
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc false
  # the scheme is fixed at create: its secret would not fit another one
  def changeset(e, attrs, :create), do: e |> cast(attrs, [:scheme]) |> changeset(attrs, :update)

  def changeset(e, attrs, :update) do
    e
    |> cast(attrs, [
      :name,
      :signature_header,
      :timestamp_header,
      :description,
      :enabled,
      :allowed_cidrs,
      :handlers
    ])
    |> validate_required([:name, :scheme])
    |> validate_format(:name, ~r/\A[A-Za-z0-9_.-]{1,100}\z/,
      message: "must be 1-100 of A-Z a-z 0-9 _ . -"
    )
    |> update_change(:signature_header, &downcase/1)
    |> validate_format(:signature_header, ~r/\A[a-z0-9-]{1,100}\z/,
      message: "must be an HTTP header name"
    )
    |> update_change(:timestamp_header, &downcase/1)
    |> validate_format(:timestamp_header, ~r/\A[a-z0-9-]{1,100}\z/,
      message: "must be an HTTP header name"
    )
    |> validate_length(:description, max: 1000)
    |> validate_change(:allowed_cidrs, &cidrs/2)
    |> validate_change(:handlers, &handlers/2)
    |> unique_constraint(:name, name: :webhook_incoming_env_id_name_index)
  end

  # a cleared header (nil) goes back to the scheme's default
  defp downcase(nil), do: nil
  defp downcase(h), do: String.downcase(h)

  @slug ~r/\A[a-z0-9][a-z0-9_-]{0,99}\z/

  defp cidrs(:allowed_cidrs, v) do
    if v == nil or (is_list(v) and length(v) <= 50 and Enum.all?(v, &Verify.cidr?/1)),
      do: [],
      else: [allowed_cidrs: "must be at most 50 IPv4/IPv6 CIDRs, e.g. 192.0.2.0/24"]
  end

  defp handlers(:handlers, v) do
    if v == nil or (is_list(v) and length(v) <= 50 and Enum.all?(v, &slug?/1)),
      do: [],
      else: [handlers: "must be at most 50 script slugs"]
  end

  defp slug?(s), do: is_binary(s) and Regex.match?(@slug, s)
end
