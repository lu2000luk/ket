defmodule Ket.Ops.Offers.GrantOffer do
  @moduledoc """
  Op `offers.grant` (05 §11.7, §10.3): grants a user an offer. The User Store write runs in `prepare/3`, before
  the audit transaction (as `flags.set_user_override`); scripts' bridge op `offers.grant` runs this Op.
  """

  alias Ket.Growth.Offers
  alias Ket.Ops.Offers.Grant
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersGrantInput",
      type: :object,
      properties:
        Map.merge(Grant.user_properties(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          key: %Schema{type: :string, description: "the offer key"},
          value: %Schema{
            description:
              "a number (percent_off, amount_off_micros, trial_days) or an object (custom)"
          },
          ttl_ms: %Schema{
            type: :integer,
            minimum: 1,
            description: "expiry (default: the offer's default_ttl_ms)"
          },
          replace: %Schema{
            type: :boolean,
            description: "overwrite an active grant (default false: kept)"
          },
          idem: %Schema{
            type: :string,
            maxLength: 200,
            description:
              "retry key: grants with the same idem write once (scripts send one per call)"
          }
        }),
      required: [:env_id, :key, :value],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "OffersGrantOutput",
      type: :object,
      properties: %{
        status: %Schema{type: :string, enum: ~w(granted exists ineligible)},
        user_id: %Schema{type: :string},
        key: %Schema{type: :string},
        grant: %Schema{allOf: [Grant], nullable: true, description: "the stored (or kept) grant"}
      },
      required: [:status, :user_id, :key]
    })
  end

  use Ket.Op,
    name: "offers.grant",
    summary: "Grant a user an offer",
    description: """
    Grants offer `key` to one user (app_user_id, or user_id usr_...) of this environment with `value`, stored in
    the user's User Store at `$offer.<key>`. The value is checked against the offer's kind and min/max; ttl_ms
    (else default_ttl_ms) sets the expiry. status: granted; exists (an active grant is kept unless replace);
    ineligible (the eligible expression is false or max_active_per_user is reached). Emits $offer_granted when
    the user has an app user id. Archived offers cannot be granted. Read grants with offers.list_active or the
    flag context user.offers; redeem with offers.redeem.
    """,
    permission: "offers:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/offers/:key/grants"},
    risk: :write,
    toolset: :offers,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "winback",
          app_user_id: "u_42",
          value: 20
        },
        output: %{
          status: "granted",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          key: "winback",
          grant: Grant.example()
        },
        note: "20% off for a week (the offer's default TTL)"
      }
    ]

  @impl true
  def prepare(actor, input, opts),
    do: with({:ok, w} <- write(actor, input, opts), do: {:ok, Keyword.put(opts, :written, w)})

  @impl true
  def run(actor, input, opts) do
    with {:ok, out} <- written(actor, input, opts) do
      if out.status == "granted" do
        Grant.sync_after_commit(actor, opts[:target].env_id, out.user_id)
        {:ok, out, %{key: input.key, user_id: [nil, out.user_id], value: [nil, input.value]}}
      else
        {:ok, out, :unchanged}
      end
    end
  end

  defp written(actor, input, opts) do
    case Keyword.fetch(opts, :written) do
      {:ok, w} -> {:ok, w}
      :error -> write(actor, input, opts)
    end
  end

  defp write(actor, input, opts) do
    t = opts[:target]

    Offers.grant(t.env_id, t.project_id, Grant.user(input), input.key, input.value,
      ttl_ms: input.ttl_ms,
      replace: input.replace == true,
      source: Grant.source(actor),
      idem: input.idem,
      timeout: opts[:timeout]
    )
  end
end
