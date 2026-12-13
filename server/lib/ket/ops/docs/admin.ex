defmodule Ket.Ops.Docs.BundleView do
  @moduledoc false
  # one docs bundle (`docs_bundles`, 30 §14.3) as the Ops answer it
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "DocsBundle",
    description: "A downloaded docs bundle",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "Docs bundle id (`dcb_...`)"},
      version: %Schema{type: :string, description: "release line `x.y`"},
      commit: %Schema{type: :string, description: "the docs site's source commit"},
      built_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "when the docs site built it"
      },
      sha256: %Schema{type: :string, description: "SHA-256 of the tarball, checked on download"},
      bytes: %Schema{type: :integer, description: "tarball size"},
      file_count: %Schema{type: :integer, description: "files in the bundle"},
      source_url: %Schema{type: :string, description: "the folder holding index.json"},
      status: %Schema{
        type: :string,
        enum: ~w(downloading ready active failed missing),
        description: "active: the local tree of every node; missing: its stored object is gone"
      },
      error: %Schema{type: :string, nullable: true, description: "why it failed"},
      fetched_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "when the download finished"
      },
      activated_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "when it last became active"
      },
      activated_by: %Schema{
        type: :string,
        nullable: true,
        description: "the actor that activated it (`<kind>:<id>`), null for a scheduled refresh"
      },
      created_at: %Schema{
        type: :string,
        format: :"date-time",
        description: "when the row was created"
      }
    }
  })

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "dcb_01h455vb4pex5vsknk084sn02q",
          version: "1.0",
          commit: "8a14738c7e2f",
          built_at: "2026-12-10T09:00:00Z",
          sha256: String.duplicate("ab", 32),
          bytes: 4_812_334,
          file_count: 1_412,
          source_url: "https://docs.example.com/bundles",
          status: "active",
          error: nil,
          fetched_at: "2026-12-11T04:29:03Z",
          activated_at: "2026-12-11T04:29:05Z",
          activated_by: "member:mem_01h455vb4pex5vsknk084sn02q",
          created_at: "2026-12-11T04:29:01Z"
        },
        over
      )
end

defmodule Ket.Ops.Docs.Status do
  @moduledoc "Op `docs.status` (30 §14.5): the local tree, the docs MCP, the docs site and auto refresh."
  alias Ket.Docs.{Bundles, Remote, Store}
  alias Ket.Ops.Admin.Input
  alias OpenApiSpex.Schema

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsStatusOutput",
      type: :object,
      properties: %{
        local: %Schema{
          type: :object,
          description: "the local tree of this node",
          properties: %{
            source: %Schema{
              type: :string,
              enum: ["bundled", "bundle"],
              description: "bundled: the docs inside the image; bundle: a refreshed bundle"
            },
            bundle_id: %Schema{
              type: :string,
              nullable: true,
              description: "the active bundle (`dcb_...`), null when bundled"
            },
            version: %Schema{type: :string, description: "release line `x.y` of the tree"},
            commit: %Schema{
              type: :string,
              nullable: true,
              description: "source commit of the tree"
            },
            files: %Schema{type: :integer, description: "files in the tree"},
            nodes: %Schema{
              type: :array,
              description: "every node's tree; error: it could not read the active bundle",
              items: %Schema{
                type: :object,
                properties: %{
                  node: %Schema{type: :string, description: "node name"},
                  bundle_id: %Schema{
                    type: :string,
                    nullable: true,
                    description: "the bundle it serves, null when bundled"
                  },
                  version: %Schema{type: :string, nullable: true, description: "its release line"},
                  error: %Schema{
                    type: :string,
                    nullable: true,
                    description: "why it could not answer"
                  }
                }
              }
            }
          }
        },
        remote: %Schema{
          type: :object,
          description: "the docs MCP (KET_DOCS_MCP)",
          properties: %{
            setting: %Schema{
              type: :string,
              nullable: true,
              description: "instance, public or a URL"
            },
            url: %Schema{
              type: :string,
              nullable: true,
              description: "the MCP URL the setting resolves to"
            },
            configured: %Schema{
              type: :boolean,
              description: "a docs MCP is set and resolves to a URL"
            },
            last_check_at: %Schema{
              type: :string,
              format: :"date-time",
              nullable: true,
              description: "the last call to it"
            },
            latency_ms: %Schema{
              type: :integer,
              nullable: true,
              description: "that call's latency"
            },
            version: %Schema{
              type: :string,
              nullable: true,
              description: "the docs version it serves"
            },
            error: %Schema{type: :string, nullable: true, description: "the last call's error"},
            breaker: %Schema{
              type: :string,
              enum: ["closed", "open"],
              description: "open: calls go to the local tree until it recovers"
            }
          }
        },
        site: %Schema{
          type: :object,
          description: "the docs site: the docs container behind /docs and the public site",
          properties: %{
            upstream: %Schema{type: :string, nullable: true, description: "KET_DOCS_UPSTREAM"},
            upstream_healthy: %Schema{
              type: :boolean,
              nullable: true,
              description: "its health check passed; null without a container"
            },
            upstream_latency_ms: %Schema{
              type: :integer,
              nullable: true,
              description: "the health check's latency"
            },
            upstream_error: %Schema{
              type: :string,
              nullable: true,
              description: "why the health check failed"
            },
            public_url: %Schema{type: :string, nullable: true, description: "KET_DOCS_PUBLIC_URL"},
            url: %Schema{
              type: :string,
              nullable: true,
              description: "where readers open the docs site"
            }
          }
        },
        auto_refresh: %Schema{
          type: :object,
          description: "scheduled bundle refresh (KET_DOCS_AUTO_REFRESH)",
          properties: %{
            mode: %Schema{
              type: :string,
              enum: ["off", "daily", "weekly"],
              description: "how often refresh runs"
            },
            source_url: %Schema{
              type: :string,
              nullable: true,
              description: "where refresh reads index.json"
            },
            last_run_at: %Schema{
              type: :string,
              format: :"date-time",
              nullable: true,
              description: "the last scheduled run"
            },
            next_run_at: %Schema{
              type: :string,
              format: :"date-time",
              nullable: true,
              description: "the next scheduled run, null when off"
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "docs.status",
    summary: "Where the agent's docs come from",
    description: """
    The docs sources of this instance: the local tree (bundled with the image or a refreshed bundle; its version,
    commit, file count and every node's tree), the docs MCP set in KET_DOCS_MCP (URL, last check, latency, version,
    error, breaker), the docs site (the docs container's health behind /docs and the public site URL) and auto
    refresh (mode, bundle source, last and next run).
    """,
    permission: "mcp:connect",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/docs/status"},
    risk: :read,
    toolset: :docs,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          local: %{
            source: "bundle",
            bundle_id: "dcb_01h455vb4pex5vsknk084sn02q",
            version: "1.0",
            commit: "8a14738c7e2f",
            files: 1412,
            nodes: [
              %{
                node: "ket@api-1",
                bundle_id: "dcb_01h455vb4pex5vsknk084sn02q",
                version: "1.0",
                error: nil
              }
            ]
          },
          remote: %{
            setting: "instance",
            url: "http://ket-docs:3000/docs/mcp",
            configured: true,
            last_check_at: "2026-12-11T10:02:11Z",
            latency_ms: 12,
            version: "1.0",
            error: nil,
            breaker: "closed"
          },
          site: %{
            upstream: "http://ket-docs:3000",
            upstream_healthy: true,
            upstream_latency_ms: 4,
            upstream_error: nil,
            public_url: nil,
            url: "https://ket.example.com/docs"
          },
          auto_refresh: %{
            mode: "daily",
            source_url: "http://ket-docs:3000/docs/bundles",
            last_run_at: "2026-12-11T04:29:03Z",
            next_run_at: "2026-12-12T04:29:00Z"
          }
        },
        note: "the docs container as agent source"
      }
    ]

  @impl true
  def run(_actor, _input, _opts) do
    boot = Application.get_env(:ket, :boot, [])
    active = Store.active()
    mode = Keyword.get(boot, :docs_auto_refresh, :off)
    last = Bundles.last_fetched_at()

    {:ok,
     %{
       local: %{
         source: if(active, do: "bundle", else: "bundled"),
         bundle_id: active && active.id,
         version: Ket.Docs.version(),
         commit: active && active.commit,
         files: length(Ket.Docs.files()),
         nodes: Store.cluster_status()
       },
       remote: remote_status(boot),
       site: site(boot),
       auto_refresh: %{
         mode: Atom.to_string(mode),
         source_url: Bundles.redact_url(Bundles.source_url()),
         last_run_at: last,
         next_run_at: Bundles.next_run(mode, last)
       }
     }}
  end

  # mcp:connect callers are not admins: configured URLs lose credentials and query (Ket.Config @unechoed)
  defp remote_status(boot) do
    status = Remote.status()

    %{status | url: Bundles.redact_url(status.url)}
    |> Map.put(:setting, Bundles.redact_url(boot[:docs_mcp]))
  end

  defp site(boot) do
    upstream = boot[:docs_upstream]
    health = if upstream, do: Remote.probe(upstream), else: %{}

    %{
      upstream: Bundles.redact_url(upstream),
      upstream_healthy: health[:healthy],
      upstream_latency_ms: health[:latency_ms],
      upstream_error: health[:error],
      public_url: Bundles.redact_url(boot[:docs_public_url]),
      url: site_url(boot)
    }
  end

  defp site_url(boot) do
    cond do
      boot[:docs_upstream] && boot[:public_url] ->
        Bundles.redact_url(String.trim_trailing(boot[:public_url], "/") <> "/docs")

      boot[:docs_public_url] ->
        Bundles.redact_url(boot[:docs_public_url])

      true ->
        nil
    end
  end
end

defmodule Ket.Ops.Docs.McpTest do
  @moduledoc "Op `docs.mcp_test` (30 §14.5): try a docs MCP before setting it."
  alias Ket.Docs.Remote
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsMcpTestInput",
      type: :object,
      properties: %{
        org_id: %Schema{
          type: :string,
          description: "Org id (`org_...`) the call is audited under"
        },
        url: %Schema{
          type: :string,
          maxLength: 2000,
          description:
            "instance, public or an http(s) URL of a docs MCP; default the KET_DOCS_MCP setting"
        }
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsMcpTestOutput",
      type: :object,
      properties: %{
        url: %Schema{type: :string, description: "the URL tried"},
        ok: %Schema{type: :boolean, description: "it answered as a docs MCP"},
        protocol_version: %Schema{
          type: :string,
          nullable: true,
          description: "the MCP protocol version it agreed"
        },
        server: %Schema{type: :string, nullable: true, description: "serverInfo name"},
        version: %Schema{type: :string, nullable: true, description: "serverInfo version"},
        tools: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "the docs tools it lists"
        },
        latency_ms: %Schema{type: :integer, description: "round trip of the test"},
        error: %Schema{type: :string, nullable: true, description: "why the test failed"}
      }
    })
  end

  use Ket.Op,
    name: "docs.mcp_test",
    summary: "Test a docs MCP",
    description: """
    Tries a docs MCP the way the agent would use it: server/discover, tools/list and one docs_search. url takes the
    KET_DOCS_MCP forms (instance: the docs container behind /docs; public: the public docs site; or an http(s)
    URL); default the current setting. Returns ok, the protocol version, the server's name and version, its tools,
    the latency and the error.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/docs/mcp-test"},
    risk: :read,
    toolset: :docs,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", url: "public"},
        output: %{
          url: "https://docs.example.com/mcp",
          ok: true,
          protocol_version: "2026-07-28",
          server: "ket-docs",
          version: "1.0",
          tools: ~w(docs_read docs_script_api docs_search docs_sections ops_describe),
          latency_ms: 84,
          error: nil
        },
        note: "the public site"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, url} <- resolve(input.url) do
      {:ok, Map.put(Remote.test(url), :url, url)}
    end
  end

  defp resolve(raw) do
    boot = Application.get_env(:ket, :boot, [])
    setting = if raw in [nil, ""], do: boot[:docs_mcp], else: raw

    with :ok <- valid(setting),
         url when is_binary(url) <-
           Remote.url_for(setting, boot) ||
             {:error, Ket.Error.new(:invalid_input, "#{setting} needs its base URL set first")} do
      {:ok, url}
    end
  end

  defp valid(nil),
    do: {:error, Ket.Error.new(:invalid_input, "no url and no KET_DOCS_MCP setting")}

  defp valid(setting) do
    case Ket.Config.parse_setting(:docs_mcp, setting) do
      {:ok, _} -> :ok
      {:error, msg} -> {:error, Ket.Error.new(:invalid_input, msg)}
    end
  end
end

defmodule Ket.Ops.Docs.Refresh do
  @moduledoc "Op `docs.refresh` (30 §14.3, §14.5): download the docs bundle of this release line."
  alias Ket.Docs.{Bundle, Bundles}
  alias Ket.Ops.Docs.BundleView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsRefreshInput",
      type: :object,
      properties: %{
        org_id: %Schema{
          type: :string,
          description: "Org id (`org_...`) the call is audited under"
        },
        source_url: %Schema{
          type: :string,
          maxLength: 2000,
          pattern: "^https?://",
          description:
            "the folder holding index.json; default KET_DOCS_BUNDLE_URL, else the docs container, else the public site"
        },
        activate: %Schema{type: :boolean, description: "activate when downloaded (default true)"}
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsRefreshOutput",
      type: :object,
      properties: %{
        bundle: BundleView,
        skipped: %Schema{
          type: :boolean,
          description: "true: the index's sha256 is already active, bundle is the active one"
        }
      }
    })
  end

  use Ket.Op,
    name: "docs.refresh",
    summary: "Refresh the local docs",
    description: """
    Downloads the docs bundle of this server's release line from a docs site's bundles/index.json and, unless
    activate is false, makes it the local docs tree of every node (search, read, sections and the /docs routes).
    The index is read now: when its sha256 is already active nothing is downloaded (skipped true); else a bundle
    row is returned with status downloading (poll docs.bundles_list). The tarball is checked (size and sha256 from
    the index, only .md, .txt and .json files, no paths leaving the tree, 512 KB per file). The 3 newest usable
    bundles are kept.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/docs/refresh"},
    risk: :write,
    toolset: :docs,
    long_running: true,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{
          bundle:
            BundleView.example(%{
              status: "downloading",
              fetched_at: nil,
              activated_at: nil,
              activated_by: nil
            }),
          skipped: false
        },
        note: "download and activate"
      }
    ]

  @impl true
  def run(actor, input, _opts) do
    with {:ok, %{bundle: b, skipped: skipped}} <-
           Bundles.refresh(%{
             source_url: input.source_url,
             activate: input.activate,
             by: by(actor)
           }) do
      {:ok, %{bundle: Bundle.view(b), skipped: skipped}, %{bundle_id: [nil, b.id]}}
    end
  end

  defp by(%Ket.Actor{kind: kind, id: id}), do: "#{kind}:#{id}"
  defp by(_actor), do: nil
end

defmodule Ket.Ops.Docs.BundlesList do
  @moduledoc "Op `docs.bundles_list` (30 §14.5): the downloaded docs bundles."
  alias Ket.Docs.{Bundle, Bundles}
  alias Ket.Ops.Docs.BundleView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsBundlesListInput",
      type: :object,
      properties: %{
        org_id: %Schema{
          type: :string,
          description: "Org id (`org_...`) the call is audited under"
        },
        limit: %Schema{
          type: :integer,
          minimum: 1,
          maximum: 200,
          description: "page size (default 50)"
        },
        after: %Schema{type: :string, description: "the next cursor of the previous page"}
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsBundlesListOutput",
      type: :object,
      properties: %{
        bundles: %Schema{type: :array, items: BundleView, description: "newest download first"},
        next: %Schema{type: :string, nullable: true, description: "cursor of the next page"}
      }
    })
  end

  use Ket.Op,
    name: "docs.bundles_list",
    summary: "List the downloaded docs bundles",
    description: """
    The docs bundles downloaded into this instance, newest first: version, commit, build time, size, file count,
    source and status (downloading, ready, active, failed with its error, missing when the stored file is gone).
    At most one is active; none active means the docs bundled with the image are in use.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/docs/bundles"},
    risk: :read,
    toolset: :docs,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q"},
        output: %{bundles: [BundleView.example()], next: nil},
        note: "one active bundle"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, {rows, next}} <- Bundles.list(input.limit, input.after),
         do: {:ok, %{bundles: Enum.map(rows, &Bundle.view/1), next: next}}
  end
end

defmodule Ket.Ops.Docs.Activate do
  @moduledoc "Op `docs.activate` (30 §14.3, §14.5): switch the local docs tree of every node."
  alias Ket.Docs.{Bundle, Bundles}
  alias Ket.Ops.Docs.BundleView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsActivateInput",
      type: :object,
      properties: %{
        org_id: %Schema{
          type: :string,
          description: "Org id (`org_...`) the call is audited under"
        },
        bundle_id: %Schema{
          type: :string,
          maxLength: 40,
          description: "a ready docs bundle (`dcb_...`), or `bundled`: the docs of the image"
        }
      },
      required: [:org_id, :bundle_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsActivateOutput",
      type: :object,
      properties: %{
        active: %Schema{
          allOf: [BundleView],
          nullable: true,
          description: "null: the bundled docs"
        },
        previous: %Schema{
          type: :string,
          description: "the tree active before (a bundle id or bundled): activate it to go back"
        }
      }
    })
  end

  use Ket.Op,
    name: "docs.activate",
    summary: "Switch the local docs",
    description: """
    Makes a downloaded docs bundle (bundle_id dcb_...) or the docs bundled with the image (bundled) the local docs
    tree of every node: search, read, sections and the /docs routes read it at once. This node switches first; when
    it cannot read the bundle (a missing or corrupt file) nothing changes. Returns the active bundle and the tree
    that was active before (previous): activate it to go back.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/docs/activate"},
    risk: :write,
    confirm: :always,
    toolset: :docs,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", bundle_id: "bundled"},
        output: %{active: nil, previous: "dcb_01h455vb4pex5vsknk084sn02q"},
        note: "back to the image's docs"
      }
    ]

  @impl true
  def run(actor, input, _opts) do
    by = if actor, do: "#{actor.kind}:#{actor.id}"

    with {:ok, %{active: row, previous: previous}} <- Bundles.activate(input.bundle_id, by) do
      {:ok, %{active: row && Bundle.view(row), previous: previous},
       %{active: [previous, (row && row.id) || "bundled"]}}
    end
  end
end

defmodule Ket.Ops.Docs.BundlesDelete do
  @moduledoc "Op `docs.bundles_delete` (30 §14.5): remove a downloaded docs bundle."
  alias Ket.Docs.{Bundle, Bundles}
  alias Ket.Ops.Docs.BundleView
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "DocsBundlesDeleteInput",
      type: :object,
      properties: %{
        org_id: %Schema{
          type: :string,
          description: "Org id (`org_...`) the call is audited under"
        },
        bundle_id: %Schema{type: :string, description: "Docs bundle id (`dcb_...`)"}
      },
      required: [:org_id, :bundle_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "docs.bundles_delete",
    summary: "Delete a docs bundle",
    description: """
    Deletes a downloaded docs bundle and its stored file. The active bundle is refused (activate another tree, or
    bundled, first). A refresh downloads it again.
    """,
    permission: "instance:admin",
    scope: :org,
    input: Input,
    output: BundleView,
    http: {:delete, "/api/v1/orgs/:org_id/docs/bundles/:bundle_id"},
    risk: :destructive,
    toolset: :docs,
    examples: [
      %{
        input: %{
          org_id: "org_01h455vb4pex5vsknk084sn02q",
          bundle_id: "dcb_01h455vb4pex5vsknk084sn02q"
        },
        output: BundleView.example(%{status: "ready", activated_at: nil, activated_by: nil}),
        note: "an older bundle"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, b} <- Bundles.delete(input.bundle_id), do: {:ok, Bundle.view(b)}
  end
end
