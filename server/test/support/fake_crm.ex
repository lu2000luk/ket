defmodule Ket.Test.FakeCRM do
  @moduledoc """
  One mock CRM server for the CRM sync adapters (05 §14.3, §21; roadmap #120), Bandit on port 0. It implements the
  endpoints the adapters call, under one prefix per kind (`url/2` gives a destination's `base_url`):

    * `/hook`: the signed webhook receiver (answers `respond/3`'s body, default `{}`);
    * `/hubspot`: contacts read, `batch/upsert` (≤ 100, 207 for inputs whose id contains `invalid`),
      `batch/update`, `batch/archive`, contact properties, manual lists and their memberships;
    * `/sf`: the OAuth token endpoint (refresh token `good-refresh`, or a JWT bearer assertion), `/limits`,
      sObject Collections upsert by external id (≤ 200; `LastName` required), update, create (`CampaignMember`) and
      delete, `Campaign` create and the two SOQL queries the adapter sends;
    * `/intercom`: `/me`, contacts search, create, update, delete, tags and their links, data attributes;
    * `/twenty`: `/rest/people`, the metadata objects and fields, and the GraphQL `people`, `createPeople`
      (≤ 60, upsert by id or primary email) and `deletePeople`.

  Every kind but the webhook and the Salesforce token endpoint wants `authorization: Bearer good-token` (Salesforce
  data calls: the issued `sf-token`) and answers 401 otherwise. `fail/4` makes the next `n` requests of a kind
  answer `status` (429 and 503 with `Retry-After: 0`). `records/2` reads a kind's records; `put/4` seeds one;
  `log/1` lists `{kind, method, path, body}` in order.
  """
  use Boundary, check: [in: false, out: false]
  import Plug.Conn

  @doc "Starts the fake: `%{server, port, agent}`."
  def start do
    {:ok, agent} =
      Agent.start(fn -> %{n: 100, fails: %{}, log: [], raws: [], data: %{}, hook: %{}} end)

    {:ok, bandit} =
      Bandit.start_link(plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false)

    Process.unlink(bandit)
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{server: bandit, port: port, agent: agent}
  end

  @doc "Stops the fake."
  def stop(%{server: s, agent: a}) do
    if Process.alive?(s), do: Supervisor.stop(s)
    if Process.alive?(a), do: Agent.stop(a)
    :ok
  end

  @doc "The `base_url` (webhook: `url`) of a destination of `kind`."
  def url(%{port: p}, :webhook), do: "http://127.0.0.1:#{p}/hook"
  def url(%{port: p}, :hubspot), do: "http://127.0.0.1:#{p}/hubspot"
  def url(%{port: p}, :salesforce), do: "http://127.0.0.1:#{p}/sf"
  def url(%{port: p}, :intercom), do: "http://127.0.0.1:#{p}/intercom"
  def url(%{port: p}, :twenty), do: "http://127.0.0.1:#{p}/twenty"

  @doc "The next `n` requests of `kind` answer `status`."
  def fail(%{agent: a}, kind, status, n \\ 1),
    do: Agent.update(a, &put_in(&1, [:fails, kind], {status, n}))

  @doc "The webhook receiver answers `status` with `body` from now on."
  def respond(%{agent: a}, status, body),
    do: Agent.update(a, &Map.put(&1, :hook, %{status: status, body: body}))

  @doc "Requests received, oldest first: `{kind, method, path, decoded body}`."
  def log(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.log))

  @doc "The raw requests, oldest first: `{kind, headers, body binary}` (signature checks)."
  def raw(%{agent: a}), do: Agent.get(a, &Enum.reverse(&1.raws))

  @doc "Requests of `kind` (optionally only those whose path contains `part`)."
  def log(fake, kind, part \\ ""),
    do: for({^kind, m, p, b} <- log(fake), String.contains?(p, part), do: {m, p, b})

  @doc "The records of a collection: `{kind, coll}` → `%{id => map}`."
  def records(%{agent: a}, kind, coll),
    do: Agent.get(a, &(get_in(&1, [:data, {kind, coll}]) || %{}))

  @doc "Seeds a record."
  def put(%{agent: a}, kind, coll, rec),
    do: Agent.update(a, &put_in(&1, [:data, Access.key({kind, coll}, %{}), rec["id"]], rec))

  # --- plug ---

  @doc false
  def init(agent), do: agent

  @doc false
  def call(conn, agent) do
    conn = fetch_query_params(conn)
    {:ok, raw, conn} = read_body(conn, length: 20_000_000)
    [prefix | rest] = conn.path_info
    kind = kind(prefix)
    body = decode(conn, raw)

    fail =
      Agent.get_and_update(agent, fn s ->
        {fail, fails} =
          case s.fails[kind] do
            {status, k} when k > 1 -> {status, Map.put(s.fails, kind, {status, k - 1})}
            {status, 1} -> {status, Map.delete(s.fails, kind)}
            _ -> {nil, s.fails}
          end

        entry = {kind, conn.method, conn.request_path <> qs(conn), body}

        {fail,
         %{
           s
           | fails: fails,
             log: [entry | s.log],
             raws: [{kind, Map.new(conn.req_headers), raw} | s.raws]
         }}
      end)

    cond do
      fail in [429, 503] ->
        conn |> put_resp_header("retry-after", "0") |> json(fail, %{"message" => "slow down"})

      fail ->
        json(conn, fail, %{"message" => "fake failure"})

      not authorized?(kind, rest, conn) ->
        json(conn, 401, %{"message" => "Authentication credentials not found"})

      true ->
        route(kind, conn.method, rest, body, conn, agent)
    end
  end

  defp qs(%{query_string: ""}), do: ""
  defp qs(%{query_string: q}), do: "?" <> q

  defp kind("hook"), do: :webhook
  defp kind("hubspot"), do: :hubspot
  defp kind("sf"), do: :salesforce
  defp kind("intercom"), do: :intercom
  defp kind("twenty"), do: :twenty

  defp decode(conn, raw) do
    case get_req_header(conn, "content-type") do
      ["application/x-www-form-urlencoded" <> _] -> URI.decode_query(raw)
      _ -> if raw == "", do: nil, else: Jason.decode!(raw)
    end
  end

  defp authorized?(:webhook, _rest, _conn), do: true
  defp authorized?(:salesforce, ["services", "oauth2", "token"], _conn), do: true

  defp authorized?(:salesforce, _rest, conn),
    do: get_req_header(conn, "authorization") == ["Bearer sf-token"]

  defp authorized?(_kind, _rest, conn),
    do: get_req_header(conn, "authorization") == ["Bearer good-token"]

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, if(body == nil, do: "", else: Jason.encode!(body)))
  end

  defp next_id(agent), do: Agent.get_and_update(agent, &{&1.n + 1, %{&1 | n: &1.n + 1}})
  defp all(agent, kind, coll), do: Agent.get(agent, &(get_in(&1, [:data, {kind, coll}]) || %{}))

  defp save(agent, kind, coll, rec),
    do: Agent.update(agent, &put_in(&1, [:data, Access.key({kind, coll}, %{}), rec["id"]], rec))

  defp drop(agent, kind, coll, id),
    do:
      Agent.update(
        agent,
        &update_in(&1, [:data, Access.key({kind, coll}, %{})], fn m -> Map.delete(m, id) end)
      )

  defp find(agent, kind, coll, fun),
    do: agent |> all(kind, coll) |> Map.values() |> Enum.find(fun)

  # --- webhook ---

  defp route(:webhook, "POST", _rest, _body, conn, agent) do
    %{status: s, body: b} = Agent.get(agent, &Map.merge(%{status: 200, body: %{}}, &1.hook))
    json(conn, s, b)
  end

  # --- HubSpot ---

  defp route(:hubspot, "GET", ["crm", "v3", "objects", "contacts"], _b, conn, _a),
    do: json(conn, 200, %{"results" => []})

  defp route(:hubspot, "GET", ["crm", "v3", "properties", "contacts", name], _b, conn, a) do
    if Map.has_key?(all(a, :hubspot, :properties), name),
      do: json(conn, 200, %{"name" => name}),
      else: json(conn, 404, %{"message" => "property not found"})
  end

  defp route(:hubspot, "POST", ["crm", "v3", "properties", "contacts"], b, conn, a) do
    save(a, :hubspot, :properties, Map.put(b, "id", b["name"]))
    json(conn, 201, b)
  end

  defp route(:hubspot, "POST", ["crm", "v3", "lists"], b, conn, a) do
    if find(a, :hubspot, :lists, &(&1["name"] == b["name"])) do
      json(conn, 409, %{"message" => "a list with this name exists"})
    else
      id = to_string(next_id(a))
      save(a, :hubspot, :lists, %{"id" => id, "name" => b["name"], "members" => []})
      json(conn, 200, %{"list" => %{"listId" => id}})
    end
  end

  defp route(
         :hubspot,
         "GET",
         ["crm", "v3", "lists", "object-type-id", "0-1", "name", name],
         _b,
         conn,
         a
       ) do
    case find(a, :hubspot, :lists, &(&1["name"] == name)) do
      nil -> json(conn, 404, %{"message" => "no list"})
      l -> json(conn, 200, %{"list" => %{"listId" => l["id"]}})
    end
  end

  defp route(:hubspot, "PUT", ["crm", "v3", "lists", id, "memberships", op], ids, conn, a) do
    case all(a, :hubspot, :lists)[id] do
      nil ->
        json(conn, 404, %{"message" => "no list"})

      l ->
        members = if op == "add", do: Enum.uniq(l["members"] ++ ids), else: l["members"] -- ids
        save(a, :hubspot, :lists, %{l | "members" => members})
        json(conn, 200, %{"recordIdsAdded" => ids})
    end
  end

  defp route(
         :hubspot,
         "POST",
         ["crm", "v3", "objects", "contacts", "batch", "upsert"],
         %{"inputs" => ins},
         conn,
         a
       ) do
    if length(ins) > 100 do
      json(conn, 400, %{"message" => "at most 100 inputs"})
    else
      {results, errors} = Enum.reduce(ins, {[], []}, &hubspot_upsert(a, &1, &2))

      json(conn, if(errors == [], do: 200, else: 207), %{
        "results" => Enum.reverse(results),
        "errors" => errors
      })
    end
  end

  defp route(
         :hubspot,
         "POST",
         ["crm", "v3", "objects", "contacts", "batch", "update"],
         %{"inputs" => ins},
         conn,
         a
       ) do
    for %{"id" => id, "properties" => props} <- ins,
        c when c != nil <- [all(a, :hubspot, :contacts)[id]],
        do: save(a, :hubspot, :contacts, %{c | "properties" => Map.merge(c["properties"], props)})

    json(conn, 200, %{"results" => []})
  end

  defp route(
         :hubspot,
         "POST",
         ["crm", "v3", "objects", "contacts", "batch", "archive"],
         %{"inputs" => ins},
         conn,
         a
       ) do
    for %{"id" => id} <- ins, do: drop(a, :hubspot, :contacts, id)
    json(conn, 204, nil)
  end

  # --- Salesforce ---

  defp route(:salesforce, "POST", ["services", "oauth2", "token"], form, conn, _a) do
    ok? =
      case form["grant_type"] do
        "refresh_token" -> form["refresh_token"] == "good-refresh" and form["client_id"] == "cid"
        "urn:ietf:params:oauth:grant-type:jwt-bearer" -> jwt_ok?(form["assertion"])
        _ -> false
      end

    if ok?,
      do:
        json(conn, 200, %{
          "access_token" => "sf-token",
          "instance_url" => "http://#{conn.host}:#{conn.port}/sf"
        }),
      else:
        json(conn, 400, %{
          "error" => "invalid_grant",
          "error_description" => "expired access/refresh token"
        })
  end

  defp route(:salesforce, method, ["services", "data", "v61.0" | rest], b, conn, a),
    do: sf(method, rest, b, conn, a)

  # --- Intercom ---

  defp route(:intercom, "GET", ["me"], _b, conn, _a),
    do: json(conn, 200, %{"type" => "admin", "app" => %{"name" => "Fake"}})

  defp route(
         :intercom,
         "POST",
         ["contacts", "search"],
         %{"query" => %{"field" => f, "value" => v}},
         conn,
         a
       ) do
    data = for c <- Map.values(all(a, :intercom, :contacts)), c[f] == v, do: c
    json(conn, 200, %{"type" => "list", "data" => data, "total_count" => length(data)})
  end

  defp route(:intercom, "POST", ["contacts"], b, conn, a) do
    id = "ic" <> to_string(next_id(a))
    c = Map.merge(b, %{"id" => id, "tags" => []})
    save(a, :intercom, :contacts, c)
    json(conn, 200, c)
  end

  defp route(:intercom, "PUT", ["contacts", id], b, conn, a) do
    case all(a, :intercom, :contacts)[id] do
      nil ->
        json(conn, 404, %{
          "type" => "error.list",
          "errors" => [%{"code" => "not_found", "message" => "User Not Found"}]
        })

      c ->
        attrs = Map.merge(c["custom_attributes"] || %{}, b["custom_attributes"] || %{})

        c =
          c
          |> Map.merge(Map.delete(b, "custom_attributes"))
          |> Map.put("custom_attributes", attrs)

        save(a, :intercom, :contacts, c)
        json(conn, 200, c)
    end
  end

  defp route(:intercom, "DELETE", ["contacts", id], _b, conn, a) do
    if all(a, :intercom, :contacts)[id] do
      drop(a, :intercom, :contacts, id)
      json(conn, 200, %{"id" => id, "deleted" => true})
    else
      json(conn, 404, %{
        "type" => "error.list",
        "errors" => [%{"code" => "not_found", "message" => "User Not Found"}]
      })
    end
  end

  defp route(:intercom, "POST", ["tags"], %{"name" => n}, conn, a) do
    t =
      find(a, :intercom, :tags, &(&1["name"] == n)) ||
        %{"id" => "t" <> to_string(next_id(a)), "name" => n}

    save(a, :intercom, :tags, t)
    json(conn, 200, t)
  end

  defp route(:intercom, "POST", ["contacts", id, "tags"], %{"id" => tag}, conn, a) do
    with_contact(conn, a, id, fn c -> %{c | "tags" => Enum.uniq([tag | c["tags"]])} end)
  end

  defp route(:intercom, "DELETE", ["contacts", id, "tags", tag], _b, conn, a) do
    with_contact(conn, a, id, fn c -> %{c | "tags" => c["tags"] -- [tag]} end)
  end

  defp route(:intercom, "GET", ["data_attributes"], _b, conn, a),
    do: json(conn, 200, %{"type" => "list", "data" => Map.values(all(a, :intercom, :attributes))})

  defp route(:intercom, "POST", ["data_attributes"], b, conn, a) do
    save(a, :intercom, :attributes, Map.put(b, "id", b["name"]))
    json(conn, 200, b)
  end

  # --- Twenty ---

  defp route(:twenty, "GET", ["rest", "people"], _b, conn, a),
    do:
      json(conn, 200, %{
        "data" => %{"people" => a |> all(:twenty, :people) |> Map.values() |> Enum.take(1)}
      })

  defp route(:twenty, "GET", ["rest", "metadata", "objects"], _b, conn, a) do
    fields = for {n, _} <- all(a, :twenty, :fields), do: %{"name" => n}
    base = [%{"name" => "id"}, %{"name" => "emails"}, %{"name" => "name"}]

    json(conn, 200, %{
      "data" => %{
        "objects" => [
          %{"id" => "obj-person", "nameSingular" => "person", "fields" => base ++ fields}
        ]
      }
    })
  end

  defp route(:twenty, "POST", ["rest", "metadata", "fields"], b, conn, a) do
    if b["objectMetadataId"] == "obj-person" do
      save(a, :twenty, :fields, Map.put(b, "id", b["name"]))
      json(conn, 201, %{"data" => %{"createOneField" => b}})
    else
      json(conn, 400, %{"message" => "unknown object"})
    end
  end

  defp route(:twenty, "POST", ["graphql"], %{"query" => q, "variables" => v}, conn, a) do
    cond do
      String.contains?(q, "createPeople") ->
        twenty_upsert(conn, a, v["data"])

      String.contains?(q, "deletePeople") ->
        twenty_delete(conn, a, get_in(v, ["filter", "id", "in"]))

      String.contains?(q, "people(") ->
        twenty_find(conn, a, v["filter"])

      true ->
        json(conn, 200, %{"errors" => [%{"message" => "unknown operation"}]})
    end
  end

  defp route(_kind, _method, _rest, _body, conn, _a),
    do: json(conn, 404, %{"message" => "no such route"})

  defp with_contact(conn, a, id, fun) do
    case all(a, :intercom, :contacts)[id] do
      nil ->
        json(conn, 404, %{
          "type" => "error.list",
          "errors" => [%{"code" => "not_found", "message" => "User Not Found"}]
        })

      c ->
        save(a, :intercom, :contacts, fun.(c))
        json(conn, 200, %{"type" => "tag"})
    end
  end

  # Salesforce data API (under /services/data/v61.0)

  defp sf("GET", ["limits"], _b, conn, _a),
    do: json(conn, 200, %{"DailyApiRequests" => %{"Max" => 100_000, "Remaining" => 99_000}})

  defp sf("GET", ["query"], _b, conn, a) do
    q = conn.query_params["q"]

    records =
      cond do
        m = Regex.run(~r/FROM Campaign WHERE Name = '(.*)' LIMIT 1/, q) ->
          for c <- Map.values(all(a, :salesforce, :Campaign)),
              c["Name"] == Enum.at(m, 1),
              do: %{"Id" => c["id"]}

        m = Regex.run(~r/FROM CampaignMember WHERE CampaignId = '(\w+)' AND (\w+) IN \((.*)\)/, q) ->
          [_, camp, link, ids] = m
          ids = ids |> String.split(",") |> Enum.map(&String.trim(&1, "'"))

          for cm <- Map.values(all(a, :salesforce, :CampaignMember)),
              cm["CampaignId"] == camp and cm[link] in ids,
              do: %{"Id" => cm["id"], link => cm[link]}

        true ->
          []
      end

    json(conn, 200, %{"totalSize" => length(records), "done" => true, "records" => records})
  end

  defp sf("POST", ["sobjects", "Campaign"], b, conn, a) do
    id = sf_id("701", next_id(a))
    save(a, :salesforce, :Campaign, Map.put(b, "id", id))
    json(conn, 201, %{"id" => id, "success" => true, "errors" => []})
  end

  defp sf("PATCH", ["composite", "sobjects", object, field], %{"records" => recs}, conn, a) do
    if length(recs) > 200 do
      json(conn, 400, [
        %{"message" => "more than 200 records", "errorCode" => "EXCEEDED_ID_LIMIT"}
      ])
    else
      json(conn, 200, Enum.map(recs, &sf_upsert(a, object, field, &1)))
    end
  end

  defp sf("PATCH", ["composite", "sobjects"], %{"records" => recs}, conn, a) do
    json(
      conn,
      200,
      for r <- recs do
        type = r["attributes"]["type"]

        case all(a, :salesforce, String.to_atom(type))[r["id"]] do
          nil ->
            %{
              "success" => false,
              "errors" => [%{"statusCode" => "ENTITY_IS_DELETED", "message" => "gone"}]
            }

          rec ->
            save(
              a,
              :salesforce,
              String.to_atom(type),
              Map.merge(rec, Map.drop(r, ["attributes"]))
            )

            %{"id" => r["id"], "success" => true, "errors" => []}
        end
      end
    )
  end

  defp sf("POST", ["composite", "sobjects"], %{"records" => recs}, conn, a) do
    json(
      conn,
      200,
      for r <- recs do
        type = r["attributes"]["type"]

        dup =
          type == "CampaignMember" and
            find(
              a,
              :salesforce,
              :CampaignMember,
              &(&1["CampaignId"] == r["CampaignId"] and &1["ContactId"] == r["ContactId"] and
                  &1["LeadId"] == r["LeadId"])
            )

        if dup do
          %{
            "success" => false,
            "errors" => [%{"statusCode" => "DUPLICATE_VALUE", "message" => "already a member"}]
          }
        else
          id = sf_id("00v", next_id(a))

          save(
            a,
            :salesforce,
            String.to_atom(type),
            r |> Map.drop(["attributes"]) |> Map.put("id", id)
          )

          %{"id" => id, "success" => true, "errors" => []}
        end
      end
    )
  end

  defp sf("DELETE", ["composite", "sobjects"], _b, conn, a) do
    ids = String.split(conn.query_params["ids"] || "", ",", trim: true)

    json(
      conn,
      200,
      for id <- ids do
        coll =
          Enum.find(
            [:Contact, :Lead, :CampaignMember],
            &Map.has_key?(all(a, :salesforce, &1), id)
          )

        if coll do
          drop(a, :salesforce, coll, id)
          %{"id" => id, "success" => true, "errors" => []}
        else
          %{
            "id" => id,
            "success" => false,
            "errors" => [%{"statusCode" => "ENTITY_IS_DELETED", "message" => "gone"}]
          }
        end
      end
    )
  end

  defp sf(_m, _rest, _b, conn, _a),
    do: json(conn, 404, [%{"message" => "not found", "errorCode" => "NOT_FOUND"}])

  defp sf_upsert(a, object, field, r) do
    coll = String.to_atom(object)
    fields = Map.drop(r, ["attributes"])

    cond do
      fields["LastName"] in [nil, ""] ->
        %{
          "success" => false,
          "errors" => [
            %{
              "statusCode" => "REQUIRED_FIELD_MISSING",
              "message" => "Required fields are missing: [LastName]"
            }
          ]
        }

      String.contains?(to_string(fields[field]), "invalid") ->
        %{
          "success" => false,
          "errors" => [%{"statusCode" => "INVALID_EMAIL_ADDRESS", "message" => "invalid email"}]
        }

      true ->
        existing = find(a, :salesforce, coll, &(&1[field] == fields[field]))
        id = (existing && existing["id"]) || sf_id("003", next_id(a))
        save(a, :salesforce, coll, Map.merge(existing || %{}, Map.put(fields, "id", id)))
        %{"id" => id, "success" => true, "errors" => [], "created" => existing == nil}
    end
  end

  defp sf_id(prefix, n), do: prefix <> String.pad_leading(Integer.to_string(n), 15, "0")

  defp jwt_ok?(assertion) do
    case String.split(assertion || "", ".") do
      [h, c, _sig] ->
        with {:ok, h} <- Base.url_decode64(h, padding: false),
             {:ok, c} <- Base.url_decode64(c, padding: false),
             {:ok, %{"alg" => "RS256"}} <- Jason.decode(h),
             {:ok, %{"iss" => "cid", "sub" => _, "exp" => _}} <- Jason.decode(c) do
          true
        else
          _ -> false
        end

      _ ->
        false
    end
  end

  # Twenty GraphQL

  defp twenty_find(conn, a, filter) do
    people = Map.values(all(a, :twenty, :people))

    matched =
      case filter do
        %{"ketUserId" => %{"in" => vs}} ->
          Enum.filter(people, &(&1["ketUserId"] in vs))

        %{"emails" => %{"primaryEmail" => %{"in" => vs}}} ->
          Enum.filter(people, &(get_in(&1, ["emails", "primaryEmail"]) in vs))

        _ ->
          []
      end

    json(conn, 200, %{"data" => %{"people" => %{"edges" => Enum.map(matched, &%{"node" => &1})}}})
  end

  defp hubspot_upsert(a, %{"idProperty" => p, "id" => v, "properties" => props}, {rs, es}) do
    if String.contains?(v, "invalid") do
      {rs, [%{"message" => "Property values were not valid", "context" => %{"ids" => [v]}} | es]}
    else
      existing = find(a, :hubspot, :contacts, &(&1["properties"][p] == v))
      id = (existing && existing["id"]) || to_string(next_id(a))
      merged = Map.merge((existing && existing["properties"]) || %{}, props)
      save(a, :hubspot, :contacts, %{"id" => id, "properties" => merged})
      {[%{"id" => id, "properties" => merged, "new" => existing == nil} | rs], es}
    end
  end

  defp twenty_upsert(conn, a, data) do
    known = Map.new(all(a, :twenty, :fields), fn {n, _} -> {n, true} end)

    unknown =
      data
      |> Enum.flat_map(&Map.keys/1)
      |> Enum.reject(&(&1 in ["id", "emails", "name"] or known[&1]))

    cond do
      length(data) > 60 ->
        json(conn, 200, %{
          "errors" => [%{"message" => "Maximum number of records to upsert is 60"}]
        })

      unknown != [] ->
        json(conn, 200, %{"errors" => [%{"message" => "Unknown field #{hd(unknown)}"}]})

      true ->
        json(conn, 200, %{"data" => %{"createPeople" => Enum.map(data, &twenty_person(a, &1))}})
    end
  end

  defp twenty_person(a, d) do
    email = get_in(d, ["emails", "primaryEmail"])

    existing =
      (d["id"] && all(a, :twenty, :people)[d["id"]]) ||
        (email && find(a, :twenty, :people, &(get_in(&1, ["emails", "primaryEmail"]) == email)))

    p = Map.merge(existing || %{"id" => "tw-#{next_id(a)}"}, Map.delete(d, "id"))
    save(a, :twenty, :people, p)
    p
  end

  defp twenty_delete(conn, a, ids) do
    for id <- ids || [], do: drop(a, :twenty, :people, id)
    json(conn, 200, %{"data" => %{"deletePeople" => Enum.map(ids || [], &%{"id" => &1})}})
  end
end
