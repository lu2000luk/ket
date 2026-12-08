defmodule Ket.Messaging.Sync.Destinations.Twenty do
  @moduledoc """
  Destination `twenty` (the open source CRM, 05 §14.3; tested against `Ket.Test.FakeCRM` only): an API key
  (`secrets.token`, Bearer) on `config.base_url` (default Twenty cloud `https://api.twenty.com`, or a self-hosted
  host).

    * `Person` records, at most 60 per batch, through the GraphQL core API (`POST /graphql`): existing people are
      looked up first (`people(filter:)` on `ketUserId` for `match_on: app_user_id`, else `emails.primaryEmail`),
      then `createPeople(data:, upsert: true)` with the known `id`s; `ketUserId` holds the app user id
      (`app_user_id` matching) or the Ket `usr_` id;
    * on the first run Ket creates its custom fields through the metadata API (`/rest/metadata/objects`,
      `/rest/metadata/fields`): `ketUserId` (text), the membership field (`membership.name`, boolean) and every
      mapped field that is missing (text);
    * membership `property` only; deletes through `deletePeople` (Twenty soft-deletes); `test` reads one person
      (`GET /rest/people?limit=1`). Default pace 1.6 requests/s (100 per minute on Twenty cloud).
  """
  @behaviour Ket.Messaging.Sync.Destination

  alias Ket.Messaging.Sync.{Destination, HTTP}

  @fields "id emails { primaryEmail } ketUserId"

  @impl true
  def validate(config, secrets) do
    with :ok <- Destination.check_common(config),
         do: Destination.require_secrets(secrets, ["token"])
  end

  @impl true
  def modes, do: ["property"]

  @impl true
  def batch_size, do: 60

  @impl true
  def default_rate, do: 1.6

  @impl true
  def connect(d, secrets) do
    {:ok,
     %{
       id: d.id,
       base: Destination.base_url(d.config, "https://api.twenty.com"),
       rate: d.config["rate_per_s"] || default_rate(),
       headers: [{"authorization", "Bearer " <> secrets["token"]}]
     }}
  end

  @impl true
  def test(ctx) do
    case rest(ctx, "GET", "/rest/people?limit=1") do
      {:ok, _} -> {:ok, %{}}
      e -> e
    end
  end

  @impl true
  def ensure_schema(ctx, sync) do
    wanted =
      [
        {"ketUserId", "TEXT", "Ket user id"},
        {sync.membership["name"], "BOOLEAN", sync.membership["name"]}
      ] ++
        for(%{"to" => to} <- sync.properties, do: {to, "TEXT", to})

    with {:ok, b} <- rest(ctx, "GET", "/rest/metadata/objects"),
         {:ok, person} <- person_object(b),
         do: create_fields(ctx, person, wanted)
  end

  defp create_fields(ctx, person, wanted) do
    have = MapSet.new(for %{"name" => n} <- person["fields"] || [], do: n)

    wanted
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reject(fn {name, _, _} ->
      MapSet.member?(have, name) or name in ["emails", "name", "id"]
    end)
    |> Enum.reduce_while({:ok, nil}, fn {name, type, label}, acc ->
      body = %{
        "objectMetadataId" => person["id"],
        "type" => type,
        "name" => name,
        "label" => label
      }

      case rest(ctx, "POST", "/rest/metadata/fields", body) do
        {:ok, _} -> {:cont, acc}
        e -> {:halt, e}
      end
    end)
  end

  defp person_object(b) do
    objects =
      case b do
        %{"data" => %{"objects" => list}} when is_list(list) -> list
        %{"data" => list} when is_list(list) -> list
        _ -> []
      end

    case Enum.find(objects, &(&1["nameSingular"] == "person")) do
      nil -> {:error, "the metadata API lists no person object"}
      p -> {:ok, p}
    end
  end

  @impl true
  def upsert(ctx, sync, records) do
    case lookup(ctx, sync, Enum.reject(records, & &1.remote_id)) do
      {:ok, known} -> write(ctx, sync, records, known)
      {:error, m} -> Destination.fail_all(records, m)
    end
  end

  defp write(ctx, sync, records, known) do
    case create_people(ctx, Enum.map(records, &person(sync, &1, known))) do
      {:ok, people} ->
        records
        |> Enum.zip(people ++ List.duplicate(nil, max(length(records) - length(people), 0)))
        |> Map.new(fn
          {r, %{"id" => id}} ->
            {r.user_id, {:ok, id, is_nil(r.remote_id || known[r.match]) or r.ket_created}}

          {r, _} ->
            {r.user_id, {:error, "not accepted by Twenty"}}
        end)

      {:error, m} ->
        Destination.fail_all(records, m)
    end
  end

  defp person(sync, r, known) do
    id = r.remote_id || known[r.match]
    base = if id, do: %{"id" => id}, else: %{}
    base = Map.merge(base, r.props)

    case sync.match_on do
      :app_user_id ->
        Map.put(base, "ketUserId", r.match)

      :email ->
        Map.merge(base, %{"ketUserId" => r.user_id, "emails" => %{"primaryEmail" => r.match}})
    end
  end

  defp lookup(_ctx, _sync, []), do: {:ok, %{}}

  defp lookup(ctx, sync, records) do
    values = Enum.map(records, & &1.match)

    {filter, key} =
      if sync.match_on == :app_user_id,
        do: {%{"ketUserId" => %{"in" => values}}, & &1["ketUserId"]},
        else:
          {%{"emails" => %{"primaryEmail" => %{"in" => values}}},
           &get_in(&1, ["emails", "primaryEmail"])}

    q =
      "query($filter: PersonFilterInput) { people(filter: $filter, first: 200) { edges { node { #{@fields} } } } }"

    with {:ok, d} <- graphql(ctx, q, %{"filter" => filter}) do
      {:ok,
       for(
         %{"node" => n} <- get_in(d, ["people", "edges"]) || [],
         into: %{},
         do: {key.(n), n["id"]}
       )}
    end
  end

  defp create_people(ctx, data) do
    q =
      "mutation($data: [PersonCreateInput!]!) { createPeople(data: $data, upsert: true) { #{@fields} } }"

    with {:ok, d} <- graphql(ctx, q, %{"data" => data}), do: {:ok, d["createPeople"] || []}
  end

  @impl true
  def membership(_ctx, _sync, :add, records), do: Destination.ok_all(records)

  def membership(ctx, sync, :remove, records) do
    {with_id, without} = Enum.split_with(records, & &1.remote_id)
    data = for r <- with_id, do: %{"id" => r.remote_id, sync.membership["name"] => false}

    result =
      case data do
        [] ->
          %{}

        _ ->
          case create_people(ctx, data) do
            {:ok, _} -> Destination.ok_all(with_id)
            {:error, m} -> Destination.fail_all(with_id, m)
          end
      end

    Map.merge(result, Destination.ok_all(without))
  end

  @impl true
  def remove(ctx, _sync, records) do
    {with_id, without} = Enum.split_with(records, & &1.remote_id)
    q = "mutation($filter: PersonFilterInput!) { deletePeople(filter: $filter) { id } }"

    result =
      case with_id do
        [] ->
          %{}

        _ ->
          case graphql(ctx, q, %{
                 "filter" => %{"id" => %{"in" => Enum.map(with_id, & &1.remote_id)}}
               }) do
            {:ok, _} -> Destination.ok_all(with_id)
            {:error, m} -> Destination.fail_all(with_id, m)
          end
      end

    Map.merge(result, Destination.ok_all(without))
  end

  defp graphql(ctx, query, variables) do
    case HTTP.request(ctx, "POST", ctx.base <> "/graphql", %{
           "query" => query,
           "variables" => variables
         }) do
      {:ok, 200, %{"errors" => [%{"message" => m} | _]}} ->
        {:error, "graphql: " <> String.slice(m, 0, 200)}

      {:ok, 200, %{"data" => d}} when is_map(d) ->
        {:ok, d}

      {:ok, s, b} ->
        {:error, HTTP.status_error(s, b)}

      {:error, m} ->
        {:error, m}
    end
  end

  defp rest(ctx, method, path, body \\ nil) do
    case HTTP.request(ctx, method, ctx.base <> path, body) do
      {:ok, s, b} when s in 200..299 -> {:ok, b}
      {:ok, s, b} -> {:error, HTTP.status_error(s, b)}
      {:error, m} -> {:error, m}
    end
  end
end
