defmodule Ket.Ops.AI.Catalog.ImportSources do
  @moduledoc "Op `ai_catalog.import_sources` (04 §6.1 import)."
  alias Ket.AI.Catalog.ModelsDev
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCatalogImportSourcesInput",
      type: :object,
      properties:
        Map.merge(
          %{
            org_id: %Schema{type: :string, description: "Org id (`org_...`)"},
            q: %Schema{
              type: :string,
              maxLength: 200,
              description: "substring of the provider id or name"
            }
          },
          Page.input()
        ),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCatalogImportSourcesOutput",
      type: :object,
      properties: %{
        providers: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              id: %Schema{type: :string, description: "the models.dev provider id"},
              name: %Schema{type: :string},
              api: %Schema{type: :string, nullable: true, description: "its API base URL"},
              doc: %Schema{type: :string, nullable: true},
              models: %Schema{type: :integer, description: "how many models it lists"}
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "ai_catalog.import_sources",
    summary: "List the providers models.dev knows",
    description: """
    Lists the providers of the public models.dev catalog (https://models.dev/api.json, fetched by the server and
    kept for an hour) that ai_catalog.import can copy models from: id, name, API base URL, docs link and model
    count. Filter q (id or name). Paged by id, `limit` (default 50) and `after`. invalid_input when the install
    disables catalog sync (KET_AI_CATALOG_SYNC=false); upstream_error when models.dev cannot be read.
    """,
    permission: "ai:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/ai/catalog/import/sources"},
    risk: :read,
    toolset: :ai,
    examples: [
      %{
        input: %{org_id: "org_01h455vb4pex5vsknk084sn02q", q: "cross"},
        output: %{
          providers: [
            %{
              id: "crossmodel",
              name: "CrossModel",
              api: "https://api.crossmodel.ai/v1",
              doc: "https://www.crossmodel.ai/docs",
              models: 76
            }
          ],
          next: nil
        },
        note: "find a provider"
      }
    ]

  @impl true
  def run(_actor, input, _opts) do
    with {:ok, rows} <- ModelsDev.providers(input.q),
         {:ok, {page, next}} <- Ket.Repo.Page.list(rows, & &1.id, input.limit, input.after),
         do: {:ok, %{providers: page, next: next}}
  end
end

defmodule Ket.Ops.AI.Catalog.Import do
  @moduledoc "Op `ai_catalog.import` (04 §6.1 import)."
  alias Ket.AI.Catalog
  alias Ket.AI.Catalog.ModelsDev
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCatalogImportInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        provider_id: %Schema{
          type: :string,
          description: "the Ket provider the models are declared on (`prv_...`)"
        },
        source: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 256,
          description: "the models.dev provider id (ai_catalog.import_sources)"
        },
        keep_prefix: %Schema{
          type: :boolean,
          default: true,
          description:
            "false drops a `vendor/` first segment: tencent/hy4-flash becomes hy4-flash"
        },
        on_conflict: %Schema{
          type: :string,
          enum: ["skip", "overwrite"],
          default: "skip",
          description:
            "a model the provider already has in the catalog: keep it, or replace its override"
        },
        dry_run: %Schema{
          type: :boolean,
          default: false,
          description: "true plans only: each model's id and status, nothing is written"
        }
      },
      required: [:project_id, :provider_id, :source],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AiCatalogImportOutput",
      type: :object,
      properties: %{
        source: %Schema{type: :string},
        provider_id: %Schema{type: :string},
        dry_run: %Schema{type: :boolean},
        added: %Schema{type: :integer},
        overwritten: %Schema{type: :integer},
        skipped: %Schema{type: :integer},
        models: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              upstream_model: %Schema{
                type: :string,
                description: "the id declared on the provider"
              },
              source_model: %Schema{type: :string, description: "the models.dev id"},
              status: %Schema{
                type: :string,
                enum: ["add", "overwrite", "skip", "duplicate", "invalid"]
              },
              existing: %Schema{
                type: :string,
                enum: ["shipped", "sync", "override"],
                nullable: true,
                description: "where the provider's current row of this id comes from (a conflict)"
              },
              data: %Schema{type: :object, additionalProperties: true}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "ai_catalog.import",
    summary: "Import a models.dev provider's models",
    description: """
    Declares every model of one models.dev provider (source, from ai_catalog.import_sources) on a Ket provider of
    the project, as ai_catalog.override does: prices, context and output limits, kind, capabilities (tools,
    reasoning, json_schema, vision, pdf, audio, video) and release date. keep_prefix: false drops a `vendor/` first
    segment of each id. A model the provider already has (shipped, synced or overridden) is skipped, or replaced
    with on_conflict: overwrite; an id that repeats once the prefix is dropped is skipped as duplicate. dry_run:
    true returns the plan without writing. ai_catalog.override with reset: true removes one model again.
    """,
    permission: "ai:admin",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/ai/catalog/import"},
    risk: :write,
    toolset: :ai,
    dry_run: true,
    undo: :none,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          source: "crossmodel",
          keep_prefix: false,
          dry_run: true
        },
        output: %{
          source: "crossmodel",
          provider_id: "prv_01h455vb4pex5vsknk084sn02q",
          dry_run: true,
          added: 1,
          overwritten: 0,
          skipped: 0,
          models: [
            %{
              upstream_model: "hy4-flash",
              source_model: "tencent/hy4-flash",
              status: "add",
              existing: nil,
              data: %{
                kind: "chat",
                context_window: 1_048_576,
                max_output: 65_536,
                price_input: 80_000,
                price_output: 320_000,
                capabilities: ["json_schema", "reasoning", "tools", "vision"],
                release_date: "2026-11-16"
              }
            }
          ]
        },
        note: "preview a provider's models without the vendor prefix"
      }
    ]

  # the fetch runs outside the write transaction; called inside an outer one, run/3 fetches itself
  @impl true
  def prepare(_actor, input, opts) do
    with {:ok, p} <- ModelsDev.provider(input.source),
         do: {:ok, Keyword.put(opts, :source, p)}
  end

  @impl true
  def run(_actor, input, opts) do
    dry? = input.dry_run == true

    with {:ok, src} <- source(input, opts),
         {:ok, r} <-
           Catalog.import_models(opts[:target].project_id, input.provider_id, src.models,
             keep_prefix: input.keep_prefix != false,
             overwrite: input.on_conflict == "overwrite",
             dry_run: dry?
           ) do
      {replaced, r} = Map.pop(r, :replaced, %{})
      out = Map.merge(r, %{source: input.source, provider_id: input.provider_id, dry_run: dry?})
      {:ok, out, changes(input, r, replaced, dry?)}
    end
  end

  defp source(input, opts),
    do: if(opts[:source], do: {:ok, opts[:source]}, else: ModelsDev.provider(input.source))

  @audit_cap 100

  # a dry run, or an import that wrote nothing, leaves no audit row
  defp changes(_input, _r, _replaced, true), do: :unchanged
  defp changes(_input, %{added: 0, overwritten: 0}, _replaced, _dry?), do: :unchanged

  # the written ids and the overrides an overwrite replaced (their data is otherwise gone), capped
  defp changes(input, r, replaced, _dry?) do
    written = for %{status: s, upstream_model: m} <- r.models, s in ["add", "overwrite"], do: m

    %{
      source: [nil, input.source],
      provider_id: [nil, input.provider_id],
      added: [nil, r.added],
      overwritten: [nil, r.overwritten],
      models: [nil, Enum.take(written, @audit_cap)],
      replaced: [replaced |> Enum.sort() |> Enum.take(@audit_cap) |> Map.new(), nil]
    }
  end
end
