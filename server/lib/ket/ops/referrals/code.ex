defmodule Ket.Ops.Referrals.Code do
  @moduledoc "Op `referrals.code` (05 §14.1): a user's stable referral code and share URL."

  alias Ket.Growth.{Redirects, Referrals}
  alias Ket.Ops.Offers.Grant
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReferralsCodeInput",
      type: :object,
      properties:
        Map.merge(Grant.user_properties(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          program: %Schema{type: :string, description: "`rfp_` id or key"}
        }),
      required: [:env_id, :program],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ReferralsCodeOutput",
      type: :object,
      properties: %{
        code: %Schema{type: :string, description: "8 Crockford base32 characters"},
        url: %Schema{
          type: :string,
          description: "the share link `<public URL>/r/<code>`, or `<referrals_base_url>/<code>`"
        },
        program: %Schema{type: :string},
        program_id: %Schema{type: :string},
        user_id: %Schema{type: :string},
        created: %Schema{type: :boolean, description: "true when this call created the code"}
      },
      required: [:code, :url, :program, :program_id, :user_id, :created]
    })
  end

  use Ket.Op,
    name: "referrals.code",
    summary: "A user's referral code",
    description: """
    Returns the user's (app_user_id, or user_id usr_...) code in a referral program, creating it on first use:
    8 random Crockford base32 characters, the same on every later call. url is the share link /r/<code> under
    KET_PUBLIC_URL, which redirects to the program's destination with ket_ref=<code>. SDKs'
    ket.referrals.code(program) run this Op for identified users.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/referral-programs/:program/codes"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          program: "friends",
          app_user_id: "u_42"
        },
        output: %{
          code: "7KQ2M9XA",
          url: "https://ket.example.com/r/7KQ2M9XA",
          program: "friends",
          program_id: "rfp_01h455vb4pex5vsknk084sn02q",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          created: true
        },
        note: "the user's share link"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, out} <- Referrals.code(opts[:target].env_id, input.program, Grant.user(input)) do
      out = %{out | url: Redirects.short_url(opts[:target].env.settings, :referral, out.code)}

      if out.created,
        do:
          {:ok, out,
           %{program: input.program, code: [nil, out.code], user_id: [nil, out.user_id]}},
        else: {:ok, out, :unchanged}
    end
  end
end
