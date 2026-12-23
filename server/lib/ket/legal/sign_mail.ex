defmodule Ket.Legal.SignMail do
  @moduledoc """
  The messages of the e-signature (22 §14.1), in the envelope's language, through the default email connection of the
  document's environment, else `KET_SMTP_URL` (`Ket.DataRequests.Mail`). A code is made here, right before sending, and
  only its hash is stored. A message that no longer fits (the envelope closed, the signer signed) is dropped.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.DataRequests.Mail
  alias Ket.Legal.{Documents, Envelope, Envelopes, Sealed, Settings, Signer, SignText, SignTokens}
  alias Ket.{Repo, Tenancy}

  @type result :: :ok | {:cancel, String.t()} | {:error, String.t()}

  @doc "Sends message `kind` to a signer."
  @spec signer(String.t(), String.t()) :: result()
  def signer(id, kind) do
    with %Signer{} = s <- Repo.get(Signer, id),
         %Envelope{} = e <- Repo.get(Envelope, s.envelope_id),
         true <- fits?(kind, e, s),
         {:ok, data} <- Sealed.open(s) do
      send_to(e, %{s | data: data}, data["email"], data["name"], kind, "#{s.id}-#{kind}")
    else
      {:error, e} -> {:error, e.message}
      _ -> :ok
    end
  end

  @doc "Tells a member how the envelope they sent ended, or (`blocked`) that it needs them."
  @spec sender(String.t(), String.t(), String.t()) :: result()
  def sender(envelope_id, member_id, kind) do
    with %Envelope{} = e <- Repo.get(Envelope, envelope_id),
         %{disabled_at: nil} = m <- Tenancy.get_member(member_id),
         {:ok, vars} <- about(e, kind) do
      send_to(e, nil, m.email, m.name || m.email, kind, "#{e.id}-#{kind}-#{m.id}", vars)
    else
      {:error, e} -> {:error, e.message}
      _ -> :ok
    end
  end

  # the member it stopped at (`Ket.Legal.Completion` takes them in this order)
  defp about(e, "blocked") do
    waiting =
      from(s in Signer,
        where: s.envelope_id == ^e.id and s.auto and s.status == "waiting",
        order_by: s.position,
        limit: 1
      )

    with true <- Envelope.open?(e),
         %Signer{} = s <- Repo.one(waiting),
         {:ok, data} <- Sealed.open(s),
         do: {:ok, %{"member" => data["name"]}}
  end

  defp about(_e, _kind), do: {:ok, %{}}

  defp fits?(kind, e, s) when kind in ~w(request reminder),
    do: Envelope.open?(e) and s.status in Signer.asked()

  # who has signed (or gets a copy) proves the mailbox again to fetch the signed file
  defp fits?("code", e, _s), do: e.status in ~w(sent in_progress completed)
  defp fits?("completed", e, _s), do: e.status == "completed"
  defp fits?(kind, e, _s), do: e.status == kind

  defp send_to(e, s, to, name, kind, delivery_id, more \\ %{}) do
    {:ok, d, _v} = Envelopes.subject(e)
    settings = Documents.settings(e.project_id)
    env = Envelopes.mail_env(d)

    {attached, files} =
      if kind == "completed", do: attach(e, s, d, settings, env), else: {%{}, []}

    vars =
      %{
        "name" => name,
        "company" => Envelopes.company(settings),
        "title" => d.title,
        "number" => d.number,
        "message" => e.message || "",
        "url" => url(e, s),
        "expires" => SignText.at(e.expires_at),
        "sha256" => e.final_sha256,
        "error" => e.error || "",
        "verify_url" => Mail.base() <> "/p/v1/legal/verify"
      }
      |> Map.merge(attached)
      |> Map.merge(more)
      |> Map.merge(if kind == "code", do: code(s, settings), else: %{})

    text = e.locale |> SignText.t("mail_#{kind}_body", vars) |> String.replace(~r/\n{3,}/, "\n\n")

    Mail.send_mail(env, delivery_id, to, %{
      # one line, whatever a title holds
      subject:
        e.locale |> SignText.t("mail_#{kind}_subject", vars) |> String.replace(~r/[\r\n]+/, " "),
      text: text,
      html: Mail.html(text),
      attachments: files
    })
  end

  # a new code replaces the one before
  defp code(s, settings) do
    minutes = Settings.signing(settings)["code_ttl_min"]
    code = SignTokens.code()

    Repo.update_all(from(x in Signer, where: x.id == ^s.id),
      set: [
        code_hash: SignTokens.hash(:code, s.id, code),
        code_expires_at: DateTime.add(DateTime.utc_now(), minutes, :minute),
        code_attempts: 0
      ]
    )

    %{"code" => code, "minutes" => minutes}
  end

  defp attach(e, s, d, settings, env) do
    max = Settings.signing(settings)["attach_max_mb"] * 1024 * 1024

    with true <- e.final_bytes <= max and Mail.attachments?(env),
         {:ok, pdf} <- Envelopes.final_pdf(e) do
      {%{"attached" => SignText.t(e.locale, "mail_attached")},
       [%{name: "#{d.number}-signed.pdf", type: "application/pdf", data: pdf}]}
    else
      _ -> {%{"attached" => SignText.t(e.locale, "mail_link", %{"url" => url(e, s)})}, []}
    end
  end

  # a member signs and reads in the dashboard, everybody else on the signing page
  defp url(_e, %{verification: v} = s) when v != "member", do: url(s)
  defp url(e, _), do: dashboard(e)

  @doc "The signing page of a signer by email."
  def url(%Signer{id: id}), do: "#{Mail.base()}/p/v1/sign/#{id |> SignTokens.link() |> elem(0)}"

  defp dashboard(e) do
    {:ok, d, _} = Envelopes.subject(e)

    with %{} = p <- Tenancy.get_project(e.project_id),
         %{} = org <- Tenancy.get_org(p.org_id),
         %{} = env <- Tenancy.get_environment(Envelopes.mail_env(d) || "") do
      "#{Mail.base()}/#{org.slug}/#{p.slug}/#{env.slug}/compliance/legal?envelope=#{e.id}"
    else
      _ -> Mail.base()
    end
  end
end
