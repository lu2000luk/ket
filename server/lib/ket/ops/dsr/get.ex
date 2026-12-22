defmodule Ket.Ops.Dsr.Get do
  @moduledoc "Op `dsr.get` (06 §5.6.1, §7): one data subject request with its per-store progress."

  alias Ket.Compliance.DSR
  alias Ket.Ops.Dsr.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DsrGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        id: %Schema{type: :string, description: "`dsr_` id"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dsr.get",
    summary: "Read a data subject request",
    description: """
    Reads one data subject request: type, status (received, resolving, processing, logically_complete, complete,
    failed, canceled, rejected), jurisdiction, deadline, the tasks of every store holding subject data (state, rows affected, attempts,
    error), report_url (the completion report, a link valid 15 minutes) and, for access requests, export_ready
    (download it with dsr.download). subject.value is null for callers without pii:read.
    """,
    permission: "dsr:read",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:get, "/api/v1/environments/:env_id/dsr/:id"},
    risk: :read,
    toolset: :compliance,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "dsr_01h455vb4pex5vsknk084sn02q"},
        output: Item.example(),
        note: "an erasure in progress"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- DSR.get(opts[:target].env_id, input.id), do: {:ok, Item.view(r, opts)}
  end
end
