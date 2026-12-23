defmodule Ket.Integrations.Kinds.ESign.OpenSign do
  @moduledoc """
  Kind `opensign` (22 §15): the OpenSign API v1.2 (`createdocument`, `document/{id}`, `signinglinks`, `resendmail`) with an
  API token. OpenSign tells signers apart by their email address, so every signer of an envelope needs their own, and
  its `audit_trail` has who opened and signed.

  Callbacks (scheme `opensign`) are signed with the webhook security key that OpenSign makes under Settings → Webhook. An
  account has one webhook, so Ket never sets it by itself.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.ESign

  alias Ket.Integrations.ESign

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "OpenSign",
      category: :esign,
      description: "Legal documents signed at OpenSign, cloud or self-hosted.",
      inbound: [scheme: :opensign, secret_key: "webhook_key", oversize: :trigger],
      docs: "docs/guides/e-signature.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "api_token" => ESign.secret_schema("API token", "Settings → API token"),
        "webhook_key" =>
          ESign.secret_schema(
            "Webhook security key",
            "Settings → Webhook; without it Ket reads the state every hour",
            %{"minLength" => 16}
          ),
        "api_url" =>
          "The API with its version; default https://app.opensignlabs.com/api/v1.2"
          |> ESign.api_url_schema()
          |> Map.put("examples", [
            "https://eu-app.opensignlabs.com/api/v1.2",
            "https://sandbox.opensignlabs.com/api/v1.2"
          ])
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
    do: "set webhook_key to the security key OpenSign shows under Settings → Webhook"

  @impl Ket.Integrations.ESign
  def rules(_config),
    do: %{
      access_code: {~r/\A[0-9]{4,12}\z/, "4 to 12 digits"},
      embedded: true,
      unique_emails: true
    }

  defp api(inst, method, path, opts \\ []) do
    token = {"x-api-token", inst.credentials["api_token"] || ""}

    ESign.request(
      method,
      ESign.api_url(inst, "opensign") <> path,
      [token],
      [install: inst] ++ opts
    )
  end

  @impl Ket.Integrations.ESign
  def account(inst, _opts) do
    with {:ok, user} <- api(inst, "GET", "/getuser") do
      user = if is_map(user), do: user, else: %{}
      {:ok, %{account: user["email"], company: user["company"]}}
    end
  end

  @impl Ket.Integrations.ESign
  def create_envelope(inst, r, _opts) do
    body =
      %{
        file: Base.encode64(r.pdf),
        title: ESign.line(r.title, 255),
        note: r.message || "",
        timeToCompleteDays: r.expiry_days,
        signers: for({s, n} <- Enum.with_index(r.signers, 1), do: signer(s, n, r)),
        send_email: not r.embedded,
        sendInOrder: r.order == "sequential",
        send_in_order_strict: r.order == "sequential",
        enableOTP: false,
        auto_reminder: false,
        # the certificate stays a file of its own
        merge_certificate: false,
        cc: Enum.map(r.copies, & &1.email)
      }
      |> put(:redirect_url, r.return_url)

    with {:ok, answer} <- api(inst, "POST", "/createdocument", json: body),
         do:
           {:ok,
            %{
              external_id: is_map(answer) && answer["objectId"],
              signers: Map.new(r.signers, &{&1.ref, String.downcase(&1.email)})
            }}
  end

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp signer(s, n, r) do
    %{
      # a label of the signer within the document
      role: "signer #{n}",
      name: s.name,
      email: s.email,
      signer_role: "signer",
      widgets: for(f <- r.fields, f.signer == s.ref, do: widget(f))
    }
    |> put(:job_title, s.title)
    |> put(:access_code, s.access_code)
  end

  defp widget(f) do
    %{
      type: type(f.kind),
      page: f.page,
      x: round(f.x),
      y: round(f.y),
      w: round(f.w),
      h: round(f.h),
      options: options(f)
    }
  end

  defp type("date_signed"), do: "date"
  defp type("text"), do: "textbox"
  defp type(kind), do: kind

  defp options(%{kind: "date_signed"} = f),
    do: %{name: f.key, required: true, signing_date: true, format: "yyyy-MM-dd"}

  defp options(%{kind: "text"} = f),
    do: %{name: f.key, required: f.required, hint: f.label || ""}

  defp options(f), do: %{name: f.key, required: true}

  defp path(id), do: "/document/" <> URI.encode_www_form(id)

  @impl Ket.Integrations.ESign
  def status(inst, id, _opts) do
    with {:ok, %{"status" => status} = d} <- api(inst, "GET", path(id)) do
      signers = for a <- d["audit_trail"] || [], is_binary(a["email"]), do: signer_state(a)
      {:ok, %{status: envelope_status(status), reason: nil, signers: signers}}
    end
  end

  defp envelope_status(status) do
    case status |> to_string() |> String.downcase() do
      done when done in ~w(completed declined expired) -> done
      gone when gone in ~w(revoked voided deleted) -> "voided"
      _ -> "sent"
    end
  end

  defp signer_state(a) do
    {opened, signed} = {ESign.iso(a["viewed"]), ESign.iso(a["signed"])}

    %{
      id: String.downcase(a["email"]),
      status:
        cond do
          signed -> "signed"
          opened -> "opened"
          true -> "notified"
        end,
      opened_at: opened,
      signed_at: signed,
      declined_at: nil,
      reason: nil
    }
  end

  # both are links to stored files, without the token
  @impl Ket.Integrations.ESign
  def download(inst, id, _opts) do
    with {:ok, %{"file" => url} = d} when is_binary(url) <- api(inst, "GET", path(id)),
         {:ok, pdf} <- file(inst, url),
         {:ok, certificate} <- file(inst, d["certificate"]) do
      {:ok, %{pdf: pdf, certificate: certificate}}
    else
      {:ok, _} -> {:error, "OpenSign names no signed file"}
      error -> error
    end
  end

  defp file(_inst, url) when url in [nil, ""], do: {:ok, nil}

  defp file(inst, url),
    do: ESign.request("GET", url, [], accept: "application/pdf", install: inst)

  @impl Ket.Integrations.ESign
  def void(inst, id, reason, _opts),
    do: with({:ok, _} <- api(inst, "POST", path(id), json: %{reason: reason}), do: :ok)

  @impl Ket.Integrations.ESign
  def remind(inst, id, signers, _opts) do
    Enum.reduce_while(signers, :ok, fn s, :ok ->
      case api(inst, "POST", "/resendmail", json: %{document_id: id, email: s.email}) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @impl Ket.Integrations.ESign
  def signing_url(inst, id, s, _opts) do
    with {:ok, d} <- api(inst, "GET", "/signinglinks/" <> URI.encode_www_form(id)) do
      links = if is_map(d), do: List.wrap(d["signurl"]), else: []

      case Enum.find(links, &(String.downcase(to_string(&1["email"])) == s.id)) do
        %{"url" => url} when is_binary(url) ->
          {:ok, %{url: url, expires_at: nil, client_id: nil}}

        _ ->
          {:error, "OpenSign has no signing link for this signer any more"}
      end
    end
  end

  @impl Ket.Integrations.ESign
  def event(_inst, request, _opts) do
    case ESign.json(request) do
      %{"objectId" => id} when is_binary(id) -> {:ok, [id]}
      _ -> {:ok, :all}
    end
  end
end
