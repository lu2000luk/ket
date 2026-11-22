defmodule Ket.Ops.Policies.Results.Output do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "PolicyResults",
    type: :object,
    properties: %{
      policy_id: %Schema{type: :string},
      key: %Schema{type: :string},
      status: %Schema{type: :string, enum: ~w(draft learning active paused halted)},
      halt_reason: %Schema{
        type: :object,
        nullable: true,
        description:
          "{reason: manual | srm | guardrail | primary_metric, note?, breached?, srm?, at, experiment_id}"
      },
      halted: %Schema{type: :boolean, description: "policies.check: this check halted the policy"},
      experiment_id: %Schema{
        type: :string,
        nullable: true,
        description: "null before the first start"
      },
      experiment_status: %Schema{type: :string, nullable: true},
      started_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description:
          "the analysis window's start (each start, resume and share change restarts it)"
      },
      control: %Schema{
        type: :string,
        nullable: true,
        description: "the comparison arm: holdout, or explore without a holdout"
      },
      arms: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{arm: %Schema{type: :string}, share: %Schema{type: :number}}
        }
      },
      biased: %Schema{type: :boolean, description: "the serving model used observational data"},
      badge: %Schema{
        type: :string,
        nullable: true,
        description: "\"possibly biased (observational)\" when biased, else null"
      },
      readout: %Schema{
        type: :object,
        nullable: true,
        description:
          "experiments.readout of the latest analysis (verdict, summary, facts, banners)"
      },
      result: %Schema{
        type: :object,
        nullable: true,
        description:
          "the latest analysis: {computed_at, window_end, result} (05 §8.4 shape: srm, guardrails, metrics per " <>
            "arm vs the control, banners, vs_explore: the policy arm against the explore arm or null)"
      }
    }
  })

  @doc false
  def render(r, halted \\ false) do
    p = r.policy
    e = r.experiment

    %{
      policy_id: p.id,
      key: p.key,
      status: to_string(p.status),
      halt_reason: p.halt_reason,
      halted: halted,
      experiment_id: e && e.id,
      experiment_status: e && to_string(e.status),
      started_at: e && e.started_at,
      control: e && e.control_variant,
      arms: arms(e),
      biased: r.biased,
      badge: Ket.Policies.badge(r.biased),
      readout: r.readout,
      result:
        r.result &&
          %{
            computed_at: r.result.computed_at,
            window_end: r.result.window_end,
            result: r.result.result
          }
    }
  end

  defp arms(nil), do: []

  defp arms(e),
    do: for([a, w] <- (e.frozen && e.frozen["split"]) || [], do: %{arm: a, share: w / 100_000})

  @doc false
  def example(halted \\ false),
    do: %{
      policy_id: "pol_01h455vb4pex5vsknk084sn02q",
      key: "checkout",
      status: if(halted, do: "halted", else: "active"),
      halt_reason:
        if(halted,
          do: %{
            "reason" => "primary_metric",
            "breached" => [%{"metric" => "met_01h455vb4pex5vsknk084sn02q", "key" => "purchase"}],
            "experiment_id" => "exp_01h455vb4pex5vsknk084sn02q",
            "at" => "2026-03-09T10:17:00.000Z"
          }
        ),
      halted: halted,
      experiment_id: "exp_01h455vb4pex5vsknk084sn02q",
      experiment_status: "running",
      started_at: "2026-03-02T10:00:00.000Z",
      control: "holdout",
      arms: [
        %{arm: "holdout", share: 0.05},
        %{arm: "explore", share: 0.1},
        %{arm: "policy", share: 0.85}
      ],
      biased: false,
      badge: nil,
      readout: %{
        experiment_id: "exp_01h455vb4pex5vsknk084sn02q",
        key: "policy-checkout",
        verdict: if(halted, do: "guardrail_breached", else: "inconclusive"),
        summary: "Policy: Checkout personalization: ..."
      },
      result: %{
        computed_at: "2026-03-09T10:17:00.000Z",
        window_end: "2026-03-09T10:17:00.000Z",
        result: %{
          "control" => "holdout",
          "srm" => %{"p" => 0.52, "ok" => true},
          "metrics" => [],
          "vs_explore" => %{"control" => "explore", "metrics" => []}
        }
      }
    }
end

defmodule Ket.Ops.Policies.Results do
  @moduledoc "Op `policies.results` (05 §8.6.5, 07 §3)."

  alias Ket.Ops.Policies.Results.Output

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.Policy

    OpenApiSpex.schema(%{
      title: "PoliciesResultsInput",
      type: :object,
      properties: Policy.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "policies.results",
    summary: "Read a behavior policy's evaluation",
    description: """
    The policy's experiment (created by policies.start): random arms by the policy's bucket on its first candidate
    flag, holdout (the fallback), explore (uniform random variants) and policy (personalized), compared on the
    target distance (ket-policy-distance, lower is better) and the owner's metrics. Returns the latest analysis
    (policy and explore vs the holdout, plus vs_explore: policy vs explore), its readout, the arms and the
    "possibly biased (observational)" badge of the serving model. Hourly checks halt the policy on harm (SRM, a
    breached guardrail or the primary metric worse in the policy arm); policies.check runs one now.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/policies/:id/results"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout"},
        output: Output.example(),
        note: "an active policy"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Ket.Policies.results(opts[:target].env_id, input.id),
         do: {:ok, Output.render(r)}
  end
end

defmodule Ket.Ops.Policies.Check do
  @moduledoc "Op `policies.check` (05 §8.6.5) **[added]**."

  alias Ket.Ops.Policies.Results.Output

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.Policy

    OpenApiSpex.schema(%{
      title: "PoliciesCheckInput",
      type: :object,
      properties: Policy.ref_properties(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "policies.check",
    summary: "Check a behavior policy's guardrails now",
    description: """
    Analyzes a learning or active policy's experiment now (at most once a minute) and applies its guardrails, as
    the hourly check does: a sample ratio mismatch, a breached guardrail metric in the policy arm, or the policy
    arm worse than the comparison arm (holdout, else explore) on the primary metric (one-sided, sequential) halts
    the policy (every user gets the fallback; webhook policy.halted). Returns the new results; halted is true when
    this check halted it.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/policies/:id/check"},
    risk: :write,
    toolset: :experiments,
    long_running: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout"},
        output: Output.example(true),
        note: "harm in the policy arm halts it"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env_id

    with {:ok, c} <- Ket.Policies.check(env, input.id, force: false),
         {:ok, r} <- Ket.Policies.results(env, c.policy.id) do
      if c.halted,
        do: {:ok, Output.render(r, true), %{halted: [false, true]}},
        else: {:ok, Output.render(r)}
    end
  end
end
