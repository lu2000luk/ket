defmodule Ket.Ops.Forges.Schemas do
  @moduledoc false
  # shared views of the forge Ops (14 §4–§6): `forges.*`, `release_sources.*`, `artifact_sources.*`
  alias Ket.Forges.Source
  alias OpenApiSpex.Schema

  @ids %{
    org_id: "org_01h455vb4pex5vsknk084sn02q",
    project_id: "prj_01h455vb4pex5vsknk084sn02q",
    integration_id: "int_01h455vb4pex5vsknk084sn02q",
    source_id: "fsr_01h455vb4pex5vsknk084sn02q"
  }

  def ids, do: @ids

  def project_id, do: %Schema{type: :string, description: "Project id (`prj_...`)"}

  def source_input(config_description),
    do: %{
      project_id: project_id(),
      integration: %Schema{
        type: :string,
        maxLength: 200,
        description:
          "the forge install (`int_` id or name; kinds github, gitlab, bitbucket, bitbucket_dc, gitea, forgejo) " <>
            "visible from the project; required on first set"
      },
      repository: %Schema{
        type: :string,
        maxLength: 300,
        description:
          "owner/name (GitLab group/subgroup/project, Data Center PROJECT/slug); required on first set"
      },
      config: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          config_description <> " Merged into the stored config; a null value removes a key."
      },
      enabled: %Schema{type: :boolean, description: "false pauses polling and webhook imports"}
    }

  def source_view,
    do: %Schema{
      type: :object,
      nullable: true,
      description: "null when the project has none",
      properties: %{
        id: %Schema{type: :string, description: "`fsr_` id"},
        project_id: %Schema{type: :string},
        type: %Schema{type: :string, enum: ["release", "artifact"]},
        integration_id: %Schema{type: :string},
        repository: %Schema{type: :string},
        config: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the stored settings"
        },
        enabled: %Schema{type: :boolean},
        status: %Schema{type: :string, enum: ["new", "ok", "error"]},
        last_error: %Schema{type: :string, nullable: true},
        stats: %Schema{
          type: :object,
          additionalProperties: true,
          description:
            "counts of the last sync (imported, updated, skipped, queued ...) and its warnings"
        },
        last_sync_at: %Schema{type: :string, format: :"date-time", nullable: true},
        next_sync_at: %Schema{type: :string, format: :"date-time", nullable: true},
        inserted_at: %Schema{type: :string, format: :"date-time"},
        updated_at: %Schema{type: :string, format: :"date-time"}
      }
    }

  # the fields the caller sent: an absent `enabled` keeps the stored value
  def given(input), do: input |> Map.from_struct() |> Map.reject(fn {_k, v} -> is_nil(v) end)

  # one page of a list the forge returned whole: `after` is the key of the previous page's last item
  def page(list, key, input) do
    rest =
      case Map.get(input, :after) do
        nil -> list
        a -> list |> Enum.drop_while(&(key.(&1) != a)) |> Enum.drop(1)
      end

    {page, more} = Enum.split(rest, Map.get(input, :limit) || 50)
    {page, if(more != [], do: key.(List.last(page)))}
  end

  def view(nil), do: nil

  def view(%Source{} = s),
    do: %{
      id: s.id,
      project_id: s.project_id,
      type: to_string(s.type),
      integration_id: s.integration_id,
      repository: s.repository,
      config: s.config,
      enabled: s.enabled,
      status: to_string(s.status),
      last_error: s.last_error,
      stats: s.stats,
      last_sync_at: s.last_sync_at,
      next_sync_at: s.next_sync_at,
      inserted_at: s.inserted_at,
      updated_at: s.updated_at
    }

  def example(type, config, stats),
    do: %{
      id: @ids.source_id,
      project_id: @ids.project_id,
      type: type,
      integration_id: @ids.integration_id,
      repository: "acme/web",
      config: config,
      enabled: true,
      status: "ok",
      last_error: nil,
      stats: stats,
      last_sync_at: "2026-12-01T10:00:00.000000Z",
      next_sync_at: "2026-12-01T10:05:00.000000Z",
      inserted_at: "2026-11-30T09:00:00.000000Z",
      updated_at: "2026-12-01T10:00:00.000000Z"
    }
end
