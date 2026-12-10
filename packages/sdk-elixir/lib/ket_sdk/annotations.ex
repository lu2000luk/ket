defmodule KetSdk.Annotations do
  @moduledoc """
  Chart annotations of the key's project (22 §20): a deploy marker from a release task, a note on a campaign.
  The key needs `insights:write` to create and `insights:read` to list.

      KetSdk.Annotations.create(%{text: "Deployed v1.4.2", tags: ["deploy"]})
      KetSdk.Annotations.list(%{from: ~U[2026-12-01 00:00:00Z]})

  `create/2` takes `:text` (required), `:at` (default now) and `:end_at` (a range), `:env` (env id or slug;
  default the key's env, `nil` every env), `:scope` and `:scope_id`, `:tags`, `:url` and `:color`. `list/2` takes
  `:from`, `:to`, `:env`, `:kinds`, `:tags`, `:scope`, `:scope_id` and `:q` and returns one page, newest first.
  Both return the API's JSON (string keys); errors are `{:error, {status, detail}}` or `{:error, reason}`.
  """
  alias KetSdk.{HTTP, JSON}

  @path "/api/v1/projects/current/annotations"

  @spec create(KetSdk.name(), map() | keyword()) :: {:ok, map()} | {:error, term()}
  def create(name \\ KetSdk, attrs) do
    a = Map.new(attrs)

    body =
      %{
        "text" => a[:text],
        "starts_at" => a[:at],
        "ends_at" => a[:end_at],
        "scope" => a[:scope],
        "scope_id" => a[:scope_id],
        "tags" => a[:tags],
        "url" => a[:url],
        "color" => a[:color]
      }
      |> Map.reject(fn {_, v} -> is_nil(v) end)
      |> then(&if Map.has_key?(a, :env), do: Map.put(&1, "env_id", a.env), else: &1)

    call(name, :post, @path, JSON.encode!(body))
  end

  @spec list(KetSdk.name(), map() | keyword()) :: {:ok, [map()]} | {:error, term()}
  def list(name \\ KetSdk, query \\ %{}) do
    q = Map.new(query)

    params =
      [
        from: q[:from],
        to: q[:to],
        env_id: q[:env],
        scope: q[:scope],
        scope_id: q[:scope_id],
        q: q[:q],
        # arrays go as JSON text (a tag may hold a comma)
        kinds: q[:kinds] && JSON.encode!(q[:kinds]),
        tags: q[:tags] && JSON.encode!(q[:tags])
      ]
      |> Enum.reject(fn {_, v} -> is_nil(v) end)
      |> Enum.map(fn {k, v} ->
        {k, if(is_struct(v, DateTime), do: DateTime.to_iso8601(v), else: v)}
      end)

    path = if params == [], do: @path, else: @path <> "?" <> URI.encode_query(params)

    with {:ok, %{"annotations" => rows}} <- call(name, :get, path, nil), do: {:ok, rows}
  end

  defp call(name, method, path, body) do
    case :persistent_term.get({KetSdk, name}, nil) do
      nil ->
        {:error, :not_started}

      %{api: api} ->
        req = %{
          method: method,
          url: api.host <> path,
          headers:
            [{"authorization", "Bearer " <> api.key}] ++
              if(body, do: [{"content-type", "application/json"}], else: []),
          body: body,
          timeout: api.timeout
        }

        case HTTP.request(api.adapter, req) do
          {:ok, status, _headers, raw} when status in 200..299 ->
            with :error <- JSON.decode(raw), do: {:error, :bad_response}

          {:ok, status, _headers, raw} ->
            detail =
              case JSON.decode(raw) do
                {:ok, %{} = p} -> p["detail"] || p["title"]
                _ -> nil
              end

            {:error, {status, detail}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end
end
