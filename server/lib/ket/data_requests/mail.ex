defmodule Ket.DataRequests.Mail do
  @moduledoc """
  The messages to a requester (14 §17.1, §18.2), sent by `Jobs.Mail`: through the environment's default email
  connection (`Ket.Messaging.Connections`), else `KET_SMTP_URL`. A secret (link token, code) is made here, right before
  sending, and only its hash is stored, so no job argument or log holds one. Every message but `verify` goes to an
  address that was proven the requester's (`contact_ok`), except `needs_info` and `rejected`, which a member decided to
  send.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Alerts.SMTP
  alias Ket.DataRequests.{Definition, Form, Limits, Submission, Submissions, Tokens}
  alias Ket.Messaging.{Channels, Connections, Links}
  alias Ket.Messaging.Templates.Liquid
  alias Ket.{Repo, Tenancy}

  @by_member ~w(needs_info rejected)

  @doc "Whether the environment can send email."
  @spec available?(String.t() | nil) :: boolean()
  def available?(env_id),
    do: smtp() != nil or (env_id != nil and Connections.default_of(env_id, "email") != nil)

  defp smtp do
    case Application.get_env(:ket, :boot, [])[:smtp_url] do
      url when is_binary(url) and url != "" -> url
      _ -> nil
    end
  end

  @doc "`KET_PUBLIC_URL`, or `\"\"`."
  @spec base() :: String.t()
  def base, do: Links.base()

  @doc "The page of `kind` (`verify`, `status`, `download`) for a link token (#275 serves them)."
  @spec url(String.t(), String.t()) :: String.t()
  def url(kind, token), do: "#{base()}/p/v1/dsr/#{kind}/#{token}"

  @doc """
  Sends message `kind` of submission `s`; `extra` adds template variables. `first?` is false on a job's retry, which
  is not counted again. `:ok` (sent, or nothing to send), `{:cancel, reason}` for a refused message, `{:error, reason}`
  to retry.
  """
  @spec deliver(Form.t(), Submission.t(), String.t(), map(), boolean()) ::
          :ok | {:cancel, String.t()} | {:error, String.t()}
  def deliver(f, s, kind, extra \\ %{}, first? \\ true) do
    with true <- may?(f, s, kind, first?),
         {:ok, to} <- Submissions.contact(s) do
      vars = Map.merge(vars(f, s, kind, first?), extra)
      send_mail(f.env_id, "#{s.id}-#{kind}", to, render(f, s, kind, vars))
    else
      _ -> :ok
    end
  end

  defp may?(f, %{status: "unverified"} = s, "verify", first?),
    do: not first? or Limits.mail?(f, s)

  defp may?(_f, _s, "verify", _first?), do: false
  defp may?(_f, _s, kind, _first?) when kind in @by_member, do: true
  defp may?(_f, s, _kind, _first?), do: s.contact_ok

  defp vars(f, s, kind, first?) do
    project = Tenancy.get_project(f.project_id)
    {status, hash} = Tokens.status(s.env_id, s.id)
    # the secret the hash came from may have been rotated since the submission
    if kind != "verify" and hash != s.status_token_hash, do: set(s, status_token_hash: hash)

    %{
      "app" => (project && project.name) || f.name,
      "type" => s.request_type,
      "request" => Definition.label(f, s.request_type, s.locale),
      "status_url" => url("status", status),
      "deadline" => s.deadline_at && s.deadline_at |> DateTime.to_date() |> Date.to_iso8601()
    }
    |> Map.merge(secret(f, s, kind, first?))
  end

  # a new verification replaces the one before
  defp secret(f, s, "verify", first?) do
    v = f.verification
    now = DateTime.utc_now()
    inc = if first?, do: [emails_sent: 1], else: []

    case Definition.email_mode(f, s.request_type) do
      "code" ->
        {code, hash} = Tokens.code(s)
        expires = DateTime.add(now, v["code_ttl_s"])
        set(s, [code_hash: hash, code_expires_at: expires, code_attempts: 0], inc)
        %{"code" => code, "valid" => duration(v["code_ttl_s"])}

      _ ->
        {token, hash} = Tokens.mint(s.id)
        set(s, [verify_hash: hash, verify_expires_at: DateTime.add(now, v["link_ttl_s"])], inc)
        %{"verify_url" => url("verify", token), "valid" => duration(v["link_ttl_s"])}
    end
  end

  defp secret(_f, s, "export_ready", _first?) do
    {token, hash} = Tokens.mint(s.id)
    set(s, download_hash: hash, downloads: 0, download_attempts: 0)
    %{"download_url" => url("download", token)}
  end

  defp secret(_f, s, "export_code", _first?) do
    {code, hash} = Tokens.code(s)
    set(s, download_code_hash: hash, download_attempts: 0)
    %{"code" => code}
  end

  defp secret(_f, _s, _kind, _first?), do: %{}

  defp set(s, fields, inc \\ []) do
    fields = Keyword.put(fields, :updated_at, DateTime.utc_now())
    q = from(x in Submission, where: x.id == ^s.id)
    q |> Repo.update_all(if(inc == [], do: [set: fields], else: [set: fields, inc: inc]))
  end

  defp duration(s) when s >= 7_200, do: "#{div(s, 3_600)} hours"
  defp duration(s), do: "#{max(div(s, 60), 1)} minutes"

  @doc "Message `kind` with `vars`: `%{subject, text, html}`."
  @spec render(Form.t(), Submission.t() | map(), String.t(), map()) :: map()
  def render(f, s, kind, vars) do
    tpl = Definition.email(f, kind, s.locale)

    text =
      tpl["body"] |> liquid(:text, vars) |> String.replace(~r/\n{3,}/, "\n\n") |> String.trim()

    %{subject: liquid(tpl["subject"], :header, vars), text: text, html: html(text)}
  end

  # templates were parsed when the form was saved
  defp liquid(src, mode, vars) do
    with {:ok, tpl, _} <- Liquid.parse(src, mode),
         {:ok, out, _unknown} <- Liquid.render(tpl, vars, mode: mode) do
      out
    else
      _ -> ""
    end
  end

  @doc "`text` as HTML paragraphs, its links clickable."
  @spec html(String.t()) :: String.t()
  def html(text) do
    text
    |> String.split(~r/\n\s*\n/)
    |> Enum.map_join("\n", fn p ->
      linked =
        Regex.replace(~r{https?://[^\s<>"&]+}, Plug.HTML.html_escape(p), fn url ->
          ~s(<a href="#{url}">#{url}</a>)
        end)

      "<p>" <> String.replace(linked, "\n", "<br>") <> "</p>"
    end)
  end

  @doc """
  Sends the text `m` (`%{subject, text}`, optional `headers`: name → value) to one address the way this environment sends email; `ref` names the
  message to the provider. The answers of `deliver/5`.
  """
  @spec send_text(String.t(), String.t(), String.t(), map()) ::
          :ok | {:cancel, String.t()} | {:error, String.t()}
  def send_text(env_id, ref, to, m),
    do: send_mail(env_id, ref, to, Map.put(m, :html, html(m.text)))

  @doc "Whether what sends the environment's email takes attachments (a script provider gets JSON)."
  @spec attachments?(String.t() | nil) :: boolean()
  def attachments?(env_id) do
    case env_id && Connections.default_of(env_id, "email") do
      nil -> true
      c -> not String.starts_with?(c.provider, "script:")
    end
  end

  @doc """
  Sends message `m` (`subject`, `text`, `html`, optional `headers`: name → value, and `attachments`:
  `[%{name:, type:, data:}]`) to the address `to` through the environment's default email connection, else `KET_SMTP_URL` (nil: no environment). The e-signature
  (`Ket.Legal.SignMail`) sends through it too.
  """
  @spec send_mail(String.t() | nil, String.t(), String.t(), map()) ::
          :ok | {:cancel, String.t()} | {:error, String.t()}
  def send_mail(env_id, delivery_id, to, m) do
    case env_id && Connections.default_of(env_id, "email") do
      nil ->
        plain(to, m)

      c ->
        msg = %{
          "delivery_id" => delivery_id,
          "to" => %{"email" => to},
          "subject" => m.subject,
          "html" => m.html,
          "text" => m.text,
          "headers" => m[:headers] || %{},
          "attachments" => m[:attachments] || [],
          "category" => "transactional"
        }

        with {:ok, secrets} <- Connections.secrets(c),
             do: c |> Channels.send(secrets, msg) |> result()
    end
  end

  defp plain(to, m) do
    case smtp() do
      nil ->
        {:error, "no email channel"}

      url ->
        opts = [headers: m[:headers] || %{}, attachments: m[:attachments] || []]
        url |> SMTP.send([to], m.subject, m.text, opts) |> result()
    end
  end

  defp result(:ok), do: :ok
  defp result({:ok, _}), do: :ok
  defp result({:ok, _, _}), do: :ok
  defp result({:rejected, r}), do: {:cancel, short(r)}
  defp result({:rejected, r, _}), do: {:cancel, short(r)}
  defp result({_, %{message: m}}), do: {:error, short(m)}
  defp result({_, r}), do: {:error, short(r)}

  # a provider may repeat the recipient in its answer: job errors keep no address
  defp short(r),
    do:
      r
      |> to_string()
      |> String.replace(~r/[^\s<>"',;:]+@[^\s<>"',;:]+/, "[address]")
      |> String.slice(0, 300)
end
