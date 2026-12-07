defmodule Ket.ObjectStore.S3 do
  @moduledoc """
  The in-house S3 client (13 §6.2) on Finch and `Ket.Pipelines.Sign` (SigV4, `UNSIGNED-PAYLOAD` bodies, query
  presigning): `CreateMultipartUpload`, `UploadPart`, `CompleteMultipartUpload`, `AbortMultipartUpload`,
  `PutObject`, `GetObject` with `Range`, `HeadObject`, `ListObjectsV2` (delimiter `/` only) and `DeleteObject`.

  Profiles (`profile`): `:s3` (AWS by region, or any endpoint: MinIO, Garage, SeaweedFS, B2, GCS interop; path
  style auto, on for non-AWS endpoints), `:r2` (`https://<account>[.<jurisdiction>].r2.cloudflarestorage.com`,
  region `auto`) and `:hf` (Hugging Face Storage Buckets, `https://<namespace>.s3.hf.co`, path style,
  `us-east-1`, 256 MiB parts). Part sizes start at 64 MiB (256 MiB for `:hf`), double until a file needs at most
  9 000 parts and stay fixed for the whole upload, so every part but the last has the same size (R2's rule).
  `upload_file/4` sends part 1 (the `.ketbak` header region and the first body bytes) last (13 §5.10), up to 4
  parts in flight, each read from the staged file (never the whole file in memory); any failure aborts the upload.

  Retries: 3 per request on 5xx, 429 and transport errors, with exponential backoff that honours `Retry-After`.
  No trailing checksums (`aws-chunked` is never sent). A redirect of a GET or HEAD (the HF gateway answers 302 to
  its CDN) is followed once; on another host without `Authorization` or any `x-amz-*` header (the target URL
  carries its own signature). No user metadata is relied on (HF drops `x-amz-meta-*`).

  Every request passes `Ket.Egress.resolve/2` first: integrations reach private networks (OD-29), loopback and
  metadata addresses stay refused unless the host is in `config :ket, Ket.ObjectStore, allow_hosts: [...]`.
  """

  alias Ket.Pipelines.Sign

  @finch Ket.ObjectStore.Finch
  @mib 1_048_576
  @max_parts 9_000
  @min_part 5 * @mib
  @put_max 64 * @mib
  @read 1 * @mib

  @enforce_keys [:endpoint, :bucket, :key, :secret]
  defstruct [
    :endpoint,
    :bucket,
    :key,
    :secret,
    region: "us-east-1",
    prefix: "",
    path_style: true,
    profile: :s3,
    part_size: nil,
    storage_class: nil,
    retries: 3,
    timeout: 120_000
  ]

  @type t :: %__MODULE__{}
  @type error :: {:error, Ket.Error.t()}

  # --- config -----------------------------------------------------------------------------------------------------

  @doc """
  A client config. `attrs`: `profile` (`:s3` | `:r2` | `:hf`), `bucket`, `key`, `secret` (access key id and secret),
  `prefix`, and per profile `endpoint` + `region` + `path_style` (`:s3`; endpoint default AWS by region),
  `account_id` + `jurisdiction` (`:r2`), `namespace` (`:hf`). `part_size` (bytes) overrides the computed size.
  """
  @spec new(map()) :: t()
  def new(attrs) do
    a = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    profile = profile(a["profile"])
    base = %{bucket: a["bucket"], key: a["key"], secret: a["secret"], prefix: clean(a["prefix"])}

    fields =
      case profile do
        :hf ->
          %{endpoint: hf_endpoint(a), region: "us-east-1", path_style: true}

        :r2 ->
          %{endpoint: r2_endpoint(a), region: "auto", path_style: true}

        :s3 ->
          region = blank(a["region"]) || "us-east-1"
          endpoint = blank(a["endpoint"]) || "https://s3.#{region}.amazonaws.com"
          aws? = URI.parse(endpoint).host |> to_string() |> String.ends_with?(".amazonaws.com")
          style = a["path_style"]

          %{
            endpoint: endpoint,
            region: region,
            path_style: if(is_boolean(style), do: style, else: not aws?)
          }
      end

    struct!(
      __MODULE__,
      base
      |> Map.merge(fields)
      |> Map.merge(%{
        profile: profile,
        part_size: a["part_size"],
        storage_class: if(profile == :s3, do: blank(a["storage_class"]))
      })
      |> Map.update!(:endpoint, &String.trim_trailing(&1, "/"))
    )
  end

  defp profile(p) when p in [:r2, "r2"], do: :r2
  defp profile(p) when p in [:hf, "hf", "hf_bucket"], do: :hf
  defp profile(_), do: :s3

  defp hf_endpoint(a), do: blank(a["endpoint"]) || "https://#{a["namespace"]}.s3.hf.co"

  defp r2_endpoint(a) do
    case blank(a["endpoint"]) do
      nil ->
        j = a["jurisdiction"]
        sub = if j in [nil, "", "default"], do: a["account_id"], else: "#{a["account_id"]}.#{j}"
        "https://#{sub}.r2.cloudflarestorage.com"

      e ->
        e
    end
  end

  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v), do: v

  defp clean(nil), do: ""
  defp clean(p), do: p |> to_string() |> String.trim("/")

  @doc "The object key of `name` under the config's prefix."
  @spec key(t(), String.t()) :: String.t()
  def key(%__MODULE__{prefix: ""}, name), do: name
  def key(%__MODULE__{prefix: p}, name), do: p <> "/" <> name

  @doc "The URL of `key` (no query)."
  @spec url(t(), String.t()) :: String.t()
  def url(cfg, key), do: base_url(cfg) <> "/" <> encode_key(key)

  @doc "The bucket's base URL: `<endpoint>/<bucket>` path style, `<scheme>://<bucket>.<host>` otherwise."
  @spec base_url(t()) :: String.t()
  def base_url(%__MODULE__{path_style: true} = cfg), do: cfg.endpoint <> "/" <> cfg.bucket

  def base_url(cfg) do
    uri = URI.parse(cfg.endpoint)
    URI.to_string(%{uri | host: cfg.bucket <> "." <> uri.host, path: nil})
  end

  defp encode_key(key),
    do:
      key
      |> String.split("/")
      |> Enum.map_join("/", fn seg -> URI.encode(seg, &URI.char_unreserved?/1) end)

  @doc "The part size of a `size`-byte upload (fixed for the whole upload; 13 §6.2)."
  @spec part_size(t(), non_neg_integer()) :: pos_integer()
  def part_size(%__MODULE__{part_size: p}, _size) when is_integer(p) and p > 0, do: p

  def part_size(cfg, size) do
    start = if cfg.profile == :hf, do: 256 * @mib, else: 64 * @mib
    grow(start, size)
  end

  defp grow(part, size) when size > part * @max_parts, do: grow(part * 2, size)
  defp grow(part, _size), do: max(part, @min_part)

  @doc "A presigned GET URL of `key` valid `ttl_s` seconds (SigV4 query signing)."
  @spec presign_get(t(), String.t(), pos_integer()) :: String.t()
  def presign_get(cfg, key, ttl_s), do: Sign.presign("GET", url(cfg, key), creds(cfg), ttl_s)

  defp creds(cfg), do: %{key: cfg.key, secret: cfg.secret, region: cfg.region}

  # --- simple calls -----------------------------------------------------------------------------------------------

  @doc "`PutObject` of `data` (iodata, at most 64 MiB) at `key`; `{:ok, etag}`."
  @spec put_object(t(), String.t(), iodata()) :: {:ok, String.t() | nil} | error()
  def put_object(cfg, key, data) do
    body = IO.iodata_to_binary(data)

    with {:ok, r} <-
           request(cfg, "PUT", url(cfg, key),
             body: fn -> body end,
             size: byte_size(body),
             headers: class(cfg)
           ),
         do: {:ok, header(r, "etag")}
  end

  @doc """
  `GetObject` of `key` into memory: `{:ok, body}`. Opts: `range` (`{first, last}` inclusive or `{first, nil}`),
  `max` (bytes kept, default 64 MiB).
  """
  @spec get_object(t(), String.t(), keyword()) :: {:ok, binary()} | error()
  def get_object(cfg, key, opts \\ []) do
    max = opts[:max] || @put_max

    collect = fn data, {acc, n} ->
      if n + byte_size(data) > max,
        do: throw({:s3_too_large, max}),
        else: {[acc, data], n + byte_size(data)}
    end

    with {:ok, {iodata, _n}, _resp} <- stream(cfg, key, {[], 0}, collect, opts),
         do: {:ok, IO.iodata_to_binary(iodata)}
  catch
    {:s3_too_large, max} ->
      {:error, Ket.Error.new(:payload_too_large, "the object is larger than #{max} bytes")}
  end

  @doc """
  Streams `GetObject` of `key`: `fun.(chunk, acc)` per body chunk. Opts: `range` (as `get_object/3`). Returns
  `{:ok, acc, %{status, headers}}` (206 for a range). Redirects are followed (see the moduledoc); a transport
  error before the first byte is retried, not after.
  """
  @spec stream(t(), String.t(), acc, (binary(), acc -> acc), keyword()) ::
          {:ok, acc, map()} | error()
        when acc: term()
  def stream(cfg, key, acc, fun, opts \\ []) do
    headers = range_header(opts[:range])
    expect = if opts[:range], do: 206

    case request(cfg, "GET", url(cfg, key), headers: headers, sink: {acc, fun}, expect: expect) do
      {:ok, _acc, %{status: s}} when expect != nil and s != 206 ->
        {:error,
         Ket.Error.new(:upstream_error, "object store ignored the Range request", %{
           range_ignored: true
         })}

      other ->
        other
    end
  end

  @doc "Streams `key` into the local file `path` (appending from `offset`, for a resumed download)."
  @spec download(t(), String.t(), Path.t(), keyword()) :: {:ok, non_neg_integer()} | error()
  # sobelow_skip ["Traversal.FileModule"]
  def download(cfg, key, path, opts \\ []) do
    offset = opts[:offset] || 0
    {:ok, fd} = :file.open(path, [:raw, :binary, :write, :read])

    try do
      {:ok, _} = :file.position(fd, offset)
      range = if offset > 0, do: [range: {offset, nil}], else: []

      write = fn d, n ->
        :ok = :file.write(fd, d)
        n + byte_size(d)
      end

      case stream(cfg, key, 0, write, range) do
        {:ok, n, _} ->
          {:ok, offset + n}

        # the store answered the ranged GET with the whole object (nothing was written): restart from 0
        {:error, %Ket.Error{details: %{range_ignored: true}}} ->
          {:ok, _} = :file.position(fd, 0)
          :ok = :file.truncate(fd)
          download(cfg, key, path, Keyword.put(opts, :offset, 0))

        error ->
          error
      end
    after
      :file.close(fd)
    end
  end

  @doc "`HeadObject`: `{:ok, %{size, etag, last_modified}}` or a `not_found` error."
  @spec head(t(), String.t()) :: {:ok, map()} | error()
  def head(cfg, key) do
    with {:ok, r} <- request(cfg, "HEAD", url(cfg, key)) do
      {:ok,
       %{
         size: r |> header("content-length") |> to_int(),
         etag: header(r, "etag"),
         last_modified: header(r, "last-modified")
       }}
    end
  end

  @doc "`DeleteObject` of `key` (a missing key is fine)."
  @spec delete(t(), String.t()) :: :ok | error()
  def delete(cfg, key) do
    case request(cfg, "DELETE", url(cfg, key)) do
      {:ok, _} -> :ok
      {:error, %Ket.Error{code: :not_found}} -> :ok
      e -> e
    end
  end

  @doc """
  `ListObjectsV2` under `prefix` (every page): `{:ok, [%{key, size, last_modified, etag}]}`. Opts: `delimiter` (`"/"`
  only), `max` (stop after this many keys).
  """
  @spec list(t(), String.t(), keyword()) :: {:ok, [map()]} | error()
  def list(cfg, prefix, opts \\ []), do: list_pages(cfg, prefix, opts, nil, [])

  defp list_pages(cfg, prefix, opts, token, acc) do
    q =
      [{"list-type", "2"}, {"prefix", prefix}]
      |> then(&if opts[:delimiter], do: [{"delimiter", "/"} | &1], else: &1)
      |> then(&if token, do: [{"continuation-token", token} | &1], else: &1)
      |> then(&if opts[:max], do: [{"max-keys", to_string(min(opts[:max], 1000))} | &1], else: &1)

    url = base_url(cfg) <> "/?" <> URI.encode_query(q, :rfc3986)

    with {:ok, r} <- request(cfg, "GET", url) do
      acc = acc ++ contents(r.body)
      next = tag(r.body, "NextContinuationToken")

      cond do
        opts[:max] && length(acc) >= opts[:max] -> {:ok, Enum.take(acc, opts[:max])}
        tag(r.body, "IsTruncated") == "true" and next -> list_pages(cfg, prefix, opts, next, acc)
        true -> {:ok, acc}
      end
    end
  end

  defp contents(xml) do
    for [_, c] <- Regex.scan(~r{<Contents>(.*?)</Contents>}s, xml) do
      %{
        key: tag(c, "Key"),
        size: to_int(tag(c, "Size")),
        last_modified: tag(c, "LastModified"),
        etag: tag(c, "ETag")
      }
    end
  end

  # --- multipart --------------------------------------------------------------------------------------------------

  @doc "`CreateMultipartUpload`: `{:ok, upload_id}`."
  @spec create_multipart(t(), String.t()) :: {:ok, String.t()} | error()
  def create_multipart(cfg, key) do
    with {:ok, r} <-
           request(cfg, "POST", url(cfg, key) <> "?uploads",
             body: fn -> "" end,
             size: 0,
             headers: class(cfg)
           ) do
      case tag(r.body, "UploadId") do
        nil ->
          {:error, Ket.Error.new(:upstream_error, "CreateMultipartUpload returned no UploadId")}

        id ->
          {:ok, id}
      end
    end
  end

  @doc "`UploadPart` number `n` of `upload_id` from bytes `offset..offset+size-1` of the file `path`; `{:ok, etag}`."
  @spec upload_part(
          t(),
          String.t(),
          String.t(),
          pos_integer(),
          Path.t(),
          non_neg_integer(),
          pos_integer()
        ) ::
          {:ok, String.t()} | error()
  def upload_part(cfg, key, upload_id, n, path, offset, size) do
    url =
      url(cfg, key) <>
        "?" <> URI.encode_query([{"partNumber", n}, {"uploadId", upload_id}], :rfc3986)

    with {:ok, r} <-
           request(cfg, "PUT", url, body: fn -> file_range(path, offset, size) end, size: size) do
      case header(r, "etag") do
        nil -> {:error, Ket.Error.new(:upstream_error, "UploadPart #{n} returned no ETag")}
        etag -> {:ok, etag}
      end
    end
  end

  @doc "`CompleteMultipartUpload` with `parts` (`[{number, etag}]`)."
  @spec complete_multipart(t(), String.t(), String.t(), [{pos_integer(), String.t()}]) ::
          :ok | error()
  def complete_multipart(cfg, key, upload_id, parts) do
    xml =
      "<CompleteMultipartUpload>" <>
        Enum.map_join(Enum.sort(parts), "", fn {n, etag} ->
          "<Part><PartNumber>#{n}</PartNumber><ETag>#{escape(etag)}</ETag></Part>"
        end) <> "</CompleteMultipartUpload>"

    url = url(cfg, key) <> "?" <> URI.encode_query([{"uploadId", upload_id}], :rfc3986)

    # S3 may answer 200 with an <Error> body when the completion failed late
    with {:ok, r} <- request(cfg, "POST", url, body: fn -> xml end, size: byte_size(xml)) do
      case tag(r.body, "Code") do
        nil ->
          :ok

        code ->
          {:error,
           Ket.Error.new(:upstream_error, "CompleteMultipartUpload: #{code}", %{s3_code: code})}
      end
    end
  end

  @doc "`AbortMultipartUpload` (best effort: a gone upload is fine)."
  @spec abort_multipart(t(), String.t(), String.t()) :: :ok | error()
  def abort_multipart(cfg, key, upload_id) do
    url = url(cfg, key) <> "?" <> URI.encode_query([{"uploadId", upload_id}], :rfc3986)

    case request(cfg, "DELETE", url) do
      {:ok, _} -> :ok
      {:error, %Ket.Error{code: :not_found}} -> :ok
      e -> e
    end
  end

  @doc """
  Uploads the local file `path` to `key`: one `PutObject` up to 64 MiB, else a multipart upload with fixed-size
  parts, part 1 last, up to 4 in flight, aborted on any failure. Opts: `multipart: true` (always multipart),
  `part_size`, `progress` (`fun.(bytes_done)`). `{:ok, %{size, parts, etag}}`.
  """
  @spec upload_file(t(), String.t(), Path.t(), keyword()) :: {:ok, map()} | error()
  # sobelow_skip ["Traversal.FileModule"]
  def upload_file(cfg, key, path, opts \\ []) do
    %File.Stat{size: size} = File.stat!(path)
    cfg = if opts[:part_size], do: %{cfg | part_size: opts[:part_size]}, else: cfg

    if size <= @put_max and opts[:multipart] != true do
      with {:ok, r} <-
             request(cfg, "PUT", url(cfg, key),
               body: fn -> file_range(path, 0, size) end,
               size: size,
               headers: class(cfg)
             ),
           do: {:ok, %{size: size, parts: 1, etag: header(r, "etag")}}
    else
      multipart(cfg, key, path, size, opts)
    end
  end

  defp multipart(cfg, key, path, size, opts) do
    part = part_size(cfg, size)
    ranges = part_ranges(size, part)

    with {:ok, id} <- create_multipart(cfg, key) do
      result =
        with {:ok, rest} <- upload_parts(cfg, key, id, path, tl(ranges), opts),
             # the first part holds the header region: it goes last (13 §5.10)
             {n, off, len} = hd(ranges),
             {:ok, etag} <- upload_part(cfg, key, id, n, path, off, len),
             parts = [{n, etag} | rest],
             :ok <- complete_multipart(cfg, key, id, parts),
             do: {:ok, %{size: size, parts: length(parts), etag: nil}}

      with {:error, _} <- result, do: abort_multipart(cfg, key, id)
      result
    end
  end

  @doc false
  # `[{number, offset, length}]`: every part `part` bytes but the last (an empty file is one empty part)
  def part_ranges(0, _part), do: [{1, 0, 0}]

  def part_ranges(size, part) do
    for {off, i} <- Enum.with_index(Stream.take_every(0..(size - 1)//1, part), 1),
        do: {i, off, min(part, size - off)}
  end

  defp upload_parts(cfg, key, id, path, ranges, opts) do
    ranges
    |> Task.async_stream(
      fn {n, off, len} ->
        r = upload_part(cfg, key, id, n, path, off, len)
        if opts[:progress], do: opts[:progress].(len)
        {n, r}
      end,
      max_concurrency: 4,
      timeout: :infinity,
      ordered: false
    )
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, {n, {:ok, etag}}}, {:ok, acc} ->
        {:cont, {:ok, [{n, etag} | acc]}}

      {:ok, {_n, {:error, _} = e}}, _acc ->
        {:halt, e}

      {:exit, reason}, _acc ->
        {:halt,
         {:error, Ket.Error.new(:upstream_error, "part upload crashed: #{inspect(reason)}")}}
    end)
  end

  # the part's bytes, read from disk 1 MiB at a time while the request streams
  # sobelow_skip ["Traversal.FileModule"]
  defp file_range(path, offset, size) do
    Stream.resource(
      fn ->
        {:ok, fd} = :file.open(path, [:raw, :binary, :read])
        {fd, offset, size}
      end,
      fn
        {fd, _off, 0} ->
          {:halt, {fd, 0, 0}}

        {fd, off, left} ->
          case :file.pread(fd, off, min(@read, left)) do
            {:ok, bin} -> {[bin], {fd, off + byte_size(bin), left - byte_size(bin)}}
            _ -> raise File.Error, reason: :eof, action: "read", path: path
          end
      end,
      fn {fd, _, _} -> :file.close(fd) end
    )
  end

  # --- transport --------------------------------------------------------------------------------------------------

  @doc false
  # one signed request with retries; opts: `headers`, `body` (0-arity fun returning iodata or an enumerable, so a
  # retry rebuilds it), `size`, `sink` (`{acc, fun}` streams the response body), `expect` (the only success
  # status whose body is streamed)
  @spec request(t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:ok, term(), map()} | error()
  def request(cfg, method, url, opts \\ []), do: attempt(cfg, method, url, opts, 0)

  defp attempt(cfg, method, url, opts, n) do
    case once(cfg, method, url, opts) do
      {:retry, wait, _error} when n < cfg.retries ->
        Process.sleep(min(wait || backoff(n), 30_000))
        attempt(cfg, method, url, opts, n + 1)

      {:retry, _wait, error} ->
        {:error, error}

      other ->
        other
    end
  end

  defp backoff(n) do
    base = Application.get_env(:ket, Ket.ObjectStore, [])[:retry_base_ms] || 500
    base * Integer.pow(2, n) + :rand.uniform(max(div(base, 2), 1))
  end

  defp once(cfg, method, url, opts) do
    extra = opts[:headers] || []
    length = if opts[:body], do: [{"content-length", to_string(opts[:size] || 0)}], else: []
    signed = Sign.sigv4(method, url, creds(cfg), unsigned: true, headers: sign_headers(extra))
    headers = signed ++ length
    body = if f = opts[:body], do: body(f.()), else: nil
    send_request(cfg, method, url, headers, body, opts, true)
  end

  # sigv4/4 returns the extra headers (Range, storage class) it signed; content-length is never signed (proxies may
  # rewrite it)
  defp sign_headers(extra), do: for({k, v} <- extra, do: {String.downcase(k), v})

  defp body(data) when is_binary(data) or is_list(data), do: data
  defp body(stream), do: {:stream, stream}

  defp send_request(cfg, method, url, headers, body, opts, follow?) do
    with :ok <- egress(url) do
      req = Finch.build(method, url, headers, body)
      sink = opts[:sink]
      acc0 = %{status: nil, headers: [], body: [], acc: sink && elem(sink, 0), data?: false}

      expect = opts[:expect]

      # a success status other than `expect` (a 200 for a ranged GET) stops before any body reaches the sink
      fun = fn
        {:status, s}, st when expect != nil and s in 200..299 and s != expect ->
          {:halt, %{st | status: s}}

        {:status, s}, st ->
          {:cont, %{st | status: s}}

        {:headers, h}, st ->
          {:cont, %{st | headers: st.headers ++ h}}

        {:data, d}, %{status: s} = st when s in 200..299 and sink != nil ->
          {:cont, sink_data(st, d, sink)}

        {:data, d}, st ->
          {:cont, buffer(st, d)}

        _, st ->
          {:cont, st}
      end

      case Finch.stream_while(req, finch(), acc0, fun, receive_timeout: cfg.timeout) do
        {:ok, st} ->
          response(cfg, method, url, %{st | body: IO.iodata_to_binary(st.body)}, opts, follow?)

        {:error, e, %{data?: false}} ->
          {:retry, nil,
           Ket.Error.new(:upstream_error, "object store unreachable: " <> Exception.message(e))}

        {:error, e, _st} ->
          {:error,
           Ket.Error.new(:upstream_error, "object store transfer broke: " <> Exception.message(e))}
      end
    end
  end

  defp sink_data(st, d, {_acc0, fun}), do: %{st | acc: fun.(d, st.acc), data?: true}

  # listings and error bodies; anything past 16 MiB is dropped
  defp buffer(st, d) do
    if IO.iodata_length(st.body) < 16 * @mib, do: %{st | body: [st.body, d]}, else: st
  end

  defp response(cfg, method, url, st, opts, follow?) do
    r = %{status: st.status, headers: st.headers, body: st.body}

    cond do
      st.status in 200..299 ->
        success(st, r, opts[:sink])

      redirect?(st.status, method, follow?) ->
        redirect(cfg, method, url, r, opts)

      st.status == 429 or st.status >= 500 ->
        {:retry, retry_after(r), s3_error(r)}

      true ->
        {:error, s3_error(r)}
    end
  end

  defp success(_st, r, nil), do: {:ok, r}
  defp success(st, _r, _sink), do: {:ok, st.acc, %{status: st.status, headers: st.headers}}

  defp redirect?(status, method, follow?),
    do: follow? and status in [301, 302, 303, 307, 308] and method in ["GET", "HEAD"]

  # the HF gateway sends GETs to its CDN: another host gets no Authorization and no x-amz-* headers
  defp redirect(cfg, method, url, r, opts) do
    case header(r, "location") do
      nil ->
        {:error, s3_error(r)}

      loc ->
        target = URI.merge(url, loc) |> URI.to_string()

        if URI.parse(target).host == URI.parse(url).host do
          extra = opts[:headers] || []

          signed =
            Sign.sigv4(method, target, creds(cfg), unsigned: true, headers: sign_headers(extra))

          send_request(cfg, method, target, signed, nil, opts, false)
        else
          send_request(cfg, method, target, opts[:headers] || [], nil, opts, false)
        end
    end
  end

  defp retry_after(r) do
    case r |> header("retry-after") |> to_int() do
      n when is_integer(n) -> n * 1000
      _ -> nil
    end
  end

  defp s3_error(%{status: status, body: body}) do
    code = tag(body, "Code")
    message = tag(body, "Message")
    text = Enum.join(Enum.reject(["HTTP #{status}", code, message], &is_nil/1), ": ")

    kind =
      cond do
        status == 404 -> :not_found
        status in [401, 403] -> :forbidden
        true -> :upstream_error
      end

    Ket.Error.new(kind, "object store: " <> String.slice(text, 0, 300), %{
      status: status,
      s3_code: code
    })
  end

  defp egress(url) do
    allow = Application.get_env(:ket, Ket.ObjectStore, [])[:allow_hosts] || []

    case Ket.Egress.resolve(URI.parse(url), allow_private: true, allow_hosts: allow) do
      {:ok, _ip} ->
        :ok

      {:error, reason} ->
        {:error, Ket.Error.new(:forbidden, "object store address refused: #{inspect(reason)}")}
    end
  end

  defp finch do
    case Finch.start_link(name: @finch, pools: %{default: [size: 8, count: 1]}) do
      {:ok, pid} -> Process.unlink(pid)
      {:error, {:already_started, _}} -> :ok
    end

    @finch
  end

  defp class(%{storage_class: nil}), do: []
  defp class(%{storage_class: c}), do: [{"x-amz-storage-class", c}]

  defp range_header(nil), do: []
  defp range_header({first, nil}), do: [{"range", "bytes=#{first}-"}]
  defp range_header({first, last}), do: [{"range", "bytes=#{first}-#{last}"}]

  defp header(%{headers: headers}, name) do
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v end)
  end

  defp tag(xml, name) do
    case Regex.run(~r{<#{name}>(.*?)</#{name}>}s, xml || "") do
      [_, v] -> unescape(v)
      _ -> nil
    end
  end

  defp unescape(s),
    do:
      s
      |> String.replace("&quot;", "\"")
      |> String.replace("&apos;", "'")
      |> String.replace("&lt;", "<")
      |> String.replace("&gt;", ">")
      |> String.replace("&amp;", "&")

  defp escape(s),
    do:
      s
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")

  defp to_int(nil), do: nil

  defp to_int(s) do
    case Integer.parse(to_string(s)) do
      {n, _} -> n
      :error -> nil
    end
  end
end
