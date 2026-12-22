defmodule Ket.Ops.Dsr.Create do
  @moduledoc """
  Op `dsr.create` (06 §5.6.1, §7): a data subject request. Always needs a human approval for agents (an erasure
  cannot be undone). A rectify request writes its profile `$set` here (the `users.set_properties` path) and is
  complete at once. The audit row names the type and subject kind, never the subject's id.
  """

  alias Ket.Compliance.{DSR, Jurisdictions}
  alias Ket.Error
  alias Ket.Ops.Dsr.Item
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DsrCreateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        type: %Schema{type: :string, enum: DSR.types()},
        subject: %Schema{
          type: :object,
          description: "exactly one identifier of the person",
          properties: %{
            app_user_id: %Schema{type: :string, maxLength: 512},
            anonymous_id: %Schema{type: :string, maxLength: 512},
            user_id: %Schema{type: :string, description: "`usr_` id"},
            email: %Schema{
              type: :string,
              maxLength: 512,
              description: "matched against the $email property"
            }
          },
          additionalProperties: false
        },
        reference: %Schema{type: :string, maxLength: 200, description: "your ticket id"},
        deadline_at: %Schema{
          type: :string,
          format: :"date-time",
          description:
            "default: the jurisdiction's time for the type (gdpr 30 days, ccpa and us_state 45, lgpd 15; the two " <>
              "opt-outs 15 business days, an appeal 45 days)"
        },
        jurisdiction: %Schema{
          type: :string,
          enum: Jurisdictions.names(),
          description: "whose law applies; sets the deadline; default gdpr"
        },
        region: %Schema{
          type: :string,
          enum: DSR.regions(),
          description: "older name of jurisdiction, which wins"
        },
        options: %Schema{
          type: :object,
          properties: %{
            retain_consent_proof: %Schema{type: :boolean, description: "default true (OD-22)"},
            include_derived: %Schema{type: :boolean, description: "default true"}
          },
          additionalProperties: false
        },
        rectify: %Schema{
          type: :object,
          description: "type rectify only: the profile properties to set",
          properties: %{set: %Schema{type: :object, additionalProperties: true}},
          required: [:set],
          additionalProperties: false
        }
      },
      required: [:env_id, :type, :subject],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "dsr.create",
    summary: "Create a data subject request",
    description: """
    Files a data subject request (GDPR/CCPA/LGPD) for one person, named by exactly one of subject.app_user_id,
    anonymous_id, user_id (usr_) or email. type: access (an export zip of everything stored about them, see
    dsr.download), erase (deletes their events, profile, sessions, crashes, feedback, AI requests and bodies,
    script invocations, User Store, computed values, cohort memberships and objects across every store, and blocks
    late data from before the request), object or restrict (drops their new data until dsr.cancel withdraws it),
    rectify (sets rectify.set on their profile; app_user_id or anonymous_id only), opt_out_sale (records marketing
    consent denied; no marketing messages, audiences or ad exports), limit_sensitive (sensitive properties are erased
    and dropped from now on), appeal or manual (members work it: dsr.update_status). The work runs in the background:
    poll dsr.get or subscribe to the dsr.* webhooks. An open request of the same type for the same person is
    returned instead of a new one. Agents need a human confirmation.
    """,
    permission: "dsr:write",
    scope: :environment,
    input: Input,
    output: Item,
    http: {:post, "/api/v1/environments/:env_id/dsr"},
    risk: :destructive,
    confirm: :always,
    toolset: :compliance,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          type: "erase",
          subject: %{app_user_id: "u_123"},
          reference: "ZD-4411"
        },
        output: Item.example(%{status: "received", tasks: []}),
        note: "erase everything about app user u_123"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = %{
      type: input.type,
      subject: input.subject,
      reference: input.reference,
      deadline_at: input.deadline_at,
      region: input.region,
      jurisdiction: input.jurisdiction,
      options: input.options
    }

    with :ok <- check_rectify(input),
         {:ok, r, how} <- DSR.create(opts[:target].env, attrs, actor),
         :ok <- rectify(r, how, input) do
      {:ok, Item.view(r, opts),
       %{dsr_id: [nil, r.id], type: [nil, r.type], subject_kind: [nil, r.subject_kind]}}
    end
  end

  defp check_rectify(%{type: "rectify"} = input) do
    case get(input.rectify, :set) do
      %{} = set when map_size(set) > 0 ->
        :ok

      _ ->
        {:error,
         Error.new(:invalid_input, "rectify needs rectify.set with at least one property")}
    end
  end

  defp check_rectify(_input), do: :ok

  defp rectify(%{type: "rectify"} = r, :created, input) do
    key = r.subject_kind

    event = %{
      "event" => "$set",
      key => get(input.subject, key),
      "set" => get(input.rectify, :set)
    }

    with {:ok, _} <- Ket.Ingest.append_server(r.env_id, [event]), do: :ok
  end

  defp rectify(_r, _how, _input), do: :ok

  # cast nested objects keep atom keys for declared properties; accept either
  defp get(nil, _key), do: nil
  defp get(map, key) when is_atom(key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp get(map, key) when is_binary(key),
    do: Map.get(map, key) || Map.get(map, String.to_existing_atom(key))
end
