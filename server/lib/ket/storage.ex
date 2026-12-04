defmodule Ket.Storage do
  @moduledoc """
  Object storage facade (01 §7.6). Keys follow `<org_id>/<project_id>/<env_id>/<kind>/<yyyy>/<mm>/<id>[.<ext>]`
  (`key/5`); a key is plain path segments of `[A-Za-z0-9._=-]`, never `..` or absolute.

  Backend from `KET_STORAGE_URL` (`config :ket, :boot, storage_url:`): `file:///var/lib/ket/objects` (default) is
  `Ket.Storage.FS`. `config :ket, Ket.Storage, root: dir` overrides the FS root (tests).
  shortcut: only the FS backend exists; `Ket.Storage.S3` (01 §7.6) lands with the first S3 consumer, so a
  multi-node install shares the objects directory (one volume mounted on the `jobs` and `api` nodes) until then.

  Downloads: `presign_get/3` returns `<KET_PUBLIC_URL>/api/v1/objects/<token>`, served by `KetWeb.Objects` on the
  public listener (`api` role) with no other auth: the token is `base64url(JSON {k, e, f}).base64url(HMAC)`,
  HMAC-SHA256 under a key derived from `KET_SECRET_KEY_BASE`, so it names one key until its expiry (`e`, unix
  seconds) and cannot be altered. Without a secret key base (dev) a random per-node key is used.

  Uploads (added #86): `presign_put/4` returns `<KET_PUBLIC_URL>/api/v1/uploads/<token>`, served by `KetWeb.Uploads`:
  a `PUT` of at most `max_bytes` streamed into the key. Its token has the same shape under a key derived for
  uploads only (`{k, e, m}`, `m` the byte cap), so a download token never authorizes an upload or the reverse.

  Encryption at rest (06 §5.8, `Ket.Storage.Encrypted`): `put/2` seals objects of the personal-data kinds with the
  environment's data key (`Ket.Storage.DataKeys`), `get/1` and `stream/1` open them, and `local_path/1` refuses a
  sealed object (`{:error, :sealed}`: serve `stream/1` instead). `put/2` still returns the plaintext bytes.
  Rotation (`rotate_data_key/1`), crypto-shredding (`shred/1`, on environment deletion) and key re-wrapping
  (`rewrap_data_keys/1`, the `vault.rewrap` job) are here too.
  """
  use Boundary, deps: [Ket.ID, Ket.Repo, Ket.Vault], exports: []

  alias Ket.Storage.{DataKeys, Encrypted, GC}

  @callback put(root :: String.t(), key :: String.t(), data :: iodata() | Enumerable.t()) ::
              {:ok, non_neg_integer()} | {:error, term()}
  @callback get(root :: String.t(), key :: String.t()) :: {:ok, binary()} | {:error, term()}
  @callback delete(root :: String.t(), key :: String.t()) :: :ok | {:error, term()}
  @callback list(root :: String.t(), prefix :: String.t() | :all, opts :: keyword()) ::
              {:ok, [String.t()]} | {:error, term()}
  @callback local_path(root :: String.t(), key :: String.t()) ::
              {:ok, String.t()} | {:error, term()}
  @callback sweep_partial(
              root :: String.t(),
              kind :: String.t(),
              older_than_s :: non_neg_integer()
            ) ::
              non_neg_integer()

  @key ~r{\A[A-Za-z0-9_=\-][A-Za-z0-9._=\-]*(/[A-Za-z0-9_=\-][A-Za-z0-9._=\-]*)*\z}
  @max_ttl 7 * 86_400

  @doc "The object key of `id` (an `att_`/`exr_`… id) of `kind` for an environment, dated `at` (UTC)."
  @spec key(map(), String.t(), String.t(), String.t() | nil, DateTime.t()) :: String.t()
  def key(%{org_id: org, project_id: prj, env_id: env}, kind, id, ext, at \\ DateTime.utc_now()) do
    mm = at.month |> Integer.to_string() |> String.pad_leading(2, "0")
    name = if ext, do: "#{id}.#{ext}", else: id
    Enum.join([org, prj, env, kind, at.year, mm, name], "/")
  end

  @doc "Whether `key` is a valid object key."
  @spec valid_key?(term()) :: boolean()
  def valid_key?(key),
    do:
      is_binary(key) and byte_size(key) <= 1024 and key =~ @key and
        ".." not in String.split(key, "/")

  @doc """
  Stores `data` (iodata, or an enumerable of iodata consumed in the calling process) at `key`, replacing it
  atomically. Returns the bytes written.
  """
  @spec put(String.t(), iodata() | Enumerable.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def put(key, data) do
    with_key(key, fn key ->
      case Encrypted.env_for(key) do
        nil -> backend().put(root(), key, data)
        env -> Encrypted.put(env, data, &backend().put(root(), key, &1))
      end
    end)
  end

  @doc """
  Stores `data` at `key` exactly as given, never sealing it: a restore puts back an object as the backup holds it
  (a sealed object stays sealed under its own data key, 13 §3.2, §8.5).
  """
  @spec put_raw(String.t(), iodata() | Enumerable.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def put_raw(key, data), do: with_key(key, &backend().put(root(), &1, data))

  @doc "The object at `key`, opened when sealed (`{:error, :destroyed}` once its environment was shredded)."
  @spec get(String.t()) :: {:ok, binary()} | {:error, term()}
  def get(key) do
    with_key(key, fn key ->
      with {:ok, bin} <- backend().get(root(), key), do: Encrypted.maybe_open(key, bin)
    end)
  end

  @doc """
  The object at `key` as a lazy stream of binaries, opened chunk by chunk when sealed, so a large object is never
  whole in memory. A sealed object whose key is gone or whose bytes were altered raises while streaming.
  """
  @spec stream(String.t()) :: {:ok, Enumerable.t()} | {:error, term()}
  def stream(key) do
    with_key(key, fn key ->
      with {:ok, path} <- backend().local_path(root(), key), do: file_stream(key, path)
    end)
  end

  # path is the backend's contained file of a validated key
  # sobelow_skip ["Traversal.FileModule"]
  defp file_stream(key, path) do
    env = Encrypted.key_env(key)
    raw = File.stream!(path, 65_536)

    case Encrypted.sealed_kid(head(path), env) do
      nil -> {:ok, raw}
      kid -> sealed_stream(raw, env, kid)
    end
  end

  # the key is checked up front, so a shredded object is an error, not a broken download
  defp sealed_stream(raw, env, kid) do
    with {:ok, _} <- DataKeys.fetch(env, kid),
         do: {:ok, Encrypted.open_stream(raw, &DataKeys.fetch(env, &1))}
  end

  # the first bytes of a file: enough for a sealed header
  # sobelow_skip ["Traversal.FileModule"]
  defp head(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, 300)) do
      {:ok, bin} when is_binary(bin) -> bin
      _ -> ""
    end
  end

  @doc """
  Deletes `key`; a missing key is `:ok`. While a backup holds object garbage collection (`hold_gc/1`, 13 §4) the
  delete is deferred: recorded, answered `:ok`, and done when the last hold is released.
  """
  @spec delete(String.t()) :: :ok | {:error, term()}
  def delete(key) do
    with_key(key, fn key ->
      if GC.held?(), do: GC.defer(key), else: backend().delete(root(), key)
    end)
  end

  @doc "Keys under `prefix` (whole segments), sorted. Opts: `limit` (default 1000, `:infinity` for all)."
  @spec list(String.t(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def list(prefix, opts \\ []), do: with_key(prefix, &backend().list(root(), &1, opts))

  @doc "Every key of the store, sorted (instance backups, 13 §3.2)."
  @spec list_all() :: {:ok, [String.t()]} | {:error, term()}
  def list_all, do: backend().list(root(), :all, limit: :infinity)

  @doc """
  The object at `key` exactly as stored, as a lazy stream of `chunk`-byte binaries: a sealed object stays sealed
  (backups copy objects as stored, 13 §3.2). `{:error, :enoent}` when it is missing.
  """
  @spec stream_raw(String.t(), pos_integer()) :: {:ok, Enumerable.t()} | {:error, term()}
  def stream_raw(key, chunk \\ 1_048_576) do
    with_key(key, fn key ->
      with {:ok, path} <- backend().local_path(root(), key), do: {:ok, raw_file(path, chunk)}
    end)
  end

  # path is the backend's contained file of a validated key
  # sobelow_skip ["Traversal.FileModule"]
  defp raw_file(path, chunk), do: File.stream!(path, chunk)

  @doc """
  Holds object garbage collection and retention deletes for `holder` (a `bkp_` id) on every node: `delete/1`
  defers until the last hold is released. A hold not refreshed (`touch_gc/1`) for 15 min no longer counts (a run that
  crashed).
  """
  @spec hold_gc(String.t()) :: :ok
  defdelegate hold_gc(holder), to: GC, as: :hold

  @doc "Refreshes `holder`'s GC hold (a running backup's heartbeat, every minute)."
  @spec touch_gc(String.t()) :: :ok
  defdelegate touch_gc(holder), to: GC, as: :touch

  @doc "Releases `holder`'s hold; once none remains, the deferred deletes run. Returns how many ran."
  @spec release_gc(String.t()) :: non_neg_integer()
  def release_gc(holder), do: GC.release(holder, &backend().delete(root(), &1), &mtime_ms/1)

  # a key put again after its delete was deferred keeps the new object
  # sobelow_skip ["Traversal.FileModule"]
  defp mtime_ms(key) do
    with {:ok, path} <- backend().local_path(root(), key),
         {:ok, %{mtime: mtime}} <- File.stat(path, time: :posix) do
      mtime * 1000
    else
      _ -> nil
    end
  end

  @doc false
  # the file of `key` on this node, for `KetWeb.Objects` (FS backend)
  # a sealed object is `{:error, :sealed}`: its file holds ciphertext, read it with get/1 or stream/1
  @spec local_path(String.t()) :: {:ok, String.t()} | {:error, term()}
  def local_path(key) do
    with_key(key, fn key ->
      with {:ok, path} <- backend().local_path(root(), key), do: unsealed(key, path)
    end)
  end

  defp unsealed(key, path) do
    if Encrypted.sealed_kid(head(path), Encrypted.key_env(key)),
      do: {:error, :sealed},
      else: {:ok, path}
  end

  @doc "The data keys of an environment, newest first (kid, state, times; never key bytes)."
  @spec data_keys(String.t()) :: [map()]
  def data_keys(env_id) do
    for k <- DataKeys.list(env_id),
        do: %{
          kid: k.kid,
          state: k.state,
          wrap_kid: k.wrap_kid,
          created_at: k.inserted_at,
          updated_at: k.updated_at
        }
  end

  @doc "Rotates an environment's object data key (old objects stay readable). Returns the new kid."
  @spec rotate_data_key(String.t()) :: {:ok, String.t()} | {:error, atom()}
  defdelegate rotate_data_key(env_id), to: DataKeys, as: :rotate

  @doc "Crypto-shreds every object data key of `env_ids` (06 §5.8): their sealed objects become unreadable."
  @spec shred([String.t()]) :: non_neg_integer()
  defdelegate shred(env_ids), to: DataKeys

  @doc "Re-wraps up to `limit` data keys wrapped by a non-active vault key (`%{rewrapped, failed, remaining}`)."
  @spec rewrap_data_keys(pos_integer()) :: map()
  defdelegate rewrap_data_keys(limit), to: DataKeys, as: :rewrap

  @doc "The object kinds sealed at rest."
  @spec encrypted_kinds() :: [String.t()]
  defdelegate encrypted_kinds(), to: Encrypted, as: :kinds

  @doc """
  Removes the partial objects of `kind` (the `key/5` kind) left by writes that never finished (a put killed
  mid-write) and older than `older_than_s` seconds; returns how many it removed.
  """
  @spec sweep_partial(String.t(), non_neg_integer()) :: non_neg_integer()
  def sweep_partial(kind, older_than_s), do: backend().sweep_partial(root(), kind, older_than_s)

  @doc """
  A download URL for `key` valid for `ttl_s` seconds (at most 7 days). Opts: `filename` (the download's
  `content-disposition` name), `now` (unix seconds, tests).
  """
  @spec presign_get(String.t(), pos_integer(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def presign_get(key, ttl_s, opts \\ []) when is_integer(ttl_s) and ttl_s > 0 do
    if valid_key?(key) do
      exp = Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end) + min(ttl_s, @max_ttl)
      claims = %{k: key, e: exp, f: opts[:filename] || Path.basename(key)}
      payload = Base.url_encode64(Jason.encode!(claims), padding: false)
      {:ok, public_url() <> "/api/v1/objects/" <> payload <> "." <> sign(payload, :get)}
    else
      {:error, :invalid_key}
    end
  end

  @doc "Checks a download token: `{:ok, %{key, filename}}`, or `{:error, :invalid | :expired}`."
  @spec verify(String.t(), keyword()) :: {:ok, map()} | {:error, :invalid | :expired}
  def verify(token, opts \\ []) when is_binary(token) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end)

    with [payload, sig] <- String.split(token, ".", parts: 2),
         true <- Plug.Crypto.secure_compare(sign(payload, :get), sig),
         {:ok, json} <- Base.url_decode64(payload, padding: false),
         {:ok, %{"k" => key, "e" => exp, "f" => name}} when is_integer(exp) <- Jason.decode(json),
         true <- valid_key?(key) and is_binary(name) do
      if exp >= now, do: {:ok, %{key: key, filename: name}}, else: {:error, :expired}
    else
      _ -> {:error, :invalid}
    end
  end

  @doc """
  An upload URL for `key` valid for `ttl_s` seconds (at most 7 days): one `PUT` body of at most `max_bytes`
  replaces the object. Opts: `now` (unix seconds, tests).
  """
  @spec presign_put(String.t(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def presign_put(key, ttl_s, max_bytes, opts \\ [])
      when is_integer(ttl_s) and ttl_s > 0 and is_integer(max_bytes) and max_bytes > 0 do
    if valid_key?(key) do
      exp = Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end) + min(ttl_s, @max_ttl)
      payload = Base.url_encode64(Jason.encode!(%{k: key, e: exp, m: max_bytes}), padding: false)
      {:ok, public_url() <> "/api/v1/uploads/" <> payload <> "." <> sign(payload, :put)}
    else
      {:error, :invalid_key}
    end
  end

  @doc "Checks an upload token: `{:ok, %{key, max_bytes}}`, or `{:error, :invalid | :expired}`."
  @spec verify_put(String.t(), keyword()) :: {:ok, map()} | {:error, :invalid | :expired}
  def verify_put(token, opts \\ []) when is_binary(token) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end)

    with [payload, sig] <- String.split(token, ".", parts: 2),
         true <- Plug.Crypto.secure_compare(sign(payload, :put), sig),
         {:ok, json} <- Base.url_decode64(payload, padding: false),
         {:ok, %{"k" => key, "e" => exp, "m" => max}} when is_integer(exp) and is_integer(max) <-
           Jason.decode(json),
         true <- valid_key?(key) do
      if exp >= now, do: {:ok, %{key: key, max_bytes: max}}, else: {:error, :expired}
    else
      _ -> {:error, :invalid}
    end
  end

  defp sign(payload, purpose),
    do:
      :crypto.mac(:hmac, :sha256, signing_key(purpose), payload)
      |> Base.url_encode64(padding: false)

  defp signing_key(purpose) do
    case Application.get_env(:ket, :boot, [])[:secret_key_base] ||
           Application.get_env(:ket, __MODULE__, [])[:secret] do
      nil -> :crypto.mac(:hmac, :sha256, node_key(), Atom.to_string(purpose))
      secret -> :crypto.mac(:hmac, :sha256, secret, label(purpose))
    end
  end

  defp label(:get), do: "ket-storage-presign-v1"
  defp label(:put), do: "ket-storage-presign-put-v1"

  # dev without KET_SECRET_KEY_BASE: links work on this node until it restarts
  defp node_key do
    case :persistent_term.get({__MODULE__, :key}, nil) do
      nil ->
        k = :crypto.strong_rand_bytes(32)
        :persistent_term.put({__MODULE__, :key}, k)
        k

      k ->
        k
    end
  end

  defp public_url do
    (Application.get_env(:ket, :boot, [])[:public_url] || "http://localhost:8080")
    |> String.trim_trailing("/")
  end

  defp with_key(key, fun), do: if(valid_key?(key), do: fun.(key), else: {:error, :invalid_key})

  defp backend, do: Ket.Storage.FS

  @doc "The FS root directory from `KET_STORAGE_URL` (or `config :ket, Ket.Storage, root:`)."
  @spec root() :: String.t()
  def root do
    Application.get_env(:ket, __MODULE__, [])[:root] ||
      case Application.get_env(:ket, :boot, [])[:storage_url] do
        "file://" <> path when path != "" -> path
        _ -> "/var/lib/ket/objects"
      end
  end
end
