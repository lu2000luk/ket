defmodule Ket.Ops.Users.LinkedGet do
  @moduledoc "Op `users.linked_get` (02 §8.6, OD-31): read-only profile of a user in the linked environment."

  alias Ket.Error
  alias Ket.Users.Links
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersLinkedGetInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "The linking environment (`env_...`)"},
        kind: %Schema{type: :string, enum: ["anonymous", "app_user"]},
        distinct_id: %Schema{type: :string, minLength: 1, maxLength: 200}
      },
      required: [:env_id, :kind, :distinct_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "UsersLinkedProfile",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "The linked environment read from"},
        user_id: %Schema{
          type: :string,
          description: "Canonical user id in the linked environment"
        },
        properties: %Schema{type: :object, additionalProperties: true},
        kv: %Schema{type: :array, items: Ket.Ops.Users.KvEntry}
      }
    })
  end

  use Ket.Op,
    name: "users.linked_get",
    summary: "Read a user's profile from the linked environment",
    description: """
    For an environment linked read-only to another environment of the project (for example staging linked to
    production), reads the same person there: give the anonymous id or app user id as `distinct_id` and its `kind`.
    Returns the linked environment's canonical user id, user properties and User Store entries (reserved `$` keys
    excluded). Nothing is written. Fails with not_found when the environment has no link. Needs `users:read` on
    both environments; without pii:read, values of PII-tagged properties are "[pii]".
    """,
    permission: "users:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/users/linked/:kind/:distinct_id"},
    risk: :read,
    toolset: :users,
    pii_output: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", kind: "app_user", distinct_id: "42"},
        output: %{
          env_id: "env_01h455vb4pex5vsknk084sn02r",
          user_id: "usr_01h455vb4pex5vsknk084sn02q",
          properties: %{"plan" => "pro"},
          kv: [%{key: "onboarded", value: true, version: 1, expires_at: nil}]
        },
        note: "staging reads the production profile of app user 42"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    link = target.env.identity_link_env_id

    # an env-restricted actor must reach the linked env too (it reads that env's end users)
    if link && !Ket.Authz.can?(actor, "users:read", %{target | env_id: link}) do
      {:error, Error.new(:forbidden, "missing permission users:read on the linked environment")}
    else
      with {:ok, p} <-
             Links.profile(
               target.env_id,
               String.to_existing_atom(input.kind),
               input.distinct_id,
               opts
             ),
           do: {:ok, %{p | properties: mask(p.properties, opts[:mask_pii])}}
    end
  end

  # OD-26: PII-tagged values masked, the property's type kept
  defp mask(props, nil), do: props

  defp mask(props, keys),
    do: Map.new(props, fn {k, v} -> {k, if(k in keys, do: %{v | value: "[pii]"}, else: v)} end)
end
