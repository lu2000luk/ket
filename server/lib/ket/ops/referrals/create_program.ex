defmodule Ket.Ops.Referrals.CreateProgram do
  @moduledoc "Op `referrals.create_program` (05 §14.1)."

  alias Ket.Growth.Referrals
  alias Ket.Ops.Referrals.Program
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReferralsCreateProgramInput",
      type: :object,
      properties:
        Map.merge(Program.properties(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          key: %Schema{type: :string, pattern: "^[a-z][a-z0-9_-]{0,63}$"}
        }),
      required: [:env_id, :key, :destination_url, :conversion_event],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "referrals.create_program",
    summary: "Create a referral program",
    description: """
    Creates a referral program in this environment. Users get a stable code each (referrals.code); the share
    link /r/<code> redirects (302) to destination_url with ket_ref=<code> and records $referral_click. A
    referred user (whose events carry ket_ref) who sends conversion_event within rules.window_days converts:
    every 10 minutes Ket checks self-referral (same merged user), same device (block_same_device) and
    max_rewards_per_referrer, then emits $referral_converted for the converted ones. Rewards are the app's: an
    events.trigger:$referral_converted script hook or a journey. status paused stops the redirect and checks.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Program,
    http: {:post, "/api/v1/environments/:env_id/referral-programs"},
    risk: :write,
    toolset: :messaging,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "friends",
          name: "Invite a friend",
          destination_url: "https://example.com/signup",
          conversion_event: "subscription_started",
          rules: %{max_rewards_per_referrer: 10}
        },
        output: Program.example(),
        note: "a subscription is a conversion; at most 10 rewards per referrer"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.delete(:env_id)

    with {:ok, p} <- Referrals.create(opts[:target].env_id, attrs), do: {:ok, Referrals.render(p)}
  end
end
