defmodule KetWeb.AI.Batches do
  @moduledoc """
  The Files and Batch APIs of the AI proxy (04 §25.6, #166) in OpenAI's shapes, for `sk` and `vk` keys of one
  environment (a `vk` key sees only what it created):

    * `POST /ai/v1/files` (multipart `file`, `purpose`, optional `expires_after[anchor]` and
      `expires_after[seconds]`), `GET /ai/v1/files` (`purpose`, `limit`, `after`, `order`), `GET /ai/v1/files/{id}`,
      `GET /ai/v1/files/{id}/content`, `DELETE /ai/v1/files/{id}` (`Ket.AI.Files`)
    * `POST /ai/v1/batches`, `GET /ai/v1/batches` (`limit`, `after`), `GET /ai/v1/batches/{id}`,
      `POST /ai/v1/batches/{id}/cancel` (`Ket.AI.Batches`)

  Errors use the OpenAI envelope.
  """
  import Plug.Conn

  alias Ket.AI.{Batches, Files, Snapshot}
  alias Ket.Error
  alias KetWeb.AI
  alias KetWeb.AI.Proxy

  @max_json 1_048_576

  @doc "Serves one Files or Batch API request."
  @spec call(Plug.Conn.t(), map(), term(), String.t()) :: Plug.Conn.t()
  def call(conn, auth, action, rid) do
    owner = %{kind: auth.kind, key_id: auth.key_id}

    case run(conn, auth, owner, action) do
      {:ok, conn, status, body} -> json(conn, status, body)
      {:file, conn, file, source} -> send_content(conn, file, source)
      {:error, conn, e} -> AI.error(conn, :oa_chat, e, rid)
    end
  end

  defp run(conn, auth, owner, :file_create) do
    case Proxy.parse_form(conn, Files.max_bytes() + 65_536) do
      {:ok, params, conn} ->
        with {:ok, data, name, ctype} <- upload(params["file"]),
             {:ok, f} <-
               Files.create(scope(auth), owner, data, %{
                 purpose: params["purpose"],
                 filename: name,
                 content_type: ctype,
                 expires_after: expires_after(params["expires_after"])
               }) do
          {:ok, conn, 200, Files.view(f)}
        else
          {:error, e} -> {:error, conn, e}
        end

      {:error, e, conn} ->
        {:error, conn, e}
    end
  end

  defp run(conn, auth, owner, :file_list) do
    q = conn.query_params

    with {:ok, limit} <- int_param(q["limit"]),
         :ok <- strings(q, ~w(purpose after order)),
         {:ok, {rows, more}} <-
           Files.list(auth.env_id, owner,
             purpose: q["purpose"],
             limit: limit,
             after: q["after"],
             order: q["order"]
           ) do
      {:ok, conn, 200, list_body(Enum.map(rows, &Files.view/1), more)}
    else
      {:error, e} -> {:error, conn, e}
    end
  end

  defp run(conn, auth, owner, {:file_get, id}) do
    case Files.get(auth.env_id, id, owner) do
      {:ok, f} -> {:ok, conn, 200, Files.view(f)}
      {:error, e} -> {:error, conn, e}
    end
  end

  defp run(conn, auth, owner, {:file_content, id}) do
    with {:ok, f} <- Files.get(auth.env_id, id, owner),
         {:ok, source} <- Files.content(f) do
      {:file, conn, f, source}
    else
      {:error, e} -> {:error, conn, e}
    end
  end

  defp run(conn, auth, owner, {:file_delete, id}) do
    case Files.delete(auth.env_id, id, owner) do
      {:ok, f} -> {:ok, conn, 200, %{"id" => f.id, "object" => "file", "deleted" => true}}
      {:error, e} -> {:error, conn, e}
    end
  end

  defp run(conn, auth, owner, :batch_create) do
    case read_json(conn) do
      {:ok, params, conn} ->
        ctx = %{scope: scope(auth), owner: owner, snap: Snapshot.get(auth.env_id)}

        case Batches.create(ctx, params) do
          {:ok, b} -> {:ok, conn, 200, Batches.view(b)}
          {:error, e} -> {:error, conn, e}
        end

      {:error, e, conn} ->
        {:error, conn, e}
    end
  end

  defp run(conn, auth, owner, :batch_list) do
    q = conn.query_params

    with {:ok, limit} <- int_param(q["limit"]),
         :ok <- strings(q, ~w(after)),
         {:ok, {rows, more}} <- Batches.list(auth.env_id, owner, limit: limit, after: q["after"]) do
      {:ok, conn, 200, list_body(Enum.map(rows, &Batches.view/1), more)}
    else
      {:error, e} -> {:error, conn, e}
    end
  end

  defp run(conn, auth, owner, {:batch_get, id}) do
    case Batches.get(auth.env_id, id, owner) do
      {:ok, b} -> {:ok, conn, 200, Batches.view(b)}
      {:error, e} -> {:error, conn, e}
    end
  end

  defp run(conn, auth, owner, {:batch_cancel, id}) do
    case Batches.cancel(auth.env_id, id, owner) do
      {:ok, b} -> {:ok, conn, 200, Batches.view(b)}
      {:error, e} -> {:error, conn, e}
    end
  end

  # the uploaded part is read once; Plug removes its temp file when the request process ends
  # `path` is the temp file Plug.Upload wrote, never request input
  # sobelow_skip ["Traversal.FileModule"]
  defp upload(%Plug.Upload{path: path, filename: name, content_type: ctype}) do
    case File.read(path) do
      {:ok, data} ->
        File.rm(path)
        {:ok, data, name, ctype}

      {:error, _} ->
        {:error, Error.new(:internal, "the uploaded file could not be read back")}
    end
  end

  defp upload(_), do: {:error, Error.new(:invalid_input, "file is a required file part")}

  defp expires_after(%{"anchor" => a, "seconds" => s}) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> %{"anchor" => a, "seconds" => n}
      _ -> %{"anchor" => a, "seconds" => s}
    end
  end

  defp expires_after(other), do: other

  defp scope(auth),
    do: %{
      org_id: auth.org_id,
      project_id: Map.get(Snapshot.get(auth.env_id), :project_id),
      env_id: auth.env_id
    }

  defp int_param(nil), do: {:ok, nil}

  defp int_param(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> {:error, Error.new(:invalid_input, "limit is a positive integer")}
    end
  end

  defp int_param(_), do: {:error, Error.new(:invalid_input, "limit is a positive integer")}

  defp strings(q, names) do
    case Enum.find(names, &(q[&1] != nil and not is_binary(q[&1]))) do
      nil -> :ok
      n -> {:error, Error.new(:invalid_input, "#{n} is a string")}
    end
  end

  defp list_body(data, more),
    do: %{
      "object" => "list",
      "data" => data,
      "first_id" => List.first(data)["id"],
      "last_id" => List.last(data)["id"],
      "has_more" => more
    }

  defp read_json(conn) do
    case read_body(conn, length: @max_json, read_length: 65_536, read_timeout: 15_000) do
      {:ok, raw, conn} ->
        case Jason.decode(raw) do
          {:ok, %{} = params} -> {:ok, params, conn}
          _ -> {:error, Error.new(:invalid_input, "the body is not a JSON object"), conn}
        end

      {:more, _, conn} ->
        {:error, Error.new(:payload_too_large, "the request body is over #{@max_json} bytes"),
         conn}

      {:error, _} ->
        {:error, Error.new(:request_timeout, "the request body did not arrive in time"), conn}
    end
  end

  # the path comes from Ket.AI.Files' own storage; the body is sent as a nosniff attachment, never as HTML
  # sobelow_skip ["Traversal.SendFile", "XSS.SendResp"]
  defp send_content(conn, f, source) do
    conn =
      conn
      |> put_resp_header("content-type", f.mime)
      |> put_resp_header("cache-control", "private, no-store")
      # uploads carry the uploader's MIME type: never rendered from the API origin
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("content-disposition", "attachment")

    case source do
      {:file, path} -> send_file(conn, 200, path)
      {:data, bin} -> send_resp(conn, 200, bin)
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
