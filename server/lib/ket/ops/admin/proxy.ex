defmodule Ket.Ops.Admin.ProxySettings do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Admin.InstanceSettings
  alias OpenApiSpex.Schema

  @request %Schema{
    type: :object,
    nullable: true,
    description:
      "how the calling request reached Ket (the /_ket/whoami answer); null outside HTTP",
    properties: %{
      peer: %Schema{type: :string, description: "the socket peer"},
      trusted: %Schema{type: :boolean, description: "the peer is a trusted proxy"},
      preset: %Schema{
        type: :string,
        nullable: true,
        description: "the first preset whose ranges hold the peer"
      },
      presets: %Schema{type: :array, items: %Schema{type: :string}},
      header: %Schema{
        type: :string,
        nullable: true,
        description: "the header that gave the client address (null: the peer is the client)"
      },
      client_ip: %Schema{type: :string},
      scheme: %Schema{type: :string, nullable: true, enum: ["http", "https", nil]},
      geo: %Schema{
        type: :object,
        nullable: true,
        description: "CDN geo fields read from the headers",
        additionalProperties: %Schema{type: :string}
      }
    }
  }

  OpenApiSpex.schema(%{
    title: "ProxySettingsOutput",
    type: :object,
    properties: %{
      settings: InstanceSettings.schema().properties.settings,
      trusted_cidrs: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description:
          "listed IPs/CIDRs (KET_TRUSTED_PROXIES, the instance value and the deprecated alias)"
      },
      presets: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            name: %Schema{type: :string},
            active: %Schema{type: :boolean},
            ranges: %Schema{type: :integer, description: "CIDRs the preset trusts"},
            source: %Schema{
              type: :string,
              enum: ["fetched", "bundled", "listed", "fixed"],
              description:
                "fetched/bundled: published lists; listed: the listed CIDRs; fixed: private ranges"
            },
            fetched_at: %Schema{type: :string, format: :"date-time", nullable: true},
            error: %Schema{type: :string, nullable: true, description: "the last refresh failure"},
            headers: %Schema{
              type: :array,
              items: %Schema{type: :string},
              description: "client IP headers it owns"
            },
            geo: %Schema{type: :string, nullable: true, description: "its geo header mapping"}
          }
        }
      },
      client_ip_headers: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "effective order; the first header that yields an address wins"
      },
      geo_headers: %Schema{type: :string, description: "geo header mapping mode"},
      geo_source: %Schema{type: :string, enum: ["headers_then_geoip", "geoip", "headers"]},
      auto_update: %Schema{
        type: :boolean,
        description: "daily range refresh (KET_PROXY_RANGES_AUTO_UPDATE)"
      },
      deprecated_alias: %Schema{type: :boolean, description: "KET_INGEST_TRUSTED_PROXIES is set"},
      request: @request
    }
  })

  @doc false
  def view(opts) do
    Map.put(Ket.Proxy.view(), :request, if(opts[:proxy], do: Ket.Proxy.describe(opts[:proxy])))
  end

  @doc false
  def example,
    do: %{
      settings: [
        %{
          key: "trusted_proxies",
          env_var: "KET_TRUSTED_PROXIES",
          type: "list",
          value: ["cloudflare", "10.0.0.0/8"],
          default: [],
          source: "instance",
          restart: false
        },
        %{
          key: "geo_source",
          env_var: "KET_GEO_SOURCE",
          type: "enum",
          options: ["headers_then_geoip", "geoip", "headers"],
          value: "headers_then_geoip",
          default: "headers_then_geoip",
          source: "default",
          restart: false
        }
      ],
      trusted_cidrs: ["10.0.0.0/8"],
      presets: [
        %{
          name: "cloudflare",
          active: true,
          ranges: 22,
          source: "fetched",
          fetched_at: "2026-12-03T04:29:00Z",
          error: nil,
          headers: ["cf-connecting-ipv6", "cf-connecting-ip", "true-client-ip"],
          geo: "cloudflare"
        },
        %{
          name: "private",
          active: false,
          ranges: 7,
          source: "fixed",
          fetched_at: nil,
          error: nil,
          headers: [],
          geo: nil
        }
      ],
      client_ip_headers: [
        "cf-connecting-ipv6",
        "cf-connecting-ip",
        "true-client-ip",
        "forwarded",
        "x-forwarded-for"
      ],
      geo_headers: "auto",
      geo_source: "headers_then_geoip",
      auto_update: true,
      deprecated_alias: false,
      request: %{
        peer: "172.70.1.9",
        trusted: true,
        preset: "cloudflare",
        presets: ["cloudflare"],
        header: "cf-connecting-ip",
        client_ip: "203.0.113.7",
        scheme: "https",
        geo: %{country_code: "DE", region_code: "BE", city: "Berlin"}
      }
    }
end

defmodule Ket.Ops.Admin.ProxyGet do
  @moduledoc "Op `proxy_settings.get` (12 §3.5): trusted proxies, presets and their ranges, header order, geo mapping."
  alias Ket.Ops.Admin.{Input, ProxySettings}

  use Ket.Op,
    name: "proxy_settings.get",
    summary: "Trusted proxies, CDN presets and how this request reached Ket",
    description: """
    Reverse proxy and CDN setup of the public listener: the proxy settings (trusted_proxies with CIDRs and presets
    cloudflare, fastly, cloudfront, vercel, akamai, railway, private; client_ip_headers; geo_headers; geo_source;
    geo_custom_headers; proxy_ranges_auto_update; the deprecated ingest_* forms) with their KET_* variable and
    source, each preset's ranges (count, fetched or bundled, last refresh, error), the effective client IP header
    order and geo mapping, and request: how the calling request reached Ket (peer, trusted, preset, header,
    client IP, scheme, CDN geo fields; the /_ket/whoami answer). Needs instance admin.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: ProxySettings,
    http: {:get, "/api/v1/orgs/:org_id/admin/network"},
    risk: :read,
    exposure: [:rest, :mcp],
    toolset: :projects,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: ProxySettings.example(),
        note: "behind Cloudflare"
      }
    ]

  @impl true
  def run(_actor, _input, opts), do: {:ok, ProxySettings.view(opts)}
end

defmodule Ket.Ops.Admin.ProxyUpdate do
  @moduledoc "Op `proxy_settings.update` (12 §3.5): stores proxy settings, applied on every node without a restart."
  alias Ket.Ops.Admin.ProxySettings
  alias Ket.Ops.Admin.SettingsUpdate.Input, as: SettingsInput

  @keys Ket.Proxy.setting_keys()

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    @props Map.take(SettingsInput.schema().properties, [:org_id | Ket.Proxy.setting_keys()])

    OpenApiSpex.schema(%{
      title: "ProxySettingsUpdateInput",
      type: :object,
      properties: @props,
      required: [:org_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "proxy_settings.update",
    summary: "Change trusted proxies and CDN headers",
    description: """
    Stores reverse proxy and CDN settings in the app DB, in the form of their KET_* variable: trusted_proxies (IPs,
    CIDRs and presets cloudflare, fastly, cloudfront, vercel, akamai, railway, private), client_ip_headers (["auto"] or an
    ordered header list), geo_headers (auto, off, cloudflare, vercel, cloudfront, fastly, custom), geo_source
    (headers_then_geoip, geoip, headers), geo_custom_headers (field=header pairs for custom), proxy_ranges_auto_update.
    null clears one back to its default; a setting whose variable is set is refused. Validated, then applied on every
    node at once without a restart. Needs instance admin; audited.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: ProxySettings,
    http: {:patch, "/api/v1/orgs/:org_id/admin/network"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :projects,
    idempotent: true,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          trusted_proxies: ["cloudflare", "10.0.0.0/8"]
        },
        output: ProxySettings.example(),
        note: "trust Cloudflare and the private load balancer"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    changes =
      input
      |> Ket.Op.params()
      |> Map.merge(Ket.Op.nulls(opts, @keys))
      |> Map.take(@keys)

    with {:ok, diff} <- Ket.Proxy.update(changes),
         do: {:ok, ProxySettings.view(opts), diff}
  end
end

defmodule Ket.Ops.Admin.ProxyRefresh do
  @moduledoc "Op `proxy_settings.refresh_ranges` (12 §3.2): fetches the Cloudflare, Fastly and CloudFront ranges now."
  alias Ket.Ops.Admin.{Input, ProxySettings}

  use Ket.Op,
    name: "proxy_settings.refresh_ranges",
    summary: "Fetch the CDN preset IP ranges now",
    description: """
    Fetches the published IP ranges of the cloudflare, fastly and cloudfront presets now (the daily job does the
    same): a provider that fails keeps its last good list and reports the error on its preset. Applied on every
    node at once. Fails when no list could be fetched, and is unavailable when KET_PROXY_RANGES_AUTO_UPDATE is
    false (air-gapped installs use the bundled snapshot). Needs instance admin; audited.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: ProxySettings,
    http: {:post, "/api/v1/orgs/:org_id/admin/network/refresh"},
    risk: :write,
    exposure: [:rest, :mcp],
    toolset: :projects,
    idempotent: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: ProxySettings.example(),
        note: "after adding the cloudflare preset"
      }
    ]

  # the HTTP fetches run before (outside) the Op's transaction
  @impl true
  def prepare(_actor, _input, opts) do
    with {:ok, results} <- Ket.Proxy.fetch_ranges(),
         do: {:ok, Keyword.put(opts, :ranges, results)}
  end

  @impl true
  def run(_actor, _input, opts) do
    with {:ok, results} <- fetched(opts),
         {:ok, _} <- Ket.Proxy.commit_ranges(results),
         do: {:ok, ProxySettings.view(opts)}
  end

  # inside an outer transaction (a batch) prepare/3 is skipped: fetch here
  defp fetched(opts) do
    case opts[:ranges] do
      nil -> Ket.Proxy.fetch_ranges()
      results -> {:ok, results}
    end
  end
end
