defmodule Ket.Ops.Cohorts.ImportCsv do
  @moduledoc "Op `cohorts.import_csv` (02 §10.6 static cohorts: CSV upload)."

  alias Ket.Ops.Cohorts.Cohort
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsImportCsvInput",
      type: :object,
      properties: %{
        project_id: %Schema{type: :string, description: "Project id (`prj_...`)"},
        id: %Schema{
          type: :string,
          description: "an existing static id-list cohort (`coh_`); omit to create one"
        },
        name: %Schema{type: :string, minLength: 1, maxLength: 200},
        description: %Schema{type: :string, maxLength: 1000},
        csv: %Schema{type: :string, maxLength: 8_388_608, description: "the CSV text"},
        id_type: %Schema{
          type: :string,
          enum: ["app_user_id", "distinct_id", "user_id"],
          default: "app_user_id"
        },
        column: %Schema{
          description: "header name, or 0-based index (default 0)",
          oneOf: [%Schema{type: :string, maxLength: 200}, %Schema{type: :integer, minimum: 0}]
        },
        delimiter: %Schema{type: :string, enum: [",", ";", "\t"], default: ","},
        mode: %Schema{type: :string, enum: ["replace", "append"], default: "replace"}
      },
      required: [:project_id, :csv],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CohortsImportCsvOutput",
      type: :object,
      properties: %{
        cohort: Cohort,
        accepted: %Schema{type: :integer, description: "distinct ids taken"},
        duplicates: %Schema{type: :integer},
        rejected_count: %Schema{type: :integer},
        rejected: %Schema{
          type: :array,
          items: %Schema{type: :object},
          description: "[{line, reason}], the first 100"
        }
      }
    })
  end

  use Ket.Op,
    name: "cohorts.import_csv",
    summary: "Upload a CSV of ids as a static cohort",
    description: """
    Creates a static cohort from CSV text (one id per row; `column` picks a header name or index; a first row named
    app_user_id, distinct_id, user_id or id is a header), or with `id` replaces or appends (`mode`) the ids of an
    existing static cohort. At most 100000 distinct ids and 8 MiB. Rows with an empty, too long (200 bytes) or
    invalid id (`user_id` takes usr_ ids) or unbalanced quotes are rejected and reported by line; repeats are
    counted. Members are materialized in the background.
    """,
    permission: "cohorts:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/projects/:project_id/cohorts/import_csv"},
    risk: :write,
    toolset: :cohorts,
    examples: [
      %{
        input: %{
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          name: "Beta testers",
          csv: "app_user_id\nu-1\nu-2\n"
        },
        output: %{
          accepted: 2,
          duplicates: 0,
          rejected_count: 0,
          rejected: [],
          cohort: %{
            id: "coh_01h455vb4pex5vsknk084sn02r",
            project_id: "prj_01h455vb4pex5vsknk084sn02q",
            name: "Beta testers",
            description: nil,
            kind: "static",
            definition: %{id_type: "app_user_id", id_count: 2},
            created_at: "2026-03-01T10:00:00.000Z",
            updated_at: "2026-03-01T10:00:00.000Z"
          }
        },
        note: "a new static cohort"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    params = Ket.Op.params(input)
    project_id = opts[:target].project_id

    old =
      with id when is_binary(id) <- params[:id],
           {:ok, c} <- Ket.Cohorts.get(project_id, id),
           do: c,
           else: (_ -> nil)

    with :ok <- name(params),
         {:ok, c, report} <- Ket.Cohorts.import_csv(project_id, params) do
      changes = %{
        definition: [old && Cohort.summary(old.definition), Cohort.summary(c.definition)]
      }

      {:ok, Map.put(report, :cohort, Cohort.render(c, false)), changes}
    end
  end

  defp name(%{id: id}) when is_binary(id), do: :ok
  defp name(%{name: n}) when is_binary(n), do: :ok
  defp name(_), do: {:error, Ket.Error.new(:invalid_input, "name is required for a new cohort")}
end
