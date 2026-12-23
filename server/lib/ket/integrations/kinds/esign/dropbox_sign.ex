defmodule Ket.Integrations.Kinds.ESign.DropboxSign do
  @moduledoc """
  Kind `dropbox_sign` (22 §15): API v3 with an API key. Boxes go as `form_fields_per_document`: with a `page` their
  position counts in 72 per inch on a page scaled to the width of US Letter, their size in 80 per inch. Text tags would
  have to be written into the PDF, which would no longer be the file on record.

  `embedded` needs the `client_id` of an API app; the app shows the URL of `signing_url/4` with Dropbox Sign's
  `hellosign-embedded` library. Expiry is Ket's (it cancels the request): `expires_at` is not in every plan.

  Callbacks (scheme `dropbox_sign`) go to the account's or the app's callback URL and are signed with the API key. The
  final PDF ends with Dropbox Sign's audit trail, there is no separate certificate.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.ESign

  alias Ket.Integrations.ESign
  alias Ket.Webhooks.Verify

  @letter_width 612

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Dropbox Sign",
      category: :esign,
      description: "Legal documents signed at Dropbox Sign (HelloSign).",
      inbound: [scheme: :dropbox_sign, secret_key: "api_key", oversize: :trigger],
      docs: "docs/guides/e-signature.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "api_key" => ESign.secret_schema("API key", nil, %{"minLength" => 16}),
        "client_id" => %{
          "type" => "string",
          "maxLength" => 100,
          "title" => "API app client ID",
          "description" => "Needed for embedded signing; its branding applies"
        },
        "test_mode" => %{
          "type" => "boolean",
          "title" => "Test mode",
          "description" => "Free requests that are not legally binding"
        }
      },
      "required" => ["api_key"]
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
    do: "api_key must be the account's primary API key, Dropbox Sign signs its callbacks with it"

  @impl Ket.Integrations.ESign
  def rules(config),
    do: %{
      access_code: {~r/\A[A-Za-z0-9]{4,12}\z/, "4 to 12 letters and digits"},
      embedded: is_binary(config["client_id"]) || "set client_id of an API app on the integration"
    }

  defp api(inst, method, path, opts \\ []) do
    basic = Base.encode64((inst.credentials["api_key"] || "") <> ":")

    {body, headers} =
      case opts[:form_data] do
        nil ->
          {[], []}

        parts ->
          parts
          |> ESign.multipart()
          |> then(fn {type, body} -> {[body: body], [{"content-type", type}]} end)
      end

    ESign.request(
      method,
      ESign.base("dropbox_sign") <> path,
      [{"authorization", "Basic " <> basic} | headers],
      Keyword.delete(opts, :form_data) ++ body
    )
  end

  @impl Ket.Integrations.ESign
  def account(inst, _opts) do
    with {:ok, %{"account" => a}} <- api(inst, "GET", "/account") do
      {:ok,
       %{
         account_id: a["account_id"],
         account: a["email_address"],
         callback_url: a["callback_url"],
         requests_left: get_in(a, ["quotas", "api_signature_requests_left"])
       }}
    end
  end

  # --- requests -----------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.ESign
  def create_envelope(inst, r, _opts) do
    signers =
      for {s, i} <- Enum.with_index(r.signers), {k, v} <- signer(s, r.order), v != nil do
        {"signers[#{i}][#{k}]", v}
      end

    copies = for {c, i} <- Enum.with_index(r.copies), do: {"cc_email_addresses[#{i}]", c.email}

    parts = form(inst, r) ++ signers ++ copies

    path =
      if r.embedded, do: "/signature_request/create_embedded", else: "/signature_request/send"

    with {:ok, answer} <- api(inst, "POST", path, form_data: parts) do
      request = (is_map(answer) && answer["signature_request"]) || %{}

      ids =
        ESign.by_email(
          r.signers,
          request["signatures"] || [],
          & &1["signer_email_address"],
          & &1["signature_id"]
        )

      {:ok, %{external_id: request["signature_request_id"], signers: ids}}
    end
  end

  defp form(inst, r) do
    [
      {"files[0]", r.filename, "application/pdf", r.pdf},
      {"title", ESign.line(r.title, 255)},
      {"subject", ESign.line(r.title, 255)},
      {"message", String.slice(r.message || "", 0, 5000)},
      {"metadata[ket_envelope]", r.ref},
      {"allow_decline", "1"},
      {"test_mode", if(inst.config["test_mode"] == true, do: "1", else: "0")},
      {"form_fields_per_document", Jason.encode!(fields(r))}
    ] ++
      option("client_id", inst.config["client_id"]) ++
      option("signing_redirect_url", if(not r.embedded, do: r.return_url))
  end

  defp option(_name, nil), do: []
  defp option(name, value), do: [{name, value}]

  defp signer(s, order),
    do: [
      {"name", s.name},
      {"email_address", s.email},
      {"order", if(order == "sequential", do: s.order - 1)},
      {"pin", s.access_code}
    ]

  defp fields(r) do
    index = r.signers |> Enum.with_index() |> Map.new(fn {s, i} -> {s.ref, i} end)

    for f <- r.fields do
      scale = @letter_width / Enum.at(r.pages, f.page - 1).w
      size = scale * 80 / 72

      %{
        document_index: 0,
        api_id: f.key,
        name: f.label || f.key,
        type: f.kind,
        required: f.required,
        signer: index[f.signer],
        page: f.page,
        x: round(f.x * scale),
        y: round(f.y * scale),
        width: round(f.w * size),
        height: round(f.h * size)
      }
    end
  end

  defp path(id), do: "/" <> URI.encode_www_form(id)

  @impl Ket.Integrations.ESign
  def status(inst, id, _opts) do
    with {:ok, %{"signature_request" => %{} = r}} <-
           api(inst, "GET", "/signature_request" <> path(id)) do
      signatures = r["signatures"] || []
      problem = Enum.find_value(signatures, & &1["error"])

      status =
        cond do
          r["is_complete"] == true -> "completed"
          r["is_declined"] == true -> "declined"
          r["has_error"] == true -> "failed"
          true -> "sent"
        end

      {:ok, %{status: status, reason: problem, signers: Enum.map(signatures, &signer_state/1)}}
    end
  end

  defp signer_state(s) do
    declined = s["status_code"] == "declined"

    %{
      id: s["signature_id"],
      status:
        cond do
          s["status_code"] == "signed" -> "signed"
          declined -> "declined"
          s["last_viewed_at"] != nil -> "opened"
          true -> "notified"
        end,
      opened_at: ESign.iso(s["last_viewed_at"]),
      signed_at: ESign.iso(s["signed_at"]),
      declined_at: nil,
      reason: if(declined, do: s["decline_reason"])
    }
  end

  @impl Ket.Integrations.ESign
  def download(inst, id, _opts) do
    case api(inst, "GET", "/signature_request/files" <> path(id),
           query: %{"file_type" => "pdf"},
           accept: "application/pdf"
         ) do
      {:ok, pdf} -> {:ok, %{pdf: pdf, certificate: nil}}
      {:error, "HTTP 409" <> _} -> {:error, "Dropbox Sign is still making the signed PDF"}
      error -> error
    end
  end

  # cancelling does not take a reason
  @impl Ket.Integrations.ESign
  def void(inst, id, _reason, _opts),
    do: with({:ok, _} <- api(inst, "POST", "/signature_request/cancel" <> path(id)), do: :ok)

  @impl Ket.Integrations.ESign
  def remind(inst, id, signers, _opts) do
    Enum.reduce_while(signers, :ok, fn s, :ok ->
      form = %{"email_address" => s.email, "name" => s.name}

      case api(inst, "POST", "/signature_request/remind" <> path(id), form: form) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @impl Ket.Integrations.ESign
  def signing_url(inst, _id, s, _opts) do
    case api(inst, "GET", "/embedded/sign_url" <> path(s.id)) do
      {:ok, %{"embedded" => %{"sign_url" => url} = e}} ->
        {:ok,
         %{url: url, expires_at: expires(e["expires_at"]), client_id: inst.config["client_id"]}}

      {:ok, _} ->
        {:error, "Dropbox Sign returned no signing URL"}

      error ->
        error
    end
  end

  defp expires(at) when is_integer(at), do: DateTime.from_unix!(at)
  defp expires(_), do: nil

  @impl Ket.Integrations.ESign
  def event(_inst, %{body: ""}, _opts), do: {:ok, :all}

  def event(_inst, request, _opts) do
    json = Verify.form_field(request.headers["content-type"], request.body, "json")

    case json && Jason.decode(json) do
      {:ok, %{"signature_request" => %{"signature_request_id" => id}}} when is_binary(id) ->
        {:ok, [id]}

      # callback_test, account and template events
      _ ->
        {:ok, []}
    end
  end
end
