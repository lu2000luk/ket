defmodule Ket.Ops.Dashboards.RunAction do
  @moduledoc """
  Op `dashboards.run_action` (08 §2.5 "Action tiles"): runs an action tile's script job with the form's values.

  The tile names a deployed script and its `jobs.run:<job>` handler; the run goes through
  `Ket.Scripts.Dispatch.run_job/4`, the same path as a crash alert's script action (12 §4.3 `script_job`), and is
  awaited so the tile can show the job's return value or its error. It runs in `prepare/3`, outside the write
  transaction (a job may take its whole timeout); `run/3` returns the outcome and audits the call.
  """
  alias Ket.Error
  alias Ket.Insights.Dashboards
  alias Ket.Insights.Dashboards.Action
  alias Ket.Ops.Dashboards.Dashboard
  alias Ket.Scripts.Dispatch

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "DashboardsRunActionInput",
      type: :object,
      properties: %{
        env_id: %Schema{
          type: :string,
          description: "Environment id (`env_...`): where the job runs"
        },
        id: %Schema{type: :string, description: "`dsh_` id"},
        tile_id: %Schema{type: :string, maxLength: 32, description: "the action tile's `id`"},
        params: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the tile's params by name; a missing one takes its default"
        }
      },
      required: [:env_id, :id, :tile_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "DashboardsRunActionOutput",
      type: :object,
      properties: %{
        status: %Schema{type: :string, enum: ["ok", "error"]},
        script: %Schema{type: :string},
        job: %Schema{type: :string},
        args: %Schema{type: :object, additionalProperties: true},
        result: %Schema{description: "what the job returned (ok)", nullable: true},
        error: %Schema{type: :string, nullable: true, description: "why the job failed (error)"},
        inv_id: %Schema{type: :string, description: "the invocation (script_invocations.get)"}
      },
      required: [:status, :script, :job, :args, :inv_id]
    })
  end

  use Ket.Op,
    name: "dashboards.run_action",
    summary: "Run a dashboard action",
    description: """
    Runs an action tile of a dashboard: the tile's script job (`jobs.run:<job>` of a script deployed in env_id)
    with `params` as the job's args (each declared param, else its default; required ones must be given). Waits
    for the job and returns status ok with what it returned, or status error with why it failed, and the inv_id
    of the invocation. Needs insights:read on the project as well.
    """,
    permission: "jobs:write",
    resource_key: {:dashboard, {Ket.Ops.Dashboards.RunAction, :name_of}},
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/dashboards/:id/tiles/:tile_id/run"},
    risk: :write,
    toolset: :insights,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "dsh_01h455vb4pex5vsknk084sn02q",
          tile_id: "t1a2b3c4d",
          params: %{"order_id" => "ord_123", "notify" => true}
        },
        output: %{
          status: "ok",
          script: "billing",
          job: "refund",
          args: %{"order_id" => "ord_123", "notify" => true},
          result: %{"refunded" => 1200},
          error: nil,
          inv_id: "inv_01jdc5m2v0ewsr4r3ph1yt8q9k"
        },
        note: "run a refund button"
      }
    ]

  @doc false
  def name_of(input, target) do
    case Dashboards.get(target.project_id, input.id) do
      {:ok, d} -> d.name
      _ -> nil
    end
  end

  @impl true
  def prepare(actor, input, opts) do
    t = opts[:target]

    with :ok <- readable(actor, t),
         {:ok, d} <- Dashboard.fetch(actor, t.project_id, input.id),
         {:ok, action} <- action(d, input.tile_id),
         {:ok, args} <- Action.args(action, stringify(input.params || %{})) do
      {:ok, Keyword.put(opts, :result, run_job(t.env_id, d, input.tile_id, action, args))}
    end
  end

  @impl true
  def run(actor, input, opts) do
    case opts[:result] do
      nil ->
        with {:ok, opts} <- prepare(actor, input, opts), do: run(actor, input, opts)

      {:error, _} = e ->
        e

      {:ok, out} ->
        {:ok, out,
         %{
           tile_id: [nil, input.tile_id],
           job: [nil, out.script <> ":" <> out.job],
           args: [nil, out.args],
           status: [nil, out.status],
           inv_id: [nil, out.inv_id]
         }}
    end
  end

  defp readable(actor, target) do
    if Ket.Authz.can?(actor, "insights:read", target),
      do: :ok,
      else: {:error, Error.new(:forbidden, "running a dashboard action needs insights:read")}
  end

  defp action(d, tile_id) do
    case Enum.find(d.tiles, &(&1["id"] == tile_id)) do
      %{"type" => "action", "action" => %{} = a} -> {:ok, a}
      nil -> {:error, Error.new(:not_found, "tile #{tile_id} is not on the dashboard")}
      _ -> {:error, Error.new(:invalid_input, "tile #{tile_id} is not an action tile")}
    end
  end

  defp run_job(env_id, d, tile_id, %{"script" => slug, "job" => job}, args) do
    hook = "jobs.run:" <> job
    trigger = "dashboard:#{d.id}:#{tile_id}:" <> Ecto.UUID.generate()
    inv = Ket.ID.generate("inv")

    ctx = fn ->
      %{
        user: nil,
        job: %{id: trigger, name: job, args: args, enqueuedAt: System.os_time(:millisecond)},
        invocation: %{attempt: 1}
      }
    end

    out = %{script: slug, job: job, args: args, inv_id: inv, result: nil, error: nil}

    case Dispatch.run_job(env_id, hook, ctx, trigger_id: trigger, script: slug, inv_id: inv) do
      {:ok, %{results: results}} ->
        {:ok, %{out | result: List.first(results)} |> Map.put(:status, "ok")}

      :none ->
        {:error,
         Error.new(:not_found, "script #{slug} has no live #{hook} handler in this environment")}

      {:error, %Error{code: :hook_failed} = e} ->
        {:ok, %{out | error: failure(e)} |> Map.put(:status, "error")}

      {:error, _} = e ->
        e
    end
  end

  defp failure(%{details: %{status: s}}) when not is_nil(s), do: to_string(s)
  defp failure(%{message: m}), do: m

  defp stringify(v), do: v |> Jason.encode!() |> Jason.decode!()
end
