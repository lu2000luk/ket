defmodule Ket.Ops.ApprovalRequests.Output do
  @moduledoc false
  # the output of the approval_requests.* Ops (`Ket.Ops.Approvals.render/1`)
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @statuses ["pending", "applied", "rejected", "failed", "expired"]

  OpenApiSpex.schema(%{
    title: "ApprovalRequest",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`apr_` id"},
      env_id: %Schema{type: :string},
      op: %Schema{type: :string, description: "the Op that waits, e.g. flags.update"},
      permission: %Schema{
        type: :string,
        description: "the protected permission, e.g. flags:write"
      },
      subject: %Schema{type: :string, nullable: true, description: "what it changes (a flag key)"},
      params: %Schema{type: :object, description: "the call as the requester made it"},
      status: %Schema{type: :string, enum: @statuses},
      comment: %Schema{type: :string, nullable: true},
      requested_by: %Schema{type: :string},
      requested_kind: %Schema{type: :string, description: "member, api_key, agent, mcp, script"},
      decided_by: %Schema{type: :string, nullable: true},
      decided_at: %Schema{type: :string, format: :"date-time", nullable: true},
      reason: %Schema{type: :string, nullable: true},
      result: %Schema{type: :object, nullable: true, description: "the Op's output once applied"},
      error: %Schema{type: :object, nullable: true, description: "`{code, message}` when failed"},
      url: %Schema{type: :string, description: "dashboard link"},
      expires_at: %Schema{type: :string, format: :"date-time"},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def statuses, do: @statuses

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "apr_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          op: "flags.update",
          permission: "flags:write",
          subject: "new-checkout",
          params: %{
            "env_id" => "env_01h455vb4pex5vsknk084sn02q",
            "key" => "new-checkout",
            "default_serve" => %{"rollout" => 25_000, "split" => [["on", 100_000]]}
          },
          status: "pending",
          comment: nil,
          requested_by: "mem_01h455vb4pex5vsknk084sn02q",
          requested_kind: "member",
          decided_by: nil,
          decided_at: nil,
          reason: nil,
          result: nil,
          error: nil,
          url:
            "https://ket.example.com/acme/app/environments/production/approvals/apr_01h455vb4pex5vsknk084sn02q",
          expires_at: "2026-12-14T10:00:00.000000Z",
          created_at: "2026-11-30T10:00:00.000000Z",
          updated_at: "2026-11-30T10:00:00.000000Z"
        },
        over
      )

  @doc false
  def ref_properties,
    do: %{
      env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
      id: %Schema{type: :string, description: "`apr_` id"}
    }
end

defmodule Ket.Ops.ApprovalRequests.List do
  @moduledoc "Op `approval_requests.list` (01 §4.5): what waits for a second member in an environment."
  alias Ket.Ops.ApprovalRequests.Output, as: Request
  alias Ket.Ops.{Approvals, Page}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ApprovalRequests.Output, as: Request

    OpenApiSpex.schema(%{
      title: "ApprovalRequestsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          status: %Schema{type: :string, enum: Request.statuses()},
          op: %Schema{type: :string, description: "only requests of this Op"},
          subject: %Schema{type: :string, description: "only requests about this flag key"}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ApprovalRequests.Output, as: Request

    OpenApiSpex.schema(%{
      title: "ApprovalRequestsListOutput",
      type: :object,
      properties: %{approval_requests: %Schema{type: :array, items: Request}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "approval_requests.list",
    summary: "List approval requests",
    description: """
    Lists an environment's approval requests, newest first, `limit` per page (default 50; `next` → `after`).
    Where environments.protection_update lists a permission (e.g. flags:write), changes needing it (flags.update,
    flags.toggle on, flags.set_rollout_plan, flags.schedule_change, ...) wait here as pending requests until a
    second member approves or rejects them. Filter by status, op and subject (flag key).
    """,
    permission: "projects:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/approval-requests"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", status: "pending"},
        output: %{approval_requests: [Request.example()], next: nil},
        note: "what waits for a decision"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    o = [status: input.status, op: input.op, subject: input.subject] ++ Page.opts(input)

    with {:ok, {rows, next}} <- Approvals.page(opts[:target].env_id, o),
         do: {:ok, %{approval_requests: Enum.map(rows, &Approvals.render/1), next: next}}
  end
end

defmodule Ket.Ops.ApprovalRequests.Get do
  @moduledoc "Op `approval_requests.get` (01 §4.5)."
  alias Ket.Ops.ApprovalRequests.Output, as: Request
  alias Ket.Ops.Approvals

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ApprovalRequests.Output, as: Request

    OpenApiSpex.schema(%{
      title: "ApprovalRequestsGetInput",
      type: :object,
      properties: Request.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "approval_requests.get",
    summary: "Get an approval request",
    description: """
    One approval request: the waiting Op and its params, who asked, status, and once decided who decided, why,
    and the Op's result or error.
    """,
    permission: "projects:read",
    scope: :environment,
    input: Input,
    output: Request,
    http: {:get, "/api/v1/environments/:env_id/approval-requests/:id"},
    risk: :read,
    toolset: :projects,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "apr_01h455vb4pex5vsknk084sn02q"},
        output: Request.example(),
        note: "a pending flag change"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Approvals.get(opts[:target].env_id, input.id),
         do: {:ok, Approvals.render(r)}
  end
end

defmodule Ket.Ops.ApprovalRequests.Decide do
  @moduledoc false
  # approve / reject: shared input and run
  alias Ket.Ops.ApprovalRequests.Output, as: Request
  alias Ket.Ops.Approvals
  alias OpenApiSpex.Schema

  def input(title, extra \\ %{}),
    do: %{
      title: title,
      type: :object,
      properties:
        Request.ref_properties()
        |> Map.put(:reason, %Schema{type: :string, maxLength: 500})
        |> Map.merge(extra),
      required: [:env_id, :id],
      additionalProperties: false
    }

  def run(action, actor, input, opts) do
    t = opts[:target]
    o = [reason: input.reason, ip: opts[:ip], user_agent: opts[:user_agent]]

    result =
      case action do
        :approve -> Approvals.approve(actor, t, input.id, [force: input.force == true] ++ o)
        :reject -> Approvals.reject(actor, t, input.id, o)
      end

    with {:ok, r} <- result,
         do: {:ok, Approvals.render(r), %{status: [:pending, r.status], op: [nil, r.op]}}
  end
end

defmodule Ket.Ops.ApprovalRequests.Approve do
  @moduledoc "Op `approval_requests.approve` (01 §4.5): a second member runs the waiting change."
  alias Ket.Ops.ApprovalRequests.{Decide, Output}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ApprovalRequests.Decide

    OpenApiSpex.schema(
      Decide.input("ApprovalRequestsApproveInput", %{
        force: %Schema{
          type: :boolean,
          description: "run it even though its target (the flag state) changed since the request"
        }
      })
    )
  end

  use Ket.Op,
    name: "approval_requests.approve",
    summary: "Approve a pending change",
    description: """
    Approves a pending approval request: its Op runs now with the stored params, as you on behalf of the
    requester, and the request becomes applied (with the Op's output) or failed (with the error, e.g. the change
    no longer validates, or the flag changed since the request; force runs it anyway). Only a member in a
    dashboard session other than the requester, holding the request's permission, may approve.
    """,
    permission: "projects:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/approval-requests/:id/approve"},
    risk: :write,
    exposure: [:rest],
    toolset: :projects,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "apr_01h455vb4pex5vsknk084sn02q"},
        output:
          Output.example(%{
            status: "applied",
            decided_by: "mem_01h455vb4pex5vsknk084sn02r",
            decided_at: "2026-11-30T11:00:00.000000Z",
            result: %{"key" => "new-checkout", "version" => 8}
          }),
        note: "the change goes live"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Decide.run(:approve, actor, input, opts)
end

defmodule Ket.Ops.ApprovalRequests.Reject do
  @moduledoc "Op `approval_requests.reject` (01 §4.5): nothing changes; the requester may withdraw."
  alias Ket.Ops.ApprovalRequests.{Decide, Output}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ApprovalRequests.Decide

    OpenApiSpex.schema(Decide.input("ApprovalRequestsRejectInput"))
  end

  use Ket.Op,
    name: "approval_requests.reject",
    summary: "Reject a pending change",
    description: """
    Rejects a pending approval request: nothing changes. The requester may reject their own request to withdraw
    it; anyone else needs the request's permission. Only members in a dashboard session decide requests.
    """,
    permission: "projects:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/approval-requests/:id/reject"},
    risk: :write,
    exposure: [:rest],
    toolset: :projects,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "apr_01h455vb4pex5vsknk084sn02q",
          reason: "not before the release"
        },
        output:
          Output.example(%{
            status: "rejected",
            decided_by: "mem_01h455vb4pex5vsknk084sn02r",
            decided_at: "2026-11-30T11:00:00.000000Z",
            reason: "not before the release"
          }),
        note: "keep it as it is"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Decide.run(:reject, actor, input, opts)
end
