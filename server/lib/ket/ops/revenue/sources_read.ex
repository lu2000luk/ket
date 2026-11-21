defmodule Ket.Ops.Revenue.SourcesList do
  @moduledoc "Op `revenue_sources.list` (02 §7.8)."

  alias Ket.Ops.Revenue.Source
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RevenueSourcesListInput",
      type: :object,
      properties: Source.env_property(),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RevenueSourcesListOutput",
      type: :object,
      properties: %{sources: %Schema{type: :array, items: Source}}
    })
  end

  use Ket.Op,
    name: "revenue_sources.list",
    summary: "List revenue sources",
    description:
      "Lists the environment's revenue sources (Stripe, App Store, Play), oldest first, with their webhook URL " <>
        "and backfill state. Secrets are never returned.",
    permission: "pipelines:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/revenue-sources"},
    risk: :read,
    toolset: :revenue,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          sources: [
            %{
              id: "rev_01h455vb4pex5vsknk084sn02q",
              env_id: "env_01h455vb4pex5vsknk084sn02q",
              provider: "stripe",
              name: "stripe-main",
              description: nil,
              enabled: true,
              config: %{},
              url: "https://ket.example.com/revenue/rev_01h455vb4pex5vsknk084sn02q",
              has_secret: true,
              has_api_key: true,
              has_credentials: false,
              previous_secret_valid_until: nil,
              backfill_status: nil,
              backfill_error: nil,
              backfill_finished_at: nil,
              created_at: "2026-03-01T10:00:00.000Z",
              updated_at: "2026-03-01T10:00:00.000Z"
            }
          ]
        },
        note: "all sources"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do:
      {:ok, %{sources: opts[:target] |> Ket.Revenue.list_sources() |> Enum.map(&Source.render/1)}}
end

defmodule Ket.Ops.Revenue.SourcesGet do
  @moduledoc "Op `revenue_sources.get` (02 §7.8)."

  alias Ket.Ops.Revenue.Source

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RevenueSourcesGetInput",
      type: :object,
      properties: Map.merge(Source.env_property(), Source.id_property()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "revenue_sources.get",
    summary: "Get a revenue source",
    description:
      "One revenue source with its webhook URL and backfill state. Secrets are never returned.",
    permission: "pipelines:read",
    scope: :environment,
    input: Input,
    output: Source,
    http: {:get, "/api/v1/environments/:env_id/revenue-sources/:id"},
    risk: :read,
    toolset: :revenue,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "rev_01h455vb4pex5vsknk084sn02q"},
        output: %{
          id: "rev_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          provider: "stripe",
          name: "stripe-main",
          description: nil,
          enabled: true,
          config: %{},
          url: "https://ket.example.com/revenue/rev_01h455vb4pex5vsknk084sn02q",
          has_secret: true,
          has_api_key: true,
          has_credentials: false,
          previous_secret_valid_until: nil,
          backfill_status: nil,
          backfill_error: nil,
          backfill_finished_at: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "one source"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Ket.Revenue.get_source(opts[:target], input.id), do: {:ok, Source.render(s)}
  end
end

defmodule Ket.Ops.Revenue.SourcesDelete do
  @moduledoc "Op `revenue_sources.delete` (02 §7.8)."

  alias Ket.Ops.Revenue.Source

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RevenueSourcesDeleteInput",
      type: :object,
      properties: Map.merge(Source.env_property(), Source.id_property()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "revenue_sources.delete",
    summary: "Delete a revenue source",
    description:
      "Deletes a revenue source: its URL answers 401 and its queued deliveries are dropped. Revenue already " <>
        "imported stays in the metrics.",
    permission: "pipelines:write",
    scope: :environment,
    input: Input,
    output: Source,
    http: {:delete, "/api/v1/environments/:env_id/revenue-sources/:id"},
    risk: :destructive,
    confirm: :destructive,
    toolset: :revenue,
    undo: :soft_delete,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "rev_01h455vb4pex5vsknk084sn02q"},
        output: %{
          id: "rev_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          provider: "stripe",
          name: "stripe-main",
          description: nil,
          enabled: true,
          config: %{},
          url: "https://ket.example.com/revenue/rev_01h455vb4pex5vsknk084sn02q",
          has_secret: true,
          has_api_key: true,
          has_credentials: false,
          previous_secret_valid_until: nil,
          backfill_status: nil,
          backfill_error: nil,
          backfill_finished_at: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "disconnect"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Ket.Revenue.delete_source(opts[:target], input.id),
         do: {:ok, Source.render(s), %{deleted_at: [nil, s.deleted_at]}}
  end
end

defmodule Ket.Ops.Revenue.SourcesBackfill do
  @moduledoc "Op `revenue_sources.backfill` (02 §7.8)."

  alias Ket.Ops.Revenue.Source

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RevenueSourcesBackfillInput",
      type: :object,
      properties: Map.merge(Source.env_property(), Source.id_property()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "revenue_sources.backfill",
    summary: "Backfill a Stripe source",
    description: """
    Imports the Stripe account's history through the API with the source's restricted `api_key` (read access to
    customers, subscriptions, invoices, refunds): customer links and countries, subscription starts, trials,
    cancellations and ends at today's price, paid invoices and refunds. Runs in the background
    (`backfill_status`); events the webhook already delivered are not counted twice. Conflict while one runs.
    """,
    permission: "pipelines:write",
    scope: :environment,
    input: Input,
    output: Source,
    http: {:post, "/api/v1/environments/:env_id/revenue-sources/:id/backfill"},
    risk: :egress,
    toolset: :revenue,
    long_running: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "rev_01h455vb4pex5vsknk084sn02q"},
        output: %{
          id: "rev_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          provider: "stripe",
          name: "stripe-main",
          description: nil,
          enabled: true,
          config: %{},
          url: "https://ket.example.com/revenue/rev_01h455vb4pex5vsknk084sn02q",
          has_secret: true,
          has_api_key: true,
          has_credentials: false,
          previous_secret_valid_until: nil,
          backfill_status: "running",
          backfill_error: nil,
          backfill_finished_at: nil,
          created_at: "2026-03-01T10:00:00.000Z",
          updated_at: "2026-03-01T10:00:00.000Z"
        },
        note: "import history"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, s} <- Ket.Revenue.start_backfill(opts[:target], input.id),
         do: {:ok, Source.render(s), %{backfill_status: [nil, "running"]}}
  end
end
