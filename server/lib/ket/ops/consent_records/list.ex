defmodule Ket.Ops.ConsentRecords.List do
  @moduledoc "Op `consent_records.list` (06 §5.3.2, §7): the consent proof ledger of an environment."

  alias Ket.Compliance.Records
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConsentRecordsListInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        from: %Schema{type: :string, format: :"date-time", description: "decision time >= from"},
        to: %Schema{type: :string, format: :"date-time", description: "decision time < to"},
        user: %Schema{
          type: :string,
          maxLength: 200,
          description: "an app user id or anonymous id (needs pii:read: forbidden without it)"
        },
        source: %Schema{type: :string, maxLength: 64, description: "banner, api, settings, tcf"},
        region: %Schema{
          type: :string,
          maxLength: 16,
          description: "the region the edge applied (DE, US-CA)"
        },
        limit: %Schema{type: :integer, minimum: 1, maximum: 200, description: "default 50"},
        after: %Schema{type: :string, maxLength: 200, description: "`next` of the previous page"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Record do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ConsentRecord",
      type: :object,
      properties: %{
        id: %Schema{type: :string, description: "the $consent event id"},
        ts: %Schema{type: :string, format: :"date-time"},
        received_at: %Schema{type: :string, format: :"date-time"},
        user_id: %Schema{type: :string, description: "the derived user UUID"},
        distinct_id: %Schema{type: :string, nullable: true, description: "null without pii:read"},
        anonymous_id: %Schema{type: :string, nullable: true, description: "null without pii:read"},
        app_user_id: %Schema{type: :string, nullable: true, description: "null without pii:read"},
        session_id: %Schema{type: :string},
        consent: %Schema{type: :integer, description: "the bitmask the client sent (06 §5.3.1)"},
        granted: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "the purposes the sent bitmask grants"
        },
        purposes: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string},
          description: "purpose → granted | denied, as the SDK recorded them"
        },
        policy_version: %Schema{type: :string, nullable: true},
        banner_version: %Schema{type: :string, nullable: true},
        source: %Schema{type: :string, nullable: true},
        gpc: %Schema{type: :boolean, description: "the browser sent Global Privacy Control"},
        tcf: %Schema{type: :string, nullable: true, description: "the IAB TCF string"},
        region: %Schema{type: :string, nullable: true},
        mode: %Schema{type: :string, nullable: true, description: "the mode the edge applied"}
      }
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ConsentRecords.List.Record
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "ConsentRecordsListOutput",
      type: :object,
      properties: %{
        records: %Schema{type: :array, items: Record},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "consent_records.list",
    summary: "List consent decisions (proof of consent)",
    description: """
    Lists the environment's consent proof ledger, newest first (default 50, at most 200 per page; pass `next` as
    `after` for the next page): one record per consent decision an SDK or banner sent ($consent), kept 5 years.
    Each record: time, the user (distinct, anonymous and app user id, null without pii:read; ids, time and bits
    are as the client sent them), the purposes bitmask and the purposes it grants, the purpose states as recorded, privacy-policy and banner
    versions, the source (banner, api, settings, tcf), Global Privacy Control, the TCF string, and the region and
    mode the edge applied (gpc is true when the request carried Sec-GPC). Filters: from/to, user (needs
    pii:read), source, region.
    """,
    permission: "compliance:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/consent-records"},
    risk: :read,
    toolset: :compliance,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", limit: 1},
        output: %{
          records: [
            %{
              id: "0193f1c2-5a2b-7c3d-8e4f-123456789abc",
              ts: "2026-11-20T10:00:00.123Z",
              received_at: "2026-11-20T10:00:01.000Z",
              user_id: "0193f1c2-0000-7000-8000-000000000001",
              distinct_id: nil,
              anonymous_id: nil,
              app_user_id: nil,
              session_id: "00000000-0000-0000-0000-000000000000",
              consent: 16_385,
              granted: ["analytics"],
              purposes: %{
                "analytics" => "granted",
                "marketing" => "denied",
                "personalization" => "denied"
              },
              policy_version: "2026-03",
              banner_version: "a1b2c3d4e5f6",
              source: "banner",
              gpc: false,
              tcf: nil,
              region: "DE",
              mode: "opt_in"
            }
          ],
          next: "MTc2MzYzMjgwMDEyMzowMTkzZjFjMi01YTJi"
        },
        note: "the newest decision, analytics only"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    filters =
      Map.take(Ket.Op.params(input), [:from, :to, :user, :source, :region, :limit, :after])

    Records.list(
      opts[:target].env_id,
      filters,
      Keyword.take(opts, [:conn]) ++ [database: Query.database(), mask_pii: opts[:mask_pii]]
    )
  end
end
