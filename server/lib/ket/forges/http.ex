defmodule Ket.Forges.HTTP do
  @moduledoc """
  HTTP for the forge clients (14 §4): every call goes through `Ket.Egress` (private networks allowed, R-1), HTTPS
  only, with the install's `base_url` (self-hosted instances) and the client's auth headers.

    * Rate limits (14 §4.4): a 429, or a 403 that is a rate limit (`x-ratelimit-remaining: 0`, `retry-after`, or
      GitHub's "secondary rate limit" text), waits `retry-after`, else until `x-ratelimit-reset` /
      `ratelimit-reset`, else ≥ 60 s with exponential backoff; 5xx and dropped connections back off 1 s, 2 s, 4 s.
      Three tries. A wait is capped at `max_wait_ms` (default 60 s): a longer one fails the call with
      `rate_limited`, so the poll job retries later instead of holding a worker.
    * Conditional requests: `etag:` sends `If-None-Match`; a 304 answers `{:ok, :not_modified}`.
    * Paging (`paged/4`): `Link: rel="next"` (GitHub, GitLab, Gitea/Forgejo), Bitbucket Cloud's `next`, Bitbucket
      Data Center's `isLastPage` / `nextPageStart`.
    * Redirects (asset and artifact downloads answer 302 to object storage) are followed up to 3 times; auth
      headers go only to the install's own host.

  `config :ket, Ket.Forges, allow_http: true, allow_hosts: ["127.0.0.1"], max_wait_ms: 0` points the clients at a
  local fake (`Ket.Test.FakeForge`).
  """

  @json_max 32 * 1_048_576
  @tries 3

  @type resp :: %{status: pos_integer(), headers: [{String.t(), String.t()}], body: term()}

  @doc "The install's API base URL without a trailing slash: `config.base_url`, else `default`."
  @spec base(map(), String.t()) :: String.t()
  def base(inst, default) do
    case inst.config["base_url"] do
      url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
      _ -> default
    end
  end

  @doc """
  One JSON call: `path` is appended to `base` (or an absolute URL on the same host). Opts: `headers:` (auth),
  `json:`, `form:` (a list of `{name, value}` pairs, urlencoded), `query:`, `etag:`, `accept:`, `tries:`. `{:ok, %{status, headers, body}}` for 2xx (body decoded),
  `{:ok, :not_modified}`, or `{:error, message}` with the forge's own message.
  """
  @spec request(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, resp() | :not_modified} | {:error, String.t()}
  def request(method, base, path, opts \\ []) do
    with {:ok, url} <- url(base, path, opts[:query]),
         # auth headers never leave the install's host (a paging link elsewhere is refused)
         true <- same_host?(base, url) || {:error, "the forge linked to another host"} do
      headers =
        [{"accept", opts[:accept] || "application/json"}, {"user-agent", "Ket"}] ++
          Keyword.get(opts, :headers, []) ++ etag(opts[:etag])

      {body, headers} =
        cond do
          opts[:json] != nil ->
            {Jason.encode!(opts[:json]), [{"content-type", "application/json"} | headers]}

          opts[:form] != nil ->
            {URI.encode_query(opts[:form]),
             [{"content-type", "application/x-www-form-urlencoded"} | headers]}

          true ->
            {"", headers}
        end

      attempt(method, url, headers, body, Keyword.get(opts, :tries, @tries), 0)
    end
  end

  defp etag(nil), do: []
  defp etag(tag), do: [{"if-none-match", tag}]

  @doc """
  Every item of a paged list, at most `max` items: `items` picks the page's list from the decoded body (default: a
  JSON array, or `values`). `{:ok, items, %{truncated, etag}}` (the first page's ETag), or `{:ok, :not_modified}`
  when `etag:` matched.
  """
  @spec paged(String.t(), String.t(), keyword(), pos_integer()) ::
          {:ok, list(), map()} | {:ok, :not_modified} | {:error, String.t()}
  def paged(base, path, opts, max \\ 1000) do
    case request("GET", base, path, opts) do
      {:ok, :not_modified} ->
        {:ok, :not_modified}

      {:ok, r} ->
        page(base, path, Keyword.delete(opts, :etag), max, r, [], header(r.headers, "etag"))

      error ->
        error
    end
  end

  defp page(base, path, opts, max, r, acc, etag) do
    acc = acc ++ (opts[:items] || (&items/1)).(r.body)

    case {next(r), length(acc) >= max} do
      {next, true} ->
        {:ok, Enum.take(acc, max), %{truncated: next != nil or length(acc) > max, etag: etag}}

      {nil, false} ->
        {:ok, acc, %{truncated: false, etag: etag}}

      {{:url, url}, false} ->
        more(base, url, Keyword.delete(opts, :query), max, acc, etag)

      {{:start, n}, false} ->
        more(base, path, start(opts, n), max, acc, etag)
    end
  end

  defp more(base, path, opts, max, acc, etag) do
    case request("GET", base, path, opts) do
      {:ok, %{} = r} -> page(base, path, opts, max, r, acc, etag)
      {:ok, :not_modified} -> {:ok, acc, %{truncated: false, etag: etag}}
      error -> error
    end
  end

  defp items(list) when is_list(list), do: list
  defp items(%{"values" => list}) when is_list(list), do: list
  defp items(_body), do: []

  defp start(opts, n), do: Keyword.put(opts, :query, Map.put(opts[:query] || %{}, "start", n))

  @doc false
  # the next page: a Link header, Bitbucket Cloud's `next`, Bitbucket DC's `nextPageStart`
  def next(%{headers: headers, body: body}) do
    cond do
      link = link_next(headers) -> {:url, link}
      is_map(body) and is_binary(body["next"]) -> {:url, body["next"]}
      is_map(body) and body["isLastPage"] == false -> {:start, body["nextPageStart"]}
      true -> nil
    end
  end

  defp link_next(headers) do
    with {_, v} <- List.keyfind(headers, "link", 0),
         [_, url] <- Regex.run(~r/<([^>]+)>\s*;\s*rel="next"/, v),
         do: url,
         else: (_ -> nil)
  end

  @doc """
  Downloads a file (`accept: application/octet-stream`), following redirects; auth headers only to `base`'s host.
  `{:ok, bytes}`, `{:error, :too_large}` past `max_bytes`, or `{:error, message}`.
  """
  # shortcut: the body is read into memory (Ket.Egress does not stream); stream to storage when multi-GiB debug files
  # become common
  @spec download(String.t(), String.t(), [{String.t(), String.t()}], pos_integer()) ::
          {:ok, binary()} | {:error, :too_large | String.t()}
  def download(base, url, auth, max_bytes) do
    with {:ok, url} <- url(base, url, nil), do: fetch(base, url, auth, max_bytes, 3)
  end

  defp fetch(_base, _url, _auth, _max, 0), do: {:error, "too many redirects"}

  defp fetch(base, url, auth, max, n) do
    headers = [{"accept", "application/octet-stream"}, {"user-agent", "Ket"}]
    headers = if same_host?(base, url), do: headers ++ auth, else: headers

    case Ket.Egress.request("GET", url, headers, "", egress(max + 1)) do
      {:ok, %{status: s, headers: h}} when s in [301, 302, 303, 307, 308] ->
        with {_, loc} <-
               List.keyfind(h, "location", 0) || {:error, "HTTP #{s} without a location"},
             do: fetch(base, URI.merge(url, loc) |> URI.to_string(), auth, max, n - 1)

      {:ok, %{status: s, body: body}} when s in 200..299 ->
        if byte_size(body) > max, do: {:error, :too_large}, else: {:ok, body}

      {:ok, %{status: s, body: body}} ->
        {:error, "HTTP #{s}: #{message(body)}"}

      {:error, :too_large} ->
        {:error, :too_large}

      {:error, reason} ->
        {:error, "download failed: #{inspect(reason)}"}
    end
  end

  defp same_host?(base, url), do: URI.parse(base).host == URI.parse(url).host

  # --- one call ---------------------------------------------------------------------------------------------------

  defp attempt(method, url, headers, body, tries, n) do
    res = Ket.Egress.request(method, url, headers, body, egress(@json_max))

    case retry_wait(res, n, tries, System.os_time(:second)) do
      nil ->
        result(res)

      ms ->
        wait_and_retry(ms, fn -> attempt(method, url, headers, body, tries, n + 1) end)
    end
  end

  # a wait longer than max_wait_ms fails the call: the poll retries later instead of holding a worker
  defp wait_and_retry(ms, fun) do
    cond do
      ms > max_wait() ->
        {:error, "rate_limited: the forge asks to wait #{div(ms, 1000)} s"}

      ms > 0 ->
        Process.sleep(ms)
        fun.()

      true ->
        fun.()
    end
  end

  @doc "Calls `fun` on each item, concatenating the `{:ok, list}` results; the first error stops."
  @spec collect(list(), (term() -> {:ok, list()} | {:error, term()})) ::
          {:ok, list()} | {:error, term()}
  def collect(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn x, {:ok, acc} ->
      case fun.(x) do
        {:ok, list} -> {:cont, {:ok, acc ++ list}}
        error -> {:halt, error}
      end
    end)
  end

  defp max_wait, do: Keyword.get(config(), :max_wait_ms, 60_000)

  @doc """
  Milliseconds to wait before retry `n` (0-based) of `tries`, or nil when the answer is final (`now` in unix
  seconds). Rate limits: `retry-after`, else the reset time, else ≥ 60 s doubling; 5xx and dropped connections:
  1 s doubling.
  """
  @spec retry_wait({:ok, map()} | {:error, term()}, non_neg_integer(), pos_integer(), integer()) ::
          non_neg_integer() | nil
  def retry_wait(_res, n, tries, _now) when n + 1 >= tries, do: nil

  def retry_wait({:ok, %{status: s} = r}, n, _tries, now) when s in [403, 429] do
    if s == 429 or rate_limited?(r),
      do: retry_after(r.headers) || reset_wait(r.headers, now) || 60_000 * Integer.pow(2, n)
  end

  def retry_wait({:ok, %{status: s}}, n, _tries, _now) when s >= 500, do: 1000 * Integer.pow(2, n)

  def retry_wait({:error, reason}, n, _tries, _now) when reason in [:timeout, :closed],
    do: 1000 * Integer.pow(2, n)

  def retry_wait(_res, _n, _tries, _now), do: nil

  defp rate_limited?(r) do
    header(r.headers, "x-ratelimit-remaining") == "0" or header(r.headers, "retry-after") != nil or
      (is_binary(r.body) and String.contains?(String.downcase(r.body), "rate limit"))
  end

  defp retry_after(headers) do
    case Integer.parse(header(headers, "retry-after") || "") do
      {s, _} when s >= 0 -> s * 1000
      _ -> nil
    end
  end

  # GitHub `x-ratelimit-reset` is a unix time; IETF `ratelimit-reset` (GitLab, Codeberg) is seconds from now
  defp reset_wait(headers, now) do
    cond do
      v = int(header(headers, "x-ratelimit-reset")) -> max(v - now, 1) * 1000
      v = int(header(headers, "ratelimit-reset")) -> max(v, 1) * 1000
      true -> nil
    end
  end

  defp int(nil), do: nil

  defp int(v) do
    case Integer.parse(v) do
      {i, _} -> i
      :error -> nil
    end
  end

  @doc "A response header (lowercase name) or nil."
  @spec header([{String.t(), String.t()}], String.t()) :: String.t() | nil
  def header(headers, name) do
    case List.keyfind(headers, name, 0) do
      {_, v} -> v
      nil -> nil
    end
  end

  defp result({:ok, %{status: 304}}), do: {:ok, :not_modified}
  defp result({:ok, %{status: s} = r}) when s in 200..299, do: {:ok, %{r | body: decode(r.body)}}
  defp result({:ok, %{status: s} = r}), do: {:error, "HTTP #{s}: #{message(r.body)}"}
  defp result({:error, :too_large}), do: {:error, "the forge's answer is too large"}
  defp result({:error, reason}), do: {:error, "request failed: #{inspect(reason)}"}

  defp decode(""), do: nil

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, v} -> v
      {:error, _} -> body
    end
  end

  # GitHub/Gitea `message`, GitLab `message` / `error`, Bitbucket `error.message`, DC `errors[0].message`
  defp message(body) do
    case decode(body) do
      %{"error" => %{"message" => m}} -> m
      %{"errors" => [%{"message" => m} | _]} -> m
      %{"message" => m} when is_binary(m) -> m
      %{"error" => m} when is_binary(m) -> m
      b when is_binary(b) -> String.slice(b, 0, 200)
      _ -> "unexpected answer"
    end
  end

  defp url(base, path, query) do
    url = if String.starts_with?(path, ["http://", "https://"]), do: path, else: base <> path

    with :ok <- scheme(url) do
      {:ok, if(query in [nil, %{}], do: url, else: with_query(url, query))}
    end
  end

  defp with_query(url, q),
    do: url <> if(String.contains?(url, "?"), do: "&", else: "?") <> URI.encode_query(q)

  defp scheme("https://" <> _), do: :ok

  defp scheme("http://" <> _) do
    if Keyword.get(config(), :allow_http, false),
      do: :ok,
      else: {:error, "forge URLs must use https"}
  end

  defp scheme(_url), do: {:error, "invalid forge URL"}

  defp egress(max),
    do: [
      timeout: 120_000,
      max_body: max,
      overflow: :error,
      allow_private: true,
      allow_hosts: Keyword.get(config(), :allow_hosts, [])
    ]

  defp config, do: Application.get_env(:ket, Ket.Forges, [])
end
