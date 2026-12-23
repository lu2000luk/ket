defmodule Ket.Integrations.Kinds.ESign.Documenso do
  @moduledoc """
  Kind `documenso` (22 §15): the cloud or a self-hosted Documenso. API v2 envelopes (create, then distribute); an
  instance that answers 404 to them is older and gets API v1 (documents, a presigned upload, fields, send). The external
  id of a v1 document is `v1:<id>`, so everything after the create knows which API to ask.

  Boxes are percentages of the page. `embedded` turns Documenso's emails off; a signer signs at their `/sign/<token>` page.
  Callbacks carry the webhook's secret in `X-Documenso-Secret` (scheme `documenso`): the secret of the install's inbound
  endpoint, entered in Documenso with its URL.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.ESign

  alias Ket.Integrations.ESign

  @languages ~w(de en fr es it nl pl pt-BR ja ko zh)

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Documenso",
      category: :esign,
      description: "Legal documents signed at Documenso, cloud or self-hosted.",
      inbound: [scheme: :documenso, oversize: :trigger],
      docs: "docs/guides/e-signature.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "api_token" => ESign.secret_schema("API token", "Settings → API tokens of the team"),
        "api_url" =>
          ESign.api_url_schema(
            "Address of a self-hosted Documenso; default https://app.documenso.com"
          )
      },
      "required" => ["api_token"]
    }

  @impl Ket.Integrations.Kind
  def capabilities, do: [ESign.capability()]

  @impl Ket.Integrations.Kind
  def test(inst, opts), do: account(inst, opts)

  @impl Ket.Integrations.Kind
  def health(inst, _opts), do: ESign.health(inst)

  @impl Ket.Integrations.Kind
  def receive(inst, request, opts), do: ESign.receive(inst, request, opts)

  @impl Ket.Integrations.ESign
  def webhook_help,
    do:
      "the secret of the webhook in Documenso must be the one of the integration's inbound endpoint (rotate it " <>
        "with integrations.rotate_inbound_secret to see a new one)"

  @impl Ket.Integrations.ESign
  def rules(_config), do: %{access_code: nil, embedded: true}

  defp host(inst), do: ESign.api_url(inst, "documenso")

  defp api(inst, method, path, opts \\ []) do
    {headers, opts} = Keyword.pop(opts, :headers, [])
    # the token as it is, without "Bearer"
    auth = {"authorization", inst.credentials["api_token"] || ""}
    ESign.request(method, host(inst) <> "/api" <> path, [auth | headers], [install: inst] ++ opts)
  end

  @impl Ket.Integrations.ESign
  def account(inst, _opts) do
    case api(inst, "GET", "/v2/envelope", query: %{"perPage" => 1}) do
      {:ok, _} ->
        {:ok, %{account: host(inst), api: "v2"}}

      {:error, "HTTP 404" <> _} ->
        with {:ok, _} <- api(inst, "GET", "/v1/documents", query: %{"perPage" => 1}),
             do: {:ok, %{account: host(inst), api: "v1"}}

      error ->
        error
    end
  end

  # --- create -------------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.ESign
  def create_envelope(inst, r, _opts) do
    payload =
      Jason.encode!(%{
        type: "DOCUMENT",
        title: ESign.line(r.title, 255),
        externalId: r.ref,
        recipients: Enum.map(r.signers, &recipient(&1, r)) ++ Enum.map(r.copies, &copy(&1, r)),
        meta:
          Map.merge(meta_v1(r), %{envelopeExpirationPeriod: %{unit: "day", amount: r.expiry_days}})
      })

    {type, body} =
      ESign.multipart([{"payload", payload}, {"files", r.filename, "application/pdf", r.pdf}])

    case api(inst, "POST", "/v2/envelope/create", headers: [{"content-type", type}], body: body) do
      {:ok, %{"id" => id}} when is_binary(id) -> distribute(inst, id, r)
      {:ok, _} -> {:ok, %{external_id: nil, signers: %{}}}
      {:error, "HTTP 404" <> _} -> create_v1(inst, r)
      error -> error
    end
  end

  defp recipient(s, r) do
    %{
      email: s.email,
      name: s.name,
      role: "SIGNER",
      signingOrder: s.order,
      fields:
        for f <- r.fields, f.signer == s.ref do
          Map.merge(percent(f, r), %{identifier: 0, type: type(f.kind), page: f.page})
          |> put_meta(f)
        end
    }
  end

  defp copy(c, r),
    do: %{email: c.email, name: c.name, role: "CC", signingOrder: length(r.signers) + 1}

  # a share of the page from its top left, 0 to 100
  defp percent(f, r) do
    page = Enum.at(r.pages, f.page - 1)
    share = fn n, all -> Float.round(n * 100 / all, 3) end

    %{
      positionX: share.(f.x, page.w),
      positionY: share.(f.y, page.h),
      width: share.(f.w, page.w),
      height: share.(f.h, page.h)
    }
  end

  defp type("signature"), do: "SIGNATURE"
  defp type("initials"), do: "INITIALS"
  defp type("date_signed"), do: "DATE"
  defp type("text"), do: "TEXT"

  defp put_meta(field, %{kind: "text"} = f),
    do: Map.put(field, :fieldMeta, %{type: "text", label: f.label || "", required: f.required})

  defp put_meta(field, _f), do: field

  defp meta_v1(r) do
    %{
      subject: ESign.line(r.title, 254),
      signingOrder: if(r.order == "parallel", do: "PARALLEL", else: "SEQUENTIAL"),
      distributionMethod: if(r.embedded, do: "NONE", else: "EMAIL"),
      language: if(r.locale in @languages, do: r.locale, else: "en")
    }
    |> put(:message, r.message)
    |> put(:redirectUrl, r.return_url)
  end

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  # a draft nobody was asked to sign must not stay behind
  defp distribute(inst, id, r) do
    case api(inst, "POST", "/v2/envelope/distribute", json: %{envelopeId: id}) do
      {:ok, %{"recipients" => recipients}} when is_list(recipients) ->
        {:ok, %{external_id: id, signers: ids(r, recipients)}}

      {:ok, _} ->
        {:ok, %{external_id: id, signers: %{}}}

      error ->
        undo(error, void(inst, id, "Not sent", []))
    end
  end

  defp undo({:error, message}, :ok), do: {:error, "it could not be sent: " <> message}
  defp undo(error, _failed), do: error

  defp ids(r, recipients) do
    signers = Enum.filter(recipients, &(&1["role"] in [nil, "SIGNER"]))
    ESign.by_email(r.signers, signers, & &1["email"], &(&1["id"] || &1["recipientId"]))
  end

  # --- API v1 -------------------------------------------------------------------------------------------------------

  defp create_v1(inst, r) do
    people =
      Enum.map(
        r.signers,
        &(&1 |> Map.take([:name, :email]) |> Map.merge(%{role: "SIGNER", signingOrder: &1.order}))
      ) ++
        Enum.map(r.copies, &copy(&1, r))

    body = %{
      title: ESign.line(r.title, 255),
      externalId: r.ref,
      recipients: people,
      meta: meta_v1(r)
    }

    case api(inst, "POST", "/v1/documents", json: body) do
      {:ok, %{"uploadUrl" => upload, "documentId" => id, "recipients" => recipients}} ->
        fill_v1(inst, id, upload, r, ids(r, recipients))

      {:ok, _} ->
        {:ok, %{external_id: nil, signers: %{}}}

      error ->
        error
    end
  end

  defp fill_v1(inst, id, upload, r, signers) do
    send = %{sendEmail: not r.embedded}

    with {:ok, _} <- upload(inst, upload, r.pdf),
         :ok <- fields_v1(inst, id, r, signers),
         {:ok, _} <- api(inst, "POST", "/v1/documents/#{id}/send", json: send) do
      {:ok, %{external_id: "v1:#{id}", signers: signers}}
    else
      error -> undo(error, void(inst, "v1:#{id}", "Not sent", []))
    end
  end

  # presigned: no token
  defp upload(inst, url, pdf),
    do: ESign.request("PUT", url, [{"content-type", "application/pdf"}], body: pdf, install: inst)

  defp fields_v1(inst, id, r, signers) do
    Enum.reduce_while(r.fields, :ok, fn f, :ok ->
      at = percent(f, r)

      field =
        %{
          recipientId: String.to_integer(signers[f.signer]),
          type: type(f.kind),
          pageNumber: f.page,
          pageX: at.positionX,
          pageY: at.positionY,
          pageWidth: at.width,
          pageHeight: at.height
        }
        |> put_meta(f)

      case api(inst, "POST", "/v1/documents/#{id}/fields", json: field) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # --- afterwards ---------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.ESign
  def status(inst, id, _opts) do
    with {:ok, %{"status" => status} = e} <- read(inst, id) do
      signers =
        for r <- e["recipients"] || [], r["role"] in [nil, "SIGNER"], do: signer_state(r)

      status =
        case status do
          "COMPLETED" -> "completed"
          "REJECTED" -> "declined"
          "CANCELLED" -> "voided"
          _ -> "sent"
        end

      {:ok, %{status: status, reason: nil, signers: signers}}
    end
  end

  defp read(inst, "v1:" <> id), do: api(inst, "GET", "/v1/documents/" <> esc(id))
  defp read(inst, id), do: api(inst, "GET", "/v2/envelope/" <> esc(id))

  defp esc(id), do: URI.encode_www_form(id)

  defp signer_state(r) do
    signed = ESign.iso(r["signedAt"])

    {status, signed_at, declined_at} =
      case r["signingStatus"] do
        "SIGNED" -> {"signed", signed, nil}
        "REJECTED" -> {"declined", nil, signed}
        _ -> {if(r["readStatus"] == "OPENED", do: "opened", else: "notified"), nil, nil}
      end

    %{
      id: to_string(r["id"]),
      status: status,
      opened_at: nil,
      signed_at: signed_at,
      declined_at: declined_at,
      reason: r["rejectionReason"]
    }
  end

  @impl Ket.Integrations.ESign
  def download(inst, "v1:" <> id, _opts) do
    # the certificate is part of the file
    with {:ok, %{"downloadUrl" => url}} <- api(inst, "GET", "/v1/documents/#{esc(id)}/download"),
         {:ok, pdf} <- ESign.request("GET", url, [], accept: "application/pdf", install: inst),
         do: {:ok, %{pdf: pdf, certificate: nil}}
  end

  def download(inst, id, _opts) do
    with {:ok, %{"envelopeItems" => [%{"id" => item} | _]}} <- read(inst, id),
         {:ok, pdf} <-
           api(inst, "GET", "/v2/envelope/item/#{esc(item)}/download",
             query: %{"version" => "signed"},
             accept: "application/pdf"
           ) do
      {:ok, %{pdf: pdf, certificate: certificate(inst, id)}}
    else
      {:ok, _} -> {:error, "Documenso names no file of the envelope"}
      error -> error
    end
  end

  # not on every version, and the signed file is what counts
  defp certificate(inst, id) do
    case api(inst, "GET", "/v2/envelope/#{esc(id)}/certificate/download",
           accept: "application/pdf"
         ) do
      {:ok, pdf} -> pdf
      _ -> nil
    end
  end

  @impl Ket.Integrations.ESign
  def void(inst, "v1:" <> id, _reason, _opts),
    do: with({:ok, _} <- api(inst, "DELETE", "/v1/documents/" <> esc(id)), do: :ok)

  def void(inst, id, reason, _opts) do
    case api(inst, "POST", "/v2/envelope/cancel", json: %{envelopeId: id, reason: reason}) do
      {:ok, _} ->
        :ok

      # drafts, and versions without cancel: deleting ends it too
      {:error, "HTTP 40" <> _} ->
        with {:ok, _} <- api(inst, "POST", "/v2/envelope/delete", json: %{envelopeId: id}),
             do: :ok

      error ->
        error
    end
  end

  @impl Ket.Integrations.ESign
  def remind(inst, id, signers, _opts) do
    ids = Enum.map(signers, &String.to_integer(&1.id))

    result =
      case id do
        "v1:" <> v1 ->
          api(inst, "POST", "/v1/documents/#{esc(v1)}/resend", json: %{recipients: ids})

        _ ->
          api(inst, "POST", "/v2/envelope/redistribute", json: %{envelopeId: id, recipients: ids})
      end

    with {:ok, _} <- result, do: :ok
  end

  @impl Ket.Integrations.ESign
  def signing_url(inst, id, s, _opts) do
    with {:ok, e} <- read(inst, id) do
      case Enum.find(e["recipients"] || [], &(to_string(&1["id"]) == s.id)) do
        %{"token" => token} when is_binary(token) ->
          {:ok, %{url: "#{host(inst)}/sign/#{esc(token)}", expires_at: nil, client_id: nil}}

        _ ->
          {:error, "Documenso does not know this signer any more"}
      end
    end
  end

  @impl Ket.Integrations.ESign
  def event(_inst, request, _opts) do
    case ESign.json(request) do
      %{"payload" => %{} = p} ->
        ids = List.wrap(p["envelopeId"]) ++ if(p["id"], do: ["v1:#{p["id"]}"], else: [])
        {:ok, Enum.filter(ids, &is_binary/1)}

      _ ->
        {:ok, :all}
    end
  end
end
