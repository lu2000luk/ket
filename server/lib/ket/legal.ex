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
    * **Settings** (`Ket.Legal.Settings`): the company facts behind `owner.*`, what signing uses, and what the owner
      changes in the generated lists: sub-processors (`Ket.Legal.Subprocessors`), processing activities
      (`Ket.Legal.Ropa`), cookies.
    * **Publishing** (`Ket.Legal.Publishing`, #425): policies at `/p/v1/legal/<org>/<project>/<slug>` with every past
      version (`Ket.Legal.Page` is their HTML, `KetWeb.Legal` serves them); `Refresh` looks daily for facts that
      changed since; `Notices` announces sub-processor changes to subscribers (`Subscribers`, `sps_`) and DPA parties,
      whose objections become `Requests` (`lrq_`).
    * **Request pages** (22 §16, #428): `RequestPages` (`lrp_`), public pages where customers ask for an agreement;
      `RequestForm` is what a page holds, `RequestFlow` the way of a request to its signed document, `RequestHtml` with
      `RequestCopy` the HTML, `KetWeb.LegalRequests` serves it.
    * **Built-in e-signature** (22 §14, #426): `Ket.Legal.Envelopes` (`lge_`: a document sent to signers `lgs_`),
      `Ket.Legal.Signing` (the signers' side, served by `KetWeb.LegalPages`), `Ket.Legal.Trail` (the hash chain of
      `legal_events`), `Ket.Legal.Completion` (the stamped PDF with its certificate), `Ket.Legal.Seal` (PAdES) and
      `Ket.Legal.Authorities` (who countersigns, stored signatures, the seal key).
    * **E-sign vendors** (22 §15, #427): `Ket.Legal.Provider` has an envelope signed at DocuSign, Dropbox Sign, Documenso or
      OpenSign (`Ket.Integrations.ESign`) instead.

    * **Helper** (`Ket.Agent.LegalAssist`, #429) uses `Ket.Legal.Consistency` (a text against the facts) and
      `Ket.Legal.Docx` (a counterparty's redline).

  The Ops `legal_templates.*`, `legal_parties.*`, `legal_documents.*`, `legal_facts.*`, `legal_settings.*`,
  `legal_envelopes.*`, `legal.verify_hash`, `legal_request_pages.*`, `legal_requests.*`, `subprocessors.*`, `subprocessor_subscribers.*` and
  `ropa.*` are in `Ket.Ops.Legal`, scripts reach a few through `utils.legal`.
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Actor,
      Ket.Audit,
      Ket.Compliance,
      Ket.Crashes,
      Ket.DataRequests,
      Ket.Error,
      Ket.Events,
      Ket.Exports,
      Ket.Feedback,
      Ket.Flags,
      Ket.Git,
      Ket.Groups,
      Ket.ID,
      Ket.Ingest,
      Ket.Integrations,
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
      Authorities,
      Builtin,
      Consistency,
      Copy,
      Document,
      Documents,
      DocumentVersion,
      Docx,
      Envelope,
      Envelopes,
      Facts,
      Jobs.Complete,
      Jobs.Daily,
      Jobs.Mail,
      Jobs.Provider,
      Jobs.Requests,
      Jobs.Sweep,
      Mail,
      Markdown,
      Notices,
      Overrides,
      Page,
      Parties,
      Party,
      Provider,
      Publishing,
      Render,
      RepoSource,
      Request,
      RequestCopy,
      RequestFlow,
      RequestForm,
      RequestHtml,
      RequestPage,
      RequestPages,
      Requests,
      Ropa,
      Seal,
      Sealed,
      Settings,
      Signature,
      Signer,
      Signing,
      SignText,
      SignTokens,
      Source,
      Subprocessors,
      Subscriber,
      Subscribers,
      Template,
      Templates,
      Tokens,
      TemplateVersion,
      Trail
    ]

  alias Ket.{Actor, Repo, Tenancy, Webhooks}
  alias Ket.Legal.{Documents, Facts, Jobs, Overrides, Provider, Settings}

  @doc "The Oban crontab entries of the daily job and of the hourly envelope sweep."
  def jobs, do: [crontab: [Jobs.Daily.cron(), Jobs.Sweep.cron()]]

  @doc "The project's legal settings (defaults when never saved)."
  defdelegate settings(project_id), to: Documents

  @doc """
  Changes the settings; the keys of `company`, `legal_bases`, `page` and `signing` are merged, an empty or null value
  removes one (an option of `signing` goes back to its default), `cookies` replaces the list. `esign_provider` is `ket`
  or the id or name of an e-sign integration. `{:ok, {old, new}}`.
  """
  @spec update_settings(String.t(), map()) ::
          {:ok, {Settings.t(), Settings.t()}} | {:error, Ecto.Changeset.t() | Ket.Error.t()}
  def update_settings(project_id, attrs) do
    old = Overrides.lock_settings(project_id)

    company =
      old.company
      |> Map.merge(Map.new(attrs[:company] || %{}, fn {k, v} -> {to_string(k), trim(v)} end))
      |> Map.reject(fn {_, v} -> v in [nil, ""] end)

    signing =
      old.signing
      |> Map.merge(Map.new(attrs[:signing] || %{}, fn {k, v} -> {to_string(k), v} end))
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    attrs =
      attrs
      |> Map.merge(%{company: company, signing: signing})
      |> merged(:legal_bases, old.legal_bases)
      |> merged(:page, old.page)

    with :ok <- authorities(project_id, attrs[:signing_authorities]),
         {:ok, attrs} <- esign_provider(project_id, attrs),
         {:ok, new} <- old |> Settings.changeset(attrs) |> Repo.insert_or_update(),
         do: {:ok, {old, new}}
  end

  # kept as the id: a renamed integration stays the default
  defp esign_provider(project_id, %{esign_provider: ref} = attrs) when is_binary(ref) do
    env =
      case Facts.env(project_id, nil) do
        {:ok, env} -> env.id
        _ -> nil
      end

    with {:ok, p} <- Provider.choose(project_id, env, ref),
         do: {:ok, %{attrs | esign_provider: if(p, do: p.id, else: "ket")}}
  end

  defp esign_provider(_project_id, attrs), do: {:ok, Map.delete(attrs, :esign_provider)}

  # the given keys over the stored ones; null removes one
  defp merged(attrs, key, old) do
    case attrs do
      %{^key => new} ->
        Map.put(attrs, key, old |> Map.merge(new) |> Map.reject(fn {_, v} -> is_nil(v) end))

      _ ->
        attrs
    end
  end

  defp authorities(_project_id, nil), do: :ok

  defp authorities(project_id, ids) do
    project = Tenancy.get_project(project_id)

    case Enum.find(ids, &(Tenancy.member_roles(&1, project.org_id, project_id) == [])) do
      nil ->
        :ok

      id ->
        {:error,
         Ket.Error.new(
           :invalid_input,
           "signing_authorities: #{id} is not an enabled member of the project (members.list)"
         )}
    end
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
      :renewal_days,
      :slug
    ])
  end
end
