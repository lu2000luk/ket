defmodule Ket.Ops.Shares.Share do
  @moduledoc false
  # a public link or embed (`shl_`, 08 §2.14) as members see it: never the token or the embed key
  require OpenApiSpex
  alias Ket.Insights.{Dashboards, Saved, Shares}
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Share",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`shl_` id"},
      org_id: %Schema{type: :string},
      project_id: %Schema{type: :string},
      env_id: %Schema{type: :string},
      target_type: %Schema{type: :string, enum: ["dashboard", "insight"]},
      target_id: %Schema{type: :string},
      target_name: %Schema{
        type: :string,
        nullable: true,
        description: "null when the target was deleted"
      },
      mode: %Schema{type: :string, enum: ["link", "embed"]},
      label: %Schema{type: :string, nullable: true},
      token_hint: %Schema{type: :string, description: "the token's last 4 characters"},
      signed: %Schema{type: :boolean, description: "embed URLs must be signed with the embed key"},
      allowed_origins: %Schema{type: :array, items: %Schema{type: :string}},
      locked_filters: %Schema{
        type: :array,
        items: %Schema{type: :object, additionalProperties: true}
      },
      max_range_days: %Schema{type: :integer},
      allow_export: %Schema{
        type: :boolean,
        description: "viewers may download files (shares.export)"
      },
      export_formats: %Schema{
        type: :array,
        items: %Schema{type: :string, enum: ["csv", "xlsx", "png", "pdf"]}
      },
      status: %Schema{type: :string, enum: ["active", "expired", "revoked"]},
      expires_at: %Schema{type: :string, format: :"date-time"},
      revoked_at: %Schema{type: :string, format: :"date-time", nullable: true},
      last_viewed_at: %Schema{type: :string, format: :"date-time", nullable: true},
      created_by: %Schema{type: :string},
      created_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @fields ~w(id org_id project_id env_id target_type target_id mode label token_hint allowed_origins
    locked_filters max_range_days allow_export export_formats expires_at revoked_at last_viewed_at created_by)a

  @doc false
  def render(s, name \\ :lookup),
    do:
      s
      |> Map.take(@fields)
      |> Map.merge(%{
        target_name: if(name == :lookup, do: target_name(s), else: name),
        signed: s.embed_secret_enc != nil,
        status: Shares.status(s),
        created_at: s.inserted_at
      })

  @doc false
  def target_name(%{target_type: "dashboard"} = s),
    do: name(Dashboards.get(s.project_id, s.target_id))

  def target_name(s), do: name(Saved.get(s.project_id, s.target_id))

  defp name({:ok, x}), do: x.name
  defp name(_), do: nil

  @doc false
  def example(overrides \\ %{}),
    do:
      Map.merge(
        %{
          id: "shl_01h455vb4pex5vsknk084sn02q",
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          target_type: "dashboard",
          target_id: "dsh_01h455vb4pex5vsknk084sn02q",
          target_name: "Growth",
          mode: "embed",
          label: "Customer admin panel",
          token_hint: "x9Qa",
          signed: true,
          allowed_origins: ["https://admin.example.com"],
          locked_filters: [],
          max_range_days: 90,
          allow_export: false,
          export_formats: ["csv", "png"],
          status: "active",
          expires_at: "2026-04-01T10:00:00.000Z",
          revoked_at: nil,
          last_viewed_at: nil,
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          created_at: "2026-03-01T10:00:00.000Z"
        },
        overrides
      )
end

defmodule Ket.Ops.Shares.Create do
  @moduledoc "Op `shares.create` (08 §2.14)."

  alias Ket.Insights.Shares
  alias Ket.Ops.Dashboards.Dashboard
  alias Ket.Ops.Shares.Share
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SharesCreateInput",
      type: :object,
      properties: %{
        env_id: %Schema{
          type: :string,
          description: "Environment id (`env_...`) whose data the share shows"
        },
        target_type: %Schema{type: :string, enum: ["dashboard", "insight"]},
        target_id: %Schema{
          type: :string,
          description: "`dsh_` or `ins_` id (SQL insights cannot be shared)"
        },
        mode: %Schema{type: :string, enum: ["link", "embed"], description: "default link"},
        label: %Schema{type: :string, maxLength: 200},
        expires_in_days: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 365,
          description: "default 30"
        },
        allowed_origins: %Schema{
          type: :array,
          maxItems: 20,
          items: %Schema{type: :string},
          description:
            "embed only: origins allowed to frame it (https://app.example.com, https://*.example.com, *)"
        },
        locked_filters: %Schema{
          type: :array,
          maxItems: 20,
          items: %Schema{type: :object, additionalProperties: true},
          description: "AST filters always applied server-side"
        },
        max_range_days: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 365,
          description: "default 90"
        },
        signed: %Schema{
          type: :boolean,
          description: "embed only: issue an embed key; URLs must then be signed"
        },
        allow_export: %Schema{
          type: :boolean,
          description: "viewers may download files with shares.export (default false)"
        },
        export_formats: %Schema{
          type: :array,
          minItems: 1,
          maxItems: 4,
          items: %Schema{type: :string, enum: ["csv", "xlsx", "png", "pdf"]},
          description: "with allow_export: the formats viewers may download (default csv, png)"
        }
      },
      required: [:env_id, :target_type, :target_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SharesCreateOutput",
      type: :object,
      properties: %{
        share: Share,
        token: %Schema{type: :string, description: "`ket_shr_…`, shown once"},
        url: %Schema{type: :string, description: "the public page, `<KET_PUBLIC_URL>/s/<token>`"},
        embed_secret: %Schema{
          type: :string,
          nullable: true,
          description: "signed embeds: the HMAC key, shown once"
        }
      }
    })
  end

  use Ket.Op,
    name: "shares.create",
    summary: "Create a public link or embed",
    description: """
    Shares a dashboard or a saved (non-SQL) insight read-only with people who have no Ket account: mode `link`
    is a page at `/s/<token>`, mode `embed` the same page framed by `allowed_origins`. Viewers only run the
    target's stored queries under `locked_filters`, pick a range up to `max_range_days` and refresh. The token
    (and, with `signed`, the embed key) is returned once. A signed embed URL appends `exp` (unix, ≤ now + 24 h),
    `filters` (base64url JSON, added to the locked filters, e.g. one tenant) and `sig` = base64url
    HMAC-SHA256(key, "<token>.<exp>.<filters>"). Expires after `expires_in_days` (default 30, max 365).
    `allow_export` lets viewers download masked files in `export_formats` (csv, xlsx, png, pdf; default csv, png).
    """,
    permission: "dashboards:share",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/shares"},
    risk: :write,
    confirm: :always,
    toolset: :insights,
    secret_output: true,
    undo: {:inverse, "shares.revoke"},
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          target_type: "dashboard",
          target_id: "dsh_01h455vb4pex5vsknk084sn02q",
          mode: "embed",
          allowed_origins: ["https://admin.example.com"],
          signed: true
        },
        output: %{
          share: Share.example(),
          token: "ket_shr_0123456789abcdefghijABCDEFGHIJ0123456x9Qa",
          url: "https://ket.example.com/s/ket_shr_0123456789abcdefghijABCDEFGHIJ0123456x9Qa",
          embed_secret: "Zx8…"
        },
        note: "a signed embed for one admin panel"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    attrs = input |> Ket.Op.params() |> Map.delete(:env_id)

    with :ok <- private_dashboard(actor, opts[:target], attrs),
         {:ok, s, token, secret} <- Shares.create(opts[:target], attrs, actor.id) do
      share = Share.render(s)

      {:ok, %{share: share, token: token, url: url(token), embed_secret: secret},
       %{
         id: [nil, s.id],
         target_type: [nil, s.target_type],
         target_id: [nil, s.target_id],
         mode: [nil, s.mode],
         allow_export: [nil, s.allow_export],
         expires_at: [nil, s.expires_at]
       }}
    end
  end

  defp url(token) do
    base = Application.get_env(:ket, :boot, [])[:public_url] || "http://localhost:8080"
    String.trim_trailing(base, "/") <> "/s/" <> token
  end

  # another member's private dashboard cannot be shared (15 §5.1)
  defp private_dashboard(actor, t, %{target_type: "dashboard", target_id: id}) do
    with {:ok, _} <- Dashboard.fetch(actor, t.project_id, id), do: :ok
  end

  defp private_dashboard(_actor, _t, _attrs), do: :ok
end

defmodule Ket.Ops.Shares.List do
  @moduledoc "Op `shares.list` (08 §2.14)."

  alias Ket.Insights.Shares
  alias Ket.Ops.{Page, Shares.Share}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "SharesListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("label or target name"), %{
          org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
          mode: %Schema{type: :string, enum: ~w(link embed), description: "only this mode"},
          status: %Schema{
            type: :string,
            enum: ~w(active expired revoked),
            description: "only this status (revoked implies include_revoked)"
          },
          project_id: %Schema{type: :string, description: "only this project's shares"},
          env_id: %Schema{type: :string, description: "only this environment's shares"},
          target_id: %Schema{
            type: :string,
            description: "only the shares of this dashboard or insight"
          },
          include_revoked: %Schema{type: :boolean, description: "default false"}
        }),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Page

    OpenApiSpex.schema(%{
      title: "SharesListOutput",
      type: :object,
      properties: %{
        shares: %Schema{type: :array, items: Share},
        next: Page.next(),
        total: Page.total()
      }
    })
  end

  use Ket.Op,
    name: "shares.list",
    summary: "List public links and embeds",
    description: """
    The org's public links and embeds, newest first: target, mode, expiry, status (active, expired, revoked),
    last view (updated at most once a minute) and who created it. Narrow by project, environment, target, mode or
    status; revoked shares only with include_revoked (or status revoked). `q` searches label and target name,
    `total` counts the matches. Tokens and embed keys are never listed.
    """,
    permission: "dashboards:share",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/shares"},
    risk: :read,
    toolset: :insights,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{shares: [Share.example()], next: nil, total: 1},
        note: "every share of the org"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    filters = [
      env_id: t.env_id,
      project_id: t.project_id,
      target_id: input.target_id,
      include_revoked: input.include_revoked,
      mode: input.mode,
      status: input.status
    ]

    with {:ok, {rows, next, total}} <- Shares.page(t.org_id, filters ++ Page.opts(input)) do
      {:ok, %{shares: Enum.map(rows, &Share.render/1), next: next, total: total}}
    end
  end
end

defmodule Ket.Ops.Shares.Revoke do
  @moduledoc "Op `shares.revoke` (08 §2.14)."

  alias Ket.Insights.Shares
  alias Ket.Ops.Shares.Share
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SharesRevokeInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "the share's environment (`env_...`)"},
        id: %Schema{type: :string, description: "`shl_` id"}
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "shares.revoke",
    summary: "Revoke a public link or embed",
    description: """
    Revokes a public link or embed at once on every node: its page and embeds answer not_found from the next
    request. Cannot be undone; create a new share instead. Revoking a revoked share changes nothing.
    """,
    permission: "dashboards:share",
    scope: :environment,
    input: Input,
    output: Share,
    http: {:post, "/api/v1/environments/:env_id/shares/:id/revoke"},
    risk: :destructive,
    toolset: :insights,
    idempotent: true,
    undo: :irreversible,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", id: "shl_01h455vb4pex5vsknk084sn02q"},
        output: Share.example(%{status: "revoked", revoked_at: "2026-03-02T10:00:00.000Z"}),
        note: "revoke"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, old} <- Shares.get(t.org_id, input.id),
         :ok <- same_env(old, t),
         {:ok, s} <- Shares.revoke(t.org_id, input.id) do
      changes = if old.revoked_at, do: :unchanged, else: %{revoked_at: [nil, s.revoked_at]}
      {:ok, Share.render(s), changes}
    end
  end

  defp same_env(%{env_id: id}, %{env_id: id}), do: :ok
  defp same_env(_share, _target), do: {:error, Ket.Error.new(:not_found, "share not found")}
end

defmodule Ket.Ops.Shares.View do
  @moduledoc """
  Op `shares.view` (08 §2.14): the only public Op. Its credential is the share token in the body;
  `KetWeb.OpsRouter` authenticates it as a `:share` actor of the share's environment (rate limits 10/s per
  token and 5/s per IP, burst 200 each), and the Op checks the token again whoever calls it.
  """

  alias Ket.{Error, Op}
  alias Ket.Insights.{Dashboards, Saved, Shares}
  alias Ket.Ops.Insights.Run
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SharesViewInput",
      type: :object,
      properties: %{
        token: %Schema{type: :string, description: "the share token `ket_shr_…`"},
        env_id: %Schema{type: :string, description: "set by the server from the token"},
        tile_id: %Schema{
          type: :string,
          description:
            "run this tile's insight (`insight` for an insight share); omit for the layout"
        },
        range: %Schema{
          type: :string,
          enum: Map.keys(Shares.ranges()),
          description: "default: the saved one"
        },
        refresh: %Schema{type: :boolean},
        exp: %Schema{type: :integer, description: "signed embeds: expiry, unix seconds"},
        filters: %Schema{type: :string, description: "signed embeds: base64url JSON filters"},
        sig: %Schema{type: :string, description: "signed embeds: base64url HMAC-SHA256"}
      },
      required: [:token],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SharesViewOutput",
      type: :object,
      properties: %{
        share: %Schema{
          type: :object,
          properties: %{
            mode: %Schema{type: :string},
            expires_at: %Schema{type: :string, format: :"date-time"},
            max_range_days: %Schema{type: :integer},
            timezone: %Schema{type: :string},
            export_formats: %Schema{
              type: :array,
              items: %Schema{type: :string},
              description:
                "what shares.export may download here; empty when the link allows no export"
            }
          }
        },
        target: %Schema{
          type: :object,
          description:
            "type, id, name, icon, description, interval, tiles [{id, type, title, w, h, text, viz, insight, available}]",
          additionalProperties: true
        },
        range: %Schema{type: :string},
        ranges: %Schema{type: :array, items: %Schema{type: :string}},
        result: %Schema{
          type: :object,
          nullable: true,
          additionalProperties: true,
          description: "with tile_id: the insight result (as insights.query returns it)"
        }
      }
    })
  end

  use Ket.Op,
    name: "shares.view",
    summary: "View a public link or embed",
    description: """
    Public: the share token is the credential (no API key or session). Without tile_id returns the shared
    dashboard's or insight's layout (names, tile sizes, text tiles, chart options; never query definitions),
    the range in effect and the ranges the share allows. With tile_id runs that tile's stored insight under the
    range, the dashboard's filters and the share's locked (and signed) filters. SQL tiles are not available in
    shared views. Signed embeds need exp, filters and sig. Unknown, expired and revoked tokens are not_found.
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/shares/view"},
    risk: :read,
    toolset: :insights,
    exposure: [:rest],
    sensitive_inputs: [:token, :sig],
    examples: [
      %{
        input: %{token: "ket_shr_0123456789abcdefghijABCDEFGHIJ0123456x9Qa"},
        output: %{
          share: %{
            mode: "link",
            expires_at: "2026-04-01T10:00:00.000Z",
            max_range_days: 90,
            timezone: "UTC",
            export_formats: []
          },
          target: %{
            type: "dashboard",
            id: "dsh_01h455vb4pex5vsknk084sn02q",
            name: "Growth",
            tiles: [
              %{
                id: "t1a2b3c4d",
                type: "insight",
                w: 6,
                h: 3,
                insight: %{name: "Signups", kind: "trends"},
                available: true
              }
            ]
          },
          range: "30d",
          ranges: ["1h", "24h", "7d", "30d", "90d"],
          result: nil
        },
        note: "the layout; then one call per tile with tile_id"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, s} <- share(input.token, t),
         {:ok, extra} <- Shares.verify(s, input.token, Op.params(input)),
         {:ok, target} <- load(s),
         {:ok, range} <- Shares.range(s, input.range, target.saved_range) do
      Shares.touch(s)

      out = %{
        share: %{
          mode: s.mode,
          expires_at: s.expires_at,
          max_range_days: s.max_range_days,
          timezone: Ket.Tenancy.get_project(s.project_id).timezone,
          export_formats: if(s.allow_export, do: s.export_formats, else: [])
        },
        target: target.public,
        range: range,
        ranges:
          for(
            {r, h} <- Enum.sort_by(Shares.ranges(), &elem(&1, 1)),
            h <= s.max_range_days * 24,
            do: r
          ),
        result: nil
      }

      run = %{
        actor: actor,
        share: s,
        target: target,
        range: range,
        extra: extra,
        input: input,
        opts: opts
      }

      with_result(out, run, input.tile_id)
    end
  end

  defp with_result(out, _run, nil), do: {:ok, out}

  defp with_result(out, run, id) do
    with {:ok, r} <- run_tile(run, id), do: {:ok, %{out | result: r}}
  end

  @doc false
  def share(token, target) do
    case Shares.authenticate(token) do
      {:ok, %{env_id: env_id} = s} when env_id == target.env_id -> {:ok, s}
      _ -> {:error, Error.new(:not_found, "share not found")}
    end
  end

  @doc false
  # the shared target: its saved range, interval and filters, `{tile, insight | nil}` pairs and the public layout
  # a dashboard turned private serves only its owner's links (15 §5.1)
  def load(%{target_type: "dashboard"} = s) do
    with {:ok, d} <- found(Dashboards.get(s.project_id, s.target_id, s.created_by)) do
      ids = d.tiles |> Enum.map(& &1["insight_id"]) |> Enum.reject(&is_nil/1) |> MapSet.new()
      insights = for i <- Saved.list(s.project_id), i.id in ids, into: %{}, do: {i.id, i}
      tiles = Enum.map(d.tiles, &{&1, insights[&1["insight_id"]]})

      {:ok,
       %{
         saved_range: d.variables["range"],
         interval: d.variables["interval"],
         filters: ready(d.variables["filters"]),
         tiles: tiles,
         public: %{
           type: "dashboard",
           id: d.id,
           name: d.name,
           icon: d.icon,
           description: d.description,
           interval: d.variables["interval"],
           tiles: Enum.map(tiles, fn {tile, i} -> public_tile(tile, i) end)
         }
       }}
    end
  end

  def load(s) do
    with {:ok, i} <- found(Saved.get(s.project_id, s.target_id)) do
      tile = %{"id" => "insight", "type" => "insight", "w" => 12, "h" => 4}

      {:ok,
       %{
         saved_range: nil,
         interval: nil,
         filters: [],
         tiles: [{tile, i}],
         public: %{
           type: "insight",
           id: i.id,
           name: i.name,
           icon: i.icon,
           description: i.description,
           interval: nil,
           tiles: [public_tile(tile, i)]
         }
       }}
    end
  end

  # the target was deleted: the share is dead too (no oracle)
  defp found({:ok, _} = ok), do: ok
  defp found(_), do: {:error, Error.new(:not_found, "share not found")}

  defp ready(fs) when is_list(fs),
    do:
      Enum.filter(fs, fn f ->
        is_map(f) and
          ((is_binary(f["prop"]) and f["prop"] != "") or
             (f["scope"] == "cohort" and f["value"] != nil))
      end)

  defp ready(_), do: []

  defp public_tile(tile, insight) do
    base = %{
      id: tile["id"],
      type: tile["type"],
      title: tile["title"],
      w: tile["w"],
      h: tile["h"],
      viz: tile["viz"]
    }

    case {tile["type"], insight} do
      {"text", _} ->
        Map.merge(base, %{text: tile["text"], insight: nil, available: true})

      {_, nil} ->
        Map.merge(base, %{insight: nil, available: false})

      {_, i} ->
        Map.merge(base, %{
          insight: %{
            name: i.name,
            description: i.description,
            kind: i.query["kind"],
            viz: i.query["viz"]
          },
          available: runnable?(tile, i)
        })
    end
  end

  defp runnable?(tile, i), do: tile["type"] in ["insight", "stat"] and i.query["kind"] != "sql"

  defp run_tile(run, id) do
    with {:ok, tile, i} <- tile(run.target, id) do
      q = query(run, tile, i)
      Shares.slot(run.share.id, fn -> Run.run_ast(run.actor, q, run.input.refresh, run.opts) end)
    end
  end

  @doc false
  # the runnable `{tile, insight}` named `id` in a loaded target
  def tile(target, id) do
    case Enum.find(target.tiles, fn {tile, _} -> tile["id"] == id end) do
      {tile, %{} = i} ->
        if runnable?(tile, i),
          do: {:ok, tile, i},
          else: {:error, Error.new(:invalid_input, "this tile is not available in shared views")}

      {_tile, nil} ->
        {:error, Error.new(:invalid_input, "this tile is not available in shared views")}

      nil ->
        {:error, Error.new(:not_found, "no tile #{id} in this share")}
    end
  end

  @doc false
  # the AST a tile runs: `run` carries the share, the loaded target, the range and the signed filters (`extra`)
  def query(%{share: s, target: target} = run, tile, i),
    do:
      Shares.query_for(i.query, %{
        range: run.range,
        interval: target.interval,
        filters: target.filters ++ s.locked_filters ++ run.extra,
        compare: tile["type"] == "stat"
      })
end

defmodule Ket.Ops.Shares.Export do
  @moduledoc """
  Op `shares.export` (15 §6.9): a public link's viewer downloads a file of the shared insight or of one dashboard
  tile. Public like `shares.view` (the token in the body is the credential; `KetWeb.OpsRouter` also takes from
  the token's export bucket, 10 per minute). A link without `allow_export` answers `not_found` (no oracle); the
  format must be in its `export_formats` (`svg` counts as `png`: the chart the viewer rasterizes while the server
  has no PNG step). The file is built by `insights.export`'s pipeline as the share actor, whose PII values are
  always masked (a share never holds `pii:read`), in at most 4 renders at once per link; the `exr_` row and the
  `read:shares.export` audit row name the link (`shl_`) as the actor.
  """

  alias Ket.{Error, Op}
  alias Ket.Insights.Shares
  alias Ket.Ops.Insights.Export, as: InsightExport
  alias Ket.Ops.Shares.View
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "SharesExportInput",
      type: :object,
      properties: %{
        token: %Schema{type: :string, description: "the share token `ket_shr_…`"},
        env_id: %Schema{type: :string, description: "set by the server from the token"},
        tile_id: %Schema{
          type: :string,
          description:
            "the dashboard tile to export (`insight` for an insight share, the default)"
        },
        format: %Schema{type: :string, enum: ["csv", "xlsx", "svg", "png", "pdf"]},
        range: %Schema{
          type: :string,
          enum: Map.keys(Shares.ranges()),
          description: "default: the saved one"
        },
        theme: %Schema{type: :string, enum: ["light", "dark"]},
        width: %Schema{type: :integer, minimum: 16, maximum: 4096, description: "px, default 960"},
        height: %Schema{
          type: :integer,
          minimum: 16,
          maximum: 4096,
          description: "px, default 540"
        },
        locale: %Schema{type: :string, maxLength: 35},
        timezone: %Schema{type: :string, maxLength: 64, description: "IANA zone"},
        shape: %Schema{type: :string, enum: ["wide", "long"]},
        inline: %Schema{type: :boolean, description: "also return the file as content_base64"},
        exp: %Schema{type: :integer, description: "signed embeds: expiry, unix seconds"},
        filters: %Schema{type: :string, description: "signed embeds: base64url JSON filters"},
        sig: %Schema{type: :string, description: "signed embeds: base64url HMAC-SHA256"}
      },
      required: [:token, :format],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "shares.export",
    summary: "Download a file of a public link",
    description: """
    Public: the share token is the credential. Exports the shared insight, or one dashboard tile (`tile_id`), as
    csv, xlsx or svg (the chart; png and pdf need the server's image step) under the range, the dashboard's
    filters and the link's locked (and signed) filters. Only links created with allow_export, in their
    export_formats (svg counts as png); others are not_found. PII values are always masked. At most 10 exports per
    minute and 4 at once per link. Returns a signed 24 h `url` (`inline: true`: also `content_base64`).
    """,
    permission: "insights:read",
    scope: :environment,
    input: Input,
    output: InsightExport.Output,
    http: {:post, "/api/v1/shares/export"},
    risk: :read,
    toolset: :insights,
    exposure: [:rest],
    sensitive_inputs: [:token, :sig],
    audit_read: true,
    pii_output: true,
    long_running: true,
    examples: [
      %{
        input: %{
          token: "ket_shr_0123456789abcdefghijABCDEFGHIJ0123456x9Qa",
          tile_id: "t1a2b3c4d",
          format: "csv"
        },
        output: %{
          status: "done",
          export_id: "exr_01h455vb4pex5vsknk084sn02r",
          name: "Signups.csv",
          content_type: "text/csv",
          bytes: 1240,
          rows: 30,
          truncated: false,
          url: "https://ket.example.com/api/v1/objects/eyJrIjoi.c2ln",
          expires_at: "2026-03-02T10:00:05.000Z"
        },
        note: "one tile of a shared dashboard as CSV"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, s} <- View.share(input.token, t),
         {:ok, extra} <- Shares.verify(s, input.token, Op.params(input)),
         :ok <- exportable(s, input.format),
         {:ok, target} <- View.load(s),
         {:ok, range} <- Shares.range(s, input.range, target.saved_range),
         {:ok, tile, i} <- View.tile(target, input.tile_id || "insight"),
         run = %{share: s, target: target, range: range, extra: extra},
         # a share actor never holds pii:read, so Ket.Ops always hands a mask set
         {:ok, spec} <-
           InsightExport.spec(params(input), source(run, tile, i, input), opts[:mask_pii]) do
      Shares.slot(s.id, :share_export, fn ->
        # untrusted viewers download at will: their files go after an hour, not the usual 7 days
        InsightExport.sync(actor, spec, %{inline: input.inline, keep_s: 3600}, opts)
      end)
    end
  end

  # no oracle: a link that allows no export looks like no link (as 08 §2.14)
  defp exportable(%{allow_export: false}, _format),
    do: {:error, Error.new(:not_found, "share not found")}

  defp exportable(s, format) do
    if if(format == "svg", do: "png", else: format) in s.export_formats,
      do: :ok,
      else:
        {:error,
         Error.new(
           :invalid_input,
           "this link exports #{Enum.join(s.export_formats, ", ")}",
           %{export_formats: s.export_formats}
         )}
  end

  defp source(run, tile, i, input) do
    q = View.query(run, tile, i)

    q =
      if input.timezone,
        do: put_in(q, ["date_range", "timezone"], input.timezone),
        else: q

    %{
      "type" => "ast",
      "query" => q,
      "viz" => tile["viz"] || i.query["viz"],
      "insight_id" => i.id,
      "name" => tile["title"] || i.name
    }
  end

  defp params(input),
    do: %{
      format: input.format,
      theme: input.theme,
      scale: nil,
      width: input.width,
      height: input.height,
      locale: input.locale,
      timezone: input.timezone,
      segment: nil,
      title: nil,
      shape: input.shape,
      viz: nil,
      include: nil
    }
end
