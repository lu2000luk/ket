defmodule Ket.Backups.URL do
  @moduledoc """
  Destination URLs of the `ket backup` commands (13 §9), for a stopped instance that cannot read its vault:

      s3://<bucket>/<key>?endpoint=<url>&region=<r>&path_style=1
      r2://<account_id>/<bucket>/<key>[?jurisdiction=eu]
      hf://buckets/<namespace>/<bucket>/<key>

  Credentials come from `KET_BACKUP_ACCESS_KEY_ID` and `KET_BACKUP_SECRET_ACCESS_KEY` (env or `KET_SECRETS_DIR`),
  never the URL or argv.
  """
  alias Ket.Backups.Format
  alias Ket.ObjectStore.S3

  @schemes ~w(s3 r2 hf)

  @doc "True when `src` is a remote destination URL this module reads."
  @spec remote?(String.t()) :: boolean()
  def remote?(src), do: Enum.any?(@schemes, &String.starts_with?(src, &1 <> "://"))

  @doc "Parses a destination URL with the credentials of `env`: `{:ok, store, key}` or `{:error, message}`."
  @spec parse(String.t(), map()) :: {:ok, S3.t(), String.t()} | {:error, String.t()}
  def parse(url, env) do
    uri = URI.parse(url)
    q = URI.decode_query(uri.query || "")
    parts = (uri.path || "") |> String.trim_leading("/") |> String.split("/", trim: true)
    key = env["KET_BACKUP_ACCESS_KEY_ID"]
    secret = env["KET_BACKUP_SECRET_ACCESS_KEY"]

    with :ok <- creds(key, secret),
         {:ok, attrs, object} <- attrs(uri.scheme, uri.host, parts, q) do
      {:ok, S3.new(Map.merge(attrs, %{"key" => key, "secret" => secret})), object}
    end
  end

  defp creds(k, s) when is_binary(k) and k != "" and is_binary(s) and s != "", do: :ok

  defp creds(_k, _s),
    do:
      {:error,
       "set KET_BACKUP_ACCESS_KEY_ID and KET_BACKUP_SECRET_ACCESS_KEY (env or KET_SECRETS_DIR)"}

  defp attrs("s3", bucket, [_ | _] = key, q) when is_binary(bucket) do
    {:ok,
     %{
       "profile" => "s3",
       "bucket" => bucket,
       "endpoint" => q["endpoint"],
       "region" => q["region"],
       "path_style" => if(q["path_style"], do: q["path_style"] in ["1", "true"])
     }, Enum.join(key, "/")}
  end

  defp attrs("r2", account, [bucket | [_ | _] = key], q) when is_binary(account) do
    {:ok,
     %{
       "profile" => "r2",
       "account_id" => account,
       "bucket" => bucket,
       "jurisdiction" => q["jurisdiction"],
       "endpoint" => q["endpoint"]
     }, Enum.join(key, "/")}
  end

  defp attrs("hf", "buckets", [namespace, bucket | [_ | _] = key], q) do
    {:ok,
     %{
       "profile" => "hf",
       "namespace" => namespace,
       "bucket" => bucket,
       "endpoint" => q["endpoint"]
     }, Enum.join(key, "/")}
  end

  defp attrs(_scheme, _host, _parts, _q),
    do:
      {:error,
       "expected s3://<bucket>/<key>, r2://<account_id>/<bucket>/<key> or hf://buckets/<namespace>/<bucket>/<key>"}

  @doc "The header region of a remote file (`ket backup inspect`)."
  @spec region(S3.t(), String.t()) :: {:ok, binary()} | {:error, Ket.Error.t()}
  def region(s3, key) do
    n = Format.region_size()
    S3.get_object(s3, key, range: {0, n - 1}, max: n)
  end

  @doc "Copies a remote file to the local `path` (`ket backup verify`)."
  @spec download(S3.t(), String.t(), Path.t()) ::
          {:ok, non_neg_integer()} | {:error, Ket.Error.t()}
  def download(s3, key, path), do: S3.download(s3, key, path)
end
