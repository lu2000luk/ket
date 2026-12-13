defmodule Ket.Ops.Links.FilterRule do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "LinkFilterRule",
    type: :object,
    nullable: true,
    description: "the click filter entry a visit matched",
    properties: %{
      list: %Schema{
        type: :string,
        enum: ["allow", "block"],
        description: "The list the rule is on"
      },
      type: %Schema{
        type: :string,
        enum: ["ua", "ip"],
        description: "What the rule matched: the user agent or the IP"
      },
      value: %Schema{
        type: :string,
        description: "the matched entry (\"\" for a preset's empty or known-bot UA rule)"
      },
      preset: %Schema{
        type: :string,
        nullable: true,
        description: "the preset the entry belongs to"
      }
    },
    required: [:list, :type, :value, :preset]
  })
end

defmodule Ket.Ops.Links.FilterPresets do
  @moduledoc "Op `links.filter_presets` (05 §14.2): the shipped user-agent presets of the click filters."

  alias Ket.Growth.ClickFilters
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LinksFilterPresetsInput",
      type: :object,
      properties: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}},
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LinksFilterPresetsOutput",
      type: :object,
      properties: %{
        presets: %Schema{
          description: "The presets shipped with this Ket version",
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{
                type: :string,
                description: "Preset id, used in presets_block and presets_allow"
              },
              name: %Schema{type: :string, description: "Display name"},
              version: %Schema{
                type: :integer,
                description: "goes up when Ket changes the entries"
              },
              ua: %Schema{
                type: :array,
                items: %Schema{type: :string},
                description: "case-insensitive user-agent substrings"
              },
              empty_ua: %Schema{type: :boolean, description: "also matches a missing or empty UA"},
              known_bots: %Schema{
                type: :boolean,
                description:
                  "matches every UA on the device-detector bot list (the one ingest uses)"
              }
            },
            required: [:id, :name, :version, :ua, :empty_ua, :known_bots]
          }
        }
      },
      required: [:presets]
    })
  end

  use Ket.Op,
    name: "links.filter_presets",
    summary: "List the click filter presets",
    description: """
    The user-agent presets Ket ships for short link and referral link click filters: known bots (the device-detector
    list), search engines, AI crawlers, social media embeds and link previews, non-browser clients (with an empty
    UA), uptime monitors and security scanners. Add an id to filters.presets_block or presets_allow
    (links.settings_update); a preset is followed by reference, so it updates with Ket.
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/link-settings/presets"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          presets: [
            %{
              id: "ai_crawlers",
              name: "AI crawlers",
              version: 1,
              ua: ["GPTBot", "ClaudeBot", "PerplexityBot"],
              empty_ua: false,
              known_bots: false
            }
          ]
        },
        note: "one preset, entries shortened"
      }
    ]

  @impl true
  def run(_actor, _input, _opts), do: {:ok, %{presets: ClickFilters.presets()}}
end

defmodule Ket.Ops.Links.FilterTest do
  @moduledoc "Op `links.filter_test` (05 §14.2): whether a visit would count as a click, and which rule matched."

  alias Ket.Error
  alias Ket.Growth.{ClickFilters, Links, Redirects}
  alias Ket.Ops.Links.{FilterRule, Filters}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LinksFilterTestInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        user_agent: %Schema{
          type: :string,
          nullable: true,
          maxLength: 1024,
          description: "The visitor's User-Agent header"
        },
        ip: %Schema{type: :string, nullable: true, maxLength: 45, description: "IPv4 or IPv6"},
        link: %Schema{
          type: :string,
          description: "a link (`lnk_` id or slug): honours its click_filters switch"
        },
        filters:
          Filters.input("test these lists instead of the saved ones (omitted lists are empty)")
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "LinksFilterTestOutput",
      type: :object,
      properties: %{
        counted: %Schema{type: :boolean, description: "whether the visit counts as a click"},
        rule: FilterRule,
        overridden: FilterRule,
        link_filters: %Schema{
          type: :boolean,
          description: "false: the link counts every visit (its click_filters is off)"
        }
      },
      required: [:counted, :rule, :overridden, :link_filters]
    })
  end

  use Ket.Op,
    name: "links.filter_test",
    summary: "Test a visit against the click filters",
    description: """
    Whether a visit with this user_agent and ip would count as a short link or referral link click under the
    environment's click filters (or the draft filters given), and which entry decided it: rule is the allow entry
    that won or the block entry that filtered it; overridden is the block entry an allow entry beat. With link, a
    link whose click_filters is off counts every visit. Nothing is recorded.
    """,
    permission: "messaging:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/link-settings/test"},
    risk: :read,
    toolset: :messaging,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          user_agent: "Mozilla/5.0 (compatible; GPTBot/1.2; +https://openai.com/gptbot)",
          ip: "203.0.113.7"
        },
        output: %{
          counted: false,
          rule: %{list: "block", type: "ua", value: "GPTBot", preset: "ai_crawlers"},
          overridden: nil,
          link_filters: true
        },
        note: "an AI crawler, with the AI crawlers preset blocked"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env

    with :ok <- ip(input.ip),
         {:ok, on} <- link(env.id, input.link),
         {:ok, compiled} <- filters(env, input.filters) do
      verdict =
        if on, do: ClickFilters.check(compiled, input.user_agent, input.ip), else: {:count, nil}

      {rule, overridden} =
        case verdict do
          {:count, nil} -> {nil, nil}
          {:count, allowed, blocked} -> {allowed, blocked}
          {:filtered, blocked} -> {blocked, nil}
        end

      {:ok,
       %{
         counted: elem(verdict, 0) == :count,
         rule: rule,
         overridden: overridden,
         link_filters: on
       }}
    end
  end

  defp ip(nil), do: :ok

  defp ip(ip) do
    case :inet.parse_strict_address(String.to_charlist(ip)) do
      {:ok, _} -> :ok
      _ -> {:error, Error.new(:invalid_input, "ip must be an IPv4 or IPv6 address")}
    end
  end

  defp link(_env_id, nil), do: {:ok, true}

  defp link(env_id, id) do
    with {:ok, l} <- Links.get(env_id, id), do: {:ok, l.click_filters != false}
  end

  defp filters(env, nil), do: {:ok, Redirects.filters(env.id)}

  defp filters(_env, given) do
    with {:ok, f} <- ClickFilters.normalize(given),
         do: {:ok, ClickFilters.compile(ClickFilters.get(%{"link_filters" => f}))}
  end
end
