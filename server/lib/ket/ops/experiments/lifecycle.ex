defmodule Ket.Ops.Experiments.Start do
  @moduledoc "Op `experiments.start` (05 §8.1, §8.5, §16)."

  alias Ket.Ops.Experiments.Experiment

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Experiment

    OpenApiSpex.schema(%{
      title: "ExperimentsStartInput",
      type: :object,
      properties: Experiment.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "experiments.start",
    summary: "Start an experiment",
    description: """
    Starts a draft experiment: freezes its flag rule's condition and split (flags.update cannot change them while
    it runs), tags that rule's exposures with the experiment and applies its layer range and the env's holdouts
    to the rule. Analyses then run hourly (daily after 14 days); experiments.analyze runs one now. One running
    experiment per flag.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Experiment,
    http: {:post, "/api/v1/environments/:env_id/experiments/:id/start"},
    risk: :write,
    confirm: :production,
    toolset: :experiments,
    undo: {:inverse, "experiments.stop"},
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout-v2"},
        output: Experiment.example("running"),
        note: "start"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, e} <- Ket.Experiments.start(opts[:target].env_id, input.id, actor),
         do: {:ok, Experiment.render(e), %{status: ["draft", "running"]}}
  end
end

defmodule Ket.Ops.Experiments.Stop do
  @moduledoc "Op `experiments.stop` (05 §8.5, §16)."

  alias Ket.Ops.Experiments.Experiment

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Experiment

    OpenApiSpex.schema(%{
      title: "ExperimentsStopInput",
      type: :object,
      properties: Experiment.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "experiments.stop",
    summary: "Stop an experiment",
    description: """
    Stops a running experiment (stop_reason "manual"; a breached guardrail with stop_on_guardrail stops it with
    "guardrail"): the analysis window ends now and new exposures no longer count; the flag rule keeps serving its
    split until the experiment is concluded (which ships a variant) or the flag is edited.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Experiment,
    http: {:post, "/api/v1/environments/:env_id/experiments/:id/stop"},
    risk: :write,
    confirm: :production,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout-v2"},
        output: Experiment.example("stopped"),
        note: "stop"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, e} <- Ket.Experiments.stop(opts[:target].env_id, input.id, actor),
         do:
           {:ok, Experiment.render(e),
            %{status: ["running", "stopped"], stop_reason: [nil, "manual"]}}
  end
end

defmodule Ket.Ops.Experiments.Restart do
  @moduledoc "Op `experiments.restart` (05 §8.1, §16)."

  alias Ket.Ops.Experiments.Experiment

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Experiment

    OpenApiSpex.schema(%{
      title: "ExperimentsRestartInput",
      type: :object,
      properties: Experiment.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "experiments.restart",
    summary: "Restart an experiment",
    description: """
    Restarts a running or stopped experiment with its flag rule as it is now (stop, edit the rule with
    flags.update, then restart): the rule is frozen again and the analysis window starts over now. Warning:
    carry-over: units exposed before keep their bucket, so a changed split moves some of them between variants;
    their earlier exposures no longer count.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Experiment,
    http: {:post, "/api/v1/environments/:env_id/experiments/:id/restart"},
    risk: :write,
    confirm: :production,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout-v2"},
        output: Experiment.example("running"),
        note: "restart after a rule edit"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env = opts[:target].env_id

    with {:ok, old} <- Ket.Experiments.get(env, input.id),
         {:ok, e} <- Ket.Experiments.restart(env, input.id, actor),
         do:
           {:ok, Experiment.render(e),
            %{started_at: [old.started_at, e.started_at], frozen: [old.frozen, e.frozen]}}
  end
end

defmodule Ket.Ops.Experiments.Conclude do
  @moduledoc "Op `experiments.conclude` (05 §8.5, §16)."

  alias Ket.Ops.Experiments.Experiment
  alias Ket.Ops.Flags.EnvFlag
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Experiment

    OpenApiSpex.schema(%{
      title: "ExperimentsConcludeInput",
      type: :object,
      properties:
        Map.merge(Experiment.ref_properties(), %{
          variant: %Schema{type: :string, description: "the variant to ship"},
          apply_flag: %Schema{
            type: :boolean,
            description: "make the rule serve it to 100 % (default true)"
          },
          comment: %Schema{type: :string, maxLength: 2000}
        }),
      required: [:env_id, :id, :variant],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Experiments.Experiment
    alias Ket.Ops.Flags.EnvFlag

    OpenApiSpex.schema(%{
      title: "ExperimentsConcludeOutput",
      type: :object,
      properties: %{
        experiment: Experiment,
        flag: %Schema{
          allOf: [EnvFlag],
          nullable: true,
          description: "the flag state after shipping"
        }
      }
    })
  end

  use Ket.Op,
    name: "experiments.conclude",
    summary: "Conclude an experiment and ship a variant",
    description: """
    Concludes a running or stopped experiment: records the decision (variant, who, when, comment) and, unless
    apply_flag is false, updates the flag so the experiment's rule serves that variant to everyone it matches
    (a flags.update, audited; needs flags:write too). Results stay readable; the experiment is read-only afterwards.
    Shipping to the flag waits for a second member where the environment's require_approval lists flags:write.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/experiments/:id/conclude"},
    risk: :write,
    confirm: :production,
    approval: true,
    toolset: :experiments,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          id: "checkout-v2",
          variant: "on",
          apply_flag: false
        },
        output: %{experiment: Experiment.example("concluded"), flag: nil},
        note: "record the decision only"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    copts = [apply_flag: input.apply_flag != false, comment: input.comment]

    # shipping rewrites the flag's rule: the caller needs what flags.update needs (analysts and scripts granted
    # only experiments:write may record the decision with apply_flag: false)
    with :ok <- flag_write(actor, copts[:apply_flag], opts[:target]),
         {:ok, e, f} <-
           Ket.Experiments.conclude(opts[:target].env_id, input.id, input.variant, actor, copts),
         do:
           {:ok, %{experiment: Experiment.render(e), flag: f && EnvFlag.render(f)},
            %{status: [nil, "concluded"], decision: [nil, e.decision]}}
  end

  # shipping rewrites the flag's rule: it gates (and is decided) like flags.update; recording the decision alone
  # gates on experiments:write
  @impl true
  def approval_permission(input),
    do: if(input.apply_flag == false, do: "experiments:write", else: "flags:write")

  @impl true
  def approval_base(input, t) do
    with {:ok, e} <- Ket.Experiments.get(t.env_id, input.id),
         %{key: key} <- Ket.Repo.get(Ket.Flags.Flag, e.flag_id) do
      EnvFlag.approval_base(t.env_id, key)
    else
      _ -> nil
    end
  end

  defp flag_write(_actor, false, _target), do: :ok

  defp flag_write(actor, true, target) do
    if Ket.Authz.can?(actor, "flags:write", target),
      do: :ok,
      else:
        {:error,
         Ket.Error.new(:forbidden, "apply_flag needs flags:write", %{permission: "flags:write"})}
  end
end
