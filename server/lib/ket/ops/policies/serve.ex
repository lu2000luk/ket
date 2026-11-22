defmodule Ket.Ops.Policies.UserRef do
  @moduledoc false
  alias OpenApiSpex.Schema

  @doc false
  def properties,
    do: %{
      user_id: %Schema{type: :string, description: "`usr_` id (merged ids resolve)"},
      app_user_id: %Schema{
        type: :string,
        description: "the app's user id (sets the bucketing unit too)"
      }
    }

  @doc false
  def of(input), do: %{user_id: input.user_id, app_user_id: input.app_user_id}

  @doc false
  def row,
    do: %Schema{
      type: :object,
      nullable: true,
      description: "the user's row of the last completed assignment run",
      properties: %{
        assignment: %Schema{type: :object, additionalProperties: %Schema{type: :string}},
        margin: %Schema{type: :number},
        sigma: %Schema{type: :number},
        cluster: %Schema{type: :integer},
        since: %Schema{type: :string, format: :"date-time"},
        changed: %Schema{type: :boolean},
        model_version: %Schema{type: :integer},
        at: %Schema{type: :string, format: :"date-time"}
      }
    }

  @doc false
  def row_example,
    do: %{
      assignment: %{"discount-banner" => "ten"},
      margin: 0.42,
      sigma: 0.11,
      cluster: 3,
      since: "2026-03-02T04:00:00.000Z",
      changed: false,
      model_version: 3,
      at: "2026-03-03T04:00:00.000Z"
    }
end

defmodule Ket.Ops.Policies.Assign do
  @moduledoc "Op `policies.assign` (05 §8.6.2, §16)."

  alias Ket.Ops.Policies.Policy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.Policy

    OpenApiSpex.schema(%{
      title: "PoliciesAssignInput",
      type: :object,
      properties:
        Map.merge(Policy.ref_properties(), %{
          mode: %Schema{
            type: :string,
            enum: ["full", "incremental"],
            default: "full",
            description: "incremental: only users whose vector changed since the last run"
          },
          wait: %Schema{
            type: :boolean,
            default: false,
            description: "run in the call and return its summary instead of queuing it"
          }
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "PoliciesAssignOutput",
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        queued: %Schema{type: :boolean},
        busy: %Schema{type: :boolean, description: "another run of this policy was in progress"},
        run: %Schema{
          type: :object,
          nullable: true,
          description: "with wait: the run's summary",
          properties: %{
            run_at: %Schema{type: :string, format: :"date-time"},
            mode: %Schema{type: :string},
            model: %Schema{type: :integer},
            scored: %Schema{type: :integer, description: "rows written (users scored)"},
            changed: %Schema{type: :integer, description: "users whose assignment changed"},
            written: %Schema{type: :integer, description: "User Store entries written"},
            skipped: %Schema{
              type: :integer,
              description:
                "users whose entry can never be written (User Store quota or invalid value)"
            },
            watermark: %Schema{type: :integer},
            decide: %Schema{
              type: :object,
              nullable: true,
              description:
                "with a policies.decide hook: batches, overridden, invalid (ignored overrides), failed (batches " <>
                  "where the hook failed on the last attempt: the model's choice stood)"
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "policies.assign",
    summary: "Assign a policy's variants to users now",
    description: """
    Scores every user's behavior vector with the policy's current model (one ClickHouse statement: linear
    scorers, min_margin_z, caps, hysteresis and min_dwell_days against the previous assignment) and writes the
    $policy.<key> User Store entry of the users whose assignment changed; their flags then serve it. Runs after
    each fit of an active policy and hourly for newly scored users; this runs one now. Queued by default,
    `wait: true` runs it in the call (long-running). Needs a fitted model in the space's current model version.
    """,
    permission: "experiments:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/policies/:id/assign"},
    risk: :write,
    toolset: :experiments,
    long_running: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout"},
        output: %{id: "pol_01h455vb4pex5vsknk084sn02q", queued: true, busy: false, run: nil},
        note: "queue a full run"
      },
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout", wait: true},
        output: %{
          id: "pol_01h455vb4pex5vsknk084sn02q",
          queued: false,
          busy: false,
          run: %{
            run_at: "2026-03-02T04:00:00.000Z",
            mode: "full",
            model: 3,
            scored: 120_400,
            changed: 8210,
            written: 8209,
            skipped: 1,
            watermark: 1_772_424_000_000_000
          }
        },
        note: "run in the call"
      }
    ]

  # ClickHouse and the User Store outside the transaction
  @impl true
  def prepare(_actor, %{wait: true} = input, opts) do
    with {:ok, r} <- assign(opts[:target].env_id, input),
         do: {:ok, Keyword.put(opts, :ran, r)}
  end

  def prepare(_actor, _input, opts), do: {:ok, opts}

  @impl true
  def run(_actor, %{wait: true} = input, opts) do
    ran =
      case opts[:ran] do
        nil -> assign(opts[:target].env_id, input)
        r -> {:ok, r}
      end

    with {:ok, r} <- ran, {:ok, p} <- Ket.Policies.get(opts[:target].env_id, input.id) do
      {:ok, render(p, r), %{assigned_model: [nil, p.assigned_model]}}
    end
  end

  def run(_actor, input, opts) do
    with {:ok, p} <- Ket.Policies.get(opts[:target].env_id, input.id) do
      :ok = Ket.Policies.enqueue_assign(p, mode(input))
      {:ok, %{id: p.id, queued: true, busy: false, run: nil}, %{queued: [nil, true]}}
    end
  end

  defp assign(env, input), do: Ket.Policies.assign(env, input.id, mode: mode(input))

  defp mode(%{mode: "incremental"}), do: :incremental
  defp mode(_), do: :full

  defp render(p, :busy), do: %{id: p.id, queued: false, busy: true, run: nil}

  defp render(p, r),
    do: %{
      id: p.id,
      queued: false,
      busy: false,
      run: %{
        run_at: DateTime.from_unix!(r.run_ms, :millisecond),
        mode: to_string(r.mode),
        model: r.model,
        scored: r.scored,
        changed: r.changed,
        written: r.written,
        skipped: r.skipped,
        watermark: r.watermark,
        decide: r[:decide]
      }
    }
end

defmodule Ket.Ops.Policies.Assignment do
  @moduledoc "Op `policies.assignment` (05 §8.6.2, §16)."

  alias Ket.Ops.Policies.{Policy, UserRef}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.{Policy, UserRef}

    OpenApiSpex.schema(%{
      title: "PoliciesAssignmentInput",
      type: :object,
      properties: Map.merge(Policy.ref_properties(), UserRef.properties()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.UserRef

    OpenApiSpex.schema(%{
      title: "PoliciesAssignmentOutput",
      type: :object,
      properties: %{
        policy_id: %Schema{type: :string},
        user_id: %Schema{type: :string},
        assignment: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: %Schema{type: :string},
          description:
            "{flag: variant} from $policy.<key>; null: none stored (the rule's fallback)"
        },
        model_version: %Schema{type: :integer, nullable: true},
        assigned_at: %Schema{type: :string, format: :"date-time", nullable: true},
        row: UserRef.row()
      }
    })
  end

  use Ket.Op,
    name: "policies.assignment",
    summary: "A user's policy assignment",
    description: """
    Returns the variants the policy assigned a user (user_id or app_user_id): the stored $policy.<key> entry
    ({flag: variant}, the model version and when it was written; null when none, so the flags serve the policy
    rule's fallback) and the user's row of the last assignment run: margin over control, its uncertainty sigma,
    cluster, since (when the current assignment began) and whether that run changed it.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/policies/:id/assignment"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout", app_user_id: "u_42"},
        output: %{
          policy_id: "pol_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          assignment: %{"discount-banner" => "ten"},
          model_version: 3,
          assigned_at: "2026-03-02T04:00:00.000Z",
          row: UserRef.row_example()
        },
        note: "what u_42 is assigned"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do: Ket.Policies.assignment(opts[:target].env_id, input.id, UserRef.of(input))
end

defmodule Ket.Ops.Policies.Explain do
  @moduledoc "Op `policies.explain` (05 §8.6, §16)."

  alias Ket.Ops.Policies.{Policy, UserRef}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.{Policy, UserRef}

    OpenApiSpex.schema(%{
      title: "PoliciesExplainInput",
      type: :object,
      properties: Map.merge(Policy.ref_properties(), UserRef.properties()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.UserRef

    @assignment %Schema{type: :object, additionalProperties: %Schema{type: :string}}

    OpenApiSpex.schema(%{
      title: "PoliciesExplainOutput",
      type: :object,
      properties: %{
        policy_id: %Schema{type: :string},
        key: %Schema{type: :string},
        status: %Schema{type: :string},
        user_id: %Schema{type: :string},
        assignment: %Schema{@assignment | nullable: true},
        model_version: %Schema{
          type: :integer,
          nullable: true,
          description: "of the stored assignment"
        },
        current_model: %Schema{type: :integer, nullable: true},
        assigned_model: %Schema{type: :integer, nullable: true},
        biased: %Schema{type: :boolean, description: "possibly biased (observational) model"},
        badge: %Schema{
          type: :string,
          nullable: true,
          description: "\"possibly biased (observational)\" when biased, else null"
        },
        reason: %Schema{
          type: :string,
          enum: ~w(policy explore holdout learning excluded halted paused draft not_served)
        },
        arm: %Schema{
          type: :string,
          nullable: true,
          enum: ["holdout", "explore", "exploit"],
          description: "the bucket arm of app_user_id (bucket_by user)"
        },
        served: %Schema{
          type: :object,
          description:
            "per candidate flag as served now: {variant, reason, reason_detail, rule_id, policy_model}",
          additionalProperties: %Schema{type: :object}
        },
        vector: %Schema{
          type: :object,
          nullable: true,
          properties: %{
            cluster: %Schema{type: :integer},
            model_version: %Schema{type: :integer},
            window_end: %Schema{type: :string, format: :date}
          }
        },
        scores: %Schema{
          type: :array,
          description: "every scorer on the user's vector, best margin first",
          items: %Schema{
            type: :object,
            properties: %{
              assignment: @assignment,
              key: %Schema{type: :string},
              margin: %Schema{type: :number, description: "gain over control"},
              sigma: %Schema{type: :number},
              passes: %Schema{
                type: :boolean,
                description: "margin > 0 and > min_margin_z * sigma"
              }
            }
          }
        },
        choice: %Schema{
          @assignment
          | nullable: true,
            description: "the model's pick now; null = control"
        },
        row: UserRef.row()
      }
    })
  end

  use Ket.Op,
    name: "policies.explain",
    summary: "Explain a user's policy decision",
    description: """
    Explains what a policy does for one user (user_id or app_user_id): reason (policy: served their assignment;
    explore; holdout; learning: no assignment yet or the model is not ready or too old; excluded; halted;
    paused; draft; not_served: no candidate flag has this policy's rule), the bucket arm, each candidate flag as
    served now, the stored assignment and model version, the user's cluster and every scorer's margin over
    control with its uncertainty on the user's vector (best first, which pass min_margin_z), the model's choice
    now and biased (the "possibly biased (observational)" badge).
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/policies/:id/explain"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout", app_user_id: "u_42"},
        output: %{
          policy_id: "pol_01h455vb4pex5vsknk084sn02q",
          key: "checkout",
          status: "active",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          assignment: %{"discount-banner" => "ten"},
          model_version: 3,
          current_model: 3,
          assigned_model: 3,
          biased: false,
          badge: nil,
          reason: "policy",
          arm: "exploit",
          served: %{
            "discount-banner" => %{
              "variant" => "ten",
              "reason" => "TARGETING_MATCH",
              "reason_detail" => "POLICY",
              "rule_id" => "r3",
              "policy_model" => 3
            }
          },
          vector: %{cluster: 3, model_version: 2, window_end: "2026-03-02"},
          scores: [
            %{
              assignment: %{"discount-banner" => "ten"},
              key: "ten",
              margin: 0.42,
              sigma: 0.11,
              passes: true
            }
          ],
          choice: %{"discount-banner" => "ten"},
          row: UserRef.row_example()
        },
        note: "why u_42 sees the ten discount"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do: Ket.Policies.explain(opts[:target].env_id, input.id, UserRef.of(input))
end

defmodule Ket.Ops.Policies.Preview do
  @moduledoc "Op `policies.preview` (05 §8.6, §16)."

  alias Ket.Ops.Policies.Policy
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Policies.Policy

    OpenApiSpex.schema(%{
      title: "PoliciesPreviewInput",
      type: :object,
      properties:
        Map.merge(Policy.ref_properties(), %{
          sample: %Schema{type: :integer, minimum: 1, maximum: 1000, default: 200},
          min_margin_z: %Schema{
            type: :number,
            minimum: 0,
            maximum: 10,
            description: "try another margin threshold"
          }
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "PoliciesPreviewOutput",
      type: :object,
      properties: %{
        policy_id: %Schema{type: :string},
        model_version: %Schema{type: :integer},
        biased: %Schema{type: :boolean},
        sample: %Schema{type: :integer},
        arms: %Schema{
          type: :object,
          properties: %{
            holdout: %Schema{type: :number},
            explore: %Schema{type: :number},
            exploit: %Schema{type: :number}
          }
        },
        personalized: %Schema{
          type: :number,
          description: "share of the sample served a non-control assignment"
        },
        assignments: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              assignment: %Schema{type: :object, additionalProperties: %Schema{type: :string}},
              share: %Schema{type: :number}
            }
          }
        },
        variants: %Schema{
          type: :object,
          description: "{flag: {variant: share}} over the sample (control included)",
          additionalProperties: %Schema{
            type: :object,
            additionalProperties: %Schema{type: :number}
          }
        },
        margin: %Schema{
          type: :object,
          properties: %{
            mean: %Schema{type: :number, nullable: true},
            p50: %Schema{type: :number, nullable: true},
            p90: %Schema{type: :number, nullable: true}
          }
        },
        caps: %Schema{
          type: :object,
          description: "{flag.variant: {cap, wanted, served}} shares",
          additionalProperties: %Schema{type: :object}
        }
      }
    })
  end

  use Ket.Op,
    name: "policies.preview",
    summary: "Preview a policy's assignments on a sample",
    description: """
    Dry run of the policy's current model on a deterministic sample of users' behavior vectors (default 200, up
    to 1000): the explore/holdout/exploit shares of the definition, the share that would be personalized, the
    assignment and per-variant shares, the margin over control (mean, p50, p90), and per capped variant the
    share it would get without and with its cap. min_margin_z tries another threshold. Nothing is written.
    """,
    permission: "experiments:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/policies/:id/preview"},
    risk: :read,
    toolset: :experiments,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "checkout", sample: 500},
        output: %{
          policy_id: "pol_01h455vb4pex5vsknk084sn02q",
          model_version: 3,
          biased: false,
          sample: 500,
          arms: %{holdout: 0.05, explore: 0.1, exploit: 0.85},
          personalized: 0.31,
          assignments: [%{assignment: %{"discount-banner" => "ten"}, share: 0.31}],
          variants: %{"discount-banner" => %{"off" => 0.69, "ten" => 0.31}},
          margin: %{mean: 0.38, p50: 0.33, p90: 0.71},
          caps: %{}
        },
        note: "what the policy would do"
      }
    ]

  @impl true
  def run(_actor, input, opts),
    do:
      Ket.Policies.preview(opts[:target].env_id, input.id,
        sample: input.sample,
        min_margin_z: input.min_margin_z
      )
end
