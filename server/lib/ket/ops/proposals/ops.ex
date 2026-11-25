defmodule Ket.Ops.Proposals.Output do
  @moduledoc false
  # the output of the proposals.* Ops (`Ket.Ops.Proposals.render/2`)
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @statuses ~w(pending approved applied failed rejected expired undone)

  OpenApiSpex.schema(%{
    title: "ActionProposal",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`prp_` id"},
      org_id: %Schema{type: :string},
      project_id: %Schema{type: :string, nullable: true},
      env_id: %Schema{type: :string, nullable: true},
      source: %Schema{type: :string, enum: ["agent", "mcp", "api"]},
      tool: %Schema{
        type: :string,
        description: "the Op the client called (ops.call wraps the gated op)"
      },
      op: %Schema{type: :string, description: "the Op that waits for a human, e.g. flags.update"},
      input: %Schema{type: :object, description: "the call's arguments"},
      dry_run: %Schema{
        type: :object,
        description: "`{output}` of the Op's dry run, when it has one"
      },
      risk: %Schema{
        type: :string,
        enum: ["read", "write", "destructive", "egress", "irreversible"]
      },
      policy: %Schema{
        type: :string,
        enum: ["card", "card_typed", "form", "url", "second_member"],
        description: "how a human confirms it (07 §4.7)"
      },
      status: %Schema{type: :string, enum: @statuses},
      requested_for: %Schema{
        type: :string,
        nullable: true,
        description: "the member the call acts for"
      },
      actor_key_id: %Schema{type: :string, nullable: true, description: "the token that asked"},
      decided_by: %Schema{type: :string, nullable: true},
      decided_via: %Schema{type: :string, nullable: true, description: "dashboard, mcp_form"},
      decision_note: %Schema{type: :string, nullable: true},
      decided_at: %Schema{type: :string, format: :"date-time", nullable: true},
      result: %Schema{
        type: :object,
        nullable: true,
        description: "`{output}` or `{error}` once run"
      },
      approve_url: %Schema{type: :string, description: "the dashboard page that decides it"},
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
          id: "prp_01h455vb4pex5vsknk084sn02q",
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          source: "mcp",
          tool: "flags.update",
          op: "flags.update",
          input: %{"env_id" => "env_01h455vb4pex5vsknk084sn02q", "key" => "checkout-v2"},
          dry_run: %{},
          risk: "write",
          policy: "form",
          status: "pending",
          requested_for: "mem_01h455vb4pex5vsknk084sn02q",
          actor_key_id: "key_01h455vb4pex5vsknk084sn02q",
          decided_by: nil,
          decided_via: nil,
          decision_note: nil,
          decided_at: nil,
          result: nil,
          approve_url:
            "https://ket.example.com/approve/prp_01h455vb4pex5vsknk084sn02q?org=org_01h455vb4pex5vsknk084sn02q",
          expires_at: "2026-11-30T10:10:00.000000Z",
          created_at: "2026-11-30T10:00:00.000000Z",
          updated_at: "2026-11-30T10:00:00.000000Z"
        },
        over
      )

  @doc false
  def ref,
    do: %{
      org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
      id: %Schema{type: :string, description: "`prp_` id"}
    }
end

defmodule Ket.Ops.Proposals.List do
  @moduledoc "Op `proposals.list` (07 §4.7): the MCP and agent calls waiting for (or decided by) a human."
  alias Ket.Ops.{Page, Proposals}
  alias Ket.Ops.Proposals.Output, as: Proposal
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Proposals.Output, as: Proposal

    OpenApiSpex.schema(%{
      title: "ProposalsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
          status: %Schema{type: :string, enum: Proposal.statuses()},
          mine: %Schema{
            type: :boolean,
            description: "only calls made for you (always on for a model)"
          }
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Proposals.Output, as: Proposal

    OpenApiSpex.schema(%{
      title: "ProposalsListOutput",
      type: :object,
      properties: %{proposals: %Schema{type: :array, items: Proposal}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "proposals.list",
    summary: "List action proposals",
    description: """
    Lists the org's action proposals, newest first, `limit` per page (default 50; `next` → `after`). A proposal is
    an MCP client's or the agent's call of a confirmation-gated Op (production writes, deletes, egress,
    irreversible changes) waiting for a human: pending ones expire after 10 minutes; approved ones run when the
    client retries. Filter by status; `mine` lists only calls made for you (a model always sees only its own).
    """,
    permission: "mcp:connect",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/proposals"},
    risk: :read,
    toolset: :meta,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", status: "pending"},
        output: %{proposals: [Proposal.example()], next: nil},
        note: "what waits for a decision"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    o =
      [status: input.status] ++
        whose(input.mine == true or Ket.Actor.model?(actor), actor) ++ Page.opts(input)

    with {:ok, {rows, next}} <- Proposals.page(opts[:target].org_id, o),
         do: {:ok, %{proposals: Enum.map(rows, &Proposals.render/1), next: next}}
  end

  defp whose(false, _actor), do: []

  defp whose(true, actor) do
    case Proposals.member_of(actor) do
      nil -> [actor_key_id: actor.key_id]
      member -> [requested_for: member]
    end
  end
end

defmodule Ket.Ops.Proposals.Get do
  @moduledoc "Op `proposals.get` (07 §4.7)."
  alias Ket.Ops.Proposals
  alias Ket.Ops.Proposals.Output, as: Proposal

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Proposals.Output, as: Proposal

    OpenApiSpex.schema(%{
      title: "ProposalsGetInput",
      type: :object,
      properties: Proposal.ref(),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "proposals.get",
    summary: "Get an action proposal",
    description: """
    One action proposal: the gated call (tool, Op, arguments, dry run), its policy (form, url, second_member),
    status (pending, approved, applied, failed, rejected, expired) and, once decided, who decided, how and the
    run's result. An MCP client polls it after a URL approval, then retries the tool call.
    """,
    permission: "mcp:connect",
    scope: :org,
    input: Input,
    output: Proposal,
    http: {:get, "/api/v1/orgs/:org_id/proposals/:id"},
    risk: :read,
    toolset: :meta,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", id: "prp_01h455vb4pex5vsknk084sn02q"},
        output: Proposal.example(),
        note: "a production flag change waiting for its member"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, p} <- Proposals.get(opts[:target].org_id, input.id),
         :ok <- visible(actor, p),
         do: {:ok, Proposals.render(p)}
  end

  # a model reads only the proposals made for its own member (or key)
  defp visible(actor, p) do
    if not Ket.Actor.model?(actor) or p.requested_for == Proposals.member_of(actor) or
         (p.requested_for == nil and p.actor_key_id == actor.key_id),
       do: :ok,
       else: {:error, Ket.Error.new(:not_found, "no such proposal")}
  end
end

defmodule Ket.Ops.Proposals.Decide do
  @moduledoc false
  # approve / reject: shared input and run
  alias Ket.Ops.Proposals
  alias Ket.Ops.Proposals.Output, as: Proposal
  alias OpenApiSpex.Schema

  def input(title),
    do: %{
      title: title,
      type: :object,
      properties: Map.put(Proposal.ref(), :note, %Schema{type: :string, maxLength: 500}),
      required: [:org_id, :id],
      additionalProperties: false
    }

  def run(action, actor, input, opts) do
    with {:ok, p} <- Proposals.decide(actor, opts[:target].org_id, input.id, action, input.note),
         do: {:ok, Proposals.render(p), %{status: [:pending, p.status], op: [nil, p.op]}}
  end
end

defmodule Ket.Ops.Proposals.Approve do
  @moduledoc "Op `proposals.approve` (07 §4.7): a human confirms a model's gated call."
  alias Ket.Ops.Proposals.{Decide, Output}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Proposals.Decide

    OpenApiSpex.schema(Decide.input("ProposalsApproveInput"))
  end

  use Ket.Op,
    name: "proposals.approve",
    summary: "Approve an action proposal",
    description: """
    Approves a pending action proposal: the MCP client (or agent) that asked may then run that exact call once,
    within 10 minutes. Policy url and form: only the member the call acts for approves; second_member (a protected
    production environment): only a different member. The approver needs the gated Op's permission and a
    dashboard session; models never approve.
    """,
    permission: "mcp:connect",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/proposals/:id/approve"},
    risk: :write,
    exposure: [:rest],
    toolset: :meta,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", id: "prp_01h455vb4pex5vsknk084sn02q"},
        output:
          Output.example(%{
            status: "approved",
            decided_by: "mem_01h455vb4pex5vsknk084sn02q",
            decided_via: "dashboard",
            decided_at: "2026-11-30T10:01:00.000000Z"
          }),
        note: "the client's retry now runs it"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Decide.run(:approve, actor, input, opts)
end

defmodule Ket.Ops.Proposals.Reject do
  @moduledoc "Op `proposals.reject` (07 §4.7): nothing runs; the member it was made for may withdraw it."
  alias Ket.Ops.Proposals.{Decide, Output}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Proposals.Decide

    OpenApiSpex.schema(Decide.input("ProposalsRejectInput"))
  end

  use Ket.Op,
    name: "proposals.reject",
    summary: "Reject an action proposal",
    description: """
    Rejects a pending action proposal: the call never runs and the client's retry gets rejected_by_user. The member
    it was made for may always reject it; anyone else needs the gated Op's permission. Dashboard sessions only.
    """,
    permission: "mcp:connect",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/proposals/:id/reject"},
    risk: :write,
    exposure: [:rest],
    toolset: :meta,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          id: "prp_01h455vb4pex5vsknk084sn02q",
          note: "not during the sale"
        },
        output:
          Output.example(%{
            status: "rejected",
            decided_by: "mem_01h455vb4pex5vsknk084sn02q",
            decided_via: "dashboard",
            decision_note: "not during the sale",
            decided_at: "2026-11-30T10:01:00.000000Z"
          }),
        note: "the change does not happen"
      }
    ]

  @impl true
  def run(actor, input, opts), do: Decide.run(:reject, actor, input, opts)
end
