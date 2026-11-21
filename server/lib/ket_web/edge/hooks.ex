defmodule KetWeb.Edge.Hooks do
  @moduledoc """
  `POST /i/v1/hooks/<whk_id>` (03 §6.2, §10.1): incoming webhooks from third parties, who hold no Ket key.

  1. a declared body over 1 MiB is 413 before anything else;
  2. the endpoint must be live and enabled, else the 401 of a bad signature (the body is not read);
  3. its rate limit (`Ket.Ingest.RateLimit.check_webhook/1`, 429 + Retry-After), then an in-flight slot
     (`Ket.Ingest.Inflight`, 503) around the body read (1 MiB, the ingest body deadline) and the insert;
  4. `Ket.Webhooks.receive_incoming/3` verifies the raw body (401 `unauthenticated` on any failure, nothing kept);
  5. the `webhooks.receive` job is inserted (`Ket.Scripts.Jobs.WebhookReceive`), then `202 {"status":"accepted"}`.
     A replayed or redelivered request within the scheme's window gets the same 202 and no second job.

  Nothing here logs headers or the body.
  """
  import Plug.Conn

  alias Ket.Error
  alias Ket.Ingest.{Inflight, RateLimit}
  alias Ket.Scripts.Jobs.WebhookReceive
  alias Ket.Webhooks
  alias KetWeb.Problem

  @max_body 1_048_576
  @read_opts [length: @max_body, read_length: 262_144, read_timeout: 5_000]

  @spec call(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def call(conn, id) do
    with :ok <- declared_size(conn),
         {:ok, e} <- Webhooks.incoming_endpoint(id),
         :ok <- rate(e),
         %Plug.Conn{} = conn <- Inflight.run(fn -> receive_body(conn, e) end) do
      conn
    else
      :full ->
        close(conn, Error.new(:unavailable, "too many requests in flight", %{retry_after: 1}))

      {:error, %Error{} = err} ->
        close(conn, err)
    end
  end

  defp declared_size(conn) do
    case Integer.parse(List.first(get_req_header(conn, "content-length")) || "0") do
      {n, _} when n > @max_body -> {:error, too_large()}
      _ -> :ok
    end
  end

  defp rate(e) do
    case RateLimit.check_webhook(e.id) do
      :ok ->
        :ok

      {:error, secs} ->
        {:error, Error.new(:rate_limited, "rate limit exceeded", %{retry_after: secs})}
    end
  end

  defp receive_body(conn, e) do
    case Inflight.deadline(body_deadline(), fn -> read(conn) end) do
      {:ok, body, conn} ->
        with {:ok, args, period} <- Webhooks.receive_incoming(e, conn.req_headers, body),
             {:ok, _job} <- WebhookReceive.enqueue(args, period) do
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(202, ~s({"status":"accepted"}))
        else
          {:error, %Error{} = err} ->
            Problem.send(conn, err)

          {:error, _} ->
            Problem.send(conn, Error.new(:unavailable, "could not persist the request"))
        end

      {:error, err, conn} ->
        close(conn, err)
    end
  end

  defp read(conn) do
    case read_body(conn, @read_opts) do
      {:ok, body, conn} -> {:ok, body, conn}
      {:more, _, conn} -> {:error, too_large(), conn}
      {:error, _} -> {:error, Error.new(:request_timeout, "the request body timed out"), conn}
    end
  end

  defp body_deadline, do: Application.get_env(:ket, :ingest, [])[:body_deadline_ms] || 20_000

  defp too_large, do: Error.new(:payload_too_large, "the request body is too large")

  defp close(conn, e), do: conn |> put_resp_header("connection", "close") |> Problem.send(e)
end
