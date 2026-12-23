defmodule KetWeb.OpsRouter do
  @moduledoc """
  The app API `/api/v1` (01 §9.3, 08 §3.1, R-3), generated from the Op registry: every registered Op answers at
  its `http` method and path (`match/2`; a literal segment wins over a `:param` one), so nothing is
  dashboard-only or script-only.

  Per request:

  1. `x-request-id` in/out (`KetWeb.RequestId`), put on the actor: audit, logs and the problem body carry it.
  2. `authorization: Bearer <ket_ key>` (`Ket.Keys.authenticate/3` on the `rest` surface, with the peer IP): `sk` for its env and
     project, `pat` (and the other member tokens) as the member. Without the header, the dashboard's `ket_session`
     cookie (`Ket.Accounts`, 08 §2.8): the member, acting in the org of each Op's target, with `x-ket-csrf` required
     on every non-GET request (`403 forbidden` without it). Missing or unusable: `401 unauthenticated`.
  3. Per-actor rate limit (08 §3.4, `Ket.Ingest.RateLimit.check_api/3`, default 600/min burst 100,
     `config :ket, #{inspect(__MODULE__)}, rate: {per_second, burst}`): `ratelimit-limit`, `ratelimit-remaining`,
     `ratelimit-reset` on every answer, `429 rate_limited` with `retry-after` over it.
  4. Input: path params (URL-decoded), plus the query string for GET/DELETE or the JSON object body for
     POST/PUT/PATCH (≤ 8 MiB). Query values for array or object fields may be JSON text (`["a","b"]`) or, for
     arrays, comma-separated; numbers and booleans are cast by the Op's input schema.
  5. `Idempotency-Key` (1 to 255 printable ASCII) on a non-GET request (`Ket.Idempotency`): a retry gets the
     stored response (`idempotent-replayed: true`, a problem with the retry's `request_id`). Transient answers
     (5xx, 408, 423, 429, any `retry_after`; a batch with such an item) and crashes release the key instead; an Op
     with `secret_output` (or a batch calling one) keeps no body, its retry is a `conflict`.
  6. `Ket.Ops.run/4` (cast, authz, confirm gate, audit with ip and user agent), then `200` with the output as
     JSON, or RFC 9457 problem+json (`KetWeb.Problem`) for a `%Ket.Error{}`. A deprecated Op (`deprecated:` in
     `use Ket.Op`) adds `Deprecation`, `Sunset` and `Link` headers, counts `ket_api_deprecated_calls_total` and
     marks the calling key (`api_keys.last_deprecated_call_at` / `last_deprecated_op`, `Ket.Keys.note_deprecated/2`).

  Routes besides the Ops: `GET /api/v1/openapi.json` (the committed document, public, ETag), `GET /api/v1/ops` (the
  Op catalog for UI gating and the command palette: name, summary, permission, scope, risk, confirm, dry_run,
  sensitive, method and path; public like the document), `POST /api/v1/batch`
  (≤ 50 `{name, input}` calls, each authorized and audited on its own, non-atomic, results in order, one
  rate-limit token per call). `events.tail` streams through `KetWeb.EventsTail`, `live_metrics.stream` through
  `KetWeb.LiveMetrics`, and `scripts.scratch_stream` through
  `KetWeb.ScratchStream` and `ai_playground.stream` through `KetWeb.PlaygroundStream` when the request accepts
  `text/event-stream`.

  Dashboard calls authenticate with the `ket_session` cookie instead (`KetWeb.Session.rest_actor/1`; `x-ket-csrf` on
  every non-GET): the member acts in the org of the resource each call names. Ops declared `sensitive: true`
  (`keys.create`, `keys.rotate`, `secrets.reveal`, `ai_virtual_keys.create`, `legal_envelopes.countersign`…) need sudo mode for a session
  (`403 reauth_required`, 08 §2.8); API credentials are not asked.
  """
  @behaviour Plug

  import Plug.Conn

  require Logger

  alias Ket.{Accounts, Error, Idempotency, Ingest, Keys, Ops, Tenancy}
  alias Ket.Insights.Shares
  alias Ket.Legal.Documents, as: LegalDocuments

  alias KetWeb.{
    EventsTail,
    LiveMetrics,
    PlaygroundStream,
    Problem,
    RequestId,
    ScratchStream,
    Session
  }

  alias KetWeb.Plugs.ClientIP

  @max_body 8 * 1024 * 1024
  @max_batch 50
  @default_rate {10, 100}

  @routes Ops.all()
          |> Enum.map(fn op ->
            {method, path} = op.http

            segs =
              for s <- String.split(path, "/", trim: true) do
                case s do
                  ":" <> p -> {p}
                  s -> s
                end
              end

            {method |> Atom.to_string() |> String.upcase(), segs, op.name}
          end)
          # a literal segment before a param one, left to right: `cohorts/from_insight` before `cohorts/:id`
          |> Enum.sort_by(fn {_m, segs, _n} -> Enum.map(segs, &is_tuple/1) end)

  @index Enum.group_by(
           @routes,
           fn {m, segs, _} -> {m, length(segs)} end,
           fn {_, segs, n} -> {segs, n} end
         )
  @methods ~w(GET POST PUT PATCH DELETE)

  @doc "Every Op route as `{method, segments, op_name}` (`{param}` tuples for path params), in match order."
  def routes, do: @routes

  @doc """
  The Op that answers `method` on `path_info`: `{:ok, op_name, %{param => raw_value}}`, `{:error,
  :method_not_allowed}` when only other methods match, or `:error`.
  """
  @spec match(String.t(), [String.t()]) ::
          {:ok, String.t(), %{String.t() => String.t()}} | {:error, :method_not_allowed} | :error
  def match(method, path_info) do
    n = length(path_info)

    case find(Map.get(@index, {method, n}, []), path_info) do
      {:ok, _, _} = ok ->
        ok

      :error ->
        if Enum.any?(
             @methods -- [method],
             &(find(Map.get(@index, {&1, n}, []), path_info) != :error)
           ),
           do: {:error, :method_not_allowed},
           else: :error
    end
  end

  defp find(routes, path_info) do
    Enum.find_value(routes, :error, fn {segs, name} ->
      case bind(segs, path_info, %{}) do
        {:ok, params} -> {:ok, name, params}
        :error -> nil
      end
    end)
  end

  defp bind([], [], acc), do: {:ok, acc}
  defp bind([{p} | segs], [v | rest], acc), do: bind(segs, rest, Map.put(acc, p, v))
  defp bind([s | segs], [s | rest], acc), do: bind(segs, rest, acc)
  defp bind(_segs, _path, _acc), do: :error

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    {conn, request_id} = RequestId.put(conn)
    route(conn, request_id)
  end

  defp route(%{method: m, path_info: ["api", "v1", "openapi.json"]} = conn, _rid)
       when m in ["GET", "HEAD"],
       do: openapi(conn)

  defp route(%{method: m, path_info: ["api", "v1", "ops"]} = conn, _rid)
       when m in ["GET", "HEAD"],
       do: catalog(conn)

  defp route(%{method: "POST", path_info: ["api", "v1", "batch"]} = conn, rid),
    do: serve(conn, rid, &batch_cost/1, &batch_mode/3)

  @env_streams %{"events.tail" => EventsTail, "live_metrics.stream" => LiveMetrics}

  defp route(conn, rid) do
    case match(conn.method, conn.path_info) do
      {:ok, name, params} ->
        route_op(conn, rid, name, params)

      {:error, :method_not_allowed} ->
        Problem.send(conn, Error.new(:method_not_allowed, "method not allowed on this route"))

      :error ->
        Problem.send(conn, Error.new(:not_found, "no such route"))
    end
  end

  # the stream authenticates and re-checks on its own heartbeat (live boards too, 26 §16.1)
  defp route_op(conn, rid, name, %{"env_id" => env_id}) when is_map_key(@env_streams, name),
    do: Map.fetch!(@env_streams, name).call(conn, env_id, rid)

  # 03 §22, 04 §15.2: SSE for an EventSource, the Op's JSON answer otherwise
  defp route_op(conn, rid, name, params)
       when name in ["scripts.scratch_stream", "ai_playground.stream"] do
    if event_stream?(conn),
      do: sse_route(conn, rid, name, params),
      else: op_route(conn, rid, name, params)
  end

  # 08 §2.14, 15 §6.9: the public share Ops, the token is the credential
  defp route_op(conn, rid, name, _) when name in ["shares.view", "shares.export"],
    do: share_route(conn, rid, name)

  # 21 §8.3: pairing requests of other Ket instances, before they have any credential
  defp route_op(conn, rid, name, params)
       when name in ["peering.request_create", "peering.request_status"],
       do: pairing_route(conn, rid, name, params)

  # 22 §14.5: whoever holds a PDF may ask whether it was issued here
  defp route_op(conn, rid, "legal.verify_hash" = name, params) do
    {:ok, op} = Ops.fetch(name)

    case Ingest.RateLimit.check_legal(client_ip(conn)) do
      :ok ->
        actor = %Ket.Actor{kind: :system, id: "legal", request_id: rid}

        conn
        |> put_resp_header("cache-control", "no-store")
        |> answer(run_op(conn, actor, %{}, op, params))

      {:error, secs} ->
        why = "too many checks from this address: try again in a moment"

        conn
        |> put_resp_header("retry-after", to_string(secs))
        |> Problem.send(Error.new(:rate_limited, why, %{retry_after: secs}))
    end
  end

  # 08 §2.14: a share link carries its own credential (the token)
  defp route_op(conn, rid, "report_runs.view" = name, params),
    do: public_route(conn, rid, name, params)

  defp route_op(conn, rid, name, params), do: op_route(conn, rid, name, params)

  # public links and embeds (08 §2.14): the body's share token authenticates a `:share` actor of the share's
  # environment. The per-IP bucket (5/s, burst 200) is charged first, so unknown tokens are throttled too; then
  # 10/s, burst 200 per token (a page load is 1 + one call per tile, and an embed has many viewers). Bodies are
  # small (16 KiB). Unknown, expired and revoked tokens are all 404. File exports (`shares.export`, 15 §6.9)
  # also take from the token's export bucket (10 per minute)
  @share_rate {10, 200}
  @share_ip_rate {5, 200}
  @share_max_body 16 * 1024

  defp share_route(conn, rid, name) do
    with {:ok, conn} <- share_limit(conn, {:share_ip, client_ip(conn)}, @share_ip_rate),
         {:ok, body, _raw, conn} <- read_json(conn, @share_max_body),
         {:ok, share} <- share_auth(body["token"]),
         {:ok, conn} <- share_limit(conn, {:share, share.id}, @share_rate),
         {:ok, conn} <- export_limit(conn, name, share.id) do
      actor = %Ket.Actor{
        kind: :share,
        id: share.id,
        org_id: share.org_id,
        env_ids: [share.env_id],
        scopes: ["insights:read"],
        via: :rest,
        request_id: rid
      }

      result =
        Ops.run(name, actor, Map.put(body, "env_id", share.env_id), audit_opts(conn))

      conn |> put_resp_header("cache-control", "no-store") |> answer(result)
    else
      {:error, %Error{code: :unauthenticated} = e} ->
        conn |> put_resp_header("www-authenticate", "Bearer") |> Problem.send(e)

      {:error, %Error{} = e} ->
        Problem.send(conn, e)

      {:error, %Error{} = e, conn} ->
        Problem.send(conn, e)
    end
  end

  defp share_auth(token) when is_binary(token) do
    case Shares.authenticate(token) do
      {:ok, share} -> {:ok, share}
      :error -> {:error, Error.new(:not_found, "share not found")}
    end
  end

  defp share_auth(_),
    do: {:error, Error.new(:unauthenticated, "missing credentials: the share token in `token`")}

  defp share_limit(conn, key, rate) do
    case share_bucket(key, rate) do
      :ok ->
        {:ok, conn}

      {:error, secs} ->
        {:error, Error.new(:rate_limited, "too many requests", %{retry_after: secs}),
         put_resp_header(conn, "retry-after", to_string(secs))}
    end
  end

  defp export_limit(conn, "shares.export", id) do
    case Ingest.RateLimit.check_share_export(id) do
      :ok ->
        {:ok, conn}

      {:error, secs} ->
        {:error, Error.new(:rate_limited, "too many exports of this link", %{retry_after: secs}),
         put_resp_header(conn, "retry-after", to_string(secs))}
    end
  end

  defp export_limit(conn, _name, _id), do: {:ok, conn}

  defp share_bucket(key, rate) do
    case Ingest.RateLimit.check_api(key, 1, rate) do
      {:ok, _remaining, _reset} -> :ok
      {:error, secs} -> {:error, secs}
    end
  end

  defp sse_route(conn, rid, "scripts.scratch_stream", params),
    do: ScratchStream.call(conn, params, rid)

  defp sse_route(conn, rid, "ai_playground.stream", params),
    do: PlaygroundStream.call(conn, params, rid)

  defp event_stream?(conn),
    do: conn |> get_req_header("accept") |> Enum.any?(&String.contains?(&1, "text/event-stream"))

  defp op_route(conn, rid, name, path_params) do
    {:ok, op} = Ops.fetch(name)
    conn = deprecation(conn, op)
    mode = if op.secret_output, do: :secret, else: :store

    # sudo runs after authentication and the body read: commits name their (env) branch in the body
    run = fn conn, actor, body ->
      path_params = current(path_params, actor)

      case sudo(conn, op, Map.merge(body, path_params)) do
        :ok -> {run_op(conn, actor, body, op, path_params), mode}
        {:error, e} -> {{:error, e}, :release}
      end
    end

    serve(conn, rid, fn _ -> 1 end, run, max_body(name))
  end

  # the PDF arrives as base64 in the JSON body (22 §14.6)
  defp max_body("legal_documents.create_from_pdf"),
    do: div(LegalDocuments.max_mb() * 4, 3) * 1024 * 1024 + 2 * 1024 * 1024

  defp max_body(_name), do: @max_body

  # a key bound to one environment (an `sk` key, used by the server SDKs) names that environment, or its project,
  # `current` in the path: `/api/v1/projects/current/annotations`
  defp current(params, %Ket.Actor{key_id: key, env_ids: [env]}) when is_binary(key) do
    Map.new(params, fn
      {"env_id", "current"} -> {"env_id", env}
      {"project_id", "current"} -> {"project_id", project_of(env)}
      kv -> kv
    end)
  end

  defp current(params, _actor), do: params

  defp project_of(env) do
    case Tenancy.get_environment(env) do
      %{project_id: p} -> p
      nil -> "current"
    end
  end

  # a public read (no credentials): a system actor runs only this Op, which checks the token itself; the rate
  # limit is per client IP (08 §2.14)
  defp public_route(conn, rid, name, path_params) do
    {:ok, op} = Ops.fetch(name)
    actor = %Ket.Actor{kind: :system, id: "share", request_id: rid}

    case limit(conn, %{actor | id: "share:" <> client_ip(conn)}, 1) do
      {:ok, conn} -> answer(conn, run_op(conn, actor, %{}, op, path_params))
      {:error, %Error{} = e, conn} -> Problem.send(conn, e)
    end
  end

  # pairing by code (21 §8.3): no credentials; the poll secret comes as a header, so it is in no access log. Bodies are
  # small, and one address asks at most `KET_PEERING_POLLS_PER_MIN` times a minute, half of them at once (a poll every
  # 5 s for several pairings)
  defp pairing_route(conn, rid, name, path_params) do
    rate = Ket.Peering.pairing_rate()

    with {:ok, conn} <- share_limit(conn, {:pairing_ip, client_ip(conn)}, rate),
         {:ok, body, _raw, conn} <- read_json(conn, @share_max_body),
         {:ok, path} <- decode_path(path_params) do
      input =
        case {name, header(conn, "ket-poll-secret")} do
          {"peering.request_status", s} when is_binary(s) -> Map.put(path, "poll_secret", s)
          _ -> Map.merge(body, path)
        end

      actor = %Ket.Actor{kind: :system, id: "peering", request_id: rid}

      conn
      |> put_resp_header("cache-control", "no-store")
      |> answer(Ops.run(name, actor, input, audit_opts(conn)))
    else
      {:error, %Error{} = e} -> Problem.send(conn, e)
      {:error, %Error{} = e, conn} -> Problem.send(conn, e)
    end
  end

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()

  # what another Ket instance says about its call (21 §8.4), for `Ket.Ops.PeerGate`
  defp peer(conn) do
    protocol =
      case Integer.parse(header(conn, "ket-peering-protocol") || "") do
        {n, ""} -> n
        _ -> nil
      end

    %{
      instance_id: header(conn, "ket-peer-instance"),
      protocol: protocol,
      op_schema: header(conn, "ket-op-schema")
    }
  end

  # authenticate → body → rate limit → idempotency → `fun.(conn, actor, body)`, which answers `{result, mode}`:
  # `{:ok, output}` or `{:error, %Ket.Error{}}`, and `:store | :secret | :release` for an `Idempotency-Key`
  defp serve(conn, rid, cost, fun, max \\ @max_body) do
    with {:ok, actor} <- authenticate(conn, rid),
         {:ok, body, raw, conn} <- read_json(conn, max),
         {:ok, conn} <- limit(conn, actor, cost.(body)) do
      idempotent(conn, actor, raw, fn -> fun.(conn, actor, body) end)
    else
      {:error, %Error{code: :unauthenticated} = e} ->
        conn |> put_resp_header("www-authenticate", "Bearer") |> Problem.send(e)

      {:error, %Error{} = e} ->
        Problem.send(conn, e)

      {:error, %Error{} = e, conn} ->
        Problem.send(conn, e)
    end
  end

  # a Bearer key, else the dashboard's `ket_session` cookie (org placed per call by `Session.in_org/2`)
  defp authenticate(conn, rid) do
    with token when is_binary(token) <- EventsTail.bearer(conn),
         {:ok, actor} <- Keys.authenticate(token, "rest", client_ip(conn)) do
      {:ok, %{actor | request_id: rid}}
    else
      nil ->
        case Session.rest_actor(conn) do
          {:ok, actor, _token} ->
            {:ok, %{actor | request_id: rid}}

          {:error, %Error{}} = err ->
            err

          :none ->
            {:error,
             Error.new(:unauthenticated, "missing credentials: authorization: Bearer <key>")}
        end

      _ ->
        {:error, Error.new(:unauthenticated, "invalid, expired or revoked credentials")}
    end
  end

  # the dashboard (#146): the `ket_session` cookie, `x-ket-csrf` on every write (08 §2.8); the actor has no org and
  # acts in each Op's target org (`Ket.Ops`)
  defp session(conn) do
    token = fetch_cookies(conn).req_cookies["ket_session"]

    case Accounts.authenticate(token) do
      {:ok, session, _member} ->
        if conn.method in ["GET", "HEAD"] or
             Accounts.valid_csrf?(token, conn |> get_req_header("x-ket-csrf") |> List.first()),
           do: {:ok, token, session},
           else: {:error, Error.new(:forbidden, "missing or wrong x-ket-csrf header")}

      :error ->
        {:error,
         Error.new(
           :unauthenticated,
           "missing credentials: authorization: Bearer <key> or a dashboard session"
         )}
    end
  end

  # 08 §2.8 sudo mode: a browser session runs `sensitive` Ops only within 10 minutes of re-entering its password;
  # API credentials are not asked (they need the Op's permission themselves)
  # changes to what runs in a production env (OXU-329): deploys, promotions, rollbacks, pauses of scripts, approved
  # deploy requests; commits and ref updates on `env/<prod>` below (scripts.scratch_promote only drafts a script)
  @sudo_production_ops ~w(scripts.deploy scripts.promote scripts.rollback scripts.pause scripts.resume
                          deploy_requests.approve git_branches.promote)
  @sudo_env_branch_ops ~w(git_commits.create git_refs.update)

  defp sudo(conn, %{sensitive: true, name: "secrets.reveal"}, _params),
    do: reauth(conn, "re-enter your password to reveal a secret")

  defp sudo(conn, %{sensitive: true, name: name}, _params)
       when name in ["legal_envelopes.countersign", "legal_settings.set_signature"],
       do: reauth(conn, "re-enter your password to sign")

  defp sudo(conn, %{sensitive: true, name: "legal_settings.set_seal"}, _params),
    do: reauth(conn, "re-enter your password to change the seal")

  defp sudo(conn, %{sensitive: true}, _params),
    do: reauth(conn, "re-enter your password to issue a credential")

  defp sudo(conn, %{name: name}, %{"env_id" => env_id})
       when name in @sudo_production_ops and is_binary(env_id) do
    case environment(env_id) do
      %{kind: :production} -> reauth(conn, "re-enter your password to change production")
      _ -> :ok
    end
  end

  defp sudo(conn, %{name: name}, %{"project_id" => pid} = input)
       when name in @sudo_env_branch_ops do
    if Enum.any?(env_branches(input), &production_slug?(pid, &1)),
      do: reauth(conn, "re-enter your password to change production"),
      else: :ok
  end

  defp sudo(_conn, _op, _params), do: :ok

  defp env_branches(%{"branch" => "env/" <> slug}), do: [slug]

  defp env_branches(%{"refs" => refs}) when is_list(refs),
    do: for(%{"name" => "refs/heads/env/" <> slug} <- refs, do: slug)

  defp env_branches(_input), do: []

  defp production_slug?(project_id, slug) do
    project_id
    |> URI.decode()
    |> Tenancy.list_environments()
    |> Enum.any?(&(&1.slug == slug and &1.kind == :production))
  rescue
    ArgumentError -> false
  end

  # malformed percent-encoding fails later in run_op (invalid_input), so nothing runs unchecked
  defp environment(id) do
    Tenancy.get_environment(URI.decode(id))
  rescue
    ArgumentError -> nil
  end

  defp reauth(conn, message) do
    # the same test `authenticate/2` uses: a non-Bearer `authorization` header still runs as the cookie session
    with nil <- EventsTail.bearer(conn),
         {:ok, _token, session} <- session(conn),
         false <- Accounts.sudo?(session) do
      {:error, Error.new(:reauth_required, message)}
    else
      _ -> :ok
    end
  end

  defp client_ip(conn),
    do: ClientIP.ip(conn)

  defp read_json(%{method: m} = conn, _max) when m in ["GET", "HEAD", "DELETE"],
    do: {:ok, %{}, "", conn}

  defp read_json(conn, max) do
    case read_body(conn, length: max, read_length: min(max, 262_144), read_timeout: 15_000) do
      {:ok, "", conn} ->
        {:ok, %{}, "", conn}

      {:ok, raw, conn} ->
        case Jason.decode(raw) do
          {:ok, %{} = body} -> {:ok, body, raw, conn}
          _ -> {:error, Error.new(:invalid_input, "the body must be a JSON object"), conn}
        end

      {:more, _, conn} ->
        {:error, Error.new(:payload_too_large, "the request body is over #{div(max, 1024)} KiB"),
         conn}

      {:error, _} ->
        {:error, Error.new(:request_timeout, "the request body timed out")}
    end
  end

  defp limit(conn, actor, cost) do
    {key, rate} = bucket(actor)

    case Ingest.RateLimit.check_api(key, cost, rate) do
      {:ok, remaining, reset} ->
        {:ok,
         conn
         |> put_resp_header("ratelimit-limit", to_string(elem(rate, 1)))
         |> put_resp_header("ratelimit-remaining", to_string(remaining))
         |> put_resp_header("ratelimit-reset", to_string(reset))}

      {:error, secs} ->
        conn =
          conn
          |> put_resp_header("ratelimit-limit", to_string(elem(rate, 1)))
          |> put_resp_header("ratelimit-remaining", "0")
          |> put_resp_header("ratelimit-reset", to_string(secs))

        {:error, Error.new(:rate_limited, "too many requests", %{retry_after: secs}), conn}
    end
  end

  # a Ket share has its own rate, shared by its rotated keys (21 §8.1)
  defp bucket(%{kind: :peer} = actor),
    do: {{:peer, actor.id}, Ket.Peering.rate(actor.share)}

  defp bucket(actor) do
    rate = Keyword.get(Application.get_env(:ket, __MODULE__, []), :rate, @default_rate)
    {{actor.kind, actor.key_id || actor.id}, rate}
  end

  defp idempotent(%{method: "GET"} = conn, _actor, _raw, fun), do: answer(conn, elem(fun.(), 0))

  defp idempotent(conn, actor, raw, fun) do
    case get_req_header(conn, "idempotency-key") do
      [] ->
        answer(conn, elem(fun.(), 0))

      [key | _] ->
        if Regex.match?(~r/\A[\x20-\x7e]{1,255}\z/, key),
          do: keyed(conn, actor, raw, key, fun),
          else:
            Problem.send(
              conn,
              Error.new(
                :invalid_input,
                "Idempotency-Key must be 1 to 255 printable ASCII characters"
              )
            )
    end
  end

  defp keyed(conn, actor, raw, key, fun) do
    scope = "#{actor.kind}:#{actor.key_id || actor.id}"

    hash =
      :crypto.hash(:sha256, [
        conn.method,
        " ",
        conn.request_path,
        "?",
        conn.query_string,
        "\n",
        raw
      ])

    now = DateTime.utc_now()

    case Idempotency.begin(scope, key, hash, now) do
      :new ->
        case claimed(conn, scope, key, now, fun) do
          {:answer, result} -> answer(conn, result)
          {:encoded, status, body} -> send_encoded(conn, status, body)
        end

      {:replay, status, body} ->
        conn
        |> put_resp_header("idempotent-replayed", "true")
        |> send_encoded(status, replay_body(conn, status, body))

      {:error, %Error{} = e} ->
        Problem.send(conn, e)
    end
  end

  # runs the claimed request and stores (or releases) its answer; a crash releases the key so a retry runs again
  defp claimed(conn, scope, key, now, fun) do
    {result, mode} = fun.()

    if mode == :release or transient?(result) do
      Idempotency.release(scope, key, now)
      {:answer, result}
    else
      {status, body} = encode(conn, result)
      kept = if mode == :secret and status < 300, do: nil, else: body
      Idempotency.finish(scope, key, now, status, kept)
      {:encoded, status, body}
    end
  catch
    kind, reason ->
      Idempotency.release(scope, key, now)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp transient?({:error, %Error{status: s, details: d}}),
    do: s >= 500 or s in [408, 423, 429] or Map.has_key?(d, :retry_after)

  defp transient?(_result), do: false

  # a stored problem carries the first request's id: the retry's instead
  defp replay_body(conn, status, body) when status >= 400 do
    case Jason.decode(body) do
      {:ok, %{} = p} -> Jason.encode!(Map.put(p, "request_id", request_id(conn)))
      _ -> body
    end
  end

  defp replay_body(_conn, _status, body), do: body

  defp answer(conn, result) do
    case result do
      {:error, %Error{details: %{retry_after: _}} = e} ->
        Problem.send(conn, e)

      result ->
        {status, body} = encode(conn, result)
        send_encoded(conn, status, body)
    end
  end

  defp encode(conn, {:ok, output}) do
    {200, Jason.encode!(output)}
  rescue
    # a result the encoder cannot handle is a bug in the Op: logged, never shown
    e ->
      Logger.error("api output encoding failed: " <> Exception.format(:error, e, __STACKTRACE__))
      encode(conn, {:error, Error.new(:internal, "internal error")})
  end

  defp encode(conn, {:error, %Error{} = e}),
    do: {e.status, Jason.encode!(Problem.body(e, request_id(conn)))}

  # type is one of two JSON media types; body is Jason output (the Op's JSON or a problem document)
  # sobelow_skip ["XSS.ContentType", "XSS.SendResp"]
  defp send_encoded(conn, status, body) do
    type = if status < 300, do: "application/json", else: "application/problem+json"
    conn |> put_resp_content_type(type) |> send_resp(status, body)
  end

  defp request_id(conn),
    do: RequestId.id(conn) || conn |> get_resp_header("x-request-id") |> List.first()

  # --- one Op ---------------------------------------------------------------------------------------------------

  defp run_op(conn, actor, body, op, path_params) do
    with {:ok, path} <- decode_path(path_params) do
      base =
        case op.http do
          {m, _} when m in [:get, :delete] ->
            conn
            |> fetch_query_params()
            |> Map.fetch!(:query_params)
            |> query_input(op.input.schema())

          _ ->
            body
        end

      input = Map.merge(base, path)

      with {:ok, placed} <- Session.place(conn, actor, input) do
        op.name
        |> Ops.run(placed, input, audit_opts(conn))
        |> tap(&note_deprecated(&1, op, actor))
      end
    end
  end

  defp decode_path(params) do
    {:ok, Map.new(params, fn {k, v} -> {k, URI.decode(v)} end)}
  rescue
    ArgumentError -> {:error, Error.new(:invalid_input, "malformed percent-encoding in the path")}
  end

  @doc false
  # `proxy`: how the request reached Ket (`proxy_settings.get` shows it to the caller); the streams pass them too
  def audit_opts(conn),
    do: [
      ip: client_ip(conn),
      user_agent: conn |> get_req_header("user-agent") |> List.first(),
      proxy: ClientIP.result(conn),
      peer: peer(conn)
    ]

  @doc false
  # query strings carry text: array and object fields may come as JSON text, arrays also comma-separated
  def query_input(query, %OpenApiSpex.Schema{properties: props}) do
    by_name = Map.new(props || %{}, fn {k, s} -> {Atom.to_string(k), s} end)
    Map.new(query, fn {k, v} -> {k, coerce_value(v, schema(Map.get(by_name, k)))} end)
  end

  defp schema(mod) when is_atom(mod) and mod not in [nil, true, false], do: mod.schema()
  defp schema(s), do: s

  defp coerce_value(v, %OpenApiSpex.Schema{type: :array}) when is_binary(v) do
    case json(v) do
      {:ok, list} when is_list(list) -> list
      _ -> if v == "", do: [], else: String.split(v, ",")
    end
  end

  defp coerce_value(v, %OpenApiSpex.Schema{type: :object}) when is_binary(v) do
    case json(v) do
      {:ok, %{} = map} -> map
      _ -> v
    end
  end

  defp coerce_value(v, _schema), do: v

  defp json("[" <> _ = v), do: Jason.decode(v)
  defp json("{" <> _ = v), do: Jason.decode(v)
  defp json(_v), do: :error

  @doc false
  # 08 §3.2: RFC 9745 `Deprecation`, RFC 8594 `Sunset`, the changelog relative to the instance
  def deprecation(conn, %{deprecated: nil}), do: conn

  def deprecation(conn, %{deprecated: d} = op) do
    count_deprecated(op)
    since = d.since |> DateTime.new!(~T[00:00:00]) |> DateTime.to_unix()

    conn =
      conn
      |> put_resp_header("deprecation", "@#{since}")
      |> put_resp_header("link", ~s(</docs/reference/api/changelog.md>; rel="deprecation"))

    case d[:sunset] do
      nil -> conn
      sunset -> put_resp_header(conn, "sunset", http_date(sunset))
    end
  end

  defp count_deprecated(%{deprecated: nil}), do: :ok

  defp count_deprecated(op),
    do: :telemetry.execute([:ket, :api, :deprecated_call], %{count: 1}, %{op: op.name})

  # 08 §3.2: the calling key's `last_deprecated_call_at` / `last_deprecated_op`
  # a successful call of a deprecated Op is noted on its key
  defp note_deprecated({:ok, _}, %{deprecated: d} = op, actor) when d != nil,
    do: Keys.note_deprecated(actor, op.name)

  defp note_deprecated(_result, _op, _actor), do: :ok

  @doc false
  def http_date(%Date{} = d),
    do: d |> DateTime.new!(~T[00:00:00]) |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")

  # --- batch ----------------------------------------------------------------------------------------------------

  defp batch_cost(%{"ops" => ops}) when is_list(ops) and ops != [],
    do: min(length(ops), @max_batch)

  defp batch_cost(_body), do: 1

  # one answer for many Ops: released when any item failed transiently, no body kept when any reveals a secret
  defp batch_mode(conn, actor, body) do
    result = batch(conn, actor, body)

    mode =
      case result do
        {:ok, %{results: rs}} ->
          cond do
            Enum.any?(rs, &transient_item?/1) -> :release
            Enum.any?(body["ops"], &secret_call?/1) -> :secret
            true -> :store
          end

        _ ->
          :store
      end

    {result, mode}
  end

  defp transient_item?(%{ok: false, error: %{status: s}}), do: s >= 500 or s in [408, 423, 429]
  defp transient_item?(_item), do: false

  defp secret_call?(%{"name" => name}) when is_binary(name),
    do: match?({:ok, %{secret_output: true}}, Ops.fetch(name))

  defp secret_call?(_call), do: false

  defp batch(conn, actor, %{"ops" => ops}) when is_list(ops) and length(ops) in 1..@max_batch do
    rid = request_id(conn)
    {:ok, %{results: Enum.map(ops, &batch_item(&1, conn, actor, rid))}}
  end

  defp batch(_conn, _actor, _body),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "the body must be {ops: [{name, input}]} with 1 to #{@max_batch} calls"
       )}

  defp batch_item(%{"name" => "events.tail"}, _conn, _actor, rid),
    do: failed(Error.new(:invalid_input, "events.tail streams: call it on its own route"), rid)

  # the share token authenticates only on its own route
  defp batch_item(%{"name" => name}, _conn, _actor, rid)
       when name in [
              "shares.view",
              "shares.export",
              "peering.request_create",
              "peering.request_status",
              "legal.verify_hash"
            ],
       do: failed(Error.new(:invalid_input, "#{name}: call it on its own route"), rid)

  defp batch_item(%{"name" => name} = call, conn, actor, rid) when is_binary(name) do
    case {Map.get(call, "input", %{}), Map.keys(call) -- ["name", "input"]} do
      {%{} = input, []} ->
        with {:ok, op} <- Ops.fetch(name), do: count_deprecated(op)

        case batch_run(conn, actor, name, input) do
          {:ok, output} -> %{ok: true, output: output}
          {:error, %Error{} = e} -> failed(e, rid)
        end

      _ ->
        failed(Error.new(:invalid_input, "each call is {name, input} with an object input"), rid)
    end
  end

  defp batch_item(_call, _conn, _actor, rid),
    do: failed(Error.new(:invalid_input, "each call is {name, input}"), rid)

  # each item gets the same sudo gate and deprecation note as its own route
  defp batch_run(conn, actor, name, input) do
    with {:ok, op} <- Ops.fetch(name),
         :ok <- sudo(conn, op, input),
         {:ok, placed} <- Session.place(conn, actor, input),
         {:ok, _} = ok <- Ops.run(name, placed, input, audit_opts(conn)) do
      note_deprecated(ok, op, actor)
      ok
    else
      # an unknown name: `Ops.run/4` answers the not-found error
      :error -> Ops.run(name, Session.in_org(actor, input), input, audit_opts(conn))
      {:error, %Error{}} = err -> err
    end
  end

  defp failed(e, rid), do: %{ok: false, error: Problem.body(e, rid)}

  # --- the Op catalog ------------------------------------------------------------------------------------------

  @catalog Jason.encode!(%{
             items:
               for op <- Ops.all() do
                 {method, path} = op.http

                 %{
                   name: op.name,
                   summary: op.summary,
                   permission: op.permission,
                   scope: op.scope,
                   risk: op.risk,
                   confirm: op.confirm,
                   dry_run: op.dry_run,
                   sensitive: op.sensitive,
                   toolset: op.toolset,
                   method: method |> Atom.to_string() |> String.upcase(),
                   path: path,
                   deprecated: op.deprecated != nil
                 }
               end
           })

  @doc false
  def catalog_json, do: @catalog

  # a compile-time constant of the Op registry
  # sobelow_skip ["XSS.SendResp"]
  defp catalog(conn) do
    conn
    |> put_resp_header("cache-control", "public, max-age=300")
    |> put_resp_content_type("application/json")
    |> send_resp(200, @catalog)
  end

  # --- the OpenAPI document --------------------------------------------------------------------------------------

  # the committed document (a test keeps it equal to `KetWeb.ApiSpec.spec/0`), read once per node (08 §3.5 AP2);
  # a constant path inside the release
  # sobelow_skip ["Traversal.FileModule"]
  defp openapi(conn) do
    {body, etag} =
      case :persistent_term.get({__MODULE__, :openapi}, nil) do
        nil ->
          body = File.read!(Application.app_dir(:ket, "priv/openapi/ket.json"))

          etag =
            ~s("#{:crypto.hash(:sha256, body) |> binary_part(0, 16) |> Base.url_encode64(padding: false)}")

          :persistent_term.put({__MODULE__, :openapi}, {body, etag})
          {body, etag}

        cached ->
          cached
      end

    conn =
      conn
      |> put_resp_header("etag", etag)
      |> put_resp_header("cache-control", "public, max-age=300")

    matches? =
      conn
      |> get_req_header("if-none-match")
      |> Enum.flat_map(&String.split(&1, ","))
      |> Enum.any?(&(String.trim(&1) in [etag, "*"]))

    if matches?,
      do: send_resp(conn, 304, ""),
      else: conn |> put_resp_content_type("application/json") |> send_resp(200, body)
  end
end
