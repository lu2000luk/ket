defmodule Ket.Ops.Redirects.Resolve do
  @moduledoc """
  Op `redirects.resolve` (05 §14.2): the redirect API of a self-hosted redirector. The customer's server or edge
  function calls it with a server-side key for each visit of its own short URL, then answers the redirect itself.
  Reads only the per-node redirect cache (`Ket.Growth.Redirects`), so it is a read Op (no transaction, no audit row);
  the click goes to the analytics store as on Ket's edge.
  """

  alias Ket.Error
  alias Ket.Growth.Redirects
  alias Ket.Ops.Links.FilterRule
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RedirectsResolveInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        slug: %Schema{
          type: :string,
          maxLength: 64,
          description: "a tracked link's slug (exactly one of slug and code)"
        },
        code: %Schema{type: :string, maxLength: 8, description: "a referral code"},
        ip: %Schema{
          type: :string,
          maxLength: 45,
          description: "the visitor's IP address (IPv4 or IPv6), as your server saw it"
        },
        user_agent: %Schema{
          type: :string,
          nullable: true,
          maxLength: 1024,
          description: "the visitor's User-Agent"
        },
        referrer: %Schema{
          type: :string,
          nullable: true,
          maxLength: 2048,
          description: "the visitor's Referer header"
        },
        host: %Schema{
          type: :string,
          nullable: true,
          maxLength: 255,
          description: "the Host the visitor asked (part of the cookieless visitor id)"
        },
        record: %Schema{
          type: :boolean,
          default: true,
          description:
            "false resolves without counting a click (link previews, HEAD requests, bots)"
        }
      },
      required: [:env_id, :ip],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "RedirectsResolveOutput",
      type: :object,
      properties: %{
        kind: %Schema{
          type: :string,
          enum: ["link", "referral"],
          description: "Whether a short link (slug) or a referral code resolved"
        },
        location: %Schema{type: :string, description: "the Location to redirect to"},
        status: %Schema{type: :integer, description: "the redirect status to answer: 302"},
        cache_control: %Schema{
          type: :string,
          description: "the Cache-Control to answer: the redirect is never cached"
        },
        recorded: %Schema{type: :boolean, description: "whether the click was stored"},
        reason: %Schema{
          type: :string,
          nullable: true,
          enum: ["filtered", "not_requested", "failed", nil],
          description:
            "why no click was stored: a click filter matched (stored as <event>_filtered), record: false, or the store failed"
        },
        rule: FilterRule
      },
      required: [:kind, :location, :status, :cache_control, :recorded, :reason, :rule]
    })
  end

  use Ket.Op,
    name: "redirects.resolve",
    summary: "Resolve a short link or referral code for your own redirector",
    description: """
    For a redirector you host (a route on your server or edge function): resolves a tracked link's slug or a
    referral code of this environment to the Location to redirect to, and records the click ($link_click or
    $referral_click) for a cookieless daily visitor id built from the forwarded ip, user_agent and host, with
    referrer as $referrer. Answer the redirect with the returned status (302) and cache_control (never cache it).
    Unknown, paused, archived or expired: not_found. record: false resolves without a click. A visit the click
    filters (links.settings_update) match still resolves, with recorded: false, reason "filtered" and the matched
    rule; it is stored as $link_click_filtered or $referral_click_filtered. Call it with a server-side key that has
    events:write.
    """,
    permission: "events:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/redirects/resolve"},
    risk: :read,
    toolset: :messaging,
    exposure: [:rest, :mcp],
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          slug: "aZ3kQ9x",
          ip: "203.0.113.7",
          user_agent: "Mozilla/5.0",
          referrer: "https://news.example.org/",
          host: "go.example.com"
        },
        output: %{
          kind: "link",
          location: "https://example.com/pricing?utm_campaign=spring&utm_source=newsletter",
          status: 302,
          cache_control: "private, no-store",
          recorded: true,
          reason: nil,
          rule: nil
        },
        note: "a visit to https://go.example.com/aZ3kQ9x"
      },
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          slug: "aZ3kQ9x",
          ip: "203.0.113.7",
          user_agent: "facebookexternalhit/1.1"
        },
        output: %{
          kind: "link",
          location: "https://example.com/pricing?utm_campaign=spring&utm_source=newsletter",
          status: 302,
          cache_control: "private, no-store",
          recorded: false,
          reason: "filtered",
          rule: %{
            list: "block",
            type: "ua",
            value: "facebookexternalhit",
            preset: "social_previews"
          }
        },
        note: "a link preview fetch, with the social media embeds preset blocked"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env_id = opts[:target].env_id

    with {:ok, kind, key} <- key(input),
         {:ok, ip} <- ip(input.ip),
         {:ok, hit} <- hit(kind, key, env_id) do
      {reason, rule} = record(input, hit, ip)

      {:ok,
       %{
         kind: Atom.to_string(kind),
         location: hit.location,
         status: 302,
         cache_control: "private, no-store",
         recorded: reason == nil,
         reason: reason,
         rule: rule
       }}
    end
  end

  # `{reason, rule}` of the click: reason nil when it was stored
  defp record(%{record: false}, _hit, _ip), do: {"not_requested", nil}

  defp record(input, hit, ip) do
    visitor = %{ip: ip, user_agent: input.user_agent, host: input.host, referrer: input.referrer}

    case Redirects.click(hit, visitor) do
      :ok -> {nil, nil}
      {:filtered, rule} -> {"filtered", rule}
      {:error, _} -> {"failed", nil}
    end
  end

  defp key(%{slug: s, code: nil}) when is_binary(s), do: {:ok, :link, s}
  defp key(%{slug: nil, code: c}) when is_binary(c), do: {:ok, :referral, c}

  defp key(_),
    do: {:error, Error.new(:invalid_input, "exactly one of slug and code is required")}

  # the forwarded address is the caller's claim: it must parse, and is stored normalized
  defp ip(ip) do
    case :inet.parse_strict_address(String.to_charlist(ip)) do
      {:ok, addr} -> {:ok, addr |> :inet.ntoa() |> to_string()}
      {:error, _} -> {:error, Error.new(:invalid_input, "ip must be an IPv4 or IPv6 address")}
    end
  end

  # a slug or code of another environment is not this key's to resolve
  defp hit(kind, key, env_id) do
    case Redirects.resolve(kind, key) do
      {:ok, %{env_id: ^env_id} = hit} ->
        {:ok, hit}

      _ ->
        {:error,
         Error.new(:not_found, "no such #{if kind == :link, do: "link", else: "referral code"}")}
    end
  end
end
