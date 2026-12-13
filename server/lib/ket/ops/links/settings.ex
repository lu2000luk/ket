defmodule Ket.Ops.Links.Filters do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  @ua "user-agent entries: a case-insensitive substring, or /regex/ (case-insensitive)"
  @ip "IPv4 or IPv6 addresses and CIDRs (10.0.0.0/8, 2001:db8::/32)"
  @presets "preset ids (links.filter_presets), followed by reference"

  OpenApiSpex.schema(%{
    title: "LinkClickFilters",
    type: :object,
    description:
      "which visits count as clicks: a visit matching an allow entry counts, else one matching a block entry is filtered",
    properties: %{
      ua_block: %Schema{type: :array, items: %Schema{type: :string}, description: @ua},
      ua_allow: %Schema{type: :array, items: %Schema{type: :string}, description: @ua},
      ip_block: %Schema{type: :array, items: %Schema{type: :string}, description: @ip},
      ip_allow: %Schema{type: :array, items: %Schema{type: :string}, description: @ip},
      presets_block: %Schema{type: :array, items: %Schema{type: :string}, description: @presets},
      presets_allow: %Schema{type: :array, items: %Schema{type: :string}, description: @presets}
    },
    required: [:ua_block, :ua_allow, :ip_block, :ip_allow, :presets_block, :presets_allow]
  })

  @doc "The input form: every list optional, at most 200 entries of at most 256 bytes."
  def input(description) do
    desc = %{
      ua_block:
        "User-agent entries whose visits are not counted: a case-insensitive substring or /regex/",
      ua_allow:
        "User-agent entries whose visits are always counted, even when a block entry matches",
      ip_block: "IPs or CIDRs (v4 or v6) whose visits are not counted",
      ip_allow:
        "IPs or CIDRs (v4 or v6) whose visits are always counted, even when a block entry matches",
      presets_block: "Preset ids (links.filter_presets) whose user agents are not counted",
      presets_allow: "Preset ids (links.filter_presets) whose user agents are always counted"
    }

    list = %Schema{
      type: :array,
      maxItems: 200,
      items: %Schema{type: :string, minLength: 1, maxLength: 256}
    }

    %Schema{
      type: :object,
      description: description,
      properties:
        Map.new(
          ~w(ua_block ua_allow ip_block ip_allow presets_block presets_allow)a,
          &{&1, %{list | description: desc[&1]}}
        ),
      additionalProperties: false
    }
  end

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          ua_block: [],
          ua_allow: [],
          ip_block: [],
          ip_allow: [],
          presets_block: [],
          presets_allow: []
        },
        over
      )
end

defmodule Ket.Ops.Links.Settings do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Links.Filters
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
      },
      filters: Filters
    },
    required: [:links_base_url, :referrals_base_url, :filters]
  })

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(%{links_base_url: nil, referrals_base_url: nil, filters: Filters.example()}, over)

  @doc false
  def env_input, do: %Schema{type: :string, description: "Environment id (`env_...`)"}
end

defmodule Ket.Ops.Links.SettingsGet do
  @moduledoc "Op `links.settings_get` (05 §14.2)."

  alias Ket.Growth.Redirects
  alias Ket.Ops.Links.{Filters, Settings}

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
    summary: "Get the short link base URLs and click filters",
    description: """
    The base URLs this environment's short links and referral links are shown under when you host the redirector
    yourself (links_base_url, referrals_base_url; null: Ket's own /l/<slug> and /r/<code> under its public URL),
    and the click filters deciding which visits count as clicks (filters: UA, IP and preset allow- and blocklists).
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
        output:
          Settings.example(%{
            links_base_url: "https://go.example.com",
            filters:
              Filters.example(%{presets_block: ["ai_crawlers"], ip_allow: ["198.51.100.0/24"]})
          }),
        note: "short links on your own domain, AI crawlers not counted except from the office"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, Redirects.settings(opts[:target].env.settings)}
end

defmodule Ket.Ops.Links.SettingsUpdate do
  @moduledoc "Op `links.settings_update` (05 §14.2)."

  alias Ket.Growth.{ClickFilters, Redirects}
  alias Ket.Ops.Links.{Filters, Settings}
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
        referrals_base_url: %Schema{
          type: :string,
          nullable: true,
          maxLength: 512,
          description:
            "Base URL for referral links (`<base>/<code>`); an http(s) URL without query or fragment, null or \"\" clears it"
        },
        filters:
          Filters.input(
            "the click filter lists to replace; omitted lists are kept, [] empties one"
          )
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "links.settings_update",
    summary: "Set the short link base URLs and click filters",
    description: """
    Sets the base URLs this environment's short links (links_base_url: <base>/<slug>) and referral links
    (referrals_base_url: <base>/<code>) are shown under, for a redirector you host that calls redirects.resolve
    (e.g. https://go.example.com). null or "" goes back to Ket's /l and /r; omitted fields are kept. Only the URLs
    Ket shows change: Ket's own /l and /r keep working. filters replaces the given click filter lists (ua_*:
    substrings or /regex/, ip_*: IPs and CIDRs, presets_*: links.filter_presets ids): a visit matching an allow
    entry counts, else one matching a block entry still redirects but is recorded as $link_click_filtered or
    $referral_click_filtered instead of a click.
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
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          filters: %{presets_block: ["search_engines", "ai_crawlers"], ua_block: ["/^curl\\//"]}
        },
        output:
          Settings.example(%{
            filters:
              Filters.example(%{
                presets_block: ["search_engines", "ai_crawlers"],
                ua_block: ["/^curl\\//"]
              })
          }),
        note: "stop counting search engines, AI crawlers and curl"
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
         {:ok, settings} <- put_filters(settings, input.filters),
         {:ok, env} <- Ket.Tenancy.update_environment(env, %{settings: settings}) do
      new = Redirects.settings(env.settings)
      if new.filters != old.filters, do: Ket.Growth.forget(env.id)
      {:ok, new, for({k, v} <- new, old[k] != v, into: %{}, do: {k, [old[k], v]})}
    end
  end

  defp put_filters(s, nil), do: {:ok, s}

  defp put_filters(s, given) do
    with {:ok, f} <- ClickFilters.normalize(given),
         do: {:ok, store_filters(s, Map.merge(ClickFilters.get(s), f))}
  end

  defp store_filters(s, f) do
    if Enum.all?(f, fn {_, l} -> l == [] end),
      do: Map.delete(s, "link_filters"),
      else: Map.put(s, "link_filters", f)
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
