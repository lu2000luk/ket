defmodule Ket.Ops.Revenue.SettingsGet do
  @moduledoc "Op `revenue_settings.get` (02 §7.8)."

  alias Ket.Ops.Revenue.{SettingsOut, Source}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RevenueSettingsGetInput",
      type: :object,
      properties: Source.env_property(),
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "revenue_settings.get",
    summary: "Get the revenue settings",
    description:
      "The environment's reporting currency, its FX overrides and the built-in approximate rates every other " <>
        "currency converts with.",
    permission: "config:read",
    scope: :environment,
    input: Input,
    output: SettingsOut,
    http: {:get, "/api/v1/environments/:env_id/revenue-settings"},
    risk: :read,
    toolset: :revenue,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          reporting_currency: "USD",
          fx_rates: %{},
          default_rates: %{"EUR" => 1.16, "GBP" => 1.36}
        },
        note: "currency and rates"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, SettingsOut.render(Ket.Revenue.settings(opts[:target].env_id))}
end

defmodule Ket.Ops.Revenue.SettingsUpdate do
  @moduledoc "Op `revenue_settings.update` (02 §7.8)."

  alias Ket.Ops.Revenue.{SettingsOut, Source}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RevenueSettingsUpdateInput",
      type: :object,
      properties:
        Map.merge(Source.env_property(), %{
          reporting_currency: %Schema{type: :string, pattern: "^[A-Za-z]{3}$"},
          fx_rates: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :number},
            description:
              "ISO 4217 code => units of the reporting currency per unit (replaces the table)"
          }
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "revenue_settings.update",
    summary: "Set the reporting currency and FX rates",
    description: """
    Sets the environment's reporting currency (ISO 4217) and/or its static FX table (`fx_rates`: code => how many
    reporting-currency units one unit is worth; replaces the table). Currencies missing from it use the built-in
    approximate rates. Conversion happens at import: the new rates apply to revenue events received from now on,
    the ones already imported keep their converted amounts. After a reporting currency change, metrics convert rows
    imported in an earlier reporting currency into the new one at today's rates, so currencies never mix.
    """,
    permission: "config:write",
    scope: :environment,
    input: Input,
    output: SettingsOut,
    http: {:patch, "/api/v1/environments/:env_id/revenue-settings"},
    risk: :write,
    toolset: :revenue,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          reporting_currency: "EUR",
          fx_rates: %{"USD" => 0.86}
        },
        output: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          reporting_currency: "EUR",
          fx_rates: %{"USD" => 0.86},
          default_rates: %{"USD" => 0.86, "GBP" => 1.17}
        },
        note: "report in euros"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = Map.drop(Ket.Op.params(input), [:env_id])
    old = Ket.Revenue.settings(opts[:target].env_id)

    with {:ok, s} <- Ket.Revenue.update_settings(opts[:target], attrs) do
      changes = Map.new(Map.keys(attrs), &{&1, [Map.get(old, &1), Map.get(s, &1)]})
      {:ok, SettingsOut.render(s), changes}
    end
  end
end

defmodule Ket.Ops.Revenue.CustomersMap do
  @moduledoc "Op `revenue_customers.map` (02 §7.8)."

  alias Ket.Ops.Revenue.{CustomerOut, Source}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RevenueCustomersMapInput",
      type: :object,
      properties:
        Map.merge(Source.env_property(), %{
          source_id: %Schema{type: :string, description: "`rev_` source id"},
          customer_id: %Schema{
            type: :string,
            minLength: 1,
            maxLength: 500,
            description: "Stripe cus_ id, App Store originalTransactionId or Play purchase token"
          },
          app_user_id: %Schema{
            type: :string,
            minLength: 1,
            maxLength: 500,
            description: "the app's user id"
          }
        }),
      required: [:env_id, :source_id, :customer_id, :app_user_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "revenue_customers.map",
    summary: "Map a provider customer to a user",
    description: """
    Links a provider customer (Stripe customer, App Store original transaction, Play purchase token) to the app
    user id it belongs to, when the payment carries no user id. New revenue events of the customer name the user;
    the customer's earlier events follow through an identity merge (within about 90 s). An explicit mapping is never
    replaced by an automatic one; a customer already merged into another user keeps its earlier events there.
    """,
    permission: "users:write",
    scope: :environment,
    input: Input,
    output: CustomerOut,
    http: {:post, "/api/v1/environments/:env_id/revenue-customers"},
    risk: :write,
    toolset: :revenue,
    idempotent: true,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          source_id: "rev_01h455vb4pex5vsknk084sn02q",
          customer_id: "cus_NffrFeUfNV2Hib",
          app_user_id: "user-42"
        },
        output: %{
          source_id: "rev_01h455vb4pex5vsknk084sn02q",
          customer_id: "cus_NffrFeUfNV2Hib",
          app_user_id: "user-42",
          country: "IT",
          origin: "api",
          updated_at: "2026-03-01T10:00:00.000000Z"
        },
        note: "link a Stripe customer"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, c} <-
           Ket.Revenue.map_customer(
             opts[:target],
             input.source_id,
             input.customer_id,
             input.app_user_id
           ) do
      {:ok, CustomerOut.render(c),
       %{
         customer_id: [nil, c.customer_id],
         app_user_id: [nil, c.app_user_id],
         source_id: [nil, c.source_id]
       }}
    end
  end
end

defmodule Ket.Ops.Revenue.CustomersList do
  @moduledoc "Op `revenue_customers.list` (02 §7.8)."

  alias Ket.Ops.Revenue.{CustomerOut, Source}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RevenueCustomersListInput",
      type: :object,
      properties:
        Map.merge(Source.env_property(), %{
          source_id: %Schema{type: :string, description: "`rev_` source id"},
          limit: %Schema{type: :integer, minimum: 1, maximum: 1000}
        }),
      required: [:env_id, :source_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RevenueCustomersListOutput",
      type: :object,
      properties: %{customers: %Schema{type: :array, items: CustomerOut}}
    })
  end

  use Ket.Op,
    name: "revenue_customers.list",
    summary: "List customer links",
    description:
      "The source's provider customers Ket knows a user or country for (automatic links from the payments and " <>
        "explicit mappings), most recently changed first (default 100, at most 1000). Without pii:read, " <>
        "app_user_id is \"[pii]\".",
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/revenue-customers"},
    risk: :read,
    toolset: :revenue,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          source_id: "rev_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          customers: [
            %{
              source_id: "rev_01h455vb4pex5vsknk084sn02q",
              customer_id: "cus_NffrFeUfNV2Hib",
              app_user_id: "user-42",
              country: "IT",
              origin: "api",
              updated_at: "2026-03-01T10:00:00.000000Z"
            }
          ]
        },
        note: "links of a source"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, cs} <-
           Ket.Revenue.list_customers(opts[:target], input.source_id, input.limit || 100),
         do: {:ok, %{customers: Enum.map(cs, &(&1 |> CustomerOut.render() |> mask(opts)))}}
  end

  # OD-26: the app's user id is end-user PII
  defp mask(%{app_user_id: id} = c, opts) when is_binary(id),
    do: if(opts[:mask_pii], do: %{c | app_user_id: "[pii]"}, else: c)

  defp mask(c, _opts), do: c
end
