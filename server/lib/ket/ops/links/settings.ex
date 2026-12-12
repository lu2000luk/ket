defmodule Ket.Ops.Links.Settings do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "LinkSettings",
    type: :object,
    properties: %{
      links_base_url: %Schema{
        type: :string,
        nullable: true,
        description: "short links show as `<base>/<slug>`; null: Ket's `/l/<slug>`"
      },
      referrals_base_url: %Schema{
        type: :string,
        nullable: true,
        description: "referral links show as `<base>/<code>`; null: Ket's `/r/<code>`"
      }
    },
    required: [:links_base_url, :referrals_base_url]
  })

  @doc false
  def example(over \\ %{}),
    do: Map.merge(%{links_base_url: nil, referrals_base_url: nil}, over)

  @doc false
  def env_input, do: %Schema{type: :string, description: "Environment id (`env_...`)"}
end

defmodule Ket.Ops.Links.SettingsGet do
  @moduledoc "Op `links.settings_get` (05 §14.2)."

  alias Ket.Growth.Redirects
  alias Ket.Ops.Links.Settings

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LinksSettingsGetInput",
      type: :object,
      properties: %{env_id: Settings.env_input()},
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "links.settings_get",
    summary: "Get the short link base URLs",
    description: """
    The base URLs this environment's short links and referral links are shown under when you host the redirector
    yourself (links_base_url, referrals_base_url; null: Ket's own /l/<slug> and /r/<code> under its public URL).
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:get, "/api/v1/environments/:env_id/link-settings"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: Settings.example(%{links_base_url: "https://go.example.com"}),
        note: "short links on your own domain"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, Redirects.settings(opts[:target].env.settings)}
end

defmodule Ket.Ops.Links.SettingsUpdate do
  @moduledoc "Op `links.settings_update` (05 §14.2)."

  alias Ket.Growth.Redirects
  alias Ket.Ops.Links.Settings
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LinksSettingsUpdateInput",
      type: :object,
      properties: %{
        env_id: Settings.env_input(),
        links_base_url: %Schema{
          type: :string,
          nullable: true,
          maxLength: 512,
          description: "an http(s) URL without query or fragment; null or \"\" clears it"
        },
        referrals_base_url: %Schema{type: :string, nullable: true, maxLength: 512}
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "links.settings_update",
    summary: "Set the short link base URLs",
    description: """
    Sets the base URLs this environment's short links (links_base_url: <base>/<slug>) and referral links
    (referrals_base_url: <base>/<code>) are shown under, for a redirector you host that calls redirects.resolve
    (e.g. https://go.example.com). null or "" goes back to Ket's /l and /r; omitted fields are kept. Only the URLs
    Ket shows change: Ket's own /l and /r keep working.
    """,
    permission: "messaging:write",
    scope: :environment,
    input: Input,
    output: Settings,
    http: {:patch, "/api/v1/environments/:env_id/link-settings"},
    risk: :write,
    toolset: :messaging,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          links_base_url: "https://go.example.com"
        },
        output: Settings.example(%{links_base_url: "https://go.example.com"}),
        note: "show short links under your own domain"
      }
    ]

  @fields [:links_base_url, :referrals_base_url]

  @impl true
  def run(_actor, input, opts) do
    # re-read under lock: `settings` is rewritten whole
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    given = Map.merge(Map.take(Ket.Op.params(input), @fields), Ket.Op.nulls(opts, @fields))
    old = Redirects.settings(env.settings)

    with {:ok, settings} <- put(env.settings || %{}, Enum.to_list(given)),
         {:ok, env} <- Ket.Tenancy.update_environment(env, %{settings: settings}) do
      new = Redirects.settings(env.settings)
      {:ok, new, for({k, v} <- new, old[k] != v, into: %{}, do: {k, [old[k], v]})}
    end
  end

  defp put(s, []), do: {:ok, s}

  defp put(s, [{k, v} | rest]) do
    case Redirects.base(v) do
      {:ok, nil} -> put(Map.delete(s, Atom.to_string(k)), rest)
      {:ok, base} -> put(Map.put(s, Atom.to_string(k), base), rest)
      {:error, _} = e -> e
    end
  end
end
