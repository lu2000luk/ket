defmodule Ket.Legal.Mail do
  @moduledoc """
  The mails around sub-processor changes (22 §13.2): `confirm` (a new subscriber), `notice` (a subscriber or the
  contacts of a DPA party), `answer` (to who objected) and `facts` (to the org's owners and admins). Sent by
  `Jobs.Mail` the way the document's environment sends email (`Ket.DataRequests.Mail`), else through `KET_SMTP_URL`.
  Job arguments name rows and hashes, never an address.
  """
  alias Ket.DataRequests

  alias Ket.Legal.{
    Copy,
    Document,
    Documents,
    Facts,
    Notices,
    Parties,
    Publishing,
    Request,
    Sealed,
    Subscriber,
    Subscribers,
    Tokens
  }

  alias Ket.Legal.DocumentVersion
  alias Ket.Messaging.Links
  alias Ket.{Repo, Tenancy}

  @type result :: :ok | {:cancel, String.t()} | {:error, term()}

  @doc "Whether mail with working links can be sent from an environment, else what is missing."
  @spec ready(String.t()) :: :ok | {:error, Ket.Error.t()}
  def ready(env_id) do
    cond do
      Links.base() == "" ->
        {:error,
         Ket.Error.new(
           :conflict,
           "the links in the email need the public address of this install: set KET_PUBLIC_URL"
         )}

      not DataRequests.Mail.available?(env_id) ->
        {:error,
         Ket.Error.new(
           :conflict,
           "nothing can send the email: add an email connection to the environment (Messaging, connections), or set KET_SMTP_URL"
         )}

      true ->
        :ok
    end
  end

  @doc "Sends the message of a job's `args`; rows that are gone or changed their mind get nothing."
  @spec deliver(map()) :: result()
  def deliver(%{"kind" => "confirm", "id" => id}) do
    with %Subscriber{status: "pending"} = s <- Repo.get(Subscriber, id),
         {:ok, s} <- Subscribers.open(s),
         {:ok, env} <- Facts.env(s.project_id, nil) do
      url = link("subscription", "confirm", [s.id])
      send_copy(env.id, s.project_id, s.locale, "confirm", s.id, s.email, %{"confirm_url" => url})
    else
      other -> gone(other)
    end
  end

  def deliver(%{"kind" => "notice", "version_id" => version_id} = args) do
    with %DocumentVersion{notice: %{} = notice} = v <- Repo.get(DocumentVersion, version_id),
         %Document{} = d <- Repo.get(Document, v.document_id),
         {:ok, to, locale, who, reason, values} <- recipient(d, args) do
      page = Documents.settings(d.project_id).page
      values = Map.put(values, "company", company(d.project_id))

      send_copy(d.env_id, d.project_id, locale, "notice", "#{v.id}-#{ref(who)}", to, %{
        "changes" => Notices.lines(notice["changes"], page, locale),
        "note" => notice["note"],
        "date" => notice["effective_at"],
        "url" => Publishing.url(d),
        "objection_url" => link("objection", "objection", [v.id | who]),
        "unsubscribe_url" => values["unsubscribe_url"],
        "reason" => Copy.text(page, locale, reason, values)
      })
    else
      other -> gone(other)
    end
  end

  def deliver(%{"kind" => "answer", "id" => id}) do
    with %Request{} = r <- Repo.get(Request, id),
         {:ok, %{"answer" => answer, "email" => to}} when is_binary(answer) and is_binary(to) <-
           Sealed.open(r),
         {:ok, env} <- request_env(r) do
      send_copy(env.id, r.project_id, nil, "answer", r.id, to, %{"answer" => answer})
    else
      {:ok, _} -> :ok
      other -> gone(other)
    end
  end

  # to staff, so in English and without the owner's texts
  def deliver(%{"kind" => "facts", "document_id" => id, "member_id" => member_id} = args) do
    with %Document{published_version: n} = d when n != nil <- Repo.get(Document, id),
         %{email: to} <- Tenancy.enabled_member(member_id) do
      next =
        cond do
          args["version"] ->
            "Version #{args["version"]} is ready: check it, then publish it and notify customers with " <>
              "subprocessors.publish_notice."

          args["problem"] ->
            "A new version could not be rendered: #{args["problem"]}"

          true ->
            "Render a new version and publish it when the document should say so."
        end

      DataRequests.Mail.send_text(d.env_id, "#{d.id}-facts-#{member_id}", to, %{
        subject: line("#{d.number}: the published #{d.title} is out of date"),
        text:
          "What changed since version #{n}:\n\n#{args["changes"]}\n\n#{next}\n\nThe public page still shows version #{n}: #{Publishing.url(d)}"
      })
    else
      other -> gone(other)
    end
  end

  defp request_env(%{document_id: id, project_id: project_id}) do
    d = id && Repo.get(Document, id)
    Facts.env(project_id, d && d.env_id)
  end

  defp recipient(_d, %{"subscriber_id" => id}) do
    with %Subscriber{status: "confirmed"} = s <- Repo.get(Subscriber, id),
         {:ok, s} <- Subscribers.open(s) do
      url = link("unsubscribe", "unsubscribe", [s.id])
      {:ok, s.email, s.locale, [s.id], "notice_reason_subscriber", %{"unsubscribe_url" => url}}
    end
  end

  defp recipient(d, %{"party_id" => id, "email_hash" => hash}) do
    with {:ok, p} <- Parties.get(d.project_id, id),
         hash = Base.decode16!(hash),
         to when is_binary(to) <- Notices.address(p, hash) do
      {:ok, to, d.locale, [p.id, {:email, hash}], "notice_reason_party",
       %{"party" => p.legal_name}}
    end
  end

  # one per recipient: a provider may drop a second message with the same reference
  defp ref([id]), do: id
  defp ref([id, {:email, <<hash::binary-8, _::binary>>}]), do: "#{id}-#{Base.encode16(hash)}"

  # nothing to send any more; a key service that does not answer is tried again
  defp gone({:error, %Ket.Error{code: :unavailable} = e}), do: {:error, e.message}
  defp gone(_), do: :ok

  defp link(path, kind, ids), do: "#{Links.base()}/p/v1/legal/#{path}/#{Tokens.sign(kind, ids)}"

  @doc "The name the pages and mails give the owner."
  @spec company(String.t()) :: String.t()
  def company(project_id) do
    project = Tenancy.get_project(project_id)
    Documents.settings(project_id).company["legal_name"] || (project && project.name) || "Ket"
  end

  defp send_copy(env_id, project_id, locale, key, ref, to, values) do
    page = Documents.settings(project_id).page
    values = Map.put_new(values, "company", company(project_id))

    text =
      page
      |> Copy.text(locale, key <> "_mail", values)
      |> String.replace(~r/\n{3,}/, "\n\n")
      |> String.trim()

    DataRequests.Mail.send_text(env_id, ref, to, %{
      subject: page |> Copy.text(locale, key <> "_subject", values) |> line(),
      text: text,
      headers: unsubscribe(values["unsubscribe_url"])
    })
  end

  # RFC 2369 and 8058: mail clients show their own unsubscribe button, which posts to the link
  defp unsubscribe(nil), do: %{}

  defp unsubscribe(url),
    do: %{
      "List-Unsubscribe" => "<#{url}>",
      "List-Unsubscribe-Post" => "List-Unsubscribe=One-Click"
    }

  # a header is one line
  defp line(text), do: text |> String.replace(~r/[\s[:cntrl:]]+/u, " ") |> String.trim()
end
