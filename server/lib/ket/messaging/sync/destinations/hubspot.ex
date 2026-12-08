defmodule Ket.Messaging.Sync.Destinations.HubSpot do
  @moduledoc """
  Destination `hubspot` (05 §14.3; tested against `Ket.Test.FakeCRM` only, the `[verify]` marks of the plan stand):
  a private-app token (`secrets.token`, Bearer) on `config.base_url` (default `https://api.hubapi.com`).

    * contacts upserted 100 at a time: `POST /crm/v3/objects/contacts/batch/upsert` with `idProperty` `email`, or
      `config.id_property` (default `ket_user_id`, a unique contact property Ket creates) for `match_on:
      app_user_id`; values are sent as strings, a partial failure (207) fails only the listed records;
    * membership `property` (a boolean contact property `membership.name`, created on the first run, set through
      `batch/update`) or `list` (a manual contact list named `membership.name`, created or found on the first run,
      its id kept in `destination_ref`; `PUT /crm/v3/lists/{id}/memberships/add|remove`);
    * deletes through `batch/archive`; `test` reads one contact. Default pace 10 requests/s (100 per 10 s).
  """
  @behaviour Ket.Messaging.Sync.Destination

  alias Ket.Messaging.Sync.{Destination, HTTP}

  @contacts "/crm/v3/objects/contacts"

  @impl true
  def validate(config, secrets) do
    with :ok <- Destination.check_common(config),
         :ok <- Destination.require_secrets(secrets, ["token"]) do
      if config["id_property"] == nil or
           Regex.match?(~r/\A[a-z][a-z0-9_]{0,99}\z/, config["id_property"]),
         do: :ok,
         else: {:error, "config.id_property must be a lowercase HubSpot property name"}
    end
  end

  @impl true
  def modes, do: ["property", "list"]

  @impl true
  def batch_size, do: 100

  @impl true
  def default_rate, do: 10

  @impl true
  def connect(d, secrets) do
    {:ok,
     %{
       id: d.id,
       base: Destination.base_url(d.config, "https://api.hubapi.com"),
       id_property: d.config["id_property"] || "ket_user_id",
       rate: d.config["rate_per_s"] || default_rate(),
       headers: [{"authorization", "Bearer " <> secrets["token"]}]
     }}
  end

  @impl true
  def test(ctx) do
    case get(ctx, @contacts <> "?limit=1") do
      {:ok, _} -> {:ok, %{}}
      e -> e
    end
  end

  @impl true
  def ensure_schema(ctx, sync) do
    with :ok <- ensure_id_property(ctx, sync), do: ensure_membership(ctx, sync)
  end

  defp ensure_membership(ctx, %{membership: %{"mode" => "property", "name" => name}}) do
    with :ok <- ensure_property(ctx, name, bool_property(name)), do: {:ok, nil}
  end

  defp ensure_membership(ctx, %{membership: %{"mode" => "list", "name" => name}} = sync),
    do: ensure_list(ctx, sync.destination_ref, name)

  defp ensure_id_property(ctx, %{match_on: :app_user_id}) do
    ensure_property(ctx, ctx.id_property, %{
      "name" => ctx.id_property,
      "label" => "Ket user id",
      "type" => "string",
      "fieldType" => "text",
      "groupName" => "contactinformation",
      "hasUniqueValue" => true
    })
  end

  defp ensure_id_property(_ctx, _sync), do: :ok

  defp bool_property(name),
    do: %{
      "name" => name,
      "label" => name,
      "type" => "bool",
      "fieldType" => "booleancheckbox",
      "groupName" => "contactinformation",
      "options" => [
        %{"label" => "Yes", "value" => "true"},
        %{"label" => "No", "value" => "false"}
      ]
    }

  defp ensure_property(ctx, name, definition) do
    case HTTP.request(ctx, "GET", ctx.base <> "/crm/v3/properties/contacts/" <> URI.encode(name)) do
      {:ok, 200, _} -> :ok
      {:ok, 404, _} -> created(post(ctx, "/crm/v3/properties/contacts", definition))
      {:ok, s, b} -> {:error, HTTP.status_error(s, b)}
      {:error, m} -> {:error, m}
    end
  end

  defp created({:ok, _}), do: :ok
  defp created({:error, m}), do: {:error, m}

  defp ensure_list(_ctx, ref, _name) when is_binary(ref), do: {:ok, ref}

  defp ensure_list(ctx, nil, name) do
    body = %{"name" => name, "objectTypeId" => "0-1", "processingType" => "MANUAL"}

    case HTTP.request(ctx, "POST", ctx.base <> "/crm/v3/lists", body) do
      {:ok, s, %{"list" => %{"listId" => id}}} when s in 200..299 ->
        {:ok, to_string(id)}

      {:ok, 409, _} ->
        case get(ctx, "/crm/v3/lists/object-type-id/0-1/name/" <> URI.encode(name)) do
          {:ok, %{"list" => %{"listId" => id}}} -> {:ok, to_string(id)}
          {:ok, _} -> {:error, "the list #{name} exists but could not be read"}
          e -> e
        end

      {:ok, s, b} ->
        {:error, HTTP.status_error(s, b)}

      {:error, m} ->
        {:error, m}
    end
  end

  @impl true
  def upsert(ctx, sync, records) do
    id_prop = if sync.match_on == :app_user_id, do: ctx.id_property, else: "email"

    inputs =
      for r <- records do
        props = r.props |> Map.new(fn {k, v} -> {k, value(v)} end) |> Map.put(id_prop, r.match)
        %{"idProperty" => id_prop, "id" => r.match, "properties" => props}
      end

    case HTTP.request(ctx, "POST", ctx.base <> @contacts <> "/batch/upsert", %{"inputs" => inputs}) do
      {:ok, s, body} when s in [200, 201, 207] ->
        upserted(records, body, id_prop)

      {:ok, s, b} ->
        Destination.fail_all(records, HTTP.status_error(s, b))

      {:error, m} ->
        Destination.fail_all(records, m)
    end
  end

  defp upserted(records, body, id_prop) do
    by_match =
      for %{"id" => id} = x <- body["results"] || [], into: %{} do
        {key(get_in(x, ["properties", id_prop])), {to_string(id), x["new"] == true}}
      end

    Map.new(records, fn r ->
      case by_match[key(r.match)] do
        {id, new?} -> {r.user_id, {:ok, id, new?}}
        nil -> {r.user_id, {:error, record_error(body, r.match)}}
      end
    end)
  end

  defp key(nil), do: nil
  defp key(v), do: v |> to_string() |> String.downcase()

  defp record_error(%{"errors" => errors}, match) when is_list(errors) do
    Enum.find_value(errors, "not accepted by HubSpot", fn e ->
      ids = get_in(e, ["context", "ids"]) || []

      if Enum.any?(ids, &(key(&1) == key(match))),
        do: String.slice(e["message"] || "error", 0, 200)
    end)
  end

  defp record_error(_body, _match), do: "not accepted by HubSpot"

  @impl true
  def membership(ctx, sync, :add, records) do
    {with_id, without} = Enum.split_with(records, & &1.remote_id)

    Map.merge(
      list_change(ctx, sync, "add", with_id),
      Destination.fail_all(without, "no remote id")
    )
  end

  def membership(ctx, %{membership: %{"mode" => "property", "name" => name}}, :remove, records) do
    {with_id, without} = Enum.split_with(records, & &1.remote_id)
    inputs = for r <- with_id, do: %{"id" => r.remote_id, "properties" => %{name => "false"}}

    result =
      case inputs do
        [] -> %{}
        _ -> batch(ctx, @contacts <> "/batch/update", inputs, with_id)
      end

    Map.merge(result, Destination.ok_all(without))
  end

  def membership(ctx, sync, :remove, records) do
    {with_id, without} = Enum.split_with(records, & &1.remote_id)
    Map.merge(list_change(ctx, sync, "remove", with_id), Destination.ok_all(without))
  end

  defp list_change(_ctx, _sync, _op, []), do: %{}

  defp list_change(ctx, sync, op, records) do
    path = "/crm/v3/lists/#{URI.encode(sync.destination_ref || "")}/memberships/#{op}"

    case HTTP.request(ctx, "PUT", ctx.base <> path, Enum.map(records, & &1.remote_id)) do
      {:ok, s, _} when s in 200..299 -> Destination.ok_all(records)
      {:ok, s, b} -> Destination.fail_all(records, HTTP.status_error(s, b))
      {:error, m} -> Destination.fail_all(records, m)
    end
  end

  @impl true
  def remove(ctx, _sync, records) do
    {with_id, without} = Enum.split_with(records, & &1.remote_id)
    inputs = for r <- with_id, do: %{"id" => r.remote_id}

    result =
      case inputs do
        [] -> %{}
        _ -> batch(ctx, @contacts <> "/batch/archive", inputs, with_id)
      end

    Map.merge(result, Destination.ok_all(without))
  end

  defp batch(ctx, path, inputs, records) do
    case HTTP.request(ctx, "POST", ctx.base <> path, %{"inputs" => inputs}) do
      {:ok, s, _} when s in 200..299 -> Destination.ok_all(records)
      {:ok, s, b} -> Destination.fail_all(records, HTTP.status_error(s, b))
      {:error, m} -> Destination.fail_all(records, m)
    end
  end

  defp get(ctx, path) do
    case HTTP.request(ctx, "GET", ctx.base <> path) do
      {:ok, 200, b} -> {:ok, b}
      {:ok, s, b} -> {:error, HTTP.status_error(s, b)}
      {:error, m} -> {:error, m}
    end
  end

  defp post(ctx, path, body) do
    case HTTP.request(ctx, "POST", ctx.base <> path, body) do
      {:ok, s, b} when s in 200..299 -> {:ok, b}
      {:ok, s, b} -> {:error, HTTP.status_error(s, b)}
      {:error, m} -> {:error, m}
    end
  end

  # HubSpot property values are strings
  defp value(nil), do: ""
  defp value(v) when is_binary(v), do: v
  defp value(v) when is_boolean(v) or is_number(v), do: to_string(v)
  defp value(v), do: Jason.encode!(v)
end
