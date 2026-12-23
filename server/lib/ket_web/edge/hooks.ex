defmodule KetWeb.Edge.Hooks do
  @moduledoc """
  `POST /i/v1/hooks/<whk_id>` (03 §6.2, §10.1): incoming webhooks from third parties, who hold no Ket key.

  1. a declared body over 1 MiB is 413 before anything else;
  2. the endpoint must be live and enabled, else the 401 of a bad signature (the body is not read); requests naming
     no live endpoint also take from a per-IP bucket (`check_unknown_webhook/1`, 429), so ids cannot be probed fast;
     while that bucket is empty every id from the IP is 429 before any lookup (no DB query, no live/unknown oracle);
  3. the client address must be in the endpoint's `allowed_cidrs` when it has some (else the same 401);
  4. its rate limit (`Ket.Ingest.RateLimit.check_webhook/1`, 429 + Retry-After), then an in-flight slot
     (`Ket.Ingest.Inflight`, 503) around the body read (1 MiB, the ingest body deadline) and the insert;
  5. `Ket.Webhooks.receive_incoming/4` verifies the raw body (401 `unauthenticated` on any failure, nothing kept but
     the log row); the signed URL for Twilio is `KET_PUBLIC_URL` + path + query, else the request URL;
  6. the `webhooks.receive` job is inserted (`Ket.Scripts.Jobs.WebhookReceive`), then `202 {"status":"accepted"}`
     (Dropbox Sign only counts a 200 whose body has `Hello API Event Received` as delivered).
     A replayed or redelivered request within the scheme's window gets the same 202 and no second job.

  An integration's inbound endpoint (12 §2.1, `Ket.Integrations.for_webhook/1`) is verified the same way and queues a
  `Ket.Integrations.Jobs.Receive` for the kind instead of the scripts job.

  An endpoint a linked git remote owns (03 §21.6) is verified the same way (`Ket.Webhooks.verify_incoming/4`: no
  48 KiB or UTF-8 limit, nothing stored) and queues a `Ket.Scripts.Jobs.SyncRemote` instead; a delivery while a
  sync already waits is logged `duplicate` (one sync covers both).

  A `rev_` id is a revenue source (`Ket.Revenue`, 02 §7.8): the same steps, verified by `Ket.Revenue.receive/3`
  (Stripe signature, App Store JWS chain, Play OIDC token) and imported by a `Ket.Revenue.Jobs.Import` job; a
  notification Ket ignores (the other App Store environment) is a 202 without a job. Unknown `rev_` ids share the
  per-IP bucket; revenue sources have no `allowed_cidrs` and no delivery log rows (their job is the record).

  Every request to a known endpoint gets a delivery log row (`Ket.Webhooks.log_incoming/3`: received, duplicate or
  rejected with the reason, client IP and body size). Nothing here logs headers or the body.
  """
  import Plug.Conn

  alias Ket.Error
  alias Ket.Git.Remotes
  alias Ket.Ingest.{Inflight, RateLimit}
  alias Ket.Integrations
  alias Ket.Revenue
  alias Ket.Scripts.Jobs.{SyncRemote, WebhookReceive}
  alias Ket.Webhooks
  alias KetWeb.Plugs.ClientIP
  alias KetWeb.Problem

  @max_body 1_048_576
  @read_opts [length: @max_body, read_length: 262_144, read_timeout: 5_000]

  @spec call(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def call(conn, id) do
    ip = client_ip(conn)

    with :ok <- declared_size(conn),
         {:ok, e} <- endpoint(id, ip),
         :ok <- source_allowed(e, ip),
         :ok <- rate(e),
         %Plug.Conn{} = conn <- Inflight.run(fn -> receive_body(conn, e, ip) end) do
      conn
    else
      :full ->
        close(conn, Error.new(:unavailable, "too many requests in flight", %{retry_after: 1}))

      {:error, %Error{} = err} ->
        close(conn, err)
    end
  end

  # revenue sources have no CIDR list or delivery log (their providers sign every request)
  defp source_allowed(%Revenue.Source{}, _ip), do: :ok

  # a refused address takes from the per-IP bucket of unknown ids before its log row is written: the endpoint's own
  # bucket runs only after this check, and refused requests must not insert rows unthrottled
  defp source_allowed(e, ip) do
    cond do
      Webhooks.Verify.source_allowed?(e.allowed_cidrs, ip) ->
        :ok

      RateLimit.check_unknown_webhook(ip) == :ok ->
        Webhooks.source_allowed(e, ip)

      true ->
        {:error, Error.new(:rate_limited, "rate limit exceeded", %{retry_after: 1})}
    end
  end

  defp accept(%Revenue.Source{} = src, conn, body, _ip) do
    case Revenue.receive(src, conn.req_headers, body) do
      {:ok, args} -> Revenue.enqueue(args)
      :ignore -> {:ok, :ignored}
      error -> error
    end
  end

  defp accept(e, conn, body, ip) do
    opts = [url: signed_url(conn, e), ip: ip]

    cond do
      # an integration's inbound endpoint (12 §2.1): the kind's receive/3 handles it, not scripts
      install = Integrations.for_webhook(e.id) ->
        opts = opts ++ Integrations.inbound_opts(install)

        with {:ok, args, period} <- Webhooks.receive_incoming(e, conn.req_headers, body, opts),
             do: Integrations.enqueue_receive(install, args, period)

      # a linked git remote's endpoint: the verified payload only triggers a sync (03 §21.6)
      remote = Remotes.for_webhook(e.id) ->
        with :ok <- Webhooks.verify_incoming(e, conn.req_headers, body, opts),
             do: SyncRemote.enqueue(remote.id, "webhook")

      true ->
        with {:ok, args, period} <- Webhooks.receive_incoming(e, conn.req_headers, body, opts),
             do: WebhookReceive.enqueue(args, period)
    end
  end

  defp declared_size(conn) do
    case Integer.parse(List.first(get_req_header(conn, "content-length")) || "0") do
      {n, _} when n > @max_body -> {:error, too_large()}
      _ -> :ok
    end
  end

  defp lookup("rev_" <> _ = id), do: Revenue.hook_source(id)
  defp lookup(id), do: Webhooks.incoming_endpoint(id)

  # an IP whose unknown-id bucket is empty gets 429 for every id before any query: a flood costs no DB work and the
  # reply no longer tells live ids from unknown ones
  defp endpoint(id, ip) do
    with :ok <- RateLimit.peek_unknown_webhook(ip),
         {:error, err} <- lookup(id),
         :ok <- RateLimit.check_unknown_webhook(ip) do
      {:error, err}
    else
      {:ok, e} -> {:ok, e}
      {:error, secs} when is_integer(secs) -> {:error, rate_limited(secs)}
    end
  end

  defp rate_limited(secs),
    do: Error.new(:rate_limited, "rate limit exceeded", %{retry_after: secs})

  defp client_ip(conn),
    do: ClientIP.ip(conn)

  # what the sender signed (Twilio): the public URL when configured, else the URL this request came to
  defp signed_url(conn, e) do
    base =
      case Keyword.get(Application.get_env(:ket, :boot, []), :public_url) do
        url when is_binary(url) and url != "" -> Webhooks.incoming_url(e)
        _ -> Plug.Conn.request_url(%{conn | query_string: ""})
      end

    if conn.query_string == "", do: base, else: base <> "?" <> conn.query_string
  end

  defp rate(e) do
    case RateLimit.check_webhook(e.id) do
      :ok ->
        :ok

      {:error, secs} ->
        {:error, Error.new(:rate_limited, "rate limit exceeded", %{retry_after: secs})}
    end
  end

  defp enqueue(e, conn, body, ip),
    do: Ket.Trace.span("webhooks.enqueue", fn -> accept(e, conn, body, ip) |> trace_job() end)

  defp receive_body(conn, e, ip) do
    case Inflight.deadline(Inflight.body_deadline(), fn -> read(conn) end) do
      {:ok, body, conn} ->
        # 13 §15.2: the signature check and the job that carries the request (13 §15.5 `job`)
        case enqueue(e, conn, body, ip) do
          {:ok, :ignored} ->
            accepted_resp(conn, e)

          {:ok, %Oban.Job{} = job} ->
            accepted(conn, e, job, ip: ip, bytes: byte_size(body))

          {:error, %Error{} = err} ->
            Problem.send(conn, err)

          {:error, _} ->
            Problem.send(conn, Error.new(:unavailable, "could not persist the request"))
        end

      {:error, err, conn} ->
        close(conn, err)
    end
  end

  defp trace_job({:ok, %Oban.Job{id: id}} = ok) when is_integer(id) do
    Ket.Trace.link("job", Integer.to_string(id))
    ok
  end

  defp trace_job(other), do: other

  # a duplicate (inside the scheme's replay window) shares the first request's job
  defp accepted(conn, %Revenue.Source{} = e, _job, _log), do: accepted_resp(conn, e)

  defp accepted(conn, e, job, log) do
    status = if job.conflict?, do: :duplicate, else: :received
    Webhooks.log_incoming(e, status, Keyword.put(log, :job_id, job.id))
    accepted_resp(conn, e)
  end

  defp accepted_resp(conn, %{scheme: :dropbox_sign}),
    do: conn |> put_resp_content_type("text/plain") |> send_resp(200, "Hello API Event Received")

  defp accepted_resp(conn, _e),
    do:
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(202, ~s({"status":"accepted"}))

  defp read(conn) do
    case read_body(conn, @read_opts) do
      {:ok, body, conn} -> {:ok, body, conn}
      {:more, _, conn} -> {:error, too_large(), conn}
      {:error, _} -> {:error, Error.new(:request_timeout, "the request body timed out"), conn}
    end
  end

  defp too_large, do: Error.new(:payload_too_large, "the request body is too large")

  defp close(conn, e), do: conn |> put_resp_header("connection", "close") |> Problem.send(e)
end
