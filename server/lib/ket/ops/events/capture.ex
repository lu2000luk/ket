defmodule Ket.Ops.Events.Capture do
  @moduledoc """
  Op `events.capture` (02 §15, §5.1): the app API's way to send events without an ingest key, and the bulk backfill
  helper (`historical: true` is `/i/v1/import`: no skew correction, no hooks, any timestamp within retention).
  Runs `Ket.Ingest.ingest_internal/3`, so limits, enrichment, governance, warnings and the WAL are the edge's.
  """

  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventsCaptureInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        events: %Schema{
          type: :array,
          minItems: 1,
          maxItems: 1000,
          items: %Schema{type: :object},
          description:
            "events as in the JSON batch: event, ts, uuid, anonymous_id | app_user_id, session_id, properties, set, set_once, unset, groups"
        },
        batch_id: %Schema{
          type: :string,
          description: "UUID; retries with the same id are not stored twice"
        },
        sent_at: %Schema{type: :string, format: :"date-time"},
        context: %Schema{type: :object, description: "merged under every event's properties"},
        historical: %Schema{
          type: :boolean,
          default: false,
          description: "backfill: no clock correction, no hooks, any ts within retention"
        },
        trust_timestamps: %Schema{type: :boolean, default: false}
      },
      required: [:env_id, :events],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventsCaptureOutput",
      type: :object,
      properties: %{
        accepted: %Schema{type: :integer},
        rejected: %Schema{type: :array, items: %Schema{type: :object}},
        duplicate: %Schema{type: :boolean},
        warnings: %Schema{type: :object}
      },
      required: [:accepted, :duplicate]
    })
  end

  use Ket.Op,
    name: "events.capture",
    summary: "Capture or backfill events",
    description: """
    Stores up to 1000 events in an environment as a server SDK would (trusted: identity verified, no rate limit
    beyond the API's), through the same limits, enrichment, governance and warnings as ingest. historical: true
    backfills history (no clock-skew correction, no event hooks, any timestamp within the retention). A batch_id
    makes a retry safe. Returns accepted, rejected (index, code), duplicate and warnings (code => count).
    """,
    permission: "events:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/events"},
    risk: :write,
    toolset: :events,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          events: [%{event: "signup", app_user_id: "u_42", properties: %{plan: "pro"}}]
        },
        output: %{accepted: 1, rejected: [], duplicate: false, warnings: %{}},
        note: "one server-side event"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    batch =
      %{"events" => Enum.map(input.events, &stringify/1)}
      |> put("batch_id", input.batch_id)
      |> put("sent_at", input.sent_at && DateTime.to_iso8601(input.sent_at))
      |> put("context", input.context && stringify(input.context))

    with {:ok, r} <-
           Ket.Ingest.ingest_internal(opts[:target].env_id, batch,
             historical: input.historical == true,
             trust_timestamps: input.trust_timestamps == true,
             sender: sender(actor)
           ) do
      # the raw batch stays out of the audit row: it would keep what PII governance hashes or drops
      {:ok, r,
       %{
         accepted: [nil, r.accepted],
         batch_id: [nil, input.batch_id],
         historical: [nil, input.historical == true]
       }}
    end
  end

  # the send permissions' sender (`Ket.Ingest.EventRules`): who called the Op
  defp sender(%{kind: :api_key, key_kind: :pk} = a), do: %{type: "client", ids: ids(a)}

  defp sender(%{kind: k} = a) when k in [:api_key, :service_account],
    do: %{type: "server", ids: ids(a)}

  defp sender(%{kind: :script} = a), do: %{type: "scripts", ids: ids(a)}
  defp sender(%{kind: :system}), do: %{type: "imports", ids: []}
  defp sender(a), do: %{type: "dashboard", ids: ids(a)}

  defp ids(a),
    do:
      Enum.filter(
        [Map.get(a, :key_id), Map.get(a, :id), Map.get(a, :on_behalf_of)],
        &is_binary/1
      )

  defp put(m, _k, nil), do: m
  defp put(m, k, v), do: Map.put(m, k, v)

  # the JSON batch decoder reads what `:json.decode/1` gives: string keys and `:null`; Op input may hold atoms, nil
  defp stringify(%{} = m) when not is_struct(m),
    do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(l) when is_list(l), do: Enum.map(l, &stringify/1)
  defp stringify(nil), do: :null
  defp stringify(v), do: v
end
