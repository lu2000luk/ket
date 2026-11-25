defmodule Ket.Ops.Dsr.List do
  @moduledoc "Op `dsr.list` (06 §5.6.1, §7): an environment's data subject requests, newest first."

  alias Ket.Compliance.DSR
  alias Ket.Ops.Dsr.Item
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DsrListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          status: %Schema{type: :string, enum: DSR.statuses()},
          type: %Schema{type: :string, enum: DSR.types()},
          user_id: %Schema{
            type: :string,
            maxLength: 512,
            description: "requests naming this `usr_` id"
          },
          app_user_id: %Schema{
            type: :string,
            maxLength: 512,
            description: "requests naming this app user id (with user_id: either)"
          }
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DsrListOutput",
      type: :object,
      properties: %{requests: %Schema{type: :array, items: Item}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "dsr.list",
    summary: "List data subject requests",
    description: """
    Lists the environment's data subject requests, newest first, optionally of one status or type, or naming one
    person (user_id and/or app_user_id, matched exactly as the request named them), each with its per-store tasks (see dsr.get). subject.value is null for callers without pii:read, and filtering by app_user_id needs it. `limit` per page (default
    50); pass `next` as `after` for the following page.
    """,
    permission: "dsr:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/dsr"},
    risk: :read,
    toolset: :compliance,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", status: "processing", limit: 1},
        output: %{requests: [Item.example()], next: "WyJkc3JfMDFoIl0"},
        note: "requests still running"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    subjects =
      for {k, v} <- [user_id: input.user_id, app_user_id: input.app_user_id], v, do: {k, v}

    filters = %{
      status: input.status,
      type: input.type,
      subjects: subjects,
      limit: input.limit,
      after: input.after
    }

    with :ok <- pii_filter(actor, input, opts[:target]),
         {:ok, {rows, next}} <- DSR.list(opts[:target].env_id, filters),
         do: {:ok, %{requests: Enum.map(rows, &Item.view(&1, opts)), next: next}}
  end

  # a filter by app_user_id would reveal whether a masked person has a request
  defp pii_filter(actor, %{app_user_id: v}, target) when is_binary(v) do
    if Ket.Authz.can?(actor, "pii:read", target),
      do: :ok,
      else: {:error, Ket.Error.new(:forbidden, "filtering by app_user_id needs pii:read")}
  end

  defp pii_filter(_actor, _input, _target), do: :ok
end
