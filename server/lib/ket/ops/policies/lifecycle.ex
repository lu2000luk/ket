defmodule Ket.Ops.Policies.Transition do
  @moduledoc false
  # the shared run of policies.start/pause/resume/halt: the audit row records the status change

  alias Ket.Ops.Policies.Policy

  @doc false
  # the experiment metrics policies.start and policies.resume take
  def metric_properties,
    do: %{
      primary_metric: %OpenApiSpex.Schema{
        type: :string,
        description:
          "metric id or key the policy is judged on (default ket-policy-distance, the target distance)"
      },
      secondary_metrics: %OpenApiSpex.Schema{
        type: :array,
        items: %OpenApiSpex.Schema{type: :string},
        maxItems: 20
      },
      guardrail_metrics: %OpenApiSpex.Schema{
        type: :array,
        items: %OpenApiSpex.Schema{type: :string},
        maxItems: 20,
        description: "harm on any of these in the policy arm halts the policy"
      }
    }

  @doc false
  def metrics(input),
    do:
      input
      |> Map.take([:primary_metric, :secondary_metrics, :guardrail_metrics])
      |> Map.reject(fn {_, v} -> is_nil(v) end)

  @doc false
  def run(fun, input, opts, attrs \\ %{}) do
    env = opts[:target].env_id

    with {:ok, old} <- Ket.Policies.get(env, input.id),
         {:ok, p} <- apply(Ket.Policies, fun, [env, input.id, attrs]) do
      {:ok, Policy.render(p), %{status: [to_string(old.status), to_string(p.status)]}}
    end
  end
end

defmodule Ket.Ops.Policies.Start do
  @moduledoc "Op `policies.start` (05 §8.6.5, §16)."

  alias Ket.Ops.Policies.{Policy, Transition}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.Policy

    OpenApiSpex.schema(%{
      title: "PoliciesStartInput",
      type: :object,
      properties:
        Map.merge(Policy.ref_properties(), Ket.Ops.Policies.Transition.metric_properties()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "policies.start",
    summary: "Start a behavior policy",
    description: """
    Starts a draft, paused or halted policy: its flags' policy rules (flags.update adds one: {"policy": {"id",
    "fallback"}}) begin serving: the holdout share gets the fallback, the explore share a uniform random variant
    (this is what fits learn from), the rest the variants the policy assigned them. Status learning until a fit
    finds an exploitable variant (every non-explore user gets the fallback meanwhile), active when the current
    model is ready. Fits run daily; assignments after each fit and hourly. Also (re)starts the policy's
    experiment (holdout vs explore vs policy arms on the first candidate flag; primary_metric default: the target
    distance); hourly guardrail checks halt the policy on harm (policies.results, policies.check).
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Policy,
    http: {:post, "/api/v1/environments/:env_id/policies/:id/start"},
    risk: :write,
    confirm: :production,
    toolset: :experiments,
    undo: {:inverse, "policies.pause"},
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout"},
        output: Policy.example("learning"),
        note: "start learning"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do: Transition.run(:start, input, opts, Transition.metrics(input))
end

defmodule Ket.Ops.Policies.Pause do
  @moduledoc "Op `policies.pause` (05 §8.6.5, §16)."

  alias Ket.Ops.Policies.{Policy, Transition}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.Policy

    OpenApiSpex.schema(%{
      title: "PoliciesPauseInput",
      type: :object,
      properties: Policy.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "policies.pause",
    summary: "Pause a behavior policy",
    description: """
    Pauses a learning or active policy: every user of its flags' policy rules gets the rule's fallback (no
    explore, no holdout, no personalization) until policies.resume. Fits and assignments stop; stored
    assignments are kept. flags.toggle is the per-flag kill switch.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Policy,
    http: {:post, "/api/v1/environments/:env_id/policies/:id/pause"},
    risk: :write,
    confirm: :production,
    toolset: :experiments,
    undo: {:inverse, "policies.resume"},
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout"},
        output: Policy.example("paused"),
        note: "pause"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: Transition.run(:pause, input, opts)
end

defmodule Ket.Ops.Policies.Resume do
  @moduledoc "Op `policies.resume` (05 §8.6.5, §16)."

  alias Ket.Ops.Policies.{Policy, Transition}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.Policy

    OpenApiSpex.schema(%{
      title: "PoliciesResumeInput",
      type: :object,
      properties:
        Map.merge(Policy.ref_properties(), Ket.Ops.Policies.Transition.metric_properties()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "policies.resume",
    summary: "Resume a paused or halted policy",
    description: """
    Resumes a paused or halted policy: learning, or active when its current model is ready; a halted policy's
    halt_reason is cleared and its experiment restarts (a fresh window: the harm that halted it is not carried
    over). Check why it halted (halt_reason, policies.results) before resuming.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Policy,
    http: {:post, "/api/v1/environments/:env_id/policies/:id/resume"},
    risk: :write,
    confirm: :production,
    toolset: :experiments,
    undo: {:inverse, "policies.pause"},
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout"},
        output: Policy.example("active"),
        note: "resume"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do: Transition.run(:resume, input, opts, Transition.metrics(input))
end

defmodule Ket.Ops.Policies.Halt do
  @moduledoc "Op `policies.halt` (05 §8.6.5, §16)."

  alias Ket.Ops.Policies.{Policy, Transition}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.Policy
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "PoliciesHaltInput",
      type: :object,
      properties:
        Map.put(Policy.ref_properties(), :note, %Schema{
          type: :string,
          maxLength: 500,
          description: "why (kept in halt_reason)"
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "policies.halt",
    summary: "Halt a behavior policy",
    description: """
    Halts a policy now (as its guardrails do on harm): every user gets the fallback of its flags' policy rules,
    halt_reason records {reason: "manual", note, at, experiment_id}; the webhook policy.halted fires.
    policies.resume restarts it.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Policy,
    http: {:post, "/api/v1/environments/:env_id/policies/:id/halt"},
    risk: :write,
    confirm: :production,
    toolset: :experiments,
    undo: {:inverse, "policies.resume"},
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "checkout",
          note: "refunds up"
        },
        output: Policy.example("halted"),
        note: "halt with a note"
      }
    ]

  @impl true
  def run(actor, input, opts),
    do: Transition.run(:halt, input, opts, %{note: input.note, actor: actor})
end
