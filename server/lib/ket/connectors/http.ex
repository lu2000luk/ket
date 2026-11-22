defmodule Ket.Connectors.HTTP do
  @moduledoc """
  The `http` connector (03 §12.2): a base URL plus secret headers, for internal services and HTTP-fronted
  databases. Every request goes through `Ket.Egress` (address guard, pinned IP, no redirects followed).

  Settings: `base_url` (http or https, no query), `headers` (non-secret, e.g. `accept`), optional
  `health_path` (`connectors.test` sends `GET <base_url><health_path>`, default the base URL) and `tls` (only
  `ca_pem` / `require` matter, for https). Credentials (write-only): `headers` (secret header values, e.g.
  `{"x-api-key": "..."}`), `bearer_token`, or `username` + `password` (basic auth).

  `kind_op` is the method helper of `HttpConnectorClient` with payload `{args}`: `request(method, path, opts)`,
  `get|head|delete(path, opts)`, `post|put|patch(path, json, opts)`; or `request` with payload `{method, path,
  query, headers, json | body | body_base64, timeoutMs}` (the app API form). Options: `query` (object),
  `headers`, `json`, `body` (text), `body_base64`, `timeoutMs`. Read access sends GET and HEAD only.

  The path stays under the base URL: it is joined to the base path and may not hold `..` / `.` segments (also
  percent-encoded), `//`, a scheme, `\\`, `?` or `#`. Headers: configured, then the caller's, then the secret ones
  (they win); `host`, `content-length`, `transfer-encoding`, `connection` and `upgrade` cannot be set.

  Reply: `{status, headers, body, truncated}`: `headers` lowercased (repeated ones joined with ", "), `body` the
  text (`{"$base64": ...}` when not UTF-8), cut at 4 MiB (`truncated: true`). Non-2xx statuses are replies, not
  errors; transport failures count for the circuit breaker.
  """
  @behaviour Ket.Connectors.Driver

  alias Ket.Connectors.Driver
  alias Ket.Error

  @methods ~w(GET HEAD POST PUT PATCH DELETE OPTIONS)
  @read ~w(GET HEAD)
  @blocked_headers ~w(host content-length transfer-encoding connection upgrade te trailer keep-alive
    proxy-connection)
  @token ~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]{1,128}\z/

  @impl true
  def host(settings) do
    with url when is_binary(url) <- settings["base_url"],
         {:ok, uri} <- Ket.Egress.parse(url) do
      uri.host
    else
      _ -> nil
    end
  end

  @impl true
  def validate(settings, creds) do
    cond do
      not match?(
        {:ok, %URI{query: nil, fragment: nil, userinfo: nil}},
        parse(settings["base_url"])
      ) ->
        {:error,
         "settings.base_url must be an http(s) URL without query, fragment or credentials"}

      not headers?(Map.get(settings, "headers", %{})) ->
        {:error, "settings.headers must be an object of header names to string values"}

      not headers?(Map.get(creds, "headers", %{})) ->
        {:error, "credentials.headers must be an object of header names to string values"}

      not Enum.all?(
        ~w(bearer_token username password),
        &(is_nil(creds[&1]) or is_binary(creds[&1]))
      ) ->
        {:error, "credentials.bearer_token, username and password must be strings"}

      not (is_nil(settings["health_path"]) or path?(settings["health_path"])) ->
        {:error, "settings.health_path must be a relative path under the base URL"}

      true ->
        Driver.validate_tls(settings["tls"])
    end
  end

  defp path?(p) do
    match?({:ok, _}, path(p))
  catch
    {:invalid, _} -> false
  end

  defp parse(url) when is_binary(url), do: Ket.Egress.parse(url)
  defp parse(_), do: :error

  defp headers?(%{} = h),
    do:
      map_size(h) <= 50 and
        Enum.all?(h, fn {k, v} ->
          is_binary(k) and k =~ @token and String.downcase(k) not in @blocked_headers and
            is_binary(v) and byte_size(v) <= 8192 and not String.contains?(v, ["\r", "\n", <<0>>])
        end)

  defp headers?(_), do: false

  @impl true
  def start(cfg), do: {:ok, cfg}

  @impl true
  def stop(_cfg), do: :ok

  @impl true
  def ping(cfg, timeout) do
    req = %{
      method: "GET",
      path: cfg.settings["health_path"] || "",
      query: nil,
      headers: %{},
      body: nil,
      timeout: nil
    }

    case send_request(cfg, req, %{timeout: timeout}) do
      {:ok, %{status: s}} when s < 500 -> :ok
      {:ok, %{status: s}} -> {:error, "HTTP #{s}"}
      {:error, {:connect, m}} -> {:error, m}
      {:error, %Error{message: m}} -> {:error, m}
    end
  end

  @impl true
  def query(cfg, op, payload, opts) do
    with {:ok, req} <- build(String.downcase(op), payload),
         :ok <- allowed(req.method, opts.access) do
      send_request(cfg, req, opts)
    end
  catch
    {:invalid, m} -> {:error, Error.new(:invalid_input, m)}
  end

  defp allowed(m, :read) when m not in @read,
    do:
      {:error,
       Error.new(:forbidden, "http #{m} needs write access (read access sends GET and HEAD)")}

  defp allowed(_m, _access), do: :ok

  # --- request ----------------------------------------------------------------------------------------------------

  defp build("request", %{"args" => [method, path | rest]}), do: req(method, path, opt(rest, 0))

  defp build(m, %{"args" => [path | rest]}) when m in ["get", "head", "delete", "options"],
    do: req(m, path, opt(rest, 0))

  defp build(m, %{"args" => [path | rest]}) when m in ["post", "put", "patch"] do
    o = opt(rest, 1)
    o = if rest != [] and not Map.has_key?(o, "json"), do: Map.put(o, "json", hd(rest)), else: o
    req(m, path, o)
  end

  defp build("request", %{"method" => m, "path" => p} = payload), do: req(m, p, payload)

  defp build(op, _payload),
    do:
      throw(
        {:invalid,
         "http connectors run request, get, head, post, put, patch, delete or options with {args}, not #{op}"}
      )

  defp opt(rest, i) do
    case Enum.at(rest, i) do
      nil -> %{}
      %{} = o -> o
      _ -> throw({:invalid, "request options must be an object"})
    end
  end

  defp req(method, path, o) do
    method =
      if is_binary(method),
        do: String.upcase(method),
        else: throw({:invalid, "method must be a string"})

    unless method in @methods,
      do: throw({:invalid, "method must be one of #{Enum.join(@methods, ", ")}"})

    {:ok, path} = path(path)
    headers = Map.get(o, "headers") || %{}

    unless headers?(headers),
      do: throw({:invalid, "headers must be an object of header names to strings"})

    {:ok,
     %{
       method: method,
       path: path,
       query: query(o["query"]),
       headers: headers,
       body: body(o),
       timeout: o["timeoutMs"]
     }}
  end

  @doc false
  # the relative path, checked to stay under the base URL
  def path(p) when is_binary(p) and byte_size(p) <= 4096 do
    rel = String.trim_leading(p, "/")
    segments = rel |> String.split("/") |> Enum.map(&URI.decode/1)

    cond do
      String.starts_with?(p, "//") or rel =~ ~r/\A[A-Za-z][A-Za-z0-9+.\-]*:/ ->
        throw({:invalid, "path must be relative to the base URL, not a URL"})

      String.contains?(p, ["?", "#", "\\", <<0>>, "\r", "\n", " "]) or String.contains?(rel, "//") ->
        throw({:invalid, "path may not hold ? # \\ // or spaces; pass query separately"})

      Enum.any?(segments, &(&1 in [".", ".."] or String.contains?(&1, ["/", "\\"]))) ->
        throw({:invalid, "path may not leave the base URL (. or .. segments)"})

      true ->
        {:ok, rel}
    end
  end

  def path(_), do: throw({:invalid, "path must be a string of at most 4096 bytes"})

  defp query(nil), do: nil

  defp query(%{} = q) do
    q
    |> Enum.flat_map(fn
      {k, v} when is_list(v) -> Enum.map(v, &{k, scalar(&1)})
      {k, v} -> [{k, scalar(v)}]
    end)
    |> URI.encode_query()
  end

  defp query(_), do: throw({:invalid, "query must be an object"})

  defp scalar(v) when is_binary(v), do: v
  defp scalar(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp scalar(_), do: throw({:invalid, "query values must be strings, numbers or booleans"})

  defp body(%{"json" => j}) when not is_nil(j), do: {"application/json", Jason.encode!(j)}
  defp body(%{"body" => b}) when is_binary(b), do: {nil, b}

  defp body(%{"body_base64" => b}) when is_binary(b) do
    case Base.decode64(b) do
      {:ok, bin} -> {nil, bin}
      :error -> throw({:invalid, "body_base64 is not base64"})
    end
  end

  defp body(_), do: nil

  defp send_request(cfg, req, opts) do
    base = String.trim_trailing(cfg.settings["base_url"], "/")
    url = base <> "/" <> req.path <> if(req.query in [nil, ""], do: "", else: "?" <> req.query)
    timeout = Enum.min(Enum.reject([req.timeout, opts.timeout], &(not is_integer(&1) or &1 <= 0)))

    egress = Driver.egress_opts(cfg, url, timeout, Driver.max_bytes() + 1)
    {content_type, payload} = req.body || {nil, ""}
    headers = headers(cfg, req.headers, content_type)

    case Ket.Egress.request(req.method, url, headers, payload, egress) do
      {:ok, resp} -> {:ok, reply(resp)}
      {:error, reason} -> {:error, Driver.egress_error(reason)}
    end
  end

  defp headers(cfg, given, content_type) do
    c = cfg.credentials

    secret =
      Map.get(c, "headers", %{})
      |> then(
        &if(c["bearer_token"],
          do: Map.put(&1, "authorization", "Bearer " <> c["bearer_token"]),
          else: &1
        )
      )
      |> then(fn h ->
        if c["username"],
          do:
            Map.put(
              h,
              "authorization",
              "Basic " <> Base.encode64("#{c["username"]}:#{c["password"]}")
            ),
          else: h
      end)

    [
      Map.get(cfg.settings, "headers", %{}),
      if(content_type, do: %{"content-type" => content_type}, else: %{}),
      given,
      secret
    ]
    |> Enum.reduce(%{}, fn h, acc ->
      Map.merge(acc, Map.new(h, fn {k, v} -> {String.downcase(k), v} end))
    end)
    |> Map.put_new("user-agent", "ket-connector")
    |> Enum.to_list()
  end

  defp reply(%{status: status, headers: hs, body: body}) do
    truncated = byte_size(body) > Driver.max_bytes()
    body = if truncated, do: utf8_cut(binary_part(body, 0, Driver.max_bytes())), else: body

    %{
      status: status,
      headers:
        hs
        |> Enum.group_by(fn {k, _} -> String.downcase(k) end, fn {_, v} -> v end)
        |> Map.new(fn {k, vs} -> {k, Enum.join(vs, ", ")} end),
      body: if(String.valid?(body), do: body, else: %{"$base64" => Base.encode64(body)}),
      truncated: truncated
    }
  end

  # a cut text body may end inside a multi-byte character: drop up to 3 bytes to keep it text
  defp utf8_cut(b) do
    Enum.find_value(0..3, b, fn n ->
      cut = binary_part(b, 0, max(byte_size(b) - n, 0))
      if String.valid?(cut), do: cut
    end)
  end
end
