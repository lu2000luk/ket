defmodule Ket.Cloudflare.Client do
  @moduledoc """
  The Cloudflare API client (28 §7): REST calls under `KET_CLOUDFLARE_API_URL` and `POST …/graphql`, nowhere else,
  through `Ket.Egress`, with no redirect followed (a 3xx is an error).

  - **Auth**: `Authorization: Bearer <API token>` only; `global_key?/1` recognises the account-wide Global API Key,
    which Ket refuses. The token leaves the vault only in that header and is masked in every error.
  - **Limits**: Cloudflare allows 1,200 calls per 5 minutes per user. A 429 pauses every call of the token on this
    node until `retry-after`; the `Ratelimit` header is kept for `limits/1`.
  - **Errors** (`%Ket.Error{}`, `details.reason`): `token_rejected` (unauthenticated at Cloudflare: revoked,
    expired, mistyped), `not_authorized` (`forbidden`; `opts[:permission]` names what to add, in the message and
    `details.permission`), `paused` / `rate_limited` (`rate_limited` with `retry_after`), `deadline`,
    `redirect`, `transport`, `http`, `api` (`upstream_error`). `details.cf_code` is Cloudflare's error code.

  `config :ket, Ket.Cloudflare, api_url: …, allow_hosts: […]` points it at a fake in tests.
  """
  require Logger

  alias Ket.Cloudflare
  alias Ket.Cloudflare.State
  alias Ket.Error

  @max_body 16 * 1024 * 1024
  # 1000 Invalid API Token, 1001/6003/6111 malformed Authorization headers
  @rejected [1000, 1001, 6003, 6111]
  # 9109 Unauthorized to access requested resource, 10000 Authentication error (also a missing permission)
  @unauthorized [9109, 10_000]

  @type meta :: %{request_id: String.t() | nil, info: map()}

  @doc "The API base URL without a trailing slash (`KET_CLOUDFLARE_API_URL`)."
  @spec url() :: String.t()
  def url do
    (config(:api_url) || Cloudflare.setting(:cloudflare_api_url)) |> String.trim_trailing("/")
  end

  @doc "Whether `token` is a Global API Key (`cfk_…`, or the older 37 to 45 hex characters), not an API token."
  @spec global_key?(String.t()) :: boolean()
  def global_key?(token),
    do: String.starts_with?(token, "cfk_") or token =~ ~r/\A[0-9a-f]{37,45}\z/

  @doc "What is known of the token's API limit on this node: `remaining`, `reset_at`, `paused_until`; nil before a call."
  @spec limits(String.t()) :: map() | nil
  def limits(token) do
    case State.lookup({:limit, key(token)}) do
      {_, l} -> Map.new(l, fn {k, v} -> {k, if(k == :remaining, do: v, else: iso(v))} end)
      nil -> nil
    end
  end

  @doc """
  One REST call: `path` is a list of segments (each is percent-encoded). `opts`: `query` (keyword), `json` (a body),
  or `body` with `content_type`, `permission` (shown when Cloudflare refuses), `timeout`, `deadline` (monotonic ms shared by several calls: past it
  the call fails with reason `deadline`). `{:ok, result, meta}` with the envelope's `result`, its
  `result_info` and the Cloudflare request id (`cf-ray`), for audit entries.
  """
  @spec request(String.t(), String.t(), [String.t()], keyword()) ::
          {:ok, term(), meta()} | {:error, Error.t()}
  def request(token, method, path, opts \\ []) do
    query = if q = opts[:query], do: "?" <> URI.encode_query(q), else: ""
    segments = Enum.map_join(path, &("/" <> URI.encode(&1, fn c -> URI.char_unreserved?(c) end)))

    body =
      if Keyword.has_key?(opts, :json), do: Jason.encode!(opts[:json]), else: opts[:body] || ""

    call(token, method, url() <> segments <> query, body, opts, fn resp ->
      case Jason.decode(resp.body) do
        {:ok, %{"success" => true} = env} ->
          {:ok, env["result"], %{request_id: ray(resp), info: env["result_info"] || %{}}}

        {:ok, %{"errors" => [_ | _] = errors}} ->
          api_error(resp, errors, opts)

        _ ->
          http_error(resp, opts)
      end
    end)
  end

  @doc """
  Every page of a list call, at most `KET_CLOUDFLARE_API_MAX_PAGES` pages or as many as fit before `deadline`:
  `{:ok, rows, truncated?}`. `opts` as `request/4` plus
  `per_page` (default 50) and `per_page_param` (the destinations API names it `perPage`). A short page ends the
  list where Cloudflare sends no `result_info`.
  """
  @spec list(String.t(), [String.t()], keyword()) ::
          {:ok, [map()], boolean()} | {:error, Error.t()}
  def list(token, path, opts \\ []), do: list(token, path, opts, 1, [])

  defp list(token, path, opts, page, acc) do
    per = opts[:per_page] || 50

    case request(token, "GET", path, paged(opts, page, per)) do
      {:ok, rows, %{info: info}} ->
        rows = List.wrap(rows)
        acc = [rows | acc]

        cond do
          not more?(info["total_pages"], page, length(rows) >= per) -> {:ok, flat(acc), false}
          page >= Cloudflare.setting(:cloudflare_api_max_pages) -> {:ok, flat(acc), true}
          true -> list(token, path, opts, page + 1, acc)
        end

      {:error, %Error{details: %{reason: "deadline"}}} when acc != [] ->
        {:ok, flat(acc), true}

      error ->
        error
    end
  end

  defp paged(opts, page, per) do
    page = [{:page, page}, {opts[:per_page_param] || :per_page, per}]
    Keyword.put(opts, :query, Keyword.merge(opts[:query] || [], page))
  end

  defp more?(total, page, _full?) when is_integer(total), do: page < total
  defp more?(_total, _page, full?), do: full?

  defp flat(pages), do: pages |> Enum.reverse() |> Enum.concat()

  @doc "A GraphQL Analytics query: `{:ok, data, meta}`; `opts` as `request/4`."
  @spec graphql(String.t(), String.t(), map(), keyword()) ::
          {:ok, map(), meta()} | {:error, Error.t()}
  def graphql(token, query, vars, opts \\ []) do
    body = Jason.encode!(%{query: query, variables: vars})

    call(token, "POST", url() <> "/graphql", body, opts, fn resp ->
      case Jason.decode(resp.body) do
        {:ok, %{"errors" => [_ | _] = errors}} -> graphql_error(resp, errors, opts)
        {:ok, %{"data" => %{} = data}} -> {:ok, data, %{request_id: ray(resp), info: %{}}}
        _ -> http_error(resp, opts)
      end
    end)
  end

  # --- transport ----------------------------------------------------------------------------------------------------

  defp call(token, method, url, body, opts, answer) do
    started = System.monotonic_time(:millisecond)

    result =
      with :ok <- unpaused(token),
           {:ok, timeout} <- timeout(opts),
           {:ok, resp} <- send_request(token, method, url, body, timeout, opts) do
        observe(token, resp)

        cond do
          resp.status == 429 ->
            limited(token)

          resp.status in 300..399 ->
            upstream(
              "Cloudflare's API answered a redirect, which Ket does not follow. " <>
                "Check KET_CLOUDFLARE_API_URL.",
              "redirect"
            )

          true ->
            answer.(resp)
        end
      end

    :telemetry.execute(
      [:ket, :cloudflare, :request],
      %{duration_ms: System.monotonic_time(:millisecond) - started},
      %{method: method, ok: match?({:ok, _, _}, result)}
    )

    mask(result, token)
  end

  defp timeout(opts) do
    limit = opts[:timeout] || Cloudflare.setting(:cloudflare_api_timeout_ms)
    left = if d = opts[:deadline], do: d - System.monotonic_time(:millisecond), else: limit
    if left > 0, do: {:ok, min(limit, left)}, else: late()
  end

  defp late do
    ms = Cloudflare.setting(:cloudflare_token_check_timeout_ms)

    upstream(
      "Not checked: Cloudflare's API took longer than the #{ms} ms one token check may take. Try again, or raise " <>
        "KET_CLOUDFLARE_TOKEN_CHECK_TIMEOUT_MS.",
      "deadline"
    )
  end

  defp send_request(token, method, url, body, timeout, opts) do
    deadline = opts[:deadline]

    headers = [
      {"authorization", "Bearer " <> token},
      {"content-type", opts[:content_type] || "application/json"},
      {"accept", "application/json"},
      {"user-agent", "ket"}
    ]

    egress = [
      timeout: timeout,
      max_body: @max_body,
      overflow: :error,
      allow_hosts: config(:allow_hosts) || []
    ]

    case Ket.Egress.request(method, url, headers, body, egress) do
      {:ok, resp} ->
        {:ok, resp}

      {:error, reason} ->
        Logger.warning("Cloudflare API #{method}: #{describe(reason)}")

        if deadline && System.monotonic_time(:millisecond) >= deadline,
          do: late(),
          else: unreachable(reason)
    end
  end

  defp unreachable(reason),
    do:
      upstream(
        "Ket could not reach Cloudflare's API (#{describe(reason)}). Check this server's outbound network and " <>
          "KET_CLOUDFLARE_API_URL, then try again.",
        "transport"
      )

  defp describe({:blocked, r}), do: "blocked address: #{r}"
  defp describe(r) when is_atom(r), do: Atom.to_string(r)
  defp describe(_r), do: "transport error"

  # --- limits -------------------------------------------------------------------------------------------------------

  defp unpaused(token) do
    case State.lookup({:limit, key(token)}) do
      {_, %{paused_until: until}} when is_integer(until) ->
        left = until - now()
        if left > 0, do: paused(left), else: :ok

      _ ->
        :ok
    end
  end

  defp limited(token) do
    {_, %{paused_until: until}} =
      State.lookup({:limit, key(token)}) || {nil, %{paused_until: now() + 60_000}}

    paused(max(until - now(), 1))
  end

  defp paused(ms) do
    s = div(ms + 999, 1000)

    {:error,
     Error.new(
       :rate_limited,
       "Cloudflare's API limit is used up (1,200 calls per 5 minutes for all tokens of a user). Ket waits #{s} s " <>
         "before the next call.",
       %{reason: "rate_limited", retry_after: s}
     )}
  end

  # `Ratelimit: "default";r=50;t=30` and, on a 429, `retry-after` seconds
  defp observe(token, resp) do
    h = Map.new(resp.headers, fn {k, v} -> {String.downcase(k), v} end)
    rl = h["ratelimit"] || ""
    old = State.lookup({:limit, key(token)})
    old = if old, do: elem(old, 1), else: %{remaining: nil, reset_at: nil, paused_until: nil}

    new = %{
      remaining: param(rl, "r") || old.remaining,
      reset_at: if(t = param(rl, "t"), do: now() + t * 1000, else: old.reset_at),
      paused_until:
        if(resp.status == 429,
          do: now() + retry_after(h["retry-after"]) * 1000,
          else: old.paused_until
        )
    }

    State.put({{:limit, key(token)}, new})
  end

  defp param(header, name) do
    case Regex.run(~r/;\s*#{name}=(\d+)/, header) do
      [_, n] -> String.to_integer(n)
      _ -> nil
    end
  end

  defp retry_after(v) do
    case Integer.parse(v || "") do
      {n, ""} when n > 0 -> min(n, 3600)
      _ -> 60
    end
  end

  # a hash prefix, never the token
  defp key(token), do: :crypto.hash(:sha256, token) |> binary_part(0, 16)

  # --- answers ------------------------------------------------------------------------------------------------------

  defp api_error(resp, errors, opts) do
    e = List.first(Enum.filter(errors, &is_map/1)) || %{}
    refused(resp, e["code"], text(detailed(e)), opts)
  end

  # Workers Observability answers "Bad Request" with the reason in `detail`
  defp detailed(%{"message" => m, "detail" => d}) when is_binary(m) and is_binary(d) and d != "",
    do: m <> ": " <> d

  defp detailed(e), do: e["message"]

  defp graphql_error(resp, errors, opts) do
    e = List.first(Enum.filter(errors, &is_map/1)) || %{}
    message = text(e["message"])
    ext = if is_map(e["extensions"]), do: e["extensions"]["code"]

    cond do
      ext == "authz" or message =~ ~r/not authorized|does not have (access|permission)/i ->
        not_authorized(nil, message, opts)

      ext == "budget" or message =~ ~r/budget depleted|limit reached/i ->
        queries_used_up()

      true ->
        refused(resp, nil, message, opts)
    end
  end

  # GraphQL has its own limit, so REST calls of the token go on
  defp queries_used_up do
    {:error,
     Error.new(
       :rate_limited,
       "Cloudflare's GraphQL limit is used up (300 queries per 5 minutes for all tokens of a user). Ket asks again " <>
         "in 5 minutes; a smaller budget_share on the connection leaves more for other tools.",
       %{reason: "rate_limited", retry_after: 300}
     )}
  end

  defp http_error(resp, opts), do: refused(resp, nil, "HTTP #{resp.status}", opts)

  defp refused(resp, code, message, opts) do
    cond do
      code in @unauthorized ->
        not_authorized(code, message, opts)

      code in @rejected or resp.status == 401 ->
        rejected(code, message)

      resp.status == 403 ->
        not_authorized(code, message, opts)

      true ->
        upstream(
          "Cloudflare's API answered an error: #{coded(code, message)}.",
          "api",
          code,
          resp.status
        )
    end
  end

  defp rejected(code, message),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "Cloudflare did not accept this token (#{coded(code, message)}): it is revoked, expired or mistyped. " <>
           "Create an API token at Cloudflare and enter it again.",
         %{reason: "token_rejected", cf_code: code}
       )}

  defp not_authorized(code, message, opts) do
    add =
      if p = opts[:permission],
        do: "Add the permission \"#{p}\" to the token at Cloudflare.",
        else: "The token lacks the permission for this call."

    {:error,
     Error.new(:forbidden, "Cloudflare refused the call (#{coded(code, message)}). #{add}", %{
       reason: "not_authorized",
       cf_code: code,
       permission: opts[:permission]
     })}
  end

  defp upstream(message, reason, code \\ nil, status \\ nil),
    do:
      {:error,
       Error.new(:upstream_error, message, %{reason: reason, cf_code: code, status: status})}

  defp coded(nil, message), do: message
  defp coded(code, message), do: "#{code}: #{message}"

  defp text(m) when is_binary(m) and m != "", do: String.slice(m, 0, 300)
  defp text(_), do: "no message"

  defp mask({:error, %Error{message: m} = e}, token) when byte_size(token) >= 6,
    do: {:error, %{e | message: String.replace(m, token, "[token]")}}

  defp mask(result, _token), do: result

  defp ray(resp) do
    Enum.find_value(resp.headers, fn {k, v} -> if String.downcase(k) == "cf-ray", do: v end)
  end

  defp config(key), do: Application.get_env(:ket, Cloudflare, [])[key]
  defp now, do: System.system_time(:millisecond)
  defp iso(nil), do: nil
  defp iso(ms), do: DateTime.from_unix!(ms, :millisecond)
end
