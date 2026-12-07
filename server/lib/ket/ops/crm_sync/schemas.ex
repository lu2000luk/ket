defmodule Ket.Ops.CrmSync.DestinationSchema do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Messaging.Sync
  alias OpenApiSpex.Schema

  @kinds ~w(webhook hubspot salesforce intercom twenty)

  OpenApiSpex.schema(%{
    title: "SyncDestination",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`sdn_` id"},
      env_id: %Schema{type: :string},
      name: %Schema{type: :string},
      kind: %Schema{type: :string, enum: @kinds},
      config: %Schema{type: :object, additionalProperties: true},
      secret_keys: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "the credential fields that are set (values are never returned)"
      },
      verified_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "last successful sync_destinations.test"
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def kinds, do: @kinds

  @doc false
  def render(d),
    do: %{
      id: d.id,
      env_id: d.env_id,
      name: d.name,
      kind: to_string(d.kind),
      config: d.config,
      secret_keys: Sync.secret_keys(d),
      verified_at: d.verified_at,
      created_at: d.inserted_at,
      updated_at: d.updated_at
    }

  @doc false
  def env, do: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}}

  @doc false
  def id_input, do: Map.put(env(), :id, %Schema{type: :string, description: "`sdn_` id"})

  @doc false
  def config,
    do: %Schema{
      type: :object,
      additionalProperties: true,
      description:
        "per kind: webhook {url}; hubspot {base_url?, id_property?}; salesforce {base_url, auth: refresh_token|jwt, username (jwt), login_url?, object: Contact|Lead, external_id_field?, api_version?, defaults?}; intercom {base_url?, api_version?}; twenty {base_url?}; all: rate_per_s"
    }

  @doc false
  def secrets,
    do: %Schema{
      type: :object,
      additionalProperties: %Schema{type: :string, maxLength: 8192},
      description:
        "write-only credentials: webhook {signing_secret: whsec_… (generated when absent)}; hubspot, intercom, twenty {token}; salesforce {client_id, client_secret, refresh_token} or jwt {client_id, private_key}"
    }

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "sdn_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          name: "HubSpot",
          kind: "hubspot",
          config: %{},
          secret_keys: ["token"],
          verified_at: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )
end

defmodule Ket.Ops.CrmSync.SyncSchema do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.CrmSync.DestinationSchema, as: D
  alias OpenApiSpex.Schema

  @membership %Schema{
    type: :object,
    properties: %{
      mode: %Schema{
        type: :string,
        enum: ["property", "list", "tag"],
        description:
          "property: a boolean field; list: a static list (HubSpot) or Campaign (Salesforce); tag: an Intercom tag. Webhook takes any; Twenty property only"
      },
      name: %Schema{type: :string, minLength: 1, maxLength: 100}
    },
    required: [:mode, :name],
    additionalProperties: false
  }

  @property %Schema{
    type: :object,
    properties: %{
      from: %Schema{type: :string, minLength: 1, maxLength: 200, description: "person property"},
      to: %Schema{type: :string, minLength: 1, maxLength: 100, description: "remote field"}
    },
    required: [:from, :to],
    additionalProperties: false
  }

  OpenApiSpex.schema(%{
    title: "AudienceSync",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`asy_` id"},
      env_id: %Schema{type: :string},
      destination_id: %Schema{type: :string},
      kind: %Schema{type: :string, enum: ["crm", "ad_audience"]},
      cohort_id: %Schema{type: :string},
      membership: @membership,
      properties: %Schema{type: :array, items: @property},
      match_on: %Schema{type: :string, enum: ["email", "app_user_id"]},
      on_exit: %Schema{type: :string, enum: ["unset", "delete", "keep"]},
      destination_ref: %Schema{
        type: :string,
        nullable: true,
        description: "remote list / tag / campaign id, set by the first run"
      },
      schedule: %Schema{
        type: :string,
        enum: ["every_15m", "every_1h", "every_6h", "daily", "manual"]
      },
      status: %Schema{type: :string, enum: ["active", "paused", "failing"]},
      failure_streak: %Schema{type: :integer, description: "runs in a row with only failures"},
      last_synced_at: %Schema{type: :string, format: :"date-time", nullable: true},
      last_result: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description:
          "run_id, added, updated, removed, dsr_removed, skipped (no match key), failed, errors [{user_id, error}] (≤ 20), error, finished_at"
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @fields [
    :id,
    :env_id,
    :destination_id,
    :cohort_id,
    :membership,
    :properties,
    :destination_ref,
    :failure_streak,
    :last_synced_at,
    :last_result
  ]

  @doc false
  def render(s),
    do:
      s
      |> Map.take(@fields)
      |> Map.merge(%{
        kind: to_string(s.kind),
        match_on: to_string(s.match_on),
        on_exit: to_string(s.on_exit),
        schedule: to_string(s.schedule),
        status: to_string(s.status),
        created_at: s.inserted_at,
        updated_at: s.updated_at
      })

  @doc false
  def id_input,
    do:
      Map.put(D.env(), :id, %Schema{
        type: :string,
        description: "`asy_` id"
      })

  @doc false
  # the fields create_sync and update_sync share
  def fields,
    do: %{
      cohort_id: %Schema{type: :string, description: "`coh_` id of a project cohort"},
      membership: @membership,
      properties: %Schema{
        type: :array,
        maxItems: 18,
        items: @property,
        description: "person properties copied to remote fields"
      },
      match_on: %Schema{
        type: :string,
        enum: ["email", "app_user_id"],
        description:
          "email: the $email or email property (default); app_user_id: the app's user id"
      },
      on_exit: %Schema{
        type: :string,
        enum: ["unset", "delete", "keep"],
        description:
          "leaving the cohort: unset the membership (default), delete records Ket created, or keep"
      },
      schedule: %Schema{
        type: :string,
        enum: ["every_15m", "every_1h", "every_6h", "daily", "manual"],
        description: "default every_1h"
      }
    }

  @doc false
  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: "asy_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          destination_id: "sdn_01h455vb4pex5vsknk084sn02q",
          kind: "crm",
          cohort_id: "coh_01h455vb4pex5vsknk084sn02q",
          membership: %{"mode" => "list", "name" => "Ket trial users"},
          properties: [%{"from" => "plan", "to" => "ket_plan"}],
          match_on: "email",
          on_exit: "unset",
          destination_ref: nil,
          schedule: "every_1h",
          status: "active",
          failure_streak: 0,
          last_synced_at: nil,
          last_result: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        extra
      )
end
