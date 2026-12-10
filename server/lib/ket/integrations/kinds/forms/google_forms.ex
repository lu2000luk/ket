defmodule Ket.Integrations.Kinds.Forms.GoogleForms do
  @moduledoc """
  Kind `google_forms` (14 §11.1). Auth: a Google OAuth refresh token of the owner's own OAuth client (scopes
  `forms.body.readonly`, `forms.responses.readonly`, and `drive.metadata.readonly` for the form list), or a
  service account key the forms are shared with (`service_account_json`, the same scopes).

  Definitions from `GET /v1/forms/{id}`: `choiceQuestion` (`RADIO` / `DROP_DOWN` → single, `CHECKBOX` → multi),
  `scaleQuestion` (`low`..`high`; 0..10 under an NPS title → NPS), `ratingQuestion` (`ratingScaleLevel` → rating),
  `textQuestion`, `dateQuestion`, `timeQuestion` → open text; grids and file uploads are not mapped. Google Forms has
  no hidden fields: a short-answer question holds the respondent token (suggested as `respondent` when its title
  names it), and the per-user link is the admin's pasted pre-filled link with that question's `entry.<n>`.

  Responses from `GET /v1/forms/{id}/responses?filter=timestamp >= …` (5000 a page): the order is undocumented and
  so is which time the filter compares, so the cursor keeps the newest `lastSubmittedTime` and each poll re-reads
  10 minutes before it (dedupe collapses the overlap). The form list comes from the Drive API (`files.list` of
  form files).

  Push: `watch/4` creates `RESPONSES` and `SCHEMA` watches (`POST /v1/forms/{id}/watches`) on the install's
  `pubsub_topic` (a topic in the owner's Google Cloud project that `forms-notifications@system.gserviceaccount.com`
  may publish to); the owner points a push subscription at the install's inbound URL (its `?key=` verifies it,
  scheme `url_secret`). With `push_service_account` set, each push must also carry Pub/Sub's OIDC token
  (`Authorization: Bearer`, RS256 against Google's JWKS, `email` that account, `aud` `push_audience` when set).
  A notification names the form and the event only, so it triggers a poll (or a definition refresh). Watches expire
  after 7 days: `renew/4` renews them (the poll job, a day before expiry).
  """
  @behaviour Ket.Integrations.Kind
  @behaviour Ket.Integrations.Forms

  alias Ket.Integrations.Forms

  @overlap_s 600
  @page 5_000
  @scopes "https://www.googleapis.com/auth/forms.body.readonly " <>
            "https://www.googleapis.com/auth/forms.responses.readonly " <>
            "https://www.googleapis.com/auth/drive.metadata.readonly"
  @issuers ["https://accounts.google.com", "accounts.google.com"]
  @skew_s 300
  @jwks_ttl_ms 3_600_000

  @question_kinds ~w(choiceQuestion scaleQuestion ratingQuestion textQuestion dateQuestion timeQuestion)

  @impl Ket.Integrations.Kind
  def meta,
    do: %{
      title: "Google Forms",
      category: :forms,
      description: "Google Forms and their responses as Ket surveys.",
      inbound: [scheme: :url_secret],
      docs: "docs/guides/form-platforms.md"
    }

  @impl Ket.Integrations.Kind
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "client_id" => %{"type" => "string", "maxLength" => 300, "title" => "OAuth client ID"},
        "client_secret" => %{
          "type" => "string",
          "maxLength" => 300,
          "writeOnly" => true,
          "title" => "OAuth client secret"
        },
        "refresh_token" => %{
          "type" => "string",
          "maxLength" => 2048,
          "writeOnly" => true,
          "title" => "Refresh token"
        },
        "service_account_json" => %{
          "type" => "string",
          "maxLength" => 8192,
          "writeOnly" => true,
          "title" => "Service account key (JSON)"
        },
        "pubsub_topic" => %{
          "type" => "string",
          "pattern" => "^projects/[^/]+/topics/[^/]+$",
          "title" => "Pub/Sub topic",
          "description" => "projects/<project>/topics/<topic>; needed for push"
        },
        "push_service_account" => %{
          "type" => "string",
          "maxLength" => 300,
          "title" => "Push subscription service account",
          "description" => "Pushes must carry its OIDC token"
        },
        "push_audience" => %{
          "type" => "string",
          "maxLength" => 2048,
          "title" => "Push token audience"
        }
      }
    }

  @impl Ket.Integrations.Kind
  def capabilities, do: ["survey_source"]

  @impl Ket.Integrations.Kind
  def test(inst, opts), do: Forms.test(inst, opts)

  @impl Ket.Integrations.Kind
  def health(_inst, _opts), do: :skip

  @impl Ket.Integrations.Kind
  def sync(inst, args, opts), do: Forms.sync(inst, args, opts)

  @impl Ket.Integrations.Kind
  def receive(inst, request, opts), do: Forms.receive(inst, request, opts)

  @impl Ket.Integrations.Forms
  def poll_minutes, do: 5

  @impl Ket.Integrations.Forms
  def link_style, do: :query

  # --- auth ---------------------------------------------------------------------------------------------------------

  defp token(inst) do
    cond do
      sa = inst.credentials["service_account_json"] -> service_token(sa)
      inst.credentials["refresh_token"] -> refresh_token(inst)
      true -> {:error, "set a refresh token or a service account key"}
    end
  end

  defp refresh_token(inst) do
    form = %{
      "grant_type" => "refresh_token",
      "refresh_token" => inst.credentials["refresh_token"],
      "client_id" => inst.config["client_id"],
      "client_secret" => inst.credentials["client_secret"]
    }

    exchange(form)
  end

  defp service_token(json) do
    with {:ok, %{"client_email" => email, "private_key" => pem}} <- Jason.decode(json),
         now = System.os_time(:second),
         claims = %{
           "iss" => email,
           "scope" => @scopes,
           "aud" => Forms.base("google_oauth") <> "/token",
           "iat" => now,
           "exp" => now + 3600
         },
         {:ok, jwt} <- sign(claims, pem) do
      exchange(%{
        "grant_type" => "urn:ietf:params:oauth:grant-type:jwt-bearer",
        "assertion" => jwt
      })
    else
      {:error, msg} when is_binary(msg) -> {:error, msg}
      _ -> {:error, "the service account key is not a Google JSON key"}
    end
  end

  defp exchange(form) do
    case Forms.request("POST", Forms.base("google_oauth") <> "/token", [], form: form) do
      {:ok, %{body: %{"access_token" => t}}} when is_binary(t) -> {:ok, t}
      {:ok, _} -> {:error, "Google returned no access token"}
      error -> error
    end
  end

  # an RS256 JWT of `claims` with the service account's PEM key
  defp sign(claims, pem) do
    [entry | _] = :public_key.pem_decode(pem)
    key = :public_key.pem_entry_decode(entry)
    input = b64(Jason.encode!(%{alg: "RS256", typ: "JWT"})) <> "." <> b64(Jason.encode!(claims))
    {:ok, input <> "." <> b64(:public_key.sign(input, :sha256, key))}
  rescue
    _ -> {:error, "the service account private key does not load"}
  end

  defp b64(bin), do: Base.url_encode64(bin, padding: false)

  defp get(inst, url, query \\ %{}) do
    with {:ok, t} <- token(inst) do
      "GET"
      |> Forms.request(url, [{"authorization", "Bearer " <> t}], query: query)
      |> Forms.body("Google Forms")
    end
  end

  # --- forms, definitions, responses ----------------------------------------------------------------------------------

  @impl Ket.Integrations.Forms
  def forms(inst, _opts) do
    q = %{
      "q" => "mimeType='application/vnd.google-apps.form' and trashed=false",
      "fields" => "files(id,name)",
      "pageSize" => 200
    }

    with {:ok, body} <- get(inst, Forms.base("google_drive") <> "/drive/v3/files", q) do
      forms =
        for f <- List.wrap(body["files"]),
            do: %{
              "id" => f["id"],
              "title" => f["name"],
              "url" => "https://docs.google.com/forms/d/#{f["id"]}/viewform"
            }

      {:ok, forms}
    end
  end

  @impl Ket.Integrations.Forms
  def definition(inst, form_id, _opts) do
    with {:ok, f} <-
           get(inst, "#{Forms.base("google_forms")}/v1/forms/#{URI.encode_www_form(form_id)}") do
      {:ok,
       %{
         "id" => f["formId"] || form_id,
         "title" => get_in(f, ["info", "title"]),
         "url" => f["responderUri"],
         "questions" => for(i <- List.wrap(f["items"]), q = question(i), do: q),
         "hidden" => []
       }}
    end
  end

  defp question(%{"title" => title, "questionItem" => %{"question" => q}}) do
    kind = Enum.find(@question_kinds, &Map.has_key?(q, &1)) || "other"
    {suggest, extra} = classify(kind, q[kind] || %{}, title)
    Forms.question(q["questionId"], title, kind, suggest, extra)
  end

  defp question(%{"title" => title, "itemId" => id, "questionGroupItem" => _}),
    do: Forms.question(id, title, "questionGroupItem", "skip")

  defp question(_item), do: nil

  defp classify("choiceQuestion", c, _title) do
    type = if c["type"] == "CHECKBOX", do: "multi_choice", else: "single_choice"

    {type,
     %{"choices" => for(o <- List.wrap(c["options"]), is_binary(o["value"]), do: o["value"])}}
  end

  defp classify("scaleQuestion", sq, title),
    do: Forms.scaled(title, sq["low"] || 1, sq["high"] || 5)

  defp classify("ratingQuestion", r, title),
    do: Forms.scaled(title, 1, r["ratingScaleLevel"] || 5)

  defp classify("textQuestion", _q, title),
    do: {if(title =~ ~r/respondent|ket.?id/i, do: "respondent", else: "open_text"), %{}}

  defp classify(kind, _q, _title) when kind in ["dateQuestion", "timeQuestion"],
    do: {"open_text", %{}}

  defp classify(_kind, _q, _title), do: {"skip", %{}}

  @impl Ket.Integrations.Forms
  def responses(inst, form_id, cursor, _opts) do
    query =
      %{"pageSize" => @page}
      |> then(&if s = cursor["since"], do: Map.put(&1, "filter", "timestamp >= " <> s), else: &1)
      |> then(&if p = cursor["page"], do: Map.put(&1, "pageToken", p), else: &1)

    url = "#{Forms.base("google_forms")}/v1/forms/#{URI.encode_www_form(form_id)}/responses"

    with {:ok, body} <- get(inst, url, query) do
      rs =
        body["responses"]
        |> List.wrap()
        |> Enum.map(&response_map/1)
        |> Enum.sort_by(& &1["submitted_at"])

      newest = cursor["newest"]

      newest =
        rs
        |> Enum.map(& &1["submitted_at"])
        |> Enum.reject(&is_nil/1)
        |> Enum.max(fn -> newest end)

      {cursor, more?} = next(body["nextPageToken"], cursor, newest)
      {:ok, rs, cursor, more?}
    end
  end

  # the next page of this read, else the read after the newest response (less the overlap)
  defp next(t, cursor, newest) when is_binary(t) and t != "",
    do: {%{"since" => cursor["since"], "page" => t, "newest" => newest}, true}

  defp next(_t, cursor, newest) do
    since = if newest, do: shift(newest, -@overlap_s), else: cursor["since"]
    {%{"since" => since, "newest" => newest}, false}
  end

  @impl Ket.Integrations.Forms
  def response(inst, form_id, id, _opts) do
    url =
      "#{Forms.base("google_forms")}/v1/forms/#{URI.encode_www_form(form_id)}/responses/#{URI.encode_www_form(id)}"

    with {:ok, r} <- get(inst, url), do: {:ok, response_map(r)}
  end

  defp shift(iso, s) do
    {:ok, dt, _} = DateTime.from_iso8601(iso)
    dt |> DateTime.add(s, :second) |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  end

  defp response_map(r) do
    answers =
      for {qid, a} <- r["answers"] || %{}, into: %{} do
        values = for v <- List.wrap(get_in(a, ["textAnswers", "answers"])), do: v["value"]

        {qid,
         case values do
           [one] -> one
           many -> many
         end}
      end

    %{
      "id" => r["responseId"],
      "submitted_at" => Forms.iso(r["lastSubmittedTime"] || r["createTime"]),
      "answers" => answers,
      "hidden" => %{},
      "email" => r["respondentEmail"]
    }
  end

  # --- push -----------------------------------------------------------------------------------------------------------

  @impl Ket.Integrations.Forms
  def push(inst, request, _opts) do
    with :ok <- oidc(inst, request),
         {:ok, body} <- Forms.json(request) do
      attrs = get_in(body, ["message", "attributes"]) || %{}

      case {attrs["eventType"], attrs["formId"]} do
        {"RESPONSES", id} when is_binary(id) -> {:ok, {:poll, id}}
        {"SCHEMA", id} when is_binary(id) -> {:ok, {:definition, id}}
        _ -> {:ok, :ignore}
      end
    end
  end

  defp oidc(inst, request) do
    case inst.config["push_service_account"] do
      email when is_binary(email) and email != "" ->
        with "Bearer " <> jwt <- Forms.header(request, "authorization") || :missing,
             {:ok, claims} <- verify_rs256(jwt),
             :ok <- claims(claims, email, inst.config["push_audience"]) do
          :ok
        else
          {:error, reason} -> {:error, "the Pub/Sub push token is invalid (#{reason})"}
          _ -> {:error, "the Pub/Sub push carries no token"}
        end

      _ ->
        :ok
    end
  end

  defp claims(c, email, aud) do
    now = System.os_time(:second)

    cond do
      c["iss"] not in @issuers -> {:error, "issuer"}
      aud not in [nil, ""] and c["aud"] != aud -> {:error, "audience"}
      not (is_integer(c["exp"]) and c["exp"] + @skew_s >= now) -> {:error, "expired"}
      not (c["email"] == email and c["email_verified"] == true) -> {:error, "email"}
      true -> :ok
    end
  end

  defp verify_rs256(jwt) do
    with [h, p, s] <- String.split(jwt, "."),
         {:ok, %{"alg" => "RS256", "kid" => kid}} <- part(h),
         {:ok, key} <- jwk(kid),
         {:ok, sig} <- Base.url_decode64(s, padding: false),
         true <- :public_key.verify(h <> "." <> p, :sha256, sig, key) || {:error, "signature"},
         {:ok, claims} <- part(p) do
      {:ok, claims}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      _ -> {:error, "malformed"}
    end
  end

  defp part(seg) do
    with {:ok, bin} <- Base.url_decode64(seg, padding: false),
         {:ok, %{} = m} <- Jason.decode(bin) do
      {:ok, m}
    end
  end

  # Google's JWKS, cached per node for an hour; an unknown kid refetches
  defp jwk(kid) do
    now = System.monotonic_time(:millisecond)
    {at, keys} = :persistent_term.get({__MODULE__, :jwks}, {nil, %{}})

    keys =
      if at == nil or now - at > @jwks_ttl_ms or not Map.has_key?(keys, kid),
        do: fetch_jwks(now, keys),
        else: keys

    case keys do
      %{^kid => key} -> {:ok, key}
      _ -> {:error, "unknown key"}
    end
  end

  defp fetch_jwks(now, old) do
    case Forms.request("GET", Forms.base("google_jwks"), []) do
      {:ok, %{body: %{"keys" => list}}} when is_list(list) ->
        fresh = for k <- list, key = rsa(k), is_binary(k["kid"]), into: %{}, do: {k["kid"], key}
        :persistent_term.put({__MODULE__, :jwks}, {now, fresh})
        fresh

      _ ->
        old
    end
  end

  defp rsa(%{"kty" => "RSA", "n" => n, "e" => e}) do
    with {:ok, nb} <- Base.url_decode64(n, padding: false),
         {:ok, eb} <- Base.url_decode64(e, padding: false),
         do: {:RSAPublicKey, :binary.decode_unsigned(nb), :binary.decode_unsigned(eb)},
         else: (_ -> nil)
  end

  defp rsa(_), do: nil

  @doc false
  def reset_jwks, do: :persistent_term.erase({__MODULE__, :jwks})

  @impl Ket.Integrations.Forms
  def watch(inst, form_id, _target, _opts) do
    case inst.config["pubsub_topic"] do
      topic when is_binary(topic) and topic != "" ->
        with {:ok, a} <- create_watch(inst, form_id, topic, "RESPONSES"),
             {:ok, b} <- create_watch(inst, form_id, topic, "SCHEMA") do
          {:ok,
           %{"id" => a["id"], "watches" => [a["id"], b["id"]], "expires_at" => a["expireTime"]}}
        end

      _ ->
        {:error, "set pubsub_topic to receive pushes"}
    end
  end

  defp create_watch(inst, form_id, topic, event) do
    url = "#{Forms.base("google_forms")}/v1/forms/#{URI.encode_www_form(form_id)}/watches"

    body = %{
      "watch" => %{"target" => %{"topic" => %{"topicName" => topic}}, "eventType" => event}
    }

    with {:ok, t} <- token(inst) do
      "POST"
      |> Forms.request(url, [{"authorization", "Bearer " <> t}], json: body)
      |> Forms.body("Google Forms")
    end
  end

  @impl Ket.Integrations.Forms
  def renew(inst, form_id, state, _opts) do
    base = "#{Forms.base("google_forms")}/v1/forms/#{URI.encode_www_form(form_id)}/watches/"

    with {:ok, t} <- token(inst) do
      renewed =
        for id <- List.wrap(state["watches"]) do
          "POST"
          |> Forms.request(
            base <> URI.encode_www_form(id) <> ":renew",
            [{"authorization", "Bearer " <> t}],
            json: %{}
          )
          |> Forms.body("Google Forms")
        end

      renewed(renewed, state)
    end
  end

  defp renewed(results, state) do
    case Enum.find(results, &match?({:error, _}, &1)) do
      nil ->
        expires = Enum.find_value(results, fn {:ok, w} -> w["expireTime"] end)
        {:ok, Map.put(state, "expires_at", expires || state["expires_at"])}

      error ->
        error
    end
  end
end
