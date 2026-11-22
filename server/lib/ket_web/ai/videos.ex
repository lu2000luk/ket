defmodule KetWeb.AI.Videos do
  @moduledoc """
  The video job routes of 04 §24.4 (`Ket.AI.Videos`); `POST /ai/v1/videos` is the proxy (`KetWeb.AI.Proxy`).

    * `GET /ai/v1/videos/{id}` → the job (`Ket.AI.Videos.view/1`). A `vk` key sees only its own jobs, an `sk` key
      every job of its environment; anything else is `404`.
    * `GET /ai/v1/videos` → `{object: "list", data, next}`, newest first (`limit`, `after`, `status`); a `vk` key
      lists its own jobs.
    * `GET /ai/v1/videos/{id}/content?index=0` → the bytes: from the stored copy (`ai_store_media`), with a single
      `Range: bytes=…` answered `206`, else streamed from the provider with Ket's provider key (the client's
      `Range` is forwarded, the provider's `206` passed through). A provider `403`/`404`/`410` with nothing stored
      is `410 output_expired`. `409 conflict` until the job is completed.
    * `DELETE /ai/v1/videos/{id}` → cancels the job if it is open and deletes its stored outputs; answers the job
      with `deleted: true`.
  """
  import Plug.Conn

  alias Ket.AI.{Relay, Videos}
  alias Ket.Error
  alias KetWeb.AI

  @copy ~w(content-type content-range accept-ranges etag last-modified)

  @doc "Serves `action` (`:list`, `:get`, `:content`, `:delete`) of job `id` for `auth`."
  @spec call(Plug.Conn.t(), map(), atom(), String.t() | nil, String.t()) :: Plug.Conn.t()
  def call(conn, auth, :list, _id, rid) do
    q = conn.query_params

    limit =
      case Integer.parse(q["limit"] || "") do
        {n, ""} -> n
        _ -> nil
      end

    opts = [
      status: q["status"],
      key_id: if(auth.kind == :vk, do: auth.key_id),
      limit: limit,
      after: q["after"]
    ]

    case Videos.list(auth.env_id, opts) do
      {:ok, {jobs, next}} ->
        json(conn, 200, %{
          "object" => "list",
          "data" => Enum.map(jobs, &Videos.view/1),
          "next" => next
        })

      {:error, e} ->
        AI.error(conn, :oa_video, e, rid)
    end
  end

  def call(conn, auth, :get, id, rid) do
    case Videos.get(auth.env_id, id, auth) do
      {:ok, j} -> json(conn, 200, Videos.view(j))
      {:error, e} -> AI.error(conn, :oa_video, e, rid)
    end
  end

  def call(conn, auth, :delete, id, rid) do
    case Videos.cancel(auth.env_id, id, auth: auth, delete_outputs: true) do
      {:ok, j} -> json(conn, 200, j |> Videos.view() |> Map.put("deleted", true))
      {:error, e} -> AI.error(conn, :oa_video, e, rid)
    end
  end

  def call(conn, auth, :content, id, rid) do
    case Videos.content(auth.env_id, id, conn.query_params["index"], auth) do
      {:stored, mime, ref} -> stored(conn, mime, ref, rid)
      {:upstream, req} -> upstream(conn, req, rid)
      {:error, e} -> AI.error(conn, :oa_video, e, rid)
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  # --- stored copy ------------------------------------------------------------------------------------------------

  defp stored(conn, mime, ref, rid) do
    conn =
      conn
      |> put_resp_header("content-type", mime)
      |> put_resp_header("accept-ranges", "bytes")
      |> put_resp_header("cache-control", "private, max-age=3600")

    case Videos.source(ref) do
      {:file, path, size} -> stored_file(conn, path, size)
      {:data, bin} -> stored_data(conn, bin)
      :error -> AI.error(conn, :oa_video, Videos.expired(), rid)
    end
  end

  # the path is Ket.Storage's own for a stored output key, never request input
  # sobelow_skip ["Traversal.SendFile"]
  defp stored_file(conn, path, size) do
    case range(AI.header(conn, "range"), size) do
      {:ok, from, len} -> conn |> partial(from, len, size) |> send_file(206, path, from, len)
      :none -> send_file(conn, 200, path)
      :invalid -> unsatisfiable(conn, size)
    end
  end

  # the bytes are the job's stored video output under its stored media type, never HTML built from request input
  # sobelow_skip ["XSS.SendResp"]
  defp stored_data(conn, bin) do
    size = byte_size(bin)

    case range(AI.header(conn, "range"), size) do
      {:ok, from, len} ->
        conn |> partial(from, len, size) |> send_resp(206, binary_part(bin, from, len))

      :none ->
        send_resp(conn, 200, bin)

      :invalid ->
        unsatisfiable(conn, size)
    end
  end

  defp partial(conn, from, len, size),
    do: put_resp_header(conn, "content-range", "bytes #{from}-#{from + len - 1}/#{size}")

  defp unsatisfiable(conn, size) do
    conn
    |> put_resp_header("content-range", "bytes */#{size}")
    |> send_resp(416, "")
  end

  @doc """
  One `Range: bytes=` spec against `size` bytes: `{:ok, offset, length}`, `:none` (no header, another unit or
  several ranges: the whole body) or `:invalid` (unsatisfiable, `416`).
  """
  @spec range(String.t() | nil, non_neg_integer()) ::
          {:ok, non_neg_integer(), pos_integer()} | :none | :invalid
  def range("bytes=" <> spec, size) do
    if String.contains?(spec, ","), do: :none, else: one_range(String.trim(spec), size)
  end

  def range(_header, _size), do: :none

  defp one_range(spec, size) do
    case String.split(spec, "-", parts: 2) do
      ["", suffix] ->
        case Integer.parse(suffix) do
          {n, ""} when n > 0 and size > 0 -> {:ok, max(size - n, 0), min(n, size)}
          _ -> :invalid
        end

      [a, b] ->
        with {from, ""} when from >= 0 and from < size <- Integer.parse(a),
             {:ok, to} <- range_end(b, size),
             true <- to >= from do
          {:ok, from, min(to, size - 1) - from + 1}
        else
          _ -> :invalid
        end

      _ ->
        :invalid
    end
  end

  defp range_end("", size), do: {:ok, size - 1}

  defp range_end(b, _size) do
    case Integer.parse(b) do
      {to, ""} when to >= 0 -> {:ok, to}
      _ -> :error
    end
  end

  # --- provider copy ------------------------------------------------------------------------------------------------

  defp upstream(conn, req, rid) do
    req =
      case AI.header(conn, "range") do
        nil -> req
        r -> %{req | headers: [{"range", r} | req.headers]}
      end

    case Relay.open(req, ttfb_ms: 60_000) do
      {:ok, %{status: s} = r} when s in 200..299 ->
        relay(conn, r)

      {:ok, r} ->
        Relay.close(r)
        upstream_failed(conn, r.status, rid)

      {:error, _} ->
        AI.error(conn, :oa_video, Error.new(:upstream_error, "could not reach the provider"), rid)
    end
  end

  # streams a 2xx provider answer through, with its media headers
  defp relay(conn, r) do
    conn =
      r.headers
      |> Enum.filter(fn {k, _} -> k in @copy end)
      |> Enum.reduce(conn, fn {k, v}, c -> put_resp_header(c, k, v) end)
      |> put_resp_header("cache-control", "private, no-store")
      |> send_chunked(r.status)

    case Relay.stream(r, conn, &relay_event/2, idle_ms: 60_000) do
      {:error, _reason, c} -> c
      {_, c} -> c
    end
  end

  defp relay_event({:data, bin}, c) do
    case chunk(c, bin) do
      {:ok, c} -> {:cont, c}
      {:error, _} -> {:halt, c}
    end
  end

  defp relay_event(:ping, c), do: {:cont, c}

  defp upstream_failed(conn, 416, _rid), do: send_resp(conn, 416, "")

  defp upstream_failed(conn, s, rid) when s in [403, 404, 410],
    do: AI.error(conn, :oa_video, Videos.expired(), rid)

  defp upstream_failed(conn, s, rid),
    do: AI.error(conn, :oa_video, Error.new(:upstream_error, "the provider answered #{s}"), rid)
end
