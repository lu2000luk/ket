defmodule Ket.Ops.Legal.ActivityItem do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Legal.Ropa
  alias Ket.Ops.Legal.Common
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "LegalProcessingActivity",
    type: :object,
    nullable: true,
    properties: %{
      key:
        Common.string("names the activity in ropa.update_manual; also the key of its legal basis"),
      source:
        Common.string("generated: a feature this environment uses; manual: added by a member", %{
          enum: ~w(generated manual)
        }),
      name: Common.string(""),
      purpose: Common.string(""),
      legal_basis: Common.string("GDPR Art 6, in words"),
      data_subjects: Common.string(""),
      data:
        Common.string(
          "categories of data; analytics names the personal properties of the event catalog"
        ),
      recipients: Common.string(""),
      transfers: Common.string("recipients outside the EEA with their safeguard"),
      retention: Common.string(""),
      hidden: %Schema{type: :boolean, description: "left out of the record"},
      overridden: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "fields a member replaced"
      }
    }
  })

  @doc false
  def view(nil), do: nil

  def view(a),
    do:
      a
      |> Map.take([:key, :source, :hidden | Ropa.fields()])
      |> Map.put(:overridden, Enum.map(a.overridden, &to_string/1))

  @doc false
  def example(over \\ %{}) do
    Map.merge(
      %{
        key: "crashes",
        source: "generated",
        name: "Crash and error reports",
        purpose: "to find and fix errors and keep the service secure",
        legal_basis: "legitimate interests, Art 6(1)(f)",
        data_subjects: "end users of our apps and websites",
        data: "error reports with device details, user ids and attachments",
        recipients: "Slack Technologies, LLC",
        transfers:
          "Slack Technologies, LLC (US): EU Standard Contractual Clauses (Art 46(2)(c) GDPR)",
        retention: "90 days",
        hidden: false,
        overridden: []
      },
      over
    )
  end
end

defmodule Ket.Ops.Legal.RopaCommon do
  @moduledoc false
  # what the ropa Ops read once: the env, its recipients and the activities, hidden ones too
  alias Ket.Legal
  alias Ket.Legal.{Facts, Ropa, Subprocessors}
  alias Ket.Ops.Legal.Common

  def read(actor, target, env_ref) do
    with {:ok, env} <- Common.env_for(actor, target.project_id, env_ref) do
      settings = Legal.settings(target.project_id)
      recipients = target.org_id |> Subprocessors.list(env, settings) |> Enum.reject(& &1.hidden)

      {:ok,
       %{
         env: env,
         settings: settings,
         activities: Ropa.list(env, settings, recipients),
         facts: Facts.snapshot(target.org_id, env, settings)
       }}
    end
  end
end

defmodule Ket.Ops.Legal.RopaGet do
  @moduledoc "Op `ropa.get` (22 §13.3, §18)."

  alias Ket.Ops.Legal.{ActivityItem, Common, RopaCommon}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "RopaGetInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        env_id: Common.env("the environment to read; default: the first production one")
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{ActivityItem, Common}
    alias OpenApiSpex.Schema

    list = %Schema{type: :array, items: %Schema{type: :object, additionalProperties: true}}

    OpenApiSpex.schema(%{
      title: "Ropa",
      type: :object,
      properties: %{
        env_id: Common.string("the environment read"),
        organisation: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the company facts of legal_settings"
        },
        activities: %Schema{type: :array, items: ActivityItem},
        recipients: %Schema{list | description: "sub-processors and infrastructure"},
        transfers: %Schema{list | description: "recipients outside the EEA"},
        retention: %Schema{list | description: "days per kind of data; null: until deleted"},
        measures: %Schema{list | description: "technical and organisational measures (Art 32)"}
      }
    })
  end

  use Ket.Op,
    name: "ropa.get",
    summary: "Get the record of processing activities",
    description:
      "Returns the record of processing activities (GDPR Art 30) of one environment: one activity per feature it uses, " <>
        "plus those added by hand, with purposes, legal basis, data, recipients, transfers, retention and the security " <>
        "measures. The ropa document prints it (template ket-ropa). A starting point, not legal advice.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/ropa"},
    risk: :read,
    toolset: :legal,
    page_items: :activities,
    examples: [
      %{
        input: %{project_id: Common.ids().project},
        output: %{
          env_id: Common.ids().env,
          organisation: %{legal_name: "Acme Ltd", address: "1 Main Street, Dublin 1, Ireland"},
          activities: [ActivityItem.example()],
          recipients: [
            %{name: "Slack Technologies, LLC", purpose: "alert notifications", country: "US"}
          ],
          transfers: [%{name: "Slack Technologies, LLC", country: "US"}],
          retention: [%{category: "crash and error reports", days: 90}],
          measures: [
            %{title: "Encryption", gdpr: "Art 32(1)(a)", measures: ["TLS on public listeners"]}
          ]
        },
        note: "the production environment (shortened)"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, r} <- RopaCommon.read(actor, opts[:target], input.env_id) do
      {:ok,
       %{
         env_id: r.env.id,
         organisation: r.settings.company,
         activities: Enum.map(r.activities, &ActivityItem.view/1),
         recipients: r.facts["subprocessors"] ++ r.facts["infrastructure"],
         transfers: r.facts["transfers"],
         retention: r.facts["retention"],
         measures: r.facts["toms"]
       }}
    end
  end
end

defmodule Ket.Ops.Legal.RopaExport do
  @moduledoc "Op `ropa.export` (22 §13.3, §18)."

  alias Ket.Exports.{Csv, Xlsx}
  alias Ket.Legal.{Ropa, Settings}
  alias Ket.Ops.Legal.{Common, RopaCommon}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "RopaExportInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        env_id: Common.env("the environment to read; default: the first production one"),
        format:
          Common.string(
            "xlsx (default): a sheet each for activities, recipients, retention, measures and the organisation; csv: the activities",
            %{
              enum: ~w(xlsx csv)
            }
          )
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "RopaExport",
      type: :object,
      properties: %{
        filename: Common.string(""),
        content_type: Common.string(""),
        data: Common.string("the file, base64"),
        bytes: Common.number("")
      }
    })
  end

  @csv "text/csv"
  @xlsx "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
  @labels [
    name: "Activity",
    purpose: "Purpose",
    legal_basis: "Legal basis",
    data_subjects: "Data subjects",
    data: "Categories of data",
    recipients: "Recipients",
    transfers: "Transfers outside the EEA",
    retention: "Kept for"
  ]

  use Ket.Op,
    name: "ropa.export",
    summary: "Export the record of processing activities",
    description:
      "Returns the record of processing activities (GDPR Art 30) as an Excel workbook or a CSV file of the activities, " <>
        "base64 in data. Hidden activities are left out. For a dated PDF render the ropa document instead.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/ropa/export"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, format: "csv"},
        output: %{
          filename: "ropa-2026-12-10.csv",
          content_type: @csv,
          data: "QWN0aXZpdHksUHVycG9zZQ0K",
          bytes: 18
        },
        note: "the activities as CSV"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    format = input.format || "xlsx"

    with {:ok, r} <- RopaCommon.read(actor, opts[:target], input.env_id),
         {:ok, file} <- file(format, r) do
      {:ok,
       %{
         filename: "ropa-#{Date.utc_today()}.#{format}",
         content_type: if(format == "csv", do: @csv, else: @xlsx),
         data: Base.encode64(file),
         bytes: byte_size(file)
       }}
    end
  end

  defp file("csv", r), do: {:ok, Csv.encode(Keyword.values(@labels), activities(r))}

  # a random name in the temp directory, never input
  # sobelow_skip ["Traversal.FileModule"]
  defp file("xlsx", r) do
    path =
      Path.join(
        System.tmp_dir!(),
        "ket-ropa-" <> Base.encode16(:crypto.strong_rand_bytes(8)) <> ".xlsx"
      )

    company = r.settings.company
    f = r.facts

    sheets = [
      {:table, "Activities", Keyword.values(@labels), activities(r)},
      {:table, "Recipients",
       [
         "Name",
         "Host",
         "Purpose",
         "Personal data",
         "Location",
         "Country",
         "Transfer safeguard",
         "Agreement",
         "Since"
       ],
       for(
         e <- f["subprocessors"] ++ f["infrastructure"],
         do: Enum.map(~w(name host purpose data location country safeguard dpa_url since), &e[&1])
       )},
      {:table, "Retention", ["Data", "Days"],
       for(x <- f["retention"], do: [x["category"], x["days"] || "until deleted"])},
      {:table, "Measures", ["Measure", "GDPR", "Details"],
       for(m <- f["toms"], line <- m["measures"], do: [m["title"], m["gdpr"], line])},
      {:pairs, "Organisation",
       [{"Environment", r.env.name}, {"Date", Date.to_iso8601(Date.utc_today())}] ++
         for({k, what} <- Settings.company(), v = company[to_string(k)], do: {what, v})}
    ]

    try do
      with {:ok, _} <- Xlsx.write(path, sheets, title: "Record of processing activities"),
           do: File.read(path)
    after
      File.rm(path)
    end
  end

  defp activities(r) do
    true = Keyword.keys(@labels) == Ropa.fields()
    for a <- r.activities, not a.hidden, do: Enum.map(Ropa.fields(), &a[&1])
  end
end

defmodule Ket.Ops.Legal.RopaUpdateManual do
  @moduledoc "Op `ropa.update_manual` (22 §13.3, §18)."

  alias Ket.Legal.{Overrides, Ropa}
  alias Ket.Op
  alias Ket.Ops.Legal.{ActivityItem, Common, RopaCommon}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "RopaUpdateManualInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        key: Common.string("an activity of ropa.get; leave it out to add one", %{maxLength: 100}),
        name: Common.nullable("", %{maxLength: 300}),
        purpose: Common.nullable("", %{maxLength: 1000}),
        legal_basis:
          Common.nullable("in words, e.g. legal obligation, Art 6(1)(c)", %{maxLength: 500}),
        data_subjects: Common.nullable("e.g. employees", %{maxLength: 1000}),
        data: Common.nullable("categories of data", %{maxLength: 1000}),
        recipients: Common.nullable("", %{maxLength: 1000}),
        transfers:
          Common.nullable("countries outside the EEA and the safeguard", %{maxLength: 1000}),
        retention: Common.nullable("", %{maxLength: 300}),
        hidden: %Schema{type: :boolean, description: "leave it out of the record"},
        remove: %Schema{
          type: :boolean,
          description:
            "delete an activity added by hand, or drop every correction of a generated one"
        }
      },
      required: [:project_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{ActivityItem, Common}

    OpenApiSpex.schema(%{
      title: "RopaActivityResult",
      type: :object,
      properties: %{key: Common.string(""), activity: ActivityItem}
    })
  end

  use Ket.Op,
    name: "ropa.update_manual",
    summary: "Add or correct a processing activity",
    description: """
    Without key adds an activity Ket cannot see to the record of processing (payroll, accounting: name, purpose,
    data_subjects and data are needed). With key changes it, or corrects a generated activity (null gives the generated
    text back), or hides it. activity is null after a manual one was removed, or when the environment does not use the
    feature of a generated one. The legal basis of a consent purpose is better set in legal_settings.update.
    """,
    permission: "legal:write",
    scope: :project,
    input: Input,
    output: Output,
    http: {:patch, "/api/v1/projects/:project_id/legal/ropa"},
    risk: :write,
    toolset: :legal,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          name: "Payroll",
          purpose: "to pay our staff",
          data_subjects: "employees",
          data: "bank details, salaries, tax data",
          legal_basis: "legal obligation, Art 6(1)(c)",
          retention: "10 years"
        },
        output: %{
          key: "manual:1",
          activity:
            ActivityItem.example(%{
              key: "manual:1",
              source: "manual",
              name: "Payroll",
              purpose: "to pay our staff",
              data_subjects: "employees",
              data: "bank details, salaries, tax data",
              legal_basis: "legal obligation, Art 6(1)(c)",
              recipients: "none",
              transfers: "none",
              retention: "10 years"
            })
        },
        note: "processing outside this install"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    fields = Ropa.fields()

    patch =
      input
      |> Op.params()
      |> Map.take([:hidden, :remove | fields])
      |> Map.merge(Op.nulls(opts, fields))

    rules = %{known: Ropa.keys(), required: ~w(name purpose data_subjects data)a}

    with {:ok, key, old, new} <-
           Overrides.update(target.project_id, :activities, input.key, patch, rules),
         {:ok, r} <- RopaCommon.read(actor, target, nil) do
      activity = Enum.find(r.activities, &(&1.key == key))
      {:ok, %{key: key, activity: ActivityItem.view(activity)}, %{key => [old, new]}}
    end
  end
end
