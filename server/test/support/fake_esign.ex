defmodule Ket.Test.FakeESign do
  @moduledoc """
  The APIs of DocuSign, Dropbox Sign, Documenso (v2, and v1 alone with `put(fake, :v2, false)`) and OpenSign as one fake
  (22 §15), Bandit on port 0, each under its own path prefix. Requests are read the way the vendors document them (JWT
  signature and claims, Basic auth, multipart forms, `x-api-token`), a wrong credential gets the vendor's own error.

  `act/4` is a signer (`:view`, `:sign`, `{:decline, reason}`, `{:error, text}`: Dropbox Sign cannot reach them) or the sender at the vendor (`:void`); the last signature
  completes the envelope and makes `final/2`, its PDF. `callback/3` is the webhook the vendor would send:
  `{headers, body}`, signed with the given key. `put(fake, :fail, {status, body})` answers the next create with that,
  `:on_create` a function that runs before each, `put(fake, :token, token)` ends DocuSign's access tokens. `ip:` is
  the address to listen on (default loopback).
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @token "fake-access-token"
  @parsers Plug.Parsers.init(
             parsers: [:urlencoded, :multipart, :json],
             json_decoder: Jason,
             pass: ["*/*"],
             length: 20_000_000
           )

  def start(opts \\ []) do
    state =
      Map.merge(
        %{envelopes: %{}, n: 0, fail: nil, on_create: nil, v2: true, creates: 0, token: @token},
        Map.new(opts)
      )

    {:ok, agent} = Agent.start(fn -> state end)

    ip = opts[:ip] || {127, 0, 0, 1}

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: ip, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    fake = %{agent: agent, bandit: bandit, url: "http://#{:inet.ntoa(ip)}:#{port}"}
    put(fake, :url, fake.url)
    fake
  end

  def stop(%{agent: a, bandit: b}) do
    if Process.alive?(b), do: Supervisor.stop(b)
    if Process.alive?(a), do: Agent.stop(a)
    :ok
  end

  @doc "`config :ket, Ket.Integrations.ESign` for this fake."
  def config(%{url: u}),
    do: [
      allow_hosts: ["127.0.0.1"],
      tries: 1,
      base_urls: %{
        "docusign_demo" => u <> "/docusign",
        "docusign_production" => u <> "/docusign",
        "dropbox_sign" => u <> "/dropbox",
        "documenso" => u <> "/documenso",
        "opensign" => u <> "/opensign"
      }
    ]

  def put(%{agent: a}, key, value), do: Agent.update(a, &Map.put(&1, key, value))
  def read(%{agent: a}, key), do: Agent.get(a, &Map.fetch!(&1, key))
  def envelope(fake, id), do: Map.fetch!(read(fake, :envelopes), plain(id))
  def envelopes(fake), do: fake |> read(:envelopes) |> Map.values()

  @doc "The signed PDF of an envelope."
  def final(fake, id), do: finished(envelope(fake, id))
  def certificate(id), do: "%PDF-1.7\n% certificate of #{plain(id)}\n%%EOF"

  defp finished(e), do: e.pdf <> "\n% signed #{e.id}\n%%EOF"
  defp plain("v1:" <> id), do: id
  defp plain(id), do: id

  @doc "Signer `email` or the sender acts at the vendor."
  def act(fake, id, email, what) do
    now = DateTime.utc_now(:second)

    Agent.update(fake.agent, fn s ->
      update_in(s.envelopes[plain(id)], &change(&1, email, what, now))
    end)
  end

  defp change(e, _email, :void, _now), do: %{e | status: "voided"}

  defp change(e, email, what, now) do
    signers = Enum.map(e.signers, &if(&1.email == email, do: signer(&1, what, now), else: &1))

    status =
      cond do
        match?({:decline, _}, what) -> "declined"
        Enum.all?(signers, &(&1.status == "signed")) -> "completed"
        true -> e.status
      end

    %{e | signers: signers, status: status}
  end

  defp signer(s, :view, now), do: %{s | status: "viewed", viewed_at: now}
  defp signer(s, :sign, now), do: %{s | status: "signed", signed_at: now}
  defp signer(s, {:error, why}, _now), do: %{s | status: "error_unknown", reason: why}
  defp signer(s, {:decline, why}, now), do: %{s | status: "declined", signed_at: now, reason: why}

  # --- callbacks ------------------------------------------------------------------------------------------------------

  def callback("docusign", id, key) do
    body = Jason.encode!(%{event: "recipient-completed", data: %{envelopeId: id}})
    old = Base.encode64(:crypto.mac(:hmac, :sha256, "an older key of the account", body))

    {[
       {"content-type", "application/json"},
       {"x-docusign-signature-1", old},
       {"x-docusign-signature-2", Base.encode64(:crypto.mac(:hmac, :sha256, key, body))}
     ], body}
  end

  def callback("dropbox_sign", id, key) do
    {at, type} = {"1797000000", "signature_request_signed"}
    hash = Base.encode16(:crypto.mac(:hmac, :sha256, key, at <> type), case: :lower)

    json =
      Jason.encode!(%{
        event: %{event_time: at, event_type: type, event_hash: hash},
        signature_request: id && %{signature_request_id: id}
      })

    body =
      "--boundary01\r\nContent-Disposition: form-data; name=\"json\"\r\n\r\n#{json}\r\n--boundary01--\r\n"

    {[{"content-type", "multipart/form-data; boundary=boundary01"}], body}
  end

  def callback("documenso", id, key) do
    payload =
      case id do
        "v1:" <> v1 -> %{id: String.to_integer(v1)}
        _ -> %{id: 77, envelopeId: id}
      end

    {[{"content-type", "application/json"}, {"x-documenso-secret", key}],
     Jason.encode!(%{event: "DOCUMENT_SIGNED", payload: payload})}
  end

  def callback("opensign", id, key) do
    body = Jason.encode!(%{event: "signed", objectId: id})
    sig = Base.encode16(:crypto.mac(:hmac, :sha256, key, body), case: :lower)
    {[{"content-type", "application/json"}, {"x-webhook-signature", sig}], body}
  end

  # --- plug -----------------------------------------------------------------------------------------------------------

  def init(agent), do: agent

  def call(conn, agent) do
    conn = conn |> fetch_query_params() |> Plug.Parsers.call(@parsers)
    [vendor | path] = conn.path_info
    state = Agent.get(agent, & &1)
    creating? = conn.method == "POST" and create?(vendor, path)
    if creating?, do: Agent.update(agent, &%{&1 | creates: &1.creates + 1})
    if creating? && state.on_create, do: state.on_create.()

    case {creating? && state.fail, allowed(vendor, path, conn, state)} do
      {{status, body}, _} ->
        Agent.update(agent, &%{&1 | fail: nil})
        json(conn, status, body)

      {_, true} ->
        route(vendor, conn.method, path, conn, agent, state)

      {_, {status, body}} ->
        json(conn, status, body)
    end
  end

  defp create?("docusign", ["restapi", _, _, _, "envelopes"]), do: true
  defp create?("dropbox", ["signature_request", _]), do: true
  defp create?("documenso", ["api", "v2", "envelope", "create"]), do: true
  defp create?("documenso", ["api", "v1", "documents"]), do: true
  defp create?("opensign", ["createdocument"]), do: true
  defp create?(_, _), do: false

  # --- auth

  defp allowed("docusign", ["oauth", "token"], conn, s), do: jwt(conn.body_params, s)

  defp allowed("docusign", _, conn, s),
    do:
      header(conn, "authorization") == "Bearer " <> s.token ||
        {401, %{errorCode: "AUTHORIZATION_INVALID_TOKEN", message: "The access token is invalid"}}

  defp allowed("dropbox", _, conn, s),
    do:
      header(conn, "authorization") == "Basic " <> Base.encode64(s.key <> ":") ||
        {401, %{error: %{error_msg: "Unauthorized api key", error_name: "unauthorized"}}}

  # presigned
  defp allowed("documenso", ["upload", _], _conn, _s), do: true

  defp allowed("documenso", _, conn, s),
    do: header(conn, "authorization") == s.key || {401, %{message: "Unauthorized"}}

  defp allowed("opensign", ["files" | _], _conn, _s), do: true

  defp allowed("opensign", _, conn, s),
    do: header(conn, "x-api-token") == s.key || {405, %{error: "Invalid API token!"}}

  defp jwt(
         %{"assertion" => jwt, "grant_type" => "urn:ietf:params:oauth:grant-type:jwt-bearer"},
         s
       ) do
    [head, payload, sig] = String.split(jwt, ".")
    raw = &Base.url_decode64!(&1, padding: false)
    claims = Jason.decode!(raw.(payload))

    ok =
      :public_key.verify(head <> "." <> payload, :sha256, raw.(sig), s.public_key) and
        claims["aud"] == "account-d.docusign.com" and claims["iss"] == "integration-key" and
        claims["scope"] == "signature impersonation" and claims["exp"] - claims["iat"] <= 3600

    cond do
      not ok -> {400, %{error: "invalid_grant", error_description: "no_valid_keys_or_signatures"}}
      claims["sub"] == "no-consent" -> {400, %{error: "consent_required"}}
      true -> true
    end
  end

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()

  # --- DocuSign

  defp route("docusign", "POST", ["oauth", "token"], conn, _a, s),
    do: json(conn, 200, %{access_token: s.token, token_type: "Bearer", expires_in: 3600})

  defp route("docusign", "GET", ["oauth", "userinfo"], conn, _a, s),
    do:
      json(conn, 200, %{
        accounts: [
          %{
            account_id: "acc-2",
            account_name: "Other",
            is_default: false,
            base_uri: "https://na4.docusign.net"
          },
          %{
            account_id: "acc-1",
            account_name: "Acme",
            is_default: true,
            base_uri: s.url <> "/docusign"
          }
        ]
      })

  defp route(
         "docusign",
         method,
         ["restapi", "v2.1", "accounts", "acc-1", "envelopes" | rest],
         conn,
         a,
         s
       ),
       do: docusign(method, rest, conn, a, s)

  # --- Dropbox Sign

  defp route("dropbox", "GET", ["account"], conn, _a, _s),
    do:
      json(conn, 200, %{
        account: %{
          account_id: "a1",
          email_address: "legal@acme.example",
          quotas: %{api_signature_requests_left: 40}
        }
      })

  defp route("dropbox", "POST", ["signature_request", kind], conn, a, _s)
       when kind in ~w(send create_embedded) do
    p = conn.body_params
    people = Enum.sort_by(p["signers"], fn {i, _} -> String.to_integer(i) end)

    e =
      add(a, %{
        pdf: File.read!(p["files"]["0"].path),
        request: Map.put(p, "embedded", kind == "create_embedded"),
        signers: for({_, s} <- people, do: person(s["name"], s["email_address"]))
      })

    json(conn, 200, %{signature_request: dropbox(e)})
  end

  defp route("dropbox", "GET", ["signature_request", "files", id], conn, _a, s) do
    e = s.envelopes[id]

    if e.status == "completed" and not Map.get(s, :preparing, false),
      do: pdf(conn, finished(e)),
      else: json(conn, 409, %{error: %{error_msg: "Files are still being processed"}})
  end

  defp route("dropbox", "POST", ["signature_request", "cancel", id], conn, a, _s) do
    set(a, id, &%{&1 | status: "voided"})
    json(conn, 200, "")
  end

  defp route("dropbox", "POST", ["signature_request", "remind", id], conn, a, s) do
    set(a, id, &%{&1 | reminded: [conn.body_params["email_address"] | &1.reminded]})
    json(conn, 200, %{signature_request: dropbox(s.envelopes[id])})
  end

  defp route("dropbox", "GET", ["signature_request", id], conn, _a, s) do
    case s.envelopes[id] do
      %{status: "voided"} -> json(conn, 404, %{error: %{error_msg: "Not found"}})
      e -> json(conn, 200, %{signature_request: dropbox(e)})
    end
  end

  defp route("dropbox", "GET", ["embedded", "sign_url", id], conn, _a, _s),
    do:
      json(conn, 200, %{
        embedded: %{sign_url: "https://app.hellosign.com/editor/#{id}", expires_at: 1_900_000_000}
      })

  # --- Documenso

  defp route("documenso", _method, ["api", "v2" | _], conn, _a, %{v2: false}),
    do: json(conn, 404, %{message: "Not found"})

  defp route("documenso", "GET", ["api", "v2", "envelope"], conn, _a, _s),
    do: json(conn, 200, %{data: []})

  defp route("documenso", "GET", ["api", "v1", "documents"], conn, _a, _s),
    do: json(conn, 200, %{documents: []})

  defp route("documenso", "POST", ["api", "v2", "envelope", "create"], conn, a, _s) do
    p = Jason.decode!(conn.body_params["payload"])

    e =
      add(a, %{
        status: "draft",
        pdf: File.read!(conn.body_params["files"].path),
        request: p,
        signers:
          for(r <- p["recipients"], r["role"] == "SIGNER", do: person(r["name"], r["email"]))
      })

    json(conn, 200, %{id: e.id})
  end

  defp route("documenso", "POST", ["api", "v2", "envelope", action], conn, a, _s) do
    id = conn.body_params["envelopeId"]

    e =
      set(a, id, fn e ->
        case action do
          "distribute" -> %{e | status: "sent"}
          "cancel" -> %{e | status: "voided"}
          "redistribute" -> %{e | reminded: conn.body_params["recipients"] ++ e.reminded}
        end
      end)

    json(conn, 200, %{success: true, id: id, recipients: recipients(e)})
  end

  defp route("documenso", "GET", ["api", "v2", "envelope", "item", item, "download"], conn, _a, s) do
    "signed" = conn.query_params["version"]
    "item_" <> id = item
    pdf(conn, finished(s.envelopes[id]))
  end

  defp route(
         "documenso",
         "GET",
         ["api", "v2", "envelope", id, "certificate", "download"],
         conn,
         _a,
         _s
       ),
       do: pdf(conn, certificate(id))

  defp route("documenso", "GET", ["api", _version, _what, id], conn, _a, s) do
    e = s.envelopes[id]

    status =
      %{"sent" => "PENDING", "draft" => "DRAFT", "completed" => "COMPLETED"}
      |> Map.merge(%{"declined" => "REJECTED", "voided" => "CANCELLED"})

    json(conn, 200, %{
      id: id,
      status: status[e.status],
      recipients: recipients(e),
      envelopeItems: [%{id: "item_" <> id}]
    })
  end

  defp route("documenso", "POST", ["api", "v1", "documents"], conn, a, s) do
    p = conn.body_params

    e =
      add(a, %{
        status: "draft",
        request: Map.put(p, "fields", []),
        signers:
          for(r <- p["recipients"], r["role"] == "SIGNER", do: person(r["name"], r["email"]))
      })

    people = for r <- recipients(e), do: Map.put(r, :recipientId, r.id)
    upload = "#{s.url}/documenso/upload/#{e.id}"
    json(conn, 200, %{uploadUrl: upload, documentId: String.to_integer(e.id), recipients: people})
  end

  defp route("documenso", "PUT", ["upload", id], conn, a, _s) do
    {:ok, pdf, conn} = read_body(conn, length: 20_000_000)
    set(a, id, &%{&1 | pdf: pdf})
    send_resp(conn, 200, "")
  end

  defp route("documenso", "POST", ["api", "v1", "documents", id, action], conn, a, _s) do
    p = conn.body_params

    set(a, id, fn e ->
      case action do
        "fields" -> update_in(e.request["fields"], &(&1 ++ [p]))
        "send" -> %{e | status: "sent", request: Map.put(e.request, "sendEmail", p["sendEmail"])}
        "resend" -> %{e | reminded: p["recipients"] ++ e.reminded}
      end
    end)

    json(conn, 200, %{message: "ok"})
  end

  defp route("documenso", "GET", ["api", "v1", "documents", id, "download"], conn, _a, s),
    do: json(conn, 200, %{downloadUrl: "#{s.url}/opensign/files/#{id}"})

  defp route("documenso", "DELETE", ["api", "v1", "documents", id], conn, a, _s) do
    set(a, id, &%{&1 | status: "voided"})
    json(conn, 200, %{id: id})
  end

  # --- OpenSign

  defp route("opensign", "GET", ["getuser"], conn, _a, _s),
    do: json(conn, 200, %{objectId: "u1", email: "legal@acme.example", company: "Acme"})

  defp route("opensign", "POST", ["createdocument"], conn, a, _s) do
    p = conn.body_params

    e =
      add(a, %{
        pdf: Base.decode64!(p["file"]),
        request: p,
        signers: for(s <- p["signers"], do: person(s["name"], s["email"]))
      })

    json(conn, 200, %{objectId: e.id, signurl: links(e), message: "Document sent successfully!"})
  end

  defp route("opensign", "GET", ["document", id], conn, _a, s) do
    e = s.envelopes[id]
    signed = e.status == "completed"
    file = "#{s.url}/opensign/files/#{id}"

    json(conn, 200, %{
      objectId: id,
      status: %{"sent" => "in-progress", "voided" => "revoked"}[e.status] || e.status,
      file: file,
      certificate: if(signed, do: file <> "/certificate", else: ""),
      audit_trail:
        for(
          p <- e.signers,
          p.status != "created",
          do: %{email: p.email, viewed: p.viewed_at, signed: p.signed_at}
        )
    })
  end

  defp route("opensign", "POST", ["document", id], conn, a, _s) do
    set(a, id, &%{&1 | status: "voided"})
    json(conn, 200, %{objectId: id})
  end

  defp route("opensign", "GET", ["signinglinks", id], conn, _a, s),
    do: json(conn, 200, %{objectId: id, signurl: links(s.envelopes[id])})

  defp route("opensign", "POST", ["resendmail"], conn, a, _s) do
    p = conn.body_params
    set(a, p["document_id"], &%{&1 | reminded: [p["email"] | &1.reminded]})
    json(conn, 200, %{result: "mail sent successfully."})
  end

  defp route("opensign", "GET", ["files", id], conn, _a, s),
    do: pdf(conn, finished(s.envelopes[id]))

  defp route("opensign", "GET", ["files", id, "certificate"], conn, _a, _s),
    do: pdf(conn, certificate(id))

  # --- DocuSign envelopes

  defp docusign("POST", [], conn, a, _s) do
    p = conn.body_params
    [document] = p["documents"]

    e =
      add(a, %{
        pdf: Base.decode64!(document["documentBase64"]),
        request: p,
        signers: for(s <- p["recipients"]["signers"], do: person(s["name"], s["email"]))
      })

    json(conn, 201, %{envelopeId: e.id, status: "sent"})
  end

  defp docusign("GET", [id], conn, _a, s) do
    e = s.envelopes[id]

    signers =
      for {p, n} <- Enum.with_index(e.signers, 1) do
        %{
          recipientId: "#{n}",
          status: %{"viewed" => "delivered", "signed" => "completed"}[p.status] || p.status,
          deliveredDateTime: p.viewed_at,
          signedDateTime: if(p.status == "signed", do: p.signed_at),
          declinedDateTime: if(p.status == "declined", do: p.signed_at),
          declinedReason: p.reason
        }
      end

    json(conn, 200, %{envelopeId: id, status: e.status, recipients: %{signers: signers}})
  end

  defp docusign("PUT", [id], conn, a, s) do
    if s.envelopes[id].status in ["completed", "voided"] do
      json(conn, 400, %{
        errorCode: "ENVELOPE_CANNOT_VOID_INVALID_STATE",
        message: "Only sent envelopes"
      })
    else
      set(a, id, &%{&1 | status: conn.body_params["status"]})
      json(conn, 200, %{envelopeId: id})
    end
  end

  defp docusign("PUT", [id, "recipients"], conn, a, _s) do
    "true" = conn.query_params["resend_envelope"]
    set(a, id, &%{&1 | reminded: Enum.map(conn.body_params["signers"], fn s -> s["email"] end)})
    json(conn, 200, %{recipientUpdateResults: []})
  end

  defp docusign("GET", [id, "documents", what], conn, _a, s) do
    case what do
      "combined" -> pdf(conn, finished(s.envelopes[id]))
      "certificate" -> pdf(conn, certificate(id))
    end
  end

  defp docusign("POST", [id, "views", "recipient"], conn, _a, s) do
    p = conn.body_params
    n = String.to_integer(p["recipientId"])
    signer = Enum.at(s.envelopes[id].request["recipients"]["signers"], n - 1)

    if signer["clientUserId"] == p["clientUserId"] and signer["email"] == p["email"],
      do: json(conn, 201, %{url: "https://demo.docusign.net/Signing/#{id}/#{n}"}),
      else:
        json(conn, 400, %{errorCode: "UNKNOWN_ENVELOPE_RECIPIENT", message: "not a recipient"})
  end

  # --- state and answers

  defp person(name, email),
    do: %{
      name: name,
      email: email,
      status: "created",
      viewed_at: nil,
      signed_at: nil,
      reason: nil
    }

  defp add(agent, e) do
    Agent.get_and_update(agent, fn s ->
      # Documenso's ids are numbers
      e = Map.merge(%{id: "#{9000 + s.n}", status: "sent", pdf: nil, reminded: []}, e)
      {e, %{s | n: s.n + 1, envelopes: Map.put(s.envelopes, e.id, e)}}
    end)
  end

  defp set(agent, id, fun) do
    Agent.get_and_update(agent, fn s ->
      s = update_in(s.envelopes[id], fun)
      {s.envelopes[id], s}
    end)
  end

  defp dropbox(e) do
    %{
      signature_request_id: e.id,
      is_complete: e.status == "completed",
      is_declined: e.status == "declined",
      has_error: Enum.any?(e.signers, &(&1.status == "error_unknown")),
      signatures:
        for {p, n} <- Enum.with_index(e.signers) do
          %{
            signature_id: "sig#{n}-#{e.id}",
            signer_email_address: p.email,
            status_code:
              if(p.status in ~w(signed declined error_unknown),
                do: p.status,
                else: "awaiting_signature"
              ),
            error: if(p.status == "error_unknown", do: p.reason),
            signed_at: if(p.status == "signed", do: DateTime.to_unix(p.signed_at)),
            last_viewed_at: p.viewed_at && DateTime.to_unix(p.viewed_at),
            decline_reason: p.reason
          }
        end
    }
  end

  defp recipients(e) do
    for {p, n} <- Enum.with_index(e.signers, 1) do
      %{
        id: n,
        name: p.name,
        email: p.email,
        role: "SIGNER",
        token: "tok#{n}",
        signingStatus:
          %{"signed" => "SIGNED", "declined" => "REJECTED"}[p.status] || "NOT_SIGNED",
        readStatus: if(p.viewed_at, do: "OPENED", else: "NOT_OPENED"),
        signedAt: p.signed_at,
        rejectionReason: p.reason
      }
    end
  end

  defp links(e),
    do: for(p <- e.signers, do: %{email: p.email, url: "https://opensign.example/#{p.email}"})

  defp json(conn, status, body),
    do:
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))

  defp pdf(conn, body),
    do: conn |> put_resp_content_type("application/pdf") |> send_resp(200, body)
end
