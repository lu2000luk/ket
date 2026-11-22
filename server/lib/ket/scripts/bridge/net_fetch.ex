defmodule Ket.Scripts.Bridge.NetFetch do
  @moduledoc """
  The `net.fetch` bridge op (03 §5.5): every outbound request of a script, from `utils.fetch` and the webhook
  helpers (`{url_ref, method?, headers?, body_b64?, timeout_ms?, max_bytes?, redirect?, sign?}` ->
  `{status, headers, body_b64, url, redirected}`) and from a plain `fetch()` that the host `Egress` entrypoint
  forwards raw (`Ket.Scripts.Bridge.Router` turns it into the same args).

  In the 03 §5.5 order:
    1. Secret refs: a `https://ket-secret.invalid/<name>` at the start of the URL (`ref` or `ref + "/path"`; a ref
       later in the URL is left as it is, since URLs often embed end-user input) and every one in header values is
       replaced by the environment's current value of that secret (`Ket.Secrets`);
       unknown name -> `not_found` (reason `secret`). `sign: {secret, id?}` adds Standard Webhooks headers
       (`webhook-id`, `webhook-timestamp`, `webhook-signature: v1,<base64 HMAC-SHA256(key, "id.ts.body")>`, key =
       the base64 part of a `whsec_` value, else the value's bytes), computed here, so the secret never enters JS;
       `id` defaults to the request's Idempotency-Key, else a random one. Every substituted value is recorded for
       the invocation's log redaction (`Ket.Scripts.Bridge.Secrets`).
    2. `https` only; `http` when `KET_SCRIPTS_ALLOW_HTTP=true` (`config :ket, :boot, scripts_allow_http: true`).
    3. The project's egress policy (`Ket.Scripts.EgressPolicy`: `deny_hosts`, `allow_hosts`,
       `block_private_network`), then `Ket.Egress` resolves the host and pins the address: loopback, link-local and
       metadata addresses are always refused. Refusals are `forbidden_capability` with reason `egress_denied`,
       `egress_not_allowed` or `egress_blocked`. `config :ket, #{inspect(__MODULE__)}, allow_hosts: [...]` skips
       the address guard for exact hosts (tests).
    4. Timeout `min(timeout_ms, remaining deadline, 10 s)` for the whole request, redirects included. The response
       body may be at most `min(max_bytes, 8 MiB, the invocation's remaining response bytes)`; a larger one is
       `quota_exceeded` (reason `response_too_large`), never silently cut.
    5. Durable invocations add `Idempotency-Key: <idempotency key>:<n>` to non-GET requests unless the script set
       one (`n` is the `seq` the shim numbers its fetches with in program order, so concurrent fetches keep their
       key on a retry; without `seq`, this invocation's fetch count).
    6. Redirects (`redirect`: `follow` default, `manual`, `error`): at most 10 hops; each hop goes through steps 2
       and 3 again. 303 (and 301/302 after POST) continue as GET without a body. A hop to another origin drops
       `authorization`, `cookie`, `proxy-authorization` and every header that carried a secret ref.
    7. Telemetry `[:ket, :scripts, :net_fetch]` (`duration_us`, `bytes`, `redirects`; meta `env_id`, `host`,
       `method`, `status`). URLs, headers and bodies are never logged; what the script gets back (`url`, response
       headers, the response body, error messages) has every substituted value replaced by its ref again.

  Methods: GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS. Request body at most 1 MiB (the bridge body cap).
  """
  alias Ket.Error
  alias Ket.Scripts.Bridge.{Dispatch, Registry, Secrets}
  alias Ket.Scripts.EgressPolicy

  @methods ~w(GET HEAD POST PUT PATCH DELETE OPTIONS)
  @ref ~r"https://ket-secret\.invalid/([A-Za-z_][A-Za-z0-9_-]{0,63})"
  # URL refs count only in prefix position: a ref an end user put into a query string must not be filled in
  @url_ref ~r"\Ahttps://ket-secret\.invalid/([A-Za-z_][A-Za-z0-9_-]{0,63})"
  @max_timeout 10_000
  @max_response 8 * 1024 * 1024
  @max_redirects 10
  @redirects [301, 302, 303, 307, 308]
  @drop_headers ~w(host content-length connection transfer-encoding)
  # a hop to another origin must not carry credentials (the fetch standard drops authorization)
  @credentials ~w(authorization cookie proxy-authorization)

  def run(call, %{"url_ref" => url} = args) when is_binary(url) do
    method = args |> Map.get("method", "GET") |> to_string() |> String.upcase()

    with true <-
           method in @methods or invalid("method must be one of #{Enum.join(@methods, ", ")}"),
         {:ok, redirect} <- redirect_mode(args["redirect"]),
         {:ok, headers} <- headers(args["headers"] || %{}),
         {:ok, body} <- body(args["body_b64"]),
         {:ok, max} <- max_bytes(call, args["max_bytes"]),
         {:ok, target, subs} <- substitute(@url_ref, call, url, %{}),
         {:ok, headers, secret_keys, subs} <- substitute_headers(call, headers, subs),
         headers = idempotency(call, method, headers, args["seq"]),
         {:ok, headers, subs} <- sign(call, args["sign"], body, headers, subs),
         :ok <- Secrets.track(call, subs),
         {:ok, uri} <- parse(target, url),
         %{} = policy <- EgressPolicy.rules(call.project_id) do
      t0 = System.monotonic_time(:microsecond)
      remaining = call.deadline_mono_ms - System.monotonic_time(:millisecond)
      timeout = Enum.min([remaining, @max_timeout | List.wrap(int(args["timeout_ms"]))])

      req = %{
        method: method,
        uri: uri,
        url: target,
        headers: headers,
        secret_keys: secret_keys,
        body: body,
        subs: subs,
        redirect: redirect,
        max: max,
        policy: policy,
        deadline: System.monotonic_time(:millisecond) + timeout
      }

      {result, req, hops} = follow(req, 0)

      :telemetry.execute(
        [:ket, :scripts, :net_fetch],
        %{
          duration_us: System.monotonic_time(:microsecond) - t0,
          bytes: bytes(result),
          redirects: hops
        },
        %{
          env_id: call.env_id,
          host: Secrets.mask(req.uri.host, subs),
          method: req.method,
          status: status(result)
        }
      )

      reply(result, req, hops)
    end
  end

  def run(_call, _args), do: invalid("net.fetch needs url_ref")

  # --- step 1: secrets ---------------------------------------------------------------------------------------

  defp substitute(re, call, text, subs) do
    names = re |> Regex.scan(text, capture: :all_but_first) |> List.flatten() |> Enum.uniq()

    with {:ok, subs} <- resolve_names(call, names, subs) do
      {:ok, Regex.replace(re, text, fn _, name -> Map.fetch!(subs, name) end), subs}
    end
  end

  defp resolve_names(call, names, subs) do
    Enum.reduce_while(names, {:ok, subs}, fn name, {:ok, acc} ->
      case resolve_name(call, name, acc) do
        {:ok, _} = ok -> {:cont, ok}
        e -> {:halt, e}
      end
    end)
  end

  defp resolve_name(_call, name, acc) when is_map_key(acc, name), do: {:ok, acc}

  defp resolve_name(call, name, acc) do
    with {:ok, v} <- Secrets.lookup(call, name), do: {:ok, Map.put(acc, name, v)}
  end

  defp substitute_headers(call, headers, subs) do
    Enum.reduce_while(headers, {:ok, [], [], subs}, fn {k, v}, {:ok, hs, keys, acc} ->
      case substitute(@ref, call, v, acc) do
        {:ok, ^v, acc} -> {:cont, {:ok, [{k, v} | hs], keys, acc}}
        {:ok, nv, acc} -> {:cont, {:ok, [{k, nv} | hs], [k | keys], acc}}
        {:error, _} = e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, hs, keys, subs} -> {:ok, Enum.reverse(hs), keys, subs}
      e -> e
    end
  end

  defp sign(_call, nil, _body, headers, subs), do: {:ok, headers, subs}

  defp sign(call, %{"secret" => name} = s, body, headers, subs) when is_binary(name) do
    with true <-
           is_nil(s["id"]) or (is_binary(s["id"]) and byte_size(s["id"]) in 1..256) or
             invalid("sign.id must be a string of 1 to 256 bytes"),
         {:ok, subs} <- resolve_names(call, [name], subs),
         {:ok, key} <- signing_key(Map.fetch!(subs, name)) do
      id =
        s["id"] ||
          case List.keyfind(headers, "idempotency-key", 0) do
            {_, k} -> k
            nil -> "msg_" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
          end

      ts = Integer.to_string(System.os_time(:second))
      sig = "v1," <> Base.encode64(:crypto.mac(:hmac, :sha256, key, [id, ".", ts, ".", body]))
      kept = Enum.reject(headers, fn {k, _} -> String.starts_with?(k, "webhook-") end)

      {:ok, [{"webhook-id", id}, {"webhook-timestamp", ts}, {"webhook-signature", sig} | kept],
       subs}
    end
  end

  defp sign(_call, _sign, _body, _headers, _subs), do: invalid("sign must be {secret, id?}")

  defp signing_key("whsec_" <> b64) do
    case Base.decode64(b64) do
      {:ok, key} -> {:ok, key}
      :error -> invalid("the signing secret is whsec_ but not base64")
    end
  end

  defp signing_key(value), do: {:ok, value}

  # --- input -------------------------------------------------------------------------------------------------

  defp redirect_mode(nil), do: {:ok, :follow}
  defp redirect_mode("follow"), do: {:ok, :follow}
  defp redirect_mode("manual"), do: {:ok, :manual}
  defp redirect_mode("error"), do: {:ok, :error}
  defp redirect_mode(_), do: invalid("redirect must be follow, manual or error")

  defp headers(h) when is_map(h) do
    if map_size(h) <= 100 and Enum.all?(h, fn {k, v} -> is_binary(k) and is_binary(v) end),
      do:
        {:ok,
         for(
           {k, v} <- h,
           k <- [String.downcase(k)],
           k not in @drop_headers,
           not String.contains?(k <> v, ["\r", "\n", <<0>>]),
           do: {k, v}
         )},
      else: invalid("headers must be at most 100 string pairs")
  end

  defp headers(_), do: invalid("headers must be an object")

  defp body(nil), do: {:ok, ""}

  defp body(b64) when is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, bin} -> {:ok, bin}
      :error -> invalid("body_b64 must be base64")
    end
  end

  defp body(_), do: invalid("body_b64 must be base64")

  # the body cap: 8 MiB, lower if the script asks, and never more than the invocation may still receive
  defp max_bytes(call, asked) do
    used = Registry.count(call.inv, :response_bytes, 0)
    left = Dispatch.limits(call).response_bytes - used

    cond do
      not (is_nil(asked) or (is_integer(asked) and asked > 0)) ->
        invalid("max_bytes must be a positive integer")

      left <= 0 ->
        {:error,
         Error.new(:quota_exceeded, "no response bytes left in this invocation", %{
           reason: "response_too_large"
         })}

      true ->
        {:ok, Enum.min([@max_response, left | List.wrap(asked)])}
    end
  end

  # `shown` is what error messages may echo: the URL as the script wrote it (refs, not values)
  defp parse(url, shown) do
    http? = Keyword.get(Application.get_env(:ket, :boot, []), :scripts_allow_http, false)

    case Ket.Egress.parse(url) do
      {:ok, %URI{scheme: "https"} = uri} -> {:ok, uri}
      {:ok, %URI{scheme: "http"} = uri} when http? -> {:ok, uri}
      {:ok, _} -> invalid("only https URLs (http needs KET_SCRIPTS_ALLOW_HTTP=true)")
      {:error, _} -> invalid("url_ref must be an http(s) URL, got #{String.slice(shown, 0, 200)}")
    end
  end

  # 03 §5.5 step 5: the same key on every retry of a durable invocation, so the receiver can dedupe
  defp idempotency(call, method, headers, seq) do
    key = call[:idempotency_key]

    if ((call.variant == :durable and key) && method != "GET") and
         not List.keymember?(headers, "idempotency-key", 0) do
      n = seq(seq) || Registry.count(call.inv, :net_fetch, 0)
      [{"idempotency-key", "#{key}:#{n}"} | headers]
    else
      headers
    end
  end

  # --- steps 3, 4, 6: send and follow ------------------------------------------------------------------------

  defp follow(req, hops) do
    timeout = req.deadline - System.monotonic_time(:millisecond)

    result =
      if timeout <= 0,
        do: {:error, :timeout},
        else:
          Ket.Egress.request(req.method, req.url, req.headers, req.body,
            timeout: timeout,
            max_body: req.max,
            overflow: :error,
            allow_private: not req.policy.block_private,
            allow: req.policy.allow,
            deny: req.policy.deny,
            allow_hosts: Keyword.get(Application.get_env(:ket, __MODULE__, []), :allow_hosts, [])
          )

    with {:ok, %{status: s, headers: hs}} when s in @redirects <- result,
         false <- req.redirect == :manual,
         {_, location} <- List.keyfind(hs, "location", 0) do
      cond do
        req.redirect == :error -> {{:error, :redirect_refused}, req, hops}
        hops >= @max_redirects -> {{:error, :too_many_redirects}, req, hops}
        true -> next_hop(req, s, location, hops)
      end
    else
      _ -> {result, req, hops}
    end
  end

  # the Location goes through the scheme check here and the policy and address guard in follow/2
  defp next_hop(req, status, location, hops) do
    next = req.uri |> URI.merge(location) |> URI.to_string()

    case parse(next, Secrets.mask(next, req.subs)) do
      {:ok, uri} -> follow(hop(req, status, uri, next), hops + 1)
      {:error, %Error{} = e} -> {{:error, e}, req, hops}
    end
  end

  defp hop(req, status, uri, url) do
    get? = status == 303 or (status in [301, 302] and req.method == "POST")

    same_origin? =
      {uri.scheme, uri.host, uri.port} == {req.uri.scheme, req.uri.host, req.uri.port}

    drop = if same_origin?, do: [], else: @credentials ++ req.secret_keys
    drop = if get?, do: ["content-type" | drop], else: drop

    %{
      req
      | method: if(get? and req.method != "HEAD", do: "GET", else: req.method),
        body: if(get?, do: "", else: req.body),
        headers: Enum.reject(req.headers, fn {k, _} -> k in drop end),
        uri: uri,
        url: url
    }
  end

  defp reply({:ok, %{status: status, body: resp} = r}, req, hops) do
    {:ok,
     %{
       status: status,
       headers: response_headers(Map.get(r, :headers, []), req.subs),
       # an upstream may echo the request (error pages quoting Authorization, echo endpoints)
       body_b64: Base.encode64(Secrets.mask(resp, req.subs)),
       url: Secrets.mask(req.url, req.subs),
       redirected: hops > 0
     }}
  end

  defp reply({:error, {:blocked, :denied}}, req, _hops),
    do: forbidden("egress denied: #{host(req)} is on the project's deny_hosts", "egress_denied")

  defp reply({:error, {:blocked, :not_allowed}}, req, _hops),
    do:
      forbidden(
        "egress not allowed: #{host(req)} is not in the project's allow_hosts",
        "egress_not_allowed"
      )

  defp reply({:error, {:blocked, :private}}, req, _hops),
    do:
      forbidden(
        "egress blocked: #{host(req)} is a private address (scripts.block_private_network)",
        "egress_blocked"
      )

  defp reply({:error, {:blocked, reason}}, _req, _hops),
    do: forbidden("egress blocked: #{reason} address", "egress_blocked")

  defp reply({:error, :timeout}, _req, _hops),
    do: {:error, Error.new(:deadline_exceeded, "the request timed out")}

  defp reply({:error, :too_large}, req, _hops),
    do:
      {:error,
       Error.new(:quota_exceeded, "the response body is over #{req.max} bytes", %{
         reason: "response_too_large",
         max_bytes: req.max
       })}

  defp reply({:error, :redirect_refused}, _req, _hops),
    do: {:error, Error.new(:upstream_unreachable, "the response is a redirect (redirect: error)")}

  defp reply({:error, :too_many_redirects}, _req, _hops),
    do: {:error, Error.new(:upstream_unreachable, "more than #{@max_redirects} redirects")}

  defp reply({:error, %Error{}} = e, _req, _hops), do: e

  defp reply({:error, :nxdomain}, req, _hops),
    do: {:error, Error.new(:upstream_unreachable, "#{host(req)} does not resolve")}

  defp reply({:error, _}, _req, _hops),
    do: {:error, Error.new(:upstream_unreachable, "the request failed")}

  defp forbidden(msg, reason), do: {:error, Error.new(:forbidden, msg, %{reason: reason})}

  defp host(req), do: Secrets.mask(req.uri.host, req.subs)

  # the body is already de-chunked (and maybe truncated), so the upstream's framing and hop-by-hop headers would lie
  @hop_by_hop ~w(transfer-encoding content-length connection keep-alive te trailer upgrade proxy-connection)

  defp response_headers(hs, subs) do
    for {k, v} <- hs, k = String.downcase(k), k not in @hop_by_hop, reduce: %{} do
      acc -> Map.update(acc, k, Secrets.mask(v, subs), &(&1 <> ", " <> Secrets.mask(v, subs)))
    end
  end

  defp seq(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> int(n)
      _ -> nil
    end
  end

  defp seq(s), do: int(s)

  defp int(n) when is_integer(n) and n > 0, do: n
  defp int(_), do: nil

  defp bytes({:ok, %{body: b}}), do: byte_size(b)
  defp bytes(_), do: 0

  defp status({:ok, %{status: s}}), do: s
  defp status({:error, {:blocked, _}}), do: :blocked
  defp status({:error, %Error{code: code}}), do: code
  defp status({:error, reason}) when is_atom(reason), do: reason
  defp status(_), do: :error

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}
end
