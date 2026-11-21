defmodule Ket.Webhooks.Endpoint do
  @moduledoc "An outbound webhook endpoint (`webhook_endpoints`, 08 §3.3); org-level when `env_id` is nil."
  use Ket.ID.Schema, prefix: "whk"

  @type t :: %__MODULE__{}

  @derive {Inspect, except: [:secret]}
  schema "webhook_endpoints" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :url, :string
    field :events, Ket.Types.JSON
    field :description, :string
    field :secret, :string, redact: true
    field :enabled, :boolean, default: true
    field :disabled_reason, :string
    field :failing_since, :utc_datetime_usec
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc false
  def changeset(endpoint, attrs) do
    endpoint
    |> cast(attrs, [:url, :events, :description, :enabled])
    |> validate_required([:url, :events])
    |> validate_length(:url, max: 2048)
    |> validate_length(:description, max: 1000)
    |> validate_change(:url, fn :url, url ->
      if match?({:ok, _}, Ket.Egress.parse(url)), do: [], else: [url: "must be an http(s) URL"]
    end)
    |> validate_change(:events, fn :events, events ->
      if is_list(events) and events != [] and
           Enum.all?(events, &(&1 in Ket.Webhooks.event_types())),
         do: [],
         else: [
           events: "must be a non-empty list of #{Enum.join(Ket.Webhooks.event_types(), ", ")}"
         ]
    end)
    # re-enabling clears the auto-disable state
    |> then(fn cs ->
      if get_change(cs, :enabled) == true,
        do: change(cs, disabled_reason: nil, failing_since: nil),
        else: cs
    end)
  end
end
