defmodule Ket.Ops.Events.Tail do
  @moduledoc """
  Op `events.tail` (02 §15, 08 §2.7): authorizes a live tail of an environment and returns its normalized filter. The
  stream itself is `GET /api/v1/environments/:env_id/events/tail` (SSE, `KetWeb.EventsTail`), which runs this Op at
  connect and on every heartbeat.

  Filters (08 §2.7): `event` names, `user` (a distinct id, an app user id, an anonymous id or a `usr_` id) and
  `props`, a list of `[key, op, value]` all of which must hold: `key` a property key (dotted for nested keys) or a
  promoted context key (`$os`, `$browser`, `$country_code`-style column names are read from the row's `columns`),
  `op` one of `eq neq contains gt gte lt lte is_set is_not_set`. A row whose properties were elided matches only
  through its columns. `stream` picks `events` (default), `warnings` or `crashes` (and the streams other
  subsystems publish). `invocations` and `scripts` (script invocations and log lines, 03 §14.2) also need
  `scripts:read`; their rows carry the hook id as `event`, so `event` filters by hook, and `user_id` for `user`.
  """

  alias Ket.Error
  alias OpenApiSpex.Schema

  @ops ~w(eq neq contains gt gte lt lte is_set is_not_set)

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventsTailInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        event: %Schema{
          type: :array,
          items: %Schema{type: :string, maxLength: 200},
          maxItems: 20,
          description: "only these event names"
        },
        user: %Schema{
          type: :string,
          maxLength: 200,
          description:
            "only events whose distinct id, app user id, anonymous id or usr_ id is this"
        },
        props: %Schema{
          type: :array,
          maxItems: 10,
          items: %Schema{type: :array, minItems: 2, maxItems: 3, items: %Schema{}},
          description: "[key, op, value] property filters, all must hold"
        },
        stream: %Schema{
          type: :string,
          enum: [
            "events",
            "warnings",
            "crashes",
            "ai_requests",
            "invocations",
            "scripts",
            "feedback"
          ],
          default: "events"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "EventsTailFrame",
      description: """
      One SSE `rows` event every 100 ms while rows arrive: `rows` (event, ts, uuid, distinct_id, anonymous_id,
      app_user_id, session_id, verified, groups, properties, truncated), `dropped` (rows over this stream's 1,000/s cap),
      `sampled_out` (events the edge left out of the env's sample) and `seq`.
      """,
      type: :object,
      properties: %{
        rows: %Schema{type: :array, items: %Schema{type: :object}},
        dropped: %Schema{type: :integer},
        sampled_out: %Schema{type: :integer},
        seq: %Schema{type: :integer}
      },
      required: [:rows, :dropped, :sampled_out, :seq]
    })
  end

  use Ket.Op,
    name: "events.tail",
    summary: "Stream an environment's live events",
    description: """
    Opens a live tail of what an environment accepts (Server-Sent Events): `stream` events (default), warnings
    (ingestion warnings), crashes, or invocations / scripts (script invocations and log lines, needs
    scripts:read, at most 200 rows/s per connection; event filters by hook id). Optional filters: `event` (names), `user` (a distinct id or `usr_` id) and
    `props` ([key, op, value] with op eq, neq, contains, gt, gte, lt, lte, is_set, is_not_set; `$os`-style keys
    read the promoted columns). The edge samples to 1,000 rows/s per environment and stream, and each connection is
    capped at 1,000 rows/s; rows over the cap are counted in `dropped`. Properties over 1.5 kB are elided
    (`truncated`). A stream, so it is not available to models.
    """,
    permission: "events:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/events/tail"},
    risk: :read,
    toolset: :events,
    exposure: [:rest],
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", event: ["checkout"]},
        output: %{
          rows: [
            %{
              event: "checkout",
              ts: "2026-03-01T10:00:00.000Z",
              uuid: "0195a8e0-4a7b-7c3d-8e9f-0a1b2c3d4e5f",
              distinct_id: "u_42",
              properties: %{"amount" => 49}
            }
          ],
          dropped: 0,
          sampled_out: 0,
          seq: 1
        },
        note: "only checkout events"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with :ok <- stream_allowed(actor, input.stream, opts[:target]),
         {:ok, props} <- props(input.props || []) do
      {:ok,
       %{
         env_id: opts[:target].env_id,
         event: input.event,
         user: input.user,
         props: props,
         stream: input.stream || "events"
       }}
    end
  end

  # script invocations and logs (03 §14.2) are script data: they need scripts:read as well
  defp stream_allowed(actor, stream, target) when stream in ["invocations", "scripts"] do
    if Ket.Authz.can?(actor, "scripts:read", target),
      do: :ok,
      else: {:error, Error.new(:forbidden, "the #{stream} stream needs scripts:read")}
  end

  defp stream_allowed(_actor, _stream, _target), do: :ok

  defp props(filters) do
    Enum.reduce_while(Enum.with_index(filters), {:ok, []}, fn
      {[k, op | rest], _}, {:ok, acc}
      when is_binary(k) and byte_size(k) in 1..200 and op in @ops ->
        {:cont, {:ok, acc ++ [{k, op, List.first(rest)}]}}

      {_, i}, _ ->
        {:halt,
         {:error,
          Error.new(:invalid_input, "invalid property filter", %{
            errors: [%{path: "/props/#{i}", message: "expected [key, op, value]"}]
          })}}
    end)
  end
end
