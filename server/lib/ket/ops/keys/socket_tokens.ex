defmodule Ket.Ops.SocketTokens.Create do
  @moduledoc """
  Op `socket_tokens.create` (08 §2.7, R-3): exchanges the calling API credential (`sk`, `pat`, `sat`, or a member
  session) for the 1 h token of the realtime socket, so app servers join the same channels as the dashboard.
  """
  alias Ket.{Actor, Error, Keys}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SocketTokensCreateInput",
      type: :object,
      properties: %{
        env_id: %Schema{
          type: :string,
          description: "Environment id (`env_...`) the caller can read"
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SocketTokensCreateOutput",
      type: :object,
      properties: %{
        token: %Schema{
          type: :string,
          description: "pass as `params: {token}` when connecting to `/socket`; shown once"
        },
        expires_at: %Schema{type: :string, format: :"date-time"},
        url: %Schema{type: :string, description: "the socket path, `/socket`"}
      },
      required: [:token, :expires_at, :url]
    })
  end

  use Ket.Op,
    name: "socket_tokens.create",
    summary: "Exchange a credential for a realtime socket token",
    description: """
    Returns a token valid for one hour for the realtime socket (`/socket`): connect with `params: {token}` and join
    the same channels the dashboard uses (env invalidation, live tails, deploys, jobs, query progress). Channel
    authorization uses the calling credential's permissions, checked again on connect, so a revoked key stops
    working there too. Any API credential (sk, pat, sat) or dashboard session may call it.
    """,
    permission: "projects:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/socket_tokens"},
    risk: :write,
    toolset: :keys,
    # the token is a credential: never stored for an Idempotency-Key replay, never shown to a model
    secret_output: true,
    exposure: [:rest],
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          token: "SFMyNTY.g2gDdAAAAAFtAAAAAWttAAAAH2tleV8wMWg0NTV2YjRwZXg1dnNrbmswODRzbjAycQ.sig",
          expires_at: "2026-03-01T11:00:00Z",
          url: "/socket"
        },
        note: "an sk asks for a socket token for its environment"
      }
    ]

  @impl true
  def run(actor, _input, _opts) do
    case claims(actor) do
      nil ->
        {:error, Error.new(:forbidden, "socket tokens are for API keys and members")}

      claims ->
        {token, expires_at} = Keys.socket_token(claims)
        {:ok, %{token: token, expires_at: expires_at, url: "/socket"}}
    end
  end

  defp claims(%Actor{key_id: id}) when is_binary(id), do: %{"k" => id}
  defp claims(%Actor{kind: :member, id: id}) when is_binary(id), do: %{"m" => id}
  defp claims(_actor), do: nil
end
