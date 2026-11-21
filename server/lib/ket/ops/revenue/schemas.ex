defmodule Ket.Ops.Revenue.Source do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @fields [
    :id,
    :env_id,
    :provider,
    :name,
    :description,
    :enabled,
    :config,
    :backfill_status,
    :backfill_error,
    :backfill_finished_at
  ]

  OpenApiSpex.schema(%{
    title: "RevenueSource",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`rev_` id"},
      env_id: %Schema{type: :string},
      provider: %Schema{type: :string, enum: ["stripe", "app_store", "play"]},
      name: %Schema{type: :string},
      description: %Schema{type: :string, nullable: true},
      enabled: %Schema{type: :boolean},
      config: %Schema{type: :object},
      url: %Schema{
        type: :string,
        description: "the webhook / push endpoint to register with the provider"
      },
      has_secret: %Schema{type: :boolean},
      has_api_key: %Schema{type: :boolean},
      has_credentials: %Schema{type: :boolean},
      previous_secret_valid_until: %Schema{type: :string, format: :"date-time", nullable: true},
      backfill_status: %Schema{
        type: :string,
        nullable: true,
        enum: ["running", "done", "failed", nil]
      },
      backfill_error: %Schema{type: :string, nullable: true},
      backfill_finished_at: %Schema{type: :string, format: :"date-time", nullable: true},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  # never a secret, a key or the credentials
  def render(s) do
    s
    |> Map.take(@fields)
    |> Map.merge(%{
      url: Ket.Revenue.url(s),
      has_secret: s.secret != nil,
      has_api_key: s.api_key != nil,
      has_credentials: s.credentials != nil,
      previous_secret_valid_until: s.previous_expires_at,
      created_at: s.inserted_at,
      updated_at: s.updated_at
    })
  end

  @doc false
  def env_property,
    do: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}}

  @doc false
  def id_property, do: %{id: %Schema{type: :string, description: "`rev_` source id"}}

  @doc false
  def fields,
    do: %{
      name: %Schema{type: :string, pattern: "^[A-Za-z0-9_.-]{1,100}$"},
      description: %Schema{type: :string, maxLength: 1000},
      enabled: %Schema{type: :boolean},
      config: %Schema{
        type: :object,
        description:
          "stripe: user_metadata_key; app_store: bundle_id, environment, products {id: P1M}; " <>
            "play: package_name, audience, service_account_email, plans {id: P1M}, accept_test_purchases"
      },
      secret: %Schema{type: :string, description: "stripe: the endpoint's whsec_ signing secret"},
      api_key: %Schema{
        type: :string,
        description: "stripe: restricted key (rk_) for the backfill"
      },
      credentials: %Schema{type: :string, description: "play: the service account JSON key"}
    }

  @doc false
  # audit changes of the given fields, secrets redacted by the Op's sensitive_inputs
  def changes(old, new, keys),
    do: Map.new(keys, fn k -> {k, [Map.get(old, k), Map.get(new, k)]} end)
end

defmodule Ket.Ops.Revenue.CustomerOut do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "RevenueCustomer",
    type: :object,
    properties: %{
      source_id: %Schema{type: :string},
      customer_id: %Schema{type: :string},
      app_user_id: %Schema{type: :string, nullable: true},
      country: %Schema{type: :string, nullable: true},
      origin: %Schema{type: :string, nullable: true},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def render(c),
    do: c |> Map.take([:source_id, :customer_id, :app_user_id, :country, :origin, :updated_at])
end

defmodule Ket.Ops.Revenue.SettingsOut do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Revenue.Money
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "RevenueSettings",
    type: :object,
    properties: %{
      env_id: %Schema{type: :string},
      reporting_currency: %Schema{type: :string},
      fx_rates: %Schema{
        type: :object,
        description: "overrides: currency => reporting units per unit"
      },
      default_rates: %Schema{
        type: :object,
        description: "the built-in approximate rates in the reporting currency"
      }
    }
  })

  @doc false
  def render(s) do
    usd = Money.default_usd()
    r = usd[s.reporting_currency]

    defaults =
      if r, do: Map.new(usd, fn {c, v} -> {c, Float.round(v / r, 8)} end), else: %{}

    %{
      env_id: s.env_id,
      reporting_currency: s.reporting_currency,
      fx_rates: s.fx_rates,
      default_rates: defaults
    }
  end
end
