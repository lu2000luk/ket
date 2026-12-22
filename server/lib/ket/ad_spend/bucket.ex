defmodule Ket.AdSpend.Bucket do
  @moduledoc """
  Object-store spend sources (22 §9.6, `kind = "object_store"`): spend files in S3, R2, GCS or Azure Blob.

  `file` is `%{"provider" => "s3" | "r2" | "gcs" | "azure", "bucket", "prefix", "glob", "format", "pick",
  "endpoint", "region", "account_id"}`:

    * `s3`, `r2` and `gcs` go through `Ket.ObjectStore.S3` (SigV4; GCS through its S3 interoperability API with
      HMAC keys, endpoint `https://storage.googleapis.com`, region `auto`; R2 by `account_id` or `endpoint`);
      `azure` through `Ket.ObjectStore.Azure` (List Blobs and Get Blob with Shared Key; `bucket` is the container);
    * `prefix` (default none) is listed, and `glob` (default `*`) matches the key below it: `*` any characters but
      `/`, `**` any characters, `?` one character;
    * `format` (`csv`, `xlsx`, `json`, `ndjson`) defaults to each file's extension, then to the bytes;
    * `pick`: `latest` (default; the newest matching file, by last-modified then key, replaces the source's dates)
      or `all` (every new or changed file, oldest first, each replacing the dates it holds).

  Credentials (`credentials`: `access_key_id` and `secret_access_key`, or the Azure `account` and `key`) are a
  `Ket.Vault` envelope on the source (`credentials_enc`, AAD `ad_spend_sources:credentials:<id>`).

  ETag skips: the source's `cursor.etags` holds `key => etag` of the files imported, pruned to the keys still
  listed; a file whose ETag is there is not read again. Files over `KET_UPLOAD_MAX_MB` (default 200) are skipped and reported.
  """
  alias Ket.AdSpend.Files
  alias Ket.ObjectStore.{Azure, S3}

  @providers ~w(s3 r2 gcs azure)
  @picks ~w(latest all)
  @keys ~w(provider bucket prefix glob format pick endpoint region account_id)
  @max_list 50_000

  @doc "The providers."
  def providers, do: @providers

  @doc "The most bytes one file may have."
  def max_file, do: Ket.Config.setting(:upload_max_mb) * 1_048_576

  @doc "Validates and normalizes `file`: `{:ok, file}` (defaults filled) or `{:error, message}`."
  @spec validate(term()) :: {:ok, map()} | {:error, String.t()}
  def validate(%{} = f) do
    f = Map.new(f, fn {k, v} -> {to_string(k), v} end)

    case Enum.find_value(checks(), fn {bad?, msg} -> bad?.(f) && msg end) do
      nil -> {:ok, Map.merge(%{"prefix" => "", "glob" => "*", "pick" => "latest"}, f)}
      msg -> {:error, msg}
    end
  end

  def validate(_), do: {:error, "file must be an object"}

  # {refused?, message} in order
  defp checks,
    do: [
      {&(Map.keys(&1) -- @keys != []), "file takes #{Enum.join(@keys, ", ")}"},
      {&(&1["provider"] not in @providers),
       "file.provider must be one of #{Enum.join(@providers, ", ")}"},
      {&(not bucket?(&1["bucket"])),
       "file.bucket is required (a bucket or Azure container name)"},
      {&(&1["format"] not in [nil | Files.file_formats()]),
       "file.format must be one of #{Enum.join(Files.file_formats(), ", ")}"},
      {&(&1["pick"] not in [nil | @picks]), "file.pick must be latest or all"},
      {&(not strings?(&1)),
       "file.prefix, glob, endpoint, region and account_id are strings of at most 1024 bytes"},
      {&(&1["endpoint"] != nil and not http?(&1["endpoint"])),
       "file.endpoint must be an http(s) URL"},
      {&(&1["provider"] == "r2" and blank?(&1["endpoint"]) and blank?(&1["account_id"])),
       "an r2 file needs account_id or endpoint"}
    ]

  defp bucket?(b), do: is_binary(b) and b =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._\-]{1,254}\z/

  @doc "Validates the credentials of `provider`: `:ok` or `{:error, message}`."
  @spec validate_credentials(String.t(), term()) :: :ok | {:error, String.t()}
  def validate_credentials("azure", %{"account" => a, "key" => k})
      when is_binary(a) and a != "" and is_binary(k) do
    if match?({:ok, _}, Base.decode64(k)),
      do: :ok,
      else: {:error, "credentials.key must be the base64 account key"}
  end

  def validate_credentials("azure", _),
    do: {:error, "azure credentials are account and key"}

  def validate_credentials(_p, %{"access_key_id" => a, "secret_access_key" => s})
      when is_binary(a) and a != "" and is_binary(s) and s != "",
      do: :ok

  def validate_credentials(_p, _),
    do: {:error, "credentials are access_key_id and secret_access_key (GCS: HMAC keys)"}

  defp strings?(f),
    do: Enum.all?(~w(prefix glob endpoint region account_id), &(f[&1] == nil or short?(f[&1])))

  defp short?(v), do: is_binary(v) and byte_size(v) <= 1024
  defp blank?(v), do: v in [nil, ""]

  defp http?(u) do
    case URI.parse(u) do
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "" -> true
      _ -> false
    end
  end

  @doc """
  The matching files of `file` with `creds`, oldest first: `{:ok, [%{key, size, last_modified, etag}]}`.
  """
  @spec list(map(), map()) :: {:ok, [map()]} | {:error, Ket.Error.t()}
  def list(file, creds) do
    prefix = file["prefix"] || ""
    re = glob(file["glob"] || "*")

    with {:ok, objects} <- do_list(file, creds, prefix) do
      {:ok,
       objects
       |> Enum.filter(
         &(&1.key |> String.replace_prefix(prefix, "") |> String.trim_leading("/") =~ re)
       )
       |> Enum.reject(&String.ends_with?(&1.key, "/"))
       |> Enum.sort_by(&{&1.last_modified || "", &1.key})}
    end
  end

  defp do_list(%{"provider" => "azure"} = f, creds, prefix),
    do: f |> azure(creds) |> Azure.list(prefix, max: @max_list)

  defp do_list(f, creds, prefix), do: f |> s3(creds) |> S3.list(prefix, max: @max_list)

  @doc "The bytes of `key` (at most `max_file/0`)."
  @spec get(map(), map(), String.t()) :: {:ok, binary()} | {:error, Ket.Error.t()}
  def get(%{"provider" => "azure"} = f, creds, key),
    do: f |> azure(creds) |> Azure.get_object(key, max: max_file())

  def get(f, creds, key), do: f |> s3(creds) |> S3.get_object(key, max: max_file())

  @doc "The format to read `key` with: the file's `format`, else the key's extension, else nil (sniffed)."
  @spec format(map(), String.t()) :: String.t() | nil
  def format(file, key), do: file["format"] || Files.format_of_name(key)

  defp azure(f, creds),
    do:
      Azure.new(%{
        endpoint: blank(f["endpoint"]),
        account: creds["account"],
        key: creds["key"],
        container: f["bucket"]
      })

  defp s3(f, creds) do
    base = %{bucket: f["bucket"], key: creds["access_key_id"], secret: creds["secret_access_key"]}

    case f["provider"] do
      "r2" ->
        S3.new(
          Map.merge(base, %{
            profile: :r2,
            endpoint: blank(f["endpoint"]),
            account_id: f["account_id"]
          })
        )

      "gcs" ->
        S3.new(
          Map.merge(base, %{
            endpoint: blank(f["endpoint"]) || "https://storage.googleapis.com",
            region: blank(f["region"]) || "auto",
            path_style: true
          })
        )

      _ ->
        S3.new(Map.merge(base, %{endpoint: blank(f["endpoint"]), region: blank(f["region"])}))
    end
  end

  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v), do: v

  @doc "A glob (`*`, `**`, `?`) as an anchored regex."
  @spec glob(String.t()) :: Regex.t()
  # the pattern holds only `.*`, `[^/]*`, `[^/]` and escaped literals of an admin's glob, matched on keys
  # sobelow_skip ["DOS.Regex"]
  def glob(g) do
    body =
      ~r/\*\*|\*|\?|[^*?]+/
      |> Regex.scan(g)
      |> Enum.map_join(fn
        ["**"] -> ".*"
        ["*"] -> "[^/]*"
        ["?"] -> "[^/]"
        [lit] -> Regex.escape(lit)
      end)

    Regex.compile!("\\A" <> body <> "\\z", "u")
  end

  @doc """
  The files a run imports from `listed` (oldest first) given the source's imported `etags` and `pick`:
  `{to_import, too_large}`.
  """
  @spec pick([map()], map(), String.t()) :: {[map()], [map()]}
  def pick(listed, etags, pick) do
    max = max_file()
    {large, ok} = Enum.split_with(listed, &(&1.size > max))
    candidates = if pick == "all", do: ok, else: Enum.take(ok, -1)
    {Enum.reject(candidates, &(&1.etag != nil and etags[&1.key] == &1.etag)), large}
  end
end
