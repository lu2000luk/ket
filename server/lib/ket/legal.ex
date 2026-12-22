defmodule Ket.Legal do
  @moduledoc """
  Legal documents (22 Part C, R-41, #424): agreements the owner offers its customers (DPA with the SCC annex, BAA,
  custom ones), its compliance records and its policies, filled from what the install knows. Templates and texts are
  starting points, not legal advice.

    * **Templates** (`Ket.Legal.Templates`, `lgt_`): built in (`Ket.Legal.Builtin`), stored with drafts and versions,
      or `legal/<key>.md` in the project's repository (`Ket.Legal.RepoSource`); Markdown with strict Liquid and
      signature tags, checked by `Ket.Legal.Render`.
    * **Parties** (`Ket.Legal.Parties`, `lgp_`): counterparties; the names and emails of their people are sealed.
    * **Documents** (`Ket.Legal.Documents`, `lgd_`) and their immutable versions (`ldv_`): rendered text, PDF with its
      SHA-256 and signature field boxes, and the facts it was made from (`Ket.Legal.Facts`).
    * **Settings** (`Ket.Legal.Settings`): the company facts behind `owner.*`.

  The Ops `legal_templates.*`, `legal_parties.*`, `legal_documents.*`, `legal_facts.*` and `legal_settings.*` are in
  `Ket.Ops.Legal`, scripts reach a few through `utils.legal`.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Compliance,
      Ket.Error,
      Ket.Flags,
      Ket.Git,
      Ket.ID,
      Ket.Messaging,
      Ket.Repo,
      Ket.Scripts,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Vault,
      Ket.Webhooks
    ],
    exports: [
      Builtin,
      Document,
      Documents,
      DocumentVersion,
      Facts,
      Jobs.Daily,
      Markdown,
      Parties,
      Party,
      Render,
      RepoSource,
      Sealed,
      Settings,
      Source,
      Template,
      Templates,
      TemplateVersion
    ]

  alias Ket.{Actor, Repo, Tenancy, Webhooks}
  alias Ket.Legal.{Documents, Jobs, Settings}

  @doc "The Oban crontab entry of the daily job."
  def jobs, do: [crontab: [Jobs.Daily.cron()]]

  @doc "The project's legal settings (defaults when never saved)."
  defdelegate settings(project_id), to: Documents

  @doc "Changes the settings; `company` keys are merged, an empty or null value removes a fact. `{:ok, {old, new}}`."
  @spec update_settings(String.t(), map()) ::
          {:ok, {Settings.t(), Settings.t()}} | {:error, Ecto.Changeset.t()}
  def update_settings(project_id, attrs) do
    old = settings(project_id)

    company =
      old.company
      |> Map.merge(Map.new(attrs[:company] || %{}, fn {k, v} -> {to_string(k), trim(v)} end))
      |> Map.reject(fn {_, v} -> v in [nil, ""] end)

    with {:ok, new} <-
           old |> Settings.changeset(Map.put(attrs, :company, company)) |> Repo.insert_or_update(),
         do: {:ok, {old, new}}
  end

  defp trim(v) when is_binary(v), do: String.trim(v)
  defp trim(v), do: v

  @doc "The legal file at an object key, opened (`Ket.Legal.Documents.file/1`)."
  defdelegate file(key), to: Documents

  @doc "Sends `legal_document.expiring` for the documents whose reminder is due on `today`."
  @spec remind(Date.t()) :: :ok
  def remind(today) do
    Documents.renewals(today, fn d ->
      if project = Tenancy.get_project(d.project_id) do
        Webhooks.enqueue_org(
          "legal_document.expiring",
          project.org_id,
          %Actor{kind: :system},
          event(d)
        )
      end
    end)

    :ok
  end

  @doc "The object of `legal_document.*` webhook events: no text, no people."
  @spec event(Ket.Legal.Document.t()) :: map()
  def event(d) do
    Map.take(d, [
      :id,
      :project_id,
      :number,
      :type,
      :title,
      :status,
      :party_id,
      :effective_at,
      :expires_at,
      :renewal_days
    ])
  end
end
