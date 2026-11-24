defmodule Ket.Ops.Crashes.Get do
  @moduledoc "Op `crashes.get` (06 §2.12, 07 §3): one raw crash occurrence with its normalized event."

  alias Ket.Compliance.PII
  alias Ket.Compliance.PII.Policy
  alias Ket.Crashes.Ingest
  alias Ket.Crashes.Occurrences

  alias Ket.Ops.Crashes.OccurrenceDetail
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashesGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "the event id (UUID)"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "crashes.get",
    summary: "Read one crash occurrence",
    description: """
    Reads one crash occurrence by its event id with the full normalized event in `payload`: exception chain with
    frames, threads, breadcrumbs, contexts (os, device, app, browser), tags, request (without cookies or bodies),
    the attachment list, the user, issue_id and grouping (fingerprint and components). Stacks are not
    symbolicated yet. Without pii:read the user ids and distinct_id are null and PII left in text is masked
    (emails j***@e***.com, phones +44 *** *** 123, IPs [ip]).
    """,
    permission: "crashes:read",
    scope: :environment,
    input: Input,
    output: OccurrenceDetail,
    http: {:get, "/api/v1/environments/:env_id/crashes/:id"},
    risk: :read,
    toolset: :crashes,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "0193f1c2-5a2b-7c3d-8e4f-123456789abc"
        },
        output: %{
          id: "0193f1c2-5a2b-7c3d-8e4f-123456789abc",
          ts: "2026-11-20T10:00:00.123Z",
          received_at: "2026-11-20T10:00:01.000Z",
          release: "web@1.4.2",
          platform: "javascript",
          level: "error",
          handled: true,
          exception_type: "TypeError",
          message: "x is undefined",
          os: "",
          os_version: "",
          device_model: "",
          app_version: "",
          distinct_id: "user-42",
          user_id: "0193f1c2-0000-7000-8000-000000000001",
          session_id: "00000000-0000-0000-0000-000000000000",
          identity_verified: false,
          issue_id: "iss_01h455vb4pex5vsknk084sn02q",
          priority: 2,
          payload: %{
            "event_id" => "0193f1c2-5a2b-7c3d-8e4f-123456789abc",
            "exception" => [%{"type" => "TypeError", "value" => "x is undefined"}],
            "user" => %{"app_user_id" => "user-42", "anonymous_id" => nil}
          }
        },
        note: "one occurrence"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    mask? = not Ket.Authz.can?(actor, "pii:read", target)

    with {:ok, o} <-
           Occurrences.get(
             target.env_id,
             input.id,
             Keyword.take(opts, [:conn]) ++ [database: Query.database(), mask_pii: mask?]
           ) do
      {:ok, if(mask?, do: mask(o, Policy.for_env(target.env)), else: o)}
    end
  end

  # OD-26 (06 §5.4.3): what the ingest scrub kept (flag_only, keep rules) is masked for readers without pii:read
  @doc false
  def mask(o, policy),
    do: %{
      o
      | message: PII.mask(o.message, policy),
        payload: PII.mask(o.payload, policy, Ingest.scan_opts())
    }
end
