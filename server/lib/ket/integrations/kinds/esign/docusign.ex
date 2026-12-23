defmodule Ket.Integrations.Kinds.ESign.DocuSign do
  @moduledoc """
  Kind `docusign` (22 §15): eSignature REST v2.1 with a JWT grant (integration key, user id, RSA key; the user consents
  to the app once in a browser). The API base comes from `/oauth/userinfo`; it and the access token are cached for less
  than the token's hour.

  Tabs are placed by coordinates (72 per inch from the top left). An `embedded` signer gets a `clientUserId`, DocuSign
  mails them nothing and `signing_url/4` makes a recipient view (it works once, for five minutes).

  With a Connect HMAC key each envelope brings its own `eventNotification`, so no Connect configuration has to be made;
  the key signs the callbacks (scheme `docusign`). Without one Ket reads the state every hour.
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.ESign

  alias Ket.Integrations.{ESign, Obs}

  @scopes "signature impersonation"
  # DocuSign tokens live an hour
  @token_ttl :timer.minutes(50)
  @hosts %{"demo" => "account-d.docusign.com", "production" => "account.docusign.com"}

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "DocuSign",
      category: :esign,
      description: "Legal documents signed at DocuSign.",
      inbound: [scheme: :docusign, secret_key: "hmac_key", oversize: :trigger],
      docs: "docs/guides/e-signature.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "environment" => %{
          "type" => "string",
          "enum" => ["production", "demo"],
          "title" => "Environment",
          "description" => "demo: a developer account (account-d.docusign.com)"
        },
        "integration_key" => %{
          "type" => "string",
          "maxLength" => 100,
          "title" => "Integration key",
          "description" => "The client ID of your app under Apps and Keys"
        },
        "user_id" => %{
          "type" => "string",
          "maxLength" => 100,
          "title" => "User ID",
          "description" => "The API user ID (a GUID) envelopes are sent as"
        },
        "account_id" => %{
          "type" => "string",
          "maxLength" => 100,
          "title" => "Account ID",
          "description" => "Default: the user's default account"
        },
        "brand_id" => %{
          "type" => "string",
          "maxLength" => 100,
          "title" => "Brand ID",
          "description" => "The DocuSign brand of emails and pages"
        },
        "private_key" =>
          ESign.secret_schema("RSA private key", "The PEM key pair made for the app", %{
            "maxLength" => 8192
          }),
        "hmac_key" =>
          ESign.secret_schema(
            "Connect HMAC key",
            "Connect → Connect keys; without it Ket reads the state every hour",
            %{"minLength" => 16}
          )
      },
      "required" => ["environment", "integration_key", "user_id", "private_key"]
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
    do: "set hmac_key to an active key of DocuSign under Connect → Connect keys"

  @impl Ket.Integrations.ESign
  def rules(_config),
    do: %{access_code: {~r/\A.{1,50}\z/u, "at most 50 characters"}, embedded: true}

  # --- auth ---------------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.ESign
  def account(inst, _opts) do
    with {:ok, a} <- fresh_session(inst),
         do:
           {:ok,
            %{
              account_id: a.account_id,
              account: a.name,
              webhooks: if(inst.credentials["hmac_key"], do: "connect", else: "hourly poll")
            }}
  end

  # `%{token, base, account_id, name}`, cached per set of credentials
  defp session(inst) do
    key = session_key(inst)

    case Cachex.get(Obs.cache(), key) do
      {:ok, %{} = session} ->
        {:ok, session}

      _ ->
        with {:ok, session} <- fresh_session(inst) do
          Cachex.put(Obs.cache(), key, session, expire: @token_ttl)
          {:ok, session}
        end
    end
  end

  defp session_key(inst),
    do:
      {:docusign, :crypto.hash(:sha256, :erlang.term_to_binary({inst.config, inst.credentials}))}

  defp fresh_session(inst) do
    with {:ok, token} <- token(inst),
         {:ok, %{"accounts" => accounts}} when is_list(accounts) <-
           ESign.request("GET", auth(inst) <> "/oauth/userinfo", bearer(token)),
         {:ok, a} <- pick(accounts, inst.config["account_id"]),
         :ok <- docusign_host(a["base_uri"]) do
      {:ok,
       %{
         token: token,
         base: String.trim_trailing(a["base_uri"], "/"),
         account_id: a["account_id"],
         name: a["account_name"]
       }}
    else
      {:ok, _} -> {:error, "DocuSign returned no accounts for the user"}
      error -> error
    end
  end

  defp auth(inst), do: ESign.base("docusign_" <> (inst.config["environment"] || "production"))
  defp bearer(token), do: [{"authorization", "Bearer " <> token}]

  defp pick(accounts, nil),
    do: found(Enum.find(accounts, hd(accounts ++ [nil]), & &1["is_default"]))

  defp pick(accounts, id), do: found(Enum.find(accounts, &(&1["account_id"] == id)), id)

  defp found(a, id \\ nil)
  defp found(%{} = a, _id), do: {:ok, a}
  defp found(nil, nil), do: {:error, "the DocuSign user has no account"}

  defp found(nil, id),
    do: {:error, "the DocuSign user is not in account #{id}: correct account_id or leave it out"}

  # the token goes to this host next
  defp docusign_host(url) do
    host = is_binary(url) && URI.parse(url).host

    if is_binary(host) and
         (String.ends_with?(host, [".docusign.net", ".docusign.com"]) or
            host in ESign.allow_hosts()),
       do: :ok,
       else: {:error, "DocuSign named an API host that is not DocuSign's"}
  end

  defp token(inst) do
    now = System.os_time(:second)

    claims = %{
      "iss" => inst.config["integration_key"],
      "sub" => inst.config["user_id"],
      "aud" => @hosts[inst.config["environment"] || "production"],
      "iat" => now,
      "exp" => now + 3600,
      "scope" => @scopes
    }

    with {:ok, jwt} <- sign(claims, inst.credentials["private_key"] || "") do
      form = %{
        "grant_type" => "urn:ietf:params:oauth:grant-type:jwt-bearer",
        "assertion" => jwt
      }

      case ESign.request("POST", auth(inst) <> "/oauth/token", [], form: form) do
        {:ok, %{"access_token" => t}} when is_binary(t) -> {:ok, t}
        {:ok, _} -> {:error, "DocuSign returned no access token"}
        {:error, message} -> {:error, consent(message, inst)}
      end
    end
  end

  defp consent(message, inst) do
    if message =~ "consent_required" do
      query =
        URI.encode_query(
          [
            response_type: "code",
            scope: @scopes,
            client_id: inst.config["integration_key"],
            redirect_uri: "https://www.docusign.com"
          ],
          :rfc3986
        )

      "the DocuSign user has not allowed the app yet: sign in as that user and open " <>
        "https://#{@hosts[inst.config["environment"] || "production"]}/oauth/auth?#{query} (add " <>
        "https://www.docusign.com to the app's redirect URIs first)"
    else
      message
    end
  end

  defp sign(claims, pem) do
    [entry | _] = :public_key.pem_decode(pem)
    key = :public_key.pem_entry_decode(entry)
    input = b64(Jason.encode!(%{alg: "RS256", typ: "JWT"})) <> "." <> b64(Jason.encode!(claims))
    {:ok, input <> "." <> b64(:public_key.sign(input, :sha256, key))}
  rescue
    _ -> {:error, "private_key is not an RSA private key in PEM form"}
  end

  defp b64(bin), do: Base.url_encode64(bin, padding: false)

  # `no_session` maps the failure of a sign-in, before the call itself
  defp api(inst, method, path, opts, no_session \\ & &1) do
    with {:ok, s} <- no_session.(session(inst)),
         {:error, "HTTP 401" <> _} <- envelopes(s, method, path, opts) do
      # a cached token that DocuSign revoked: once more with a new one
      Cachex.del(Obs.cache(), session_key(inst))

      with {:ok, s} <- no_session.(session(inst)), do: envelopes(s, method, path, opts)
    end
  end

  defp envelopes(s, method, path, opts) do
    url = "#{s.base}/restapi/v2.1/accounts/#{s.account_id}/envelopes#{path}"
    ESign.request(method, url, bearer(s.token), opts)
  end

  # --- envelopes ----------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.ESign
  def create_envelope(inst, r, _opts) do
    signers = Enum.with_index(r.signers, 1)

    body =
      %{
        "status" => "sent",
        "emailSubject" => ESign.line(r.title, 100),
        "emailBlurb" => r.message || "",
        "documents" => [
          %{
            "documentId" => "1",
            "name" => ESign.line(r.title, 100),
            "fileExtension" => "pdf",
            "documentBase64" => Base.encode64(r.pdf)
          }
        ],
        "recipients" => %{
          "signers" => Enum.map(signers, fn {s, n} -> signer(s, n, r) end),
          "carbonCopies" =>
            for {c, n} <- Enum.with_index(r.copies, length(signers) + 1) do
              %{
                "recipientId" => "#{n}",
                "routingOrder" => "#{last_order(r) + 1}",
                "name" => c.name,
                "email" => c.email
              }
            end
        },
        "customFields" => %{
          "textCustomFields" => [%{"name" => "ket_envelope", "value" => r.ref, "show" => "false"}]
        },
        # Ket reminds by itself (`reminder_max` has no counterpart here)
        "notification" => %{
          "useAccountDefaults" => "false",
          "reminders" => %{"reminderEnabled" => "false"},
          "expirations" => %{
            "expireEnabled" => "true",
            "expireAfter" => "#{r.expiry_days}",
            "expireWarn" => "0"
          }
        }
      }
      |> put("brandId", inst.config["brand_id"])
      |> put("eventNotification", notification(inst, r.webhook_url))

    with {:ok, answer} <- api(inst, "POST", "", [json: body], &ESign.before_create/1),
         do:
           {:ok,
            %{
              external_id: is_map(answer) && answer["envelopeId"],
              signers: Map.new(signers, fn {s, n} -> {s.ref, "#{n}"} end)
            }}
  end

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp last_order(r), do: r.signers |> Enum.map(& &1.order) |> Enum.max()

  defp notification(_inst, nil), do: nil

  defp notification(inst, url) do
    if inst.credentials["hmac_key"],
      do: %{
        "url" => url,
        "requireAcknowledgment" => "true",
        "includeHMAC" => "true",
        "loggingEnabled" => "true",
        "deliveryMode" => "SIM",
        "events" => [
          "envelope-completed",
          "envelope-declined",
          "envelope-voided",
          "recipient-sent",
          "recipient-delivered",
          "recipient-completed",
          "recipient-declined"
        ],
        "eventData" => %{"version" => "restv2.1", "includeData" => []}
      }
  end

  defp signer(s, n, r) do
    %{
      "recipientId" => "#{n}",
      "routingOrder" => "#{s.order}",
      "name" => s.name,
      "email" => s.email,
      "tabs" =>
        r.fields
        |> Enum.filter(&(&1.signer == s.ref))
        |> Enum.group_by(&tab_kind(&1.kind), &tab/1)
    }
    |> put("accessCode", s.access_code)
    |> put("clientUserId", if(r.embedded, do: s.ref))
  end

  defp tab_kind("signature"), do: "signHereTabs"
  defp tab_kind("initials"), do: "initialHereTabs"
  defp tab_kind("date_signed"), do: "dateSignedTabs"
  defp tab_kind("text"), do: "textTabs"

  # DocuSign asks for (+1, -7) on its own coordinates
  defp tab(f) do
    tab = %{
      "documentId" => "1",
      "pageNumber" => "#{f.page}",
      "xPosition" => "#{round(f.x) + 1}",
      "yPosition" => "#{max(round(f.y) - 7, 0)}",
      "tabLabel" => f.key
    }

    case f.kind do
      "text" ->
        Map.merge(tab, %{
          "name" => f.label || "",
          "required" => to_string(f.required),
          "width" => "#{round(f.w)}",
          "height" => "#{round(f.h)}"
        })

      "date_signed" ->
        tab

      # a sign tab of scale 1 is about 40 points high
      _ ->
        Map.put(tab, "scaleValue", "#{(f.h / 40) |> max(0.5) |> min(2.0) |> Float.round(2)}")
    end
  end

  @impl Ket.Integrations.ESign
  def status(inst, id, _opts) do
    with {:ok, %{"status" => status} = e} <-
           api(inst, "GET", path(id), query: %{"include" => "recipients"}) do
      signers = for s <- get_in(e, ["recipients", "signers"]) || [], do: signer_state(s)

      {:ok,
       %{
         status: envelope_status(status, e["voidedReason"]),
         reason: e["voidedReason"],
         signers: signers
       }}
    end
  end

  defp path(id), do: "/" <> URI.encode_www_form(id)

  defp envelope_status("completed", _), do: "completed"
  defp envelope_status("declined", _), do: "declined"

  defp envelope_status("voided", reason),
    do: if(to_string(reason) =~ ~r/expired/i, do: "expired", else: "voided")

  defp envelope_status(s, _) when s in ~w(deleted), do: "voided"
  defp envelope_status(_, _), do: "sent"

  defp signer_state(s) do
    %{
      id: s["recipientId"],
      status:
        case s["status"] do
          done when done in ~w(completed signed) -> "signed"
          "declined" -> "declined"
          "delivered" -> "opened"
          _ -> "notified"
        end,
      opened_at: ESign.iso(s["deliveredDateTime"]),
      signed_at: ESign.iso(s["signedDateTime"]),
      declined_at: ESign.iso(s["declinedDateTime"]),
      reason: s["declinedReason"]
    }
  end

  @impl Ket.Integrations.ESign
  def download(inst, id, _opts) do
    file = fn name, query ->
      api(inst, "GET", "#{path(id)}/documents/#{name}", query: query, accept: "application/pdf")
    end

    # the certificate is a file of its own
    with {:ok, pdf} <- file.("combined", %{"certificate" => "false"}),
         {:ok, certificate} <- file.("certificate", nil),
         do: {:ok, %{pdf: pdf, certificate: certificate}}
  end

  @impl Ket.Integrations.ESign
  def void(inst, id, reason, _opts) do
    body = %{"status" => "voided", "voidedReason" => ESign.line(reason, 200)}
    with {:ok, _} <- api(inst, "PUT", path(id), json: body), do: :ok
  end

  @impl Ket.Integrations.ESign
  def remind(inst, id, signers, _opts) do
    body = %{
      "signers" =>
        for(s <- signers, do: %{"recipientId" => s.id, "name" => s.name, "email" => s.email})
    }

    with {:ok, _} <-
           api(inst, "PUT", path(id) <> "/recipients",
             json: body,
             query: %{"resend_envelope" => "true"}
           ),
         do: :ok
  end

  @impl Ket.Integrations.ESign
  def signing_url(inst, id, s, _opts) do
    body = %{
      "returnUrl" => s.return_url,
      "authenticationMethod" => "none",
      "recipientId" => s.id,
      "clientUserId" => s.ref,
      "userName" => s.name,
      "email" => s.email
    }

    case api(inst, "POST", path(id) <> "/views/recipient", json: body) do
      {:ok, %{"url" => url}} ->
        {:ok,
         %{url: url, expires_at: DateTime.add(DateTime.utc_now(:second), 300), client_id: nil}}

      {:ok, _} ->
        {:error, "DocuSign returned no signing URL"}

      error ->
        error
    end
  end

  @impl Ket.Integrations.ESign
  def event(_inst, request, _opts) do
    case ESign.json(request) do
      %{"data" => %{"envelopeId" => id}} when is_binary(id) -> {:ok, [id]}
      _ -> {:ok, :all}
    end
  end
end
