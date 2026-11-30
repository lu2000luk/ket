defmodule Ket.Ops.Agent.ChangesGet do
  @moduledoc """
  Op `agent.changes_get` (07 §5.13 "agents' changes are visible", Added Quality pass): the agent's latest change
  to one object, for the line its page shows. Read from the audit log: the newest write entries of the object;
  when the newest is the agent's, the run of consecutive entries by that same run is merged (per field the first
  before and the last after). A later write by anyone else (a member, a script, a key) means `change: null`.
  """
  alias Ket.Audit
  alias OpenApiSpex.Schema

  # newest entries read per object; a streak longer than this shows its newest part
  @window 50
  # audit bookkeeping keys, not fields of the object
  @meta ~w(proposal approval_request run_id)

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentChangesGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        resource_type: %Schema{
          type: :string,
          description: "the Op name's first segment, e.g. `flags`, `scripts`, `insights`"
        },
        resource_id: %Schema{
          type: :string,
          description:
            "the object's id (`flg_...`); omit for a settings singleton (then the project's entries of resource_type in this env or project-wide)"
        },
        op: %Schema{
          type: :string,
          description: "only these Ops: a name, or a prefix ending in `*` (`crash_settings.*`)"
        }
      },
      required: [:env_id, :resource_type],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AgentChangesGetOutput",
      type: :object,
      properties: %{
        change: %Schema{
          type: :object,
          nullable: true,
          description: "null when the agent's change is not the latest one",
          properties: %{
            id: %Schema{type: :string, description: "the newest audit entry (`aud_...`)"},
            run_id: %Schema{type: :string, description: "`agr_...`"},
            run_title: %Schema{
              type: :string,
              nullable: true,
              description: "null when the caller cannot see the run"
            },
            summary: %Schema{
              type: :string,
              description: "the changed fields (`Changed rollout, name`), else the Op's summary"
            },
            ops: %Schema{type: :array, items: %Schema{type: :string}},
            proposal_ids: %Schema{type: :array, items: %Schema{type: :string}},
            changes: %Schema{
              type: :array,
              items: %Schema{
                type: :object,
                properties: %{
                  field: %Schema{type: :string},
                  before: %Schema{nullable: true, description: "any JSON value"},
                  after: %Schema{nullable: true, description: "any JSON value"}
                }
              }
            },
            first_at: %Schema{type: :string, format: :"date-time"},
            at: %Schema{type: :string, format: :"date-time"}
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "agent.changes_get",
    summary: "Get the agent's latest change to an object",
    description: """
    What the dashboard agent last changed on one object (a flag, script, insight, dashboard, settings page...),
    from the audit log: the run, a one-line summary (the changed fields, else the Op's summary), the Ops it ran and
    the fields as before/after. Consecutive changes by the same run are merged. change is null when the newest
    change is not the agent's (a member edited it since) or the agent never touched it. Pass resource_type (the
    Op name's first segment) and resource_id, or for a settings singleton resource_type with op.
    """,
    permission: "agent:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/agent/changes"},
    risk: :read,
    toolset: :agent,
    exposure: [:rest, :mcp],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          resource_type: "flags",
          resource_id: "flg_01h455vb4pex5vsknk084sn02q"
        },
        output: %{
          change: %{
            id: "aud_01h455vb4pex5vsknk084sn02q",
            run_id: "agr_01h455vb4pex5vsknk084sn02q",
            run_title: "Roll new-checkout out to half of users",
            summary: "Changed rollout",
            ops: ["flags.update"],
            proposal_ids: ["prp_01h455vb4pex5vsknk084sn02q"],
            changes: [%{field: "rollout", before: 10, after: 50}],
            first_at: "2026-03-01T10:00:00.000Z",
            at: "2026-03-01T10:00:00.000Z"
          }
        },
        note: "the agent raised a rollout"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          resource_type: "crash_settings",
          op: "crash_settings.*"
        },
        output: %{change: nil},
        note: "a member changed it after the agent"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    filters = [
      object: input.resource_id && {input.resource_type, input.resource_id},
      resource_type: if(is_nil(input.resource_id), do: input.resource_type),
      op: input.op,
      project_id: if(is_nil(input.resource_id), do: target.project_id),
      # a flag is project-level with per-env state: another env's change is not this page's
      env_scope: target.env_id,
      writes: true
    ]

    with {:ok, {entries, _}} <- Audit.list(target.org_id, filters, @window, nil) do
      case streak(entries) do
        [] -> {:ok, %{change: nil}}
        streak -> {:ok, %{change: view(actor, target, streak)}}
      end
    end
  end

  # newest first: the agent entries of the newest entry's run, up to the first entry by anyone else
  defp streak([%{actor_kind: "agent", actor_id: run} | _] = entries),
    do: Enum.take_while(entries, &(&1.actor_kind == "agent" and &1.actor_id == run))

  defp streak(_entries), do: []

  defp view(actor, target, [newest | _] = streak) do
    oldest_first = Enum.reverse(streak)
    ops = oldest_first |> Enum.map(& &1.op) |> Enum.uniq()
    title = run_title(actor, target, newest.actor_id)
    changes = merge(oldest_first)

    %{
      id: newest.id,
      run_id: newest.actor_id,
      run_title: title,
      summary: summary(changes) || op_summary(List.last(ops)),
      ops: ops,
      proposal_ids: Enum.flat_map(oldest_first, &proposal_id/1),
      changes: changes,
      first_at: hd(oldest_first).inserted_at,
      at: newest.inserted_at
    }
  end

  defp run_title(actor, target, run_id) do
    case Ket.Agent.get(actor, target, run_id) do
      {:ok, %{title: title}} when is_binary(title) and title != "" -> title
      _ -> nil
    end
  end

  @doc false
  # what changed, not the member's prompt: "Changed rollout, name"; ids (`script_id`) are references, not edits
  def summary(changes) do
    case changes |> Enum.map(& &1.field) |> Enum.reject(&String.ends_with?(&1, "_id")) do
      [] ->
        nil

      fields when length(fields) > 3 ->
        "Changed #{Enum.join(Enum.take(fields, 3), ", ")} and #{length(fields) - 3} more"

      fields ->
        "Changed " <> Enum.join(fields, ", ")
    end
  end

  defp op_summary(name) do
    case Ket.Ops.fetch(name) do
      {:ok, op} -> op.summary
      :error -> name
    end
  end

  defp proposal_id(%{changes: %{"proposal" => [_, id]}}) when is_binary(id), do: [id]
  defp proposal_id(_entry), do: []

  @doc false
  # oldest first → `[%{field, before, after}]` in first-seen order: the first before, the last after
  def merge(entries) do
    {order, acc} =
      for e <- entries,
          {k, v} <- e.changes || %{},
          to_string(k) not in @meta,
          reduce: {[], %{}} do
        {order, acc} ->
          k = to_string(k)
          {old, new} = pair(v)

          case acc do
            %{^k => {b, _}} -> {order, Map.put(acc, k, {b, new})}
            _ -> {[k | order], Map.put(acc, k, {old, new})}
          end
      end

    for k <- Enum.reverse(order), {b, a} <- [acc[k]], do: %{field: k, before: b, after: a}
  end

  defp pair([old, new]), do: {old, new}
  defp pair(v), do: {nil, v}
end
