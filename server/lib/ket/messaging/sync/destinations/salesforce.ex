defmodule Ket.Messaging.Sync.Destinations.Salesforce do
  @moduledoc """
  Destination `salesforce` (05 §14.3; tested against `Ket.Test.FakeCRM` only, the `[verify]` marks of the plan
  stand). OAuth 2.0 on `config.base_url` (the My Domain or login URL; `config.login_url` overrides the token host):

    * `config.auth` `refresh_token` (default; `secrets.client_id`, `client_secret`, `refresh_token`) or `jwt`
      (JWT bearer flow: `secrets.client_id`, `secrets.private_key` PEM, `config.username`), exchanged at
      `/services/oauth2/token` once per run; calls go to the returned `instance_url`.
    * `config.object` `Contact` (default) or `Lead`, upserted 200 at a time through sObject Collections
      (`PATCH /services/data/<api_version>/composite/sobjects/<Object>/<external_id_field>`, `allOrNone: false`) on
      `config.external_id_field` (an external-id field: default `Ket_User_Id__c` for `match_on: app_user_id`,
      `Ket_Email__c` for `email`, which also fills `Email`). `config.defaults` adds static fields to every upsert;
      without a mapped `LastName` the match value is used (Contact and Lead require it).
    * membership `property` (a checkbox field `membership.name`, which must exist: Ket does not edit the org's
      metadata) or `list` (a Campaign named `membership.name`, created or found on the first run; members as
      `CampaignMember` rows).
    * deletes through `DELETE /composite/sobjects?ids=`; `test` reads `/limits` and returns the daily API quota.
  """
  @behaviour Ket.Messaging.Sync.Destination

  alias Ket.Messaging.Sync.{Destination, HTTP}

  @ident ~r/\A[A-Za-z][A-Za-z0-9_]{0,79}\z/
  @sf_id ~r/\A[A-Za-z0-9]{15,18}\z/

  @impl true
  def validate(config, secrets) do
    with :ok <- Destination.check_common(config),
         :ok <- check_config(config) do
      case config["auth"] || "refresh_token" do
        "refresh_token" ->
          Destination.require_secrets(secrets, ~w(client_id client_secret refresh_token))

        "jwt" ->
          check_jwt(config, secrets)
      end
    end
  end

  defp check_config(config) do
    checks = [
      {Destination.url?(config["base_url"]), "config.base_url must be the org's https URL"},
      {opt?(config["login_url"], &Destination.url?/1), "config.login_url must be an http(s) URL"},
      {config["auth"] in [nil, "refresh_token", "jwt"], "config.auth is refresh_token or jwt"},
      {config["object"] in [nil, "Contact", "Lead"], "config.object is Contact or Lead"},
      {opt?(config["external_id_field"], &ident?/1),
       "config.external_id_field must be a field API name"},
      {opt?(config["api_version"], &(is_binary(&1) and Regex.match?(~r/\Av\d{2,3}\.\d\z/, &1))),
       "config.api_version looks like v61.0"},
      {defaults?(config["defaults"]), "config.defaults must map field API names to values"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      nil -> :ok
      {_, m} -> {:error, m}
    end
  end

  defp opt?(nil, _check), do: true
  defp opt?(v, check), do: check.(v)

  defp ident?(v), do: is_binary(v) and Regex.match?(@ident, v)

  defp defaults?(nil), do: true
  defp defaults?(m) when is_map(m) and map_size(m) <= 50, do: Enum.all?(Map.keys(m), &ident?/1)
  defp defaults?(_), do: false

  defp check_jwt(config, secrets) do
    with :ok <- Destination.require_secrets(secrets, ~w(client_id private_key)) do
      cond do
        not is_binary(config["username"]) ->
          {:error, "config.username is required for jwt"}

        private_key(secrets["private_key"]) == nil ->
          {:error, "secrets.private_key must be an RSA private key (PEM)"}

        true ->
          :ok
      end
    end
  end

  defp private_key(pem) do
    case :public_key.pem_decode(pem) do
      [entry | _] -> :public_key.pem_entry_decode(entry)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @impl true
  def modes, do: ["property", "list"]

  @impl true
  def batch_size, do: 200

  @impl true
  def default_rate, do: 5

  @impl true
  def connect(d, secrets) do
    c = d.config
    base = Destination.base_url(c, "")
    pre = %{id: d.id, rate: c["rate_per_s"] || default_rate(), headers: []}
    token_url = if c["login_url"], do: String.trim_trailing(c["login_url"], "/"), else: base

    case HTTP.request(
           pre,
           "POST",
           token_url <> "/services/oauth2/token",
           {:form, grant(c, secrets, token_url)}
         ) do
      {:ok, 200, %{"access_token" => token} = b} ->
        {:ok, ctx(d, c, pre.rate, b["instance_url"] || base, token)}

      {:ok, s, b} ->
        {:error, "token exchange failed: " <> HTTP.status_error(s, error_body(b))}

      {:error, m} ->
        {:error, m}
    end
  end

  defp ctx(d, c, rate, instance, token),
    do: %{
      id: d.id,
      rate: rate,
      api: instance <> "/services/data/" <> (c["api_version"] || "v61.0"),
      object: c["object"] || "Contact",
      external_id_field: c["external_id_field"],
      defaults: c["defaults"] || %{},
      headers: [{"authorization", "Bearer " <> token}]
    }

  # OAuth errors are {"error", "error_description"}
  defp error_body(%{"error_description" => d}), do: %{"message" => d}
  defp error_body(b), do: b

  defp grant(c, s, token_url) do
    case c["auth"] || "refresh_token" do
      "refresh_token" ->
        [
          {"grant_type", "refresh_token"},
          {"client_id", s["client_id"]},
          {"client_secret", s["client_secret"]},
          {"refresh_token", s["refresh_token"]}
        ]

      "jwt" ->
        [
          {"grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer"},
          {"assertion", jwt(s["client_id"], c["username"], token_url, s["private_key"])}
        ]
    end
  end

  @doc false
  # an RS256 JWT bearer assertion (RFC 7523): iss = consumer key, sub = username, aud = the login host
  def jwt(client_id, username, aud, pem) do
    enc = &Base.url_encode64(&1, padding: false)
    header = enc.(Jason.encode!(%{"alg" => "RS256"}))

    claims =
      enc.(
        Jason.encode!(%{
          "iss" => client_id,
          "sub" => username,
          "aud" => aud,
          "exp" => System.os_time(:second) + 180
        })
      )

    input = header <> "." <> claims
    input <> "." <> enc.(:public_key.sign(input, :sha256, private_key(pem)))
  end

  @impl true
  def test(ctx) do
    case request(ctx, "GET", "/limits") do
      {:ok, b} ->
        daily = (is_map(b) && b["DailyApiRequests"]) || %{}
        {:ok, %{"daily_api_max" => daily["Max"], "daily_api_remaining" => daily["Remaining"]}}

      e ->
        e
    end
  end

  @impl true
  def ensure_schema(_ctx, %{membership: %{"mode" => "list"}, destination_ref: ref})
      when is_binary(ref), do: {:ok, ref}

  def ensure_schema(ctx, %{membership: %{"mode" => "list", "name" => name}}) do
    q = "SELECT Id FROM Campaign WHERE Name = '#{soql(name)}' LIMIT 1"

    with {:ok, b} <- request(ctx, "GET", "/query?q=" <> URI.encode_www_form(q)),
         do: campaign(ctx, b["records"], name)
  end

  def ensure_schema(_ctx, _sync), do: {:ok, nil}

  defp campaign(_ctx, [%{"Id" => id} | _], _name), do: {:ok, id}

  defp campaign(ctx, _none, name) do
    with {:ok, c} <-
           request(ctx, "POST", "/sobjects/Campaign", %{"Name" => name, "IsActive" => true}),
         do: {:ok, c["id"]}
  end

  defp soql(v), do: v |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")

  defp ext_field(ctx, sync),
    do:
      ctx.external_id_field ||
        if(sync.match_on == :app_user_id, do: "Ket_User_Id__c", else: "Ket_Email__c")

  @impl true
  def upsert(ctx, sync, records) do
    field = ext_field(ctx, sync)

    rows =
      for r <- records do
        base = %{"attributes" => %{"type" => ctx.object}, field => r.match}
        base = if sync.match_on == :email, do: Map.put(base, "Email", r.match), else: base

        ctx.defaults
        |> Map.put_new("LastName", r.match)
        |> Map.merge(r.props)
        |> Map.merge(base)
      end

    collection(ctx, "PATCH", "/composite/sobjects/#{ctx.object}/#{field}", rows, records)
  end

  @impl true
  def membership(ctx, sync, :add, records) do
    {ok, bad} = Enum.split_with(records, &valid_id?(&1.remote_id))
    link = if ctx.object == "Lead", do: "LeadId", else: "ContactId"

    rows =
      for r <- ok,
          do: %{
            "attributes" => %{"type" => "CampaignMember"},
            "CampaignId" => sync.destination_ref,
            link => r.remote_id
          }

    ok
    |> then(&collection(ctx, "POST", "/composite/sobjects", rows, &1, ["DUPLICATE_VALUE"]))
    |> Map.merge(Destination.fail_all(bad, "no remote id"))
  end

  def membership(ctx, %{membership: %{"mode" => "property", "name" => name}}, :remove, records) do
    {ok, bad} = Enum.split_with(records, &valid_id?(&1.remote_id))

    rows =
      for r <- ok,
          do: %{"attributes" => %{"type" => ctx.object}, "id" => r.remote_id, name => false}

    ok
    |> then(&collection(ctx, "PATCH", "/composite/sobjects", rows, &1))
    |> Map.merge(Destination.ok_all(bad))
  end

  def membership(ctx, sync, :remove, records) do
    {ok, bad} = Enum.split_with(records, &valid_id?(&1.remote_id))
    link = if ctx.object == "Lead", do: "LeadId", else: "ContactId"
    ids = Enum.map_join(ok, ",", &"'#{&1.remote_id}'")

    q =
      "SELECT Id, #{link} FROM CampaignMember WHERE CampaignId = '#{soql(sync.destination_ref || "")}' AND #{link} IN (#{ids})"

    Map.merge(unlink(ctx, ok, q, link), Destination.ok_all(bad))
  end

  defp unlink(_ctx, [], _q, _link), do: %{}

  defp unlink(ctx, records, q, link) do
    case request(ctx, "GET", "/query?q=" <> URI.encode_www_form(q)) do
      {:ok, b} ->
        members = for %{"Id" => id, ^link => rid} <- b["records"] || [], into: %{}, do: {rid, id}
        delete_members(ctx, records, members)

      {:error, m} ->
        Destination.fail_all(records, m)
    end
  end

  defp delete_members(ctx, records, members) do
    {linked, absent} = Enum.split_with(records, &Map.has_key?(members, &1.remote_id))
    ids = Enum.map(linked, &members[&1.remote_id])

    linked
    |> then(&delete(ctx, ids, &1))
    |> Map.merge(Destination.ok_all(absent))
  end

  @impl true
  def remove(ctx, _sync, records) do
    {ok, bad} = Enum.split_with(records, &valid_id?(&1.remote_id))
    Map.merge(delete(ctx, Enum.map(ok, & &1.remote_id), ok), Destination.ok_all(bad))
  end

  defp delete(_ctx, [], _records), do: %{}

  defp delete(ctx, ids, records) do
    path = "/composite/sobjects?allOrNone=false&ids=" <> Enum.join(ids, ",")

    case HTTP.request(ctx, "DELETE", ctx.api <> path) do
      {:ok, 200, list} when is_list(list) ->
        results(records, list, ["ENTITY_IS_DELETED", "INVALID_CROSS_REFERENCE_KEY", "NOT_FOUND"])

      {:ok, s, b} ->
        Destination.fail_all(records, HTTP.status_error(s, b))

      {:error, m} ->
        Destination.fail_all(records, m)
    end
  end

  defp valid_id?(id), do: is_binary(id) and Regex.match?(@sf_id, id)

  defp collection(ctx, method, path, rows, records, ok_codes \\ [])

  defp collection(_ctx, _method, _path, [], _records, _ok_codes), do: %{}

  defp collection(ctx, method, path, rows, records, ok_codes) do
    case HTTP.request(ctx, method, ctx.api <> path, %{"allOrNone" => false, "records" => rows}) do
      {:ok, s, list} when s in 200..299 and is_list(list) -> results(records, list, ok_codes)
      {:ok, s, b} -> Destination.fail_all(records, HTTP.status_error(s, b))
      {:error, m} -> Destination.fail_all(records, m)
    end
  end

  # sObject Collections answer one result per record, in order
  defp results(records, list, ok_codes) do
    records
    |> Enum.zip(list ++ List.duplicate(nil, max(length(records) - length(list), 0)))
    |> Map.new(fn
      {r, %{"success" => true} = x} ->
        {r.user_id, {:ok, x["id"] || r.remote_id, x["created"] == true}}

      {r, %{"errors" => [%{"statusCode" => code} = e | _]}} ->
        if code in ok_codes,
          do: {r.user_id, {:ok, r.remote_id, false}},
          else: {r.user_id, {:error, String.slice("#{code}: #{e["message"]}", 0, 200)}}

      {r, _} ->
        {r.user_id, {:error, "not accepted by Salesforce"}}
    end)
  end

  defp request(ctx, method, path, body \\ nil) do
    case HTTP.request(ctx, method, ctx.api <> path, body) do
      {:ok, s, b} when s in 200..299 -> {:ok, b}
      {:ok, s, b} -> {:error, HTTP.status_error(s, b)}
      {:error, m} -> {:error, m}
    end
  end
end
