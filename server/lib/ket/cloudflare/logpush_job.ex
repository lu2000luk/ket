defmodule Ket.Cloudflare.LogpushJob do
  @moduledoc """
  One Logpush job that delivers to Ket (`cloudflare_logpush_jobs`, `cfj_`, 28 §12, §20): its `dataset`, the
  Cloudflare `scope` it reads (an account or a zone, `scope_id` nil when unknown), `key_id` (the `sk` key bound to
  this row) and what Ket does with its rows: `edge_mode` (`http_requests` without a kept trace: `errors` stores
  errors and blocks, `all` everything) and `annotate` (the `Ket.Cloudflare.Logpush.Mapper.groups/0` of audit log changes
  that become chart annotations).

  `mode` `paste`: the admin made the job at Cloudflare; `api`: Ket made or adopted it (`cloudflare_job_id`,
  `integration_id`), so `fields`, `filter`, `sample_rate` and `enabled` are what the job has there and the
  `cloudflare_*` columns what Cloudflare last said of it. Counters are totals, up to a minute late
  (`Ket.Cloudflare.State`): `items` rows written, `sampled` requests left out by `edge_mode`, `limited` those over
  `KET_LOGPUSH_EDGE_ROWS_PER_S`. `silence_after_s` (nil or 0: never) is when the job counts as silent, `watch_state`
  the health `Ket.Cloudflare.DeliveryWatch` last saw.
  """
  use Ket.ID.Schema, prefix: "cfj"

  alias Ket.Cloudflare.Logpush.{Datasets, Mapper}

  @type t :: %__MODULE__{}

  # Cloudflare's own limit for a filter
  @max_filter 1_000

  schema "cloudflare_logpush_jobs" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :integration_id, Ket.ID.Type, prefix: "int"
    field :name, :string
    field :dataset, :string
    field :scope, Ecto.Enum, values: [:account, :zone]
    field :scope_id, :string
    field :scope_name, :string
    field :mode, Ecto.Enum, values: [:paste, :api], default: :paste
    field :cloudflare_job_id, :string
    field :key_id, Ket.ID.Type, prefix: "key"
    field :fields, Ket.Types.JSON
    field :filter, :string
    field :sample_rate, :float, default: 1.0
    field :edge_mode, Ecto.Enum, values: [:errors, :all], default: :errors
    field :annotate, Ket.Types.JSON
    field :enabled, :boolean, default: true
    field :verified_at, :utc_datetime_usec
    field :ownership_challenge, :string, redact: true
    field :ownership_at, :utc_datetime_usec
    field :last_delivery_at, :utc_datetime_usec
    field :last_error, :string
    field :last_error_at, :utc_datetime_usec
    field :silence_after_s, :integer
    field :watch_state, :string
    field :cloudflare_last_complete, :utc_datetime_usec
    field :cloudflare_last_error, :utc_datetime_usec
    field :cloudflare_error, :string
    field :cloudflare_checked_at, :utc_datetime_usec
    field :requests, :integer, default: 0
    field :items, :integer, default: 0
    field :bytes, :integer, default: 0
    field :rejected, :integer, default: 0
    field :deduped, :integer, default: 0
    field :sampled, :integer, default: 0
    field :limited, :integer, default: 0
    field :created_by, Ket.ID.Type, prefix: "mem"
    timestamps()
  end

  @doc "Changes to a job; `dataset` and `scope` are set before and never change."
  def changeset(j, attrs) do
    j
    |> cast(attrs, [
      :name,
      :fields,
      :filter,
      :sample_rate,
      :edge_mode,
      :annotate,
      :enabled,
      :silence_after_s
    ])
    |> validate_required([:name, :fields, :sample_rate, :edge_mode, :annotate, :enabled])
    |> validate_length(:name, max: 128)
    |> validate_number(:sample_rate, greater_than: 0, less_than_or_equal_to: 1)
    |> validate_number(:silence_after_s,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 604_800
    )
    |> validate_length(:filter, max: @max_filter, count: :bytes)
    |> validate_change(:fields, &fields(&1, &2, j.dataset))
    |> validate_change(:annotate, &groups/2)
  end

  defp fields(:fields, fields, dataset) do
    known = Datasets.get(dataset).fields
    need = Mapper.required(dataset)

    cond do
      bad = Enum.find(fields, &(&1 not in known)) ->
        [
          fields:
            "#{inspect(bad)} is not a field of #{dataset} that Ket takes; cloudflare_logpush.guide lists them"
        ]

      need -- fields != [] ->
        [
          fields:
            "must include #{Enum.join(need -- fields, ", ")}: Ket cannot place a row without"
        ]

      true ->
        []
    end
  end

  defp groups(:annotate, groups) do
    if Enum.all?(groups, &(&1 in Mapper.groups())),
      do: [],
      else: [annotate: "must be a list of #{Enum.join(Mapper.groups(), ", ")}"]
  end
end
