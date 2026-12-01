defmodule Ket.Ops.Flags.List do
  @moduledoc "Op `flags.list` (05 §16)."

  alias Ket.Ops.Page

  alias Ket.Flags.{Lifecycle, Store}
  alias Ket.Ops.Flags.EnvFlag
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListInput",
      type: :object,
      properties:
        Map.merge(Page.search_input("key, name, description or a tag"), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
          archived: %Schema{type: :boolean, description: "include archived flags"},
          value_type: %Schema{
            type: :string,
            enum: ~w(boolean string number integer enum json),
            description: "only flags of this value type"
          },
          enabled: %Schema{
            type: :boolean,
            description: "only flags on (true) or off in this environment"
          },
          lifecycle_status: %Schema{
            type: :string,
            maxLength: 32,
            description:
              "only flags whose lifecycle_status is this (new, active, launched, stale, ...)"
          }
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsListOutput",
      type: :object,
      properties: %{
        flags: %Schema{type: :array, items: EnvFlag},
        next: Page.next(),
        total: Page.total()
      }
    })
  end

  use Ket.Op,
    name: "flags.list",
    summary: "List the flags of an environment",
    description: """
    Lists the project's flags with their state in this environment (same shape as flags.get), sorted by key,
    `limit` per page (default 50; pass `next` as `after`); `q` searches key, name, description and tags, `total`
    counts the matches; value_type, enabled and lifecycle_status narrow further. Archived flags only with
    archived: true. lifecycle_status is
    the badge of the last daily lifecycle check (stale = cleanup candidate, flags.stale_report has the details).
    """,
    permission: "flags:read",
    resource_key: {:flag, :list},
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/flags"},
    risk: :read,
    toolset: :flags,
    core: true,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q"},
        output: %{
          flags: [
            %{
              id: "flg_01h455vb4pex5vsknk084sn02q",
              project_id: "prj_01h455vb4pex5vsknk084sn02q",
              key: "new-checkout",
              name: "New checkout",
              description: nil,
              value_type: "boolean",
              variants: [%{key: "on", value: true}, %{key: "off", value: false}],
              value_schema: nil,
              enum_values: nil,
              lifecycle: "temporary",
              owner_member_id: nil,
              tags: [],
              expires_on: nil,
              client_visible: false,
              archived_at: nil,
              updated_at: "2026-03-01T10:00:00.000Z",
              env_id: "env_01h455vb4pex5vsknk084sn02q",
              version: 1,
              enabled: true,
              off_variant: "off",
              default_serve: %{variant: "off"},
              rules: [],
              targets: %{},
              prerequisites: [],
              bucket_by: "user",
              track_exposures: true,
              hook_enabled: false,
              allow_user_overrides: false,
              allow_script_control: false,
              locality: "local",
              updated_by: "mem_01h455vb4pex5vsknk084sn02q"
            }
          ],
          next: nil,
          total: 1
        },
        note: "live flags"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    flags =
      opts[:target].env_id
      |> Store.list(archived: input.archived == true)
      # R-19: a key whose grants match flag keys sees only those
      |> then(
        &Ket.Authz.filter_keys(actor, "flags:read", opts[:target], "flag", &1, fn f -> f.key end)
      )
      |> Enum.filter(
        &Ket.Repo.Page.matches?(input.q, [&1.key, &1.name, &1.description | &1.tags || []])
      )

    statuses = Lifecycle.statuses(opts[:target].project_id)

    flags =
      for f <- flags,
          input.value_type in [nil, to_string(f.value_type)],
          input.enabled in [nil, f.enabled],
          input.lifecycle_status in [nil, statuses[f.id]],
          do: f

    with {:ok, {page, next}} <- Ket.Repo.Page.list(flags, & &1.key, input.limit, input.after) do
      {:ok,
       %{flags: Enum.map(page, &EnvFlag.render(&1, statuses)), next: next, total: length(flags)}}
    end
  end
end
