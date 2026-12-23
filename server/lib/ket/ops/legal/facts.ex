defmodule Ket.Ops.Legal.FactsGet do
  @moduledoc "Op `legal_facts.get` (22 §18)."

  alias Ket.Legal.Facts
  alias Ket.Ops.Legal.Common

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalFactsGetInput",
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
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalFacts",
      type: :object,
      properties: %{facts: Common.facts_schema()}
    })
  end

  use Ket.Op,
    name: "legal_facts.get",
    summary: "Show the facts legal documents are filled from",
    description:
      "Returns what the install does in one environment, as legal templates read it (generated.*): subprocessors, " <>
        "infrastructure, transfers outside the EEA, processing activities, technical and organisational measures (toms), " <>
        "processing, retention, purposes, consent, cookies, the data request form. Each " <>
        "document version stores the snapshot it was rendered from.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/facts"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project},
        output: %{
          facts: %{
            "env" => %{"id" => Common.ids().env, "name" => "Production", "slug" => "production"},
            "retention" => [
              %{"kind" => "events", "label" => "product usage events and sessions", "days" => 365}
            ],
            "consent" => %{"mode" => "auto", "description" => "by region"}
          }
        },
        note: "the production environment (shortened)"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, env} <- Common.env_for(actor, opts[:target].project_id, input.env_id),
         do: {:ok, %{facts: Facts.snapshot(opts[:target].org_id, env)}}
  end
end

defmodule Ket.Ops.Legal.FactsDiff do
  @moduledoc "Op `legal_facts.diff` (22 §18)."

  alias Ket.Error
  alias Ket.Legal.{Documents, Facts}
  alias Ket.Ops.Legal.{Common, FactChange}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalFactsDiffInput",
      type: :object,
      properties: %{
        project_id: Common.project(),
        document_id: Common.document_id(),
        version: Common.number("a version of it (default: the current one)")
      },
      required: [:project_id, :document_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.{Common, FactChange}
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "LegalFactsDiff",
      type: :object,
      properties: %{
        version: Common.number("the version compared with today"),
        changes: %Schema{type: :array, items: FactChange}
      }
    })
  end

  use Ket.Op,
    name: "legal_facts.diff",
    summary: "Show what changed since a legal document was rendered",
    description:
      "Compares the facts a legal document version was rendered from with the install today: a subprocessor added or " <>
        "gone, a retention period or purpose changed. An empty list means its generated parts are still right.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/projects/:project_id/legal/facts/diff"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project, document_id: "DPA-2026-0001"},
        output: %{version: 1, changes: [FactChange.example()]},
        note: "a provider was added since"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    target = opts[:target]

    with {:ok, d} <- Documents.get(target.project_id, input.document_id),
         {:ok, v} <- Documents.version(d, input.version),
         :ok <- has_facts(d, v),
         {:ok, env} <- Facts.env(d.project_id, d.env_id) do
      {:ok,
       %{version: v.version, changes: Facts.diff(v.facts, Facts.snapshot(target.org_id, env))}}
    end
  end

  defp has_facts(d, %{facts: nil}),
    do:
      {:error, Error.new(:conflict, "#{d.number} is an uploaded PDF: Ket filled nothing into it")}

  defp has_facts(_d, _v), do: :ok
end

defmodule Ket.Ops.Legal.SettingsItem do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Legal.Common

  OpenApiSpex.schema(%{
    title: "LegalSettings",
    type: :object,
    properties: Common.settings_properties()
  })
end

defmodule Ket.Ops.Legal.SettingsGet do
  @moduledoc "Op `legal_settings.get` (22 §18)."

  alias Ket.Legal
  alias Ket.Ops.Legal.{Common, SettingsItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalSettingsGetInput",
      type: :object,
      properties: %{project_id: Common.project()},
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_settings.get",
    summary: "Get the project's legal settings",
    description:
      "Returns the owner's company facts that legal templates print as owner.* (legal name, address, privacy contact, " <>
        "signatory, governing law…; null when not set), the default locale and paper of documents, the cookies and legal " <>
        "bases policies name, the days of notice of a sub-processor change and the look of the public pages.",
    permission: "legal:read",
    scope: :project,
    input: Input,
    output: SettingsItem,
    http: {:get, "/api/v1/projects/:project_id/legal/settings"},
    risk: :read,
    toolset: :legal,
    examples: [
      %{
        input: %{project_id: Common.ids().project},
        output: Common.settings_example(),
        note: "the company facts"
      }
    ]

  @impl true
  def run(_actor, _input, opts),
    do: {:ok, opts[:target].project_id |> Legal.settings() |> Common.settings()}
end

defmodule Ket.Ops.Legal.SettingsUpdate do
  @moduledoc "Op `legal_settings.update` (22 §18)."

  alias Ket.{Legal, Op}
  alias Ket.Ops.Legal.{Common, SettingsItem}

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Legal.Common

    OpenApiSpex.schema(%{
      title: "LegalSettingsUpdateInput",
      type: :object,
      properties: Map.put(Common.settings_properties(), :project_id, Common.project()),
      required: [:project_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "legal_settings.update",
    summary: "Change the project's legal settings",
    description:
      "Changes the owner's company facts (merged; null or an empty text removes one), default locale, paper, cookies (the " <>
        "whole list), legal bases, notice days or the public pages (theme, texts, origins; merged). Documents already " <>
        "rendered keep their text; the next render uses the new facts, the pages change at once.",
    permission: "legal:admin",
    scope: :project,
    input: Input,
    output: SettingsItem,
    http: {:patch, "/api/v1/projects/:project_id/legal/settings"},
    risk: :write,
    toolset: :legal,
    idempotent: true,
    examples: [
      %{
        input: %{
          project_id: Common.ids().project,
          company: %{legal_name: "Acme Ltd", privacy_email: "privacy@acme.example"}
        },
        output: Common.settings_example(),
        note: "name and privacy contact"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    keys = [:company, :default_locale, :paper, :cookies, :legal_bases, :notice_days, :page]

    attrs =
      for {k, v} <- input |> Op.params() |> Map.take(keys), into: %{} do
        # `company` and `page` keep an explicit null: it removes the key
        {k, if(k == :cookies, do: Common.json(v), else: strings(v))}
      end

    with {:ok, {old, new}} <- Legal.update_settings(opts[:target].project_id, attrs) do
      changes =
        for k <- keys,
            Map.get(old, k) != Map.get(new, k),
            into: %{},
            do: {k, [Map.get(old, k), Map.get(new, k)]}

      {:ok, Common.settings(new), changes}
    end
  end

  # a cast object has atom keys; a null in it is one the caller wrote and removes the key
  defp strings(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), strings(v)} end)
  defp strings(v), do: v
end
