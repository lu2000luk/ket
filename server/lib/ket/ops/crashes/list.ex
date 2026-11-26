defmodule Ket.Ops.Crashes.List do
  @moduledoc "Op `crashes.list` (06 §2.12, 07 §3): raw ungrouped crash occurrences of an environment."

  alias Ket.Compliance.PII
  alias Ket.Compliance.PII.Policy
  alias Ket.Crashes.{Issues, Occurrences}

  alias Ket.Ops.Crashes.Occurrence
  alias Ket.Ops.Insights.Query
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashesListInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        from: %Schema{type: :string, format: :"date-time", description: "crash time >= from"},
        to: %Schema{type: :string, format: :"date-time", description: "crash time < to"},
        platform: %Schema{type: :string, maxLength: 64},
        level: %Schema{type: :string, enum: ~w(debug info warning error fatal)},
        release: %Schema{type: :string, maxLength: 200},
        issue_id: %Schema{
          type: :string,
          maxLength: 64,
          description: "`iss_` id: its occurrences (and those of issues merged into it)"
        },
        user_id: %Schema{
          type: :string,
          maxLength: 64,
          description: "`usr_` id: one user's crashes"
        },
        limit: %Schema{type: :integer, minimum: 1, maximum: 200, description: "default 50"},
        after: %Schema{type: :string, maxLength: 200, description: "`next` of the previous page"}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CrashesListOutput",
      type: :object,
      properties: %{
        occurrences: %Schema{type: :array, items: Occurrence},
        next: %Schema{type: :string, nullable: true, description: "cursor of the next page"}
      }
    })
  end

  use Ket.Op,
    name: "crashes.list",
    summary: "List crash occurrences",
    description: """
    Lists the environment's crash occurrences as received, newest crash time first (default 50, at most 200 per
    page; pass `next` as `after` for the next page). Filters: from/to (crash time), platform, level, release,
    issue_id (the occurrences of one issue), user_id (one user's crashes, `usr_`). Each row: event id, time, release, platform, level, handled, the
    outermost exception type and message, os, device, app version, the user, its issue_id and priority (1..5);
    crashes.get returns the full event. distinct_id is null for callers without pii:read.
    """,
    permission: "crashes:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/crashes"},
    risk: :read,
    toolset: :crashes,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", level: "fatal", limit: 1},
        output: %{
          occurrences: [
            %{
              id: "0193f1c2-5a2b-7c3d-8e4f-123456789abc",
              ts: "2026-11-20T10:00:00.123Z",
              received_at: "2026-11-20T10:00:01.000Z",
              release: "web@1.4.2",
              platform: "javascript",
              level: "fatal",
              handled: false,
              exception_type: "TypeError",
              message: "x is undefined",
              os: "Windows",
              os_version: "11",
              device_model: "",
              app_version: "1.4.2",
              distinct_id: nil,
              user_id: "0193f1c2-0000-7000-8000-000000000001",
              session_id: "00000000-0000-0000-0000-000000000000",
              identity_verified: false,
              issue_id: "iss_01h455vb4pex5vsknk084sn02q",
              priority: 3
            }
          ],
          next: "MTc2MzYzMjgwMDEyMzowMTkzZjFjMi01YTJi"
        },
        note: "the newest fatal crash"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    filters =
      Map.take(Ket.Op.params(input), [:from, :to, :platform, :level, :release, :limit, :after])

    with {:ok, filters} <- issue_filter(filters, input.issue_id, target.env_id),
         {:ok, filters} <- user_filter(filters, input.user_id) do
      list(actor, target, filters, opts)
    end
  end

  defp user_filter(filters, nil), do: {:ok, filters}

  defp user_filter(filters, user_id) do
    case Ket.ID.decode(user_id, "usr") do
      {:ok, bin} -> {:ok, Map.put(filters, :user_uuid, Ecto.UUID.load!(bin))}
      :error -> {:error, Ket.Error.new(:invalid_input, "user_id is a usr_ id")}
    end
  end

  defp issue_filter(filters, nil, _env_id), do: {:ok, filters}

  defp issue_filter(filters, issue_id, env_id) do
    with {:ok, ids} <- Issues.with_merged(env_id, issue_id),
         do: {:ok, Map.put(filters, :issue_ids, ids)}
  end

  defp list(actor, target, filters, opts) do
    mask? = not Ket.Authz.can?(actor, "pii:read", target)

    with {:ok, page} <-
           Occurrences.list(
             target.env_id,
             filters,
             Keyword.take(opts, [:conn]) ++ [database: Query.database(), mask_pii: mask?]
           ) do
      {:ok, if(mask?, do: mask(page, Policy.for_env(target.env)), else: page)}
    end
  end

  # OD-26 (06 §5.4.3): PII left in the message is masked for readers without pii:read
  defp mask(page, policy),
    do: %{
      page
      | occurrences: Enum.map(page.occurrences, &%{&1 | message: PII.mask(&1.message, policy)})
    }
end
