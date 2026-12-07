defmodule Ket.Messaging.Sync.Destinations.Intercom do
  @moduledoc """
  Destination `intercom` (05 §14.3; tested against `Ket.Test.FakeCRM` only, the `[verify]` marks of the plan stand):
  an access token (`secrets.token`, Bearer) on `config.base_url` (default `https://api.intercom.io`, or the EU/AU
  regional host), `Intercom-Version` `config.api_version` (default `2.11`).

    * contacts one call at a time: a known remote id is updated (`PUT /contacts/{id}`), else found by `external_id`
      (`match_on: app_user_id`) or `email` (`POST /contacts/search`) and updated, else created (`POST /contacts`,
      role `user`); mapped properties are custom data attributes, created on the first run (`string`) when missing;
    * membership `tag` (a tag named `membership.name`, created or found on the first run, its id in
      `destination_ref`: `POST /contacts/{id}/tags`, `DELETE /contacts/{id}/tags/{tag}`) or `property` (a boolean
      custom attribute);
    * deletes `DELETE /contacts/{id}`; `test` reads `/me`. Default pace 16 requests/s (about 1000 per minute).
  """
  @behaviour Ket.Messaging.Sync.Destination

  alias Ket.Messaging.Sync.{Destination, HTTP}

  @impl true
  def validate(config, secrets) do
    with :ok <- Destination.check_common(config),
         :ok <- Destination.require_secrets(secrets, ["token"]) do
      if config["api_version"] == nil or Regex.match?(~r/\A[0-9.]{1,10}\z/, config["api_version"]),
        do: :ok,
        else: {:error, "config.api_version looks like 2.11"}
    end
  end

  @impl true
  def modes, do: ["property", "tag"]

  @impl true
  def batch_size, do: 1

  @impl true
  def default_rate, do: 16

  @impl true
  def connect(d, secrets) do
    {:ok,
     %{
       id: d.id,
       base: Destination.base_url(d.config, "https://api.intercom.io"),
       rate: d.config["rate_per_s"] || default_rate(),
       headers: [
         {"authorization", "Bearer " <> secrets["token"]},
         {"intercom-version", d.config["api_version"] || "2.11"}
       ]
     }}
  end

  @impl true
  def test(ctx) do
    case request(ctx, "GET", "/me") do
      {:ok, b} -> {:ok, %{"app" => get_in(b, ["app", "name"])}}
      e -> e
    end
  end

  @impl true
  def ensure_schema(ctx, sync) do
    bool =
      if sync.membership["mode"] == "property",
        do: [{sync.membership["name"], "boolean"}],
        else: []

    wanted = bool ++ for(%{"to" => to} <- sync.properties, do: {to, "string"})

    with :ok <- ensure_attributes(ctx, wanted), do: ensure_tag(ctx, sync)
  end

  defp ensure_tag(_ctx, %{membership: %{"mode" => "tag"}, destination_ref: ref})
       when is_binary(ref), do: {:ok, ref}

  defp ensure_tag(ctx, %{membership: %{"mode" => "tag", "name" => name}}) do
    with {:ok, t} <- request(ctx, "POST", "/tags", %{"name" => name}),
         do: {:ok, to_string(t["id"])}
  end

  defp ensure_tag(_ctx, _sync), do: {:ok, nil}

  defp ensure_attributes(_ctx, []), do: :ok

  defp ensure_attributes(ctx, wanted) do
    with {:ok, b} <- request(ctx, "GET", "/data_attributes?model=contact") do
      have = MapSet.new(for %{"name" => n} <- (is_map(b) && b["data"]) || [], do: n)

      wanted
      |> Enum.reject(fn {name, _type} -> MapSet.member?(have, name) end)
      |> Enum.reduce_while(:ok, fn {name, type}, :ok -> create_attribute(ctx, name, type) end)
    end
  end

  defp create_attribute(ctx, name, type) do
    case request(ctx, "POST", "/data_attributes", %{
           "name" => name,
           "model" => "contact",
           "data_type" => type
         }) do
      {:ok, _} -> {:cont, :ok}
      e -> {:halt, e}
    end
  end

  @impl true
  def upsert(ctx, sync, records), do: Map.new(records, &{&1.user_id, upsert_one(ctx, sync, &1)})

  defp upsert_one(ctx, sync, r) do
    field = if sync.match_on == :app_user_id, do: "external_id", else: "email"
    body = %{field => r.match, "custom_attributes" => r.props}

    with {:ok, id} <- find(ctx, field, r), do: write(ctx, id, body, r)
  end

  defp write(ctx, nil, body, _r) do
    with {:ok, c} <- request(ctx, "POST", "/contacts", Map.put(body, "role", "user")),
         do: {:ok, to_string(c["id"]), true}
  end

  defp write(ctx, id, body, r) do
    with {:ok, _} <- request(ctx, "PUT", "/contacts/" <> URI.encode(id), body),
         do: {:ok, id, r.ket_created}
  end

  defp find(_ctx, _field, %{remote_id: id}) when is_binary(id), do: {:ok, id}

  defp find(ctx, field, r) do
    q = %{"query" => %{"field" => field, "operator" => "=", "value" => r.match}}

    with {:ok, b} <- request(ctx, "POST", "/contacts/search", q) do
      case b["data"] do
        [%{"id" => id} | _] -> {:ok, to_string(id)}
        _ -> {:ok, nil}
      end
    end
  end

  @impl true
  def membership(ctx, sync, op, records),
    do: Map.new(records, &{&1.user_id, member_one(ctx, sync, op, &1)})

  defp member_one(_ctx, _sync, :add, %{remote_id: nil}), do: {:error, "no remote id"}
  defp member_one(_ctx, _sync, :remove, %{remote_id: nil}), do: {:ok, nil, false}

  defp member_one(ctx, %{membership: %{"mode" => "property", "name" => name}}, :remove, r) do
    body = %{"custom_attributes" => %{name => false}}
    tolerate_404(request(ctx, "PUT", "/contacts/" <> URI.encode(r.remote_id), body), r)
  end

  defp member_one(ctx, sync, :add, r) do
    path = "/contacts/#{URI.encode(r.remote_id)}/tags"
    tolerate_404(request(ctx, "POST", path, %{"id" => sync.destination_ref}), r, false)
  end

  defp member_one(ctx, sync, :remove, r) do
    path = "/contacts/#{URI.encode(r.remote_id)}/tags/#{URI.encode(sync.destination_ref || "")}"
    tolerate_404(request(ctx, "DELETE", path), r)
  end

  @impl true
  def remove(ctx, _sync, records), do: Map.new(records, &{&1.user_id, remove_one(ctx, &1)})

  defp remove_one(_ctx, %{remote_id: nil}), do: {:ok, nil, false}

  defp remove_one(ctx, r),
    do: tolerate_404(request(ctx, "DELETE", "/contacts/" <> URI.encode(r.remote_id)), r)

  # a contact (or tag link) that is already gone counts as done when removing
  defp tolerate_404(result, r, gone_ok \\ true)
  defp tolerate_404({:ok, _}, r, _gone_ok), do: {:ok, r.remote_id, r.ket_created}
  defp tolerate_404({:error, "http 404" <> _}, r, true), do: {:ok, r.remote_id, r.ket_created}
  defp tolerate_404({:error, m}, _r, _gone_ok), do: {:error, m}

  defp request(ctx, method, path, body \\ nil) do
    case HTTP.request(ctx, method, ctx.base <> path, body) do
      {:ok, s, b} when s in 200..299 -> {:ok, b}
      {:ok, s, b} -> {:error, HTTP.status_error(s, intercom_error(b))}
      {:error, m} -> {:error, m}
    end
  end

  # Intercom errors are {"type": "error.list", "errors": [{"code", "message"}]}
  defp intercom_error(%{"errors" => [%{"message" => m} | _]}), do: %{"message" => m}
  defp intercom_error(b), do: b
end
