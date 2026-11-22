defmodule Ket.Ops.ConsentConfigs.Update do
  @moduledoc "Op `consent_configs.update` (06 §7): always needs a human approval for agents."

  alias Ket.Compliance.{Banner, Consent}
  alias Ket.Error
  alias Ket.Ops.ConsentConfigs.Config
  alias OpenApiSpex.Schema

  @modes ["opt_in", "opt_out", "cookieless"]

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.ConsentConfigs.Banner, as: BannerSchema

    OpenApiSpex.schema(%{
      title: "ConsentConfigsUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        mode: %Schema{type: :string, enum: ["auto", "opt_in", "opt_out", "cookieless"]},
        enforcement: %Schema{type: :string, enum: ["strict", "trust_sdk"]},
        region_overrides: %Schema{
          type: :object,
          additionalProperties: %Schema{type: :string, enum: ["opt_in", "opt_out", "cookieless"]},
          description:
            "replaces the env's overrides; keys are ISO 3166-1 alpha-2 (`GB`), ISO 3166-2 (`US-CA`) or `*`"
        },
        banner: BannerSchema.schema(true)
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "consent_configs.update",
    summary: "Change an environment's consent config",
    description: """
    Changes how the edge enforces consent: `mode` (auto by region is the default; opt_in, opt_out, cookieless),
    `region_overrides` (region → mode entries that replace the defaults for auto, e.g. GB → opt_out) and
    `enforcement` (strict re-checks every event; trust_sdk stores what the SDK sent) and `banner` (the cookie
    banner: layout, purposes, texts per locale, links, show_only_opt_in, policy_version, reprompt_days; replaced
    whole). Omitted fields are kept.
    Cookieless reduces but does not remove the need for consent; it never rewrites server-key (`ket_sk_`) events'
    identities. Under auto, server-key events without a per-event `consent` get analytics only (no region is known
    for a backend): send `consent` per event to grant marketing or personalization.
    """,
    permission: "compliance:admin",
    scope: :environment,
    input: Input,
    output: Ket.Ops.ConsentConfigs.Config,
    http: {:patch, "/api/v1/environments/:env_id/consent-config"},
    risk: :write,
    confirm: :always,
    toolset: :compliance,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", region_overrides: %{"GB" => "opt_out"}},
        output: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          mode: "auto",
          enforcement: "strict",
          region_overrides: %{"GB" => "opt_out"},
          region_map: %{"FR" => "opt_in", "GB" => "opt_out", "*" => "opt_out"}
        },
        note: "UK analytics opt-out under the DUAA exemption"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    # re-read under lock: `settings` is rewritten whole, a stale copy would revert a concurrent identity_update
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    o = Ket.Op.params(input)
    old = Consent.stored(env.settings)

    new =
      Enum.reduce(
        [
          mode: "mode",
          enforcement: "enforcement",
          region_overrides: "region_map",
          banner: "banner"
        ],
        old,
        fn
          {k, key}, acc -> if Map.has_key?(o, k), do: Map.put(acc, key, o[k]), else: acc
        end
      )

    with :ok <- regions(new["region_map"] || %{}),
         {:ok, banner} <- Banner.validate(new["banner"] || %{}),
         new = if(Map.has_key?(new, "banner"), do: Map.put(new, "banner", banner), else: new),
         {:ok, env} <-
           Ket.Tenancy.update_environment(env, %{
             settings: Map.put(env.settings || %{}, "consent", new)
           }) do
      Consent.changed(env.id)
      {:ok, Config.view(env), %{consent: [old, new]}}
    end
  end

  defp regions(map) do
    case Enum.reject(map, fn {k, v} ->
           (k == "*" or k =~ ~r/\A[A-Z]{2}(-[A-Z0-9]{1,3})?\z/) and v in @modes
         end) do
      [] ->
        :ok

      bad ->
        {:error,
         Error.new(:invalid_input, "invalid region overrides", %{
           errors:
             for(
               {k, _} <- bad,
               do: %{path: "/region_overrides/#{k}", message: "invalid region or mode"}
             )
         })}
    end
  end
end
