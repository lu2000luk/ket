defmodule Ket.Integrations.Kinds.BackupTargets do
  @moduledoc """
  The backup destinations of 13 §6 as integration kinds with the `backup_target` capability: `s3` (AWS S3, MinIO,
  Garage, SeaweedFS, Backblaze B2, GCS interop), `r2` (Cloudflare R2) and `hf_bucket` (Hugging Face Storage Buckets
  through their S3 gateway). All three run on `Ket.ObjectStore.S3` with a profile; `store/1` builds the client of
  an install.

  `test/2` (13 §6.3): writes `_ket_probe/<random>`, reads it back and deletes it, then checks that a multipart
  upload of two 5 MiB parts completes (and is deleted) and that another one aborts cleanly. A missing bucket is
  reported as such. `health/2`: one `ListObjectsV2` page of at most one key under the prefix.

  `use Ket.Integrations.Kinds.BackupTargets, profile: ..., title: ..., schema: ...` defines one kind.
  """
  alias Ket.ObjectStore.S3

  @probe_part 5 * 1_048_576

  @doc false
  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts, targets: __MODULE__] do
      @behaviour Ket.Integrations.Kind
      @targets targets
      @title Keyword.fetch!(opts, :title)
      @schema Keyword.fetch!(opts, :schema)
      @description Keyword.fetch!(opts, :description)

      @impl true
      def meta,
        do: %{
          title: @title,
          category: :backups,
          description: @description,
          docs: "docs/hosting/backups.md"
        }

      @impl true
      def config_schema, do: @schema

      @impl true
      def capabilities, do: ["backup_target"]

      @impl true
      def test(install, opts), do: @targets.probe(install, opts)

      @impl true
      def health(install, _opts), do: @targets.health(install)
    end
  end

  @doc "The `Ket.ObjectStore.S3` client of a resolved install of kind `s3`, `r2` or `hf_bucket`."
  @spec store(map()) :: S3.t()
  def store(%{kind: kind, config: config, credentials: creds}) do
    config
    |> Map.merge(%{
      "profile" => kind,
      "key" => creds["access_key_id"],
      "secret" => creds["secret_access_key"]
    })
    |> S3.new()
  end

  @doc false
  def probe(install, _opts) do
    s3 = store(install)
    key = S3.key(s3, "_ket_probe/" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower))
    data = "ket probe " <> key

    with :ok <- step("write", S3.put_object(s3, key, data)),
         {:ok, ^data} <- read_back(s3, key, data),
         :ok <- step("delete", S3.delete(s3, key)),
         :ok <- multipart(s3, key) do
      {:ok, %{"bucket" => s3.bucket, "endpoint" => s3.endpoint, "multipart" => true}}
    end
  end

  defp read_back(s3, key, data) do
    case S3.get_object(s3, key, max: 1024) do
      {:ok, ^data} -> {:ok, data}
      {:ok, _other} -> {:error, "read: the probe object came back changed"}
      e -> step("read", e)
    end
  end

  # two 5 MiB parts that complete (then deleted) and an upload that aborts cleanly (13 §6.3); the probe file is a
  # random name in the system temp directory
  # sobelow_skip ["Traversal.FileModule"]
  defp multipart(s3, key) do
    path =
      Path.join(System.tmp_dir!(), "ket-probe-" <> Base.encode16(:crypto.strong_rand_bytes(6)))

    File.write!(path, :binary.copy(<<0>>, 2 * @probe_part))

    try do
      with :ok <-
             step(
               "multipart",
               S3.upload_file(s3, key <> ".mp", path, multipart: true, part_size: @probe_part)
             ),
           :ok <- step("multipart delete", S3.delete(s3, key <> ".mp")),
           {:ok, id} <- step_value("multipart abort", S3.create_multipart(s3, key <> ".abort")) do
        step("multipart abort", S3.abort_multipart(s3, key <> ".abort", id))
      end
    after
      File.rm(path)
    end
  end

  defp step(_what, :ok), do: :ok
  defp step(_what, {:ok, _}), do: :ok
  defp step(what, {:error, e}), do: {:error, message(what, e)}

  defp step_value(_what, {:ok, v}), do: {:ok, v}
  defp step_value(what, {:error, e}), do: {:error, message(what, e)}

  defp message(_what, %Ket.Error{details: %{s3_code: "NoSuchBucket"}}),
    do: "the bucket does not exist: create it first (private)"

  defp message(what, %Ket.Error{message: m}), do: "#{what}: #{m}"

  @doc false
  def health(install) do
    s3 = store(install)

    case S3.list(s3, if(s3.prefix == "", do: "", else: s3.prefix <> "/"), max: 1) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, message("list", e)}
    end
  end

  @doc false
  def credentials(hint),
    do: %{
      "access_key_id" =>
        Map.merge(
          %{
            "type" => "string",
            "title" => "Access key ID",
            "writeOnly" => true,
            "minLength" => 1,
            "maxLength" => 256
          },
          if(hint, do: %{"description" => hint}, else: %{})
        ),
      "secret_access_key" => %{
        "type" => "string",
        "title" => "Secret access key",
        "writeOnly" => true,
        "minLength" => 1,
        "maxLength" => 256
      }
    }

  @doc false
  def common,
    do: %{
      "bucket" => %{"type" => "string", "title" => "Bucket", "minLength" => 1, "maxLength" => 255},
      "prefix" => %{
        "type" => "string",
        "title" => "Prefix",
        "maxLength" => 512,
        "pattern" => "^[A-Za-z0-9._/-]*$",
        "description" => "Folder for backup files; no leading or trailing slash"
      }
    }

  @doc false
  def endpoint(desc),
    do: %{
      "type" => "string",
      "format" => "uri",
      "title" => "Endpoint",
      "maxLength" => 2048,
      "description" => desc
    }
end

defmodule Ket.Integrations.Kinds.BackupTargets.S3 do
  @moduledoc "Kind `s3`: any S3-compatible bucket (AWS S3, MinIO, Garage, SeaweedFS, Backblaze B2, GCS interop)."
  alias Ket.Integrations.Kinds.BackupTargets

  use BackupTargets,
    title: "S3-compatible storage",
    description:
      "Backups to an S3 bucket: AWS, MinIO, Garage, SeaweedFS, Backblaze B2 or GCS interop.",
    schema: %{
      "type" => "object",
      "properties" =>
        BackupTargets.common()
        |> Map.merge(BackupTargets.credentials(nil))
        |> Map.merge(%{
          "endpoint" => BackupTargets.endpoint("Empty for AWS (by region)"),
          "region" => %{
            "type" => "string",
            "title" => "Region",
            "maxLength" => 64,
            "default" => "us-east-1"
          },
          "path_style" => %{
            "type" => "boolean",
            "title" => "Path-style addressing",
            "description" => "Default: on for non-AWS endpoints"
          },
          "storage_class" => %{
            "type" => "string",
            "title" => "Storage class",
            "enum" => ~w(STANDARD STANDARD_IA ONEZONE_IA INTELLIGENT_TIERING GLACIER_IR),
            "description" => "AWS only"
          }
        }),
      "required" => ["bucket", "access_key_id", "secret_access_key"]
    }
end

defmodule Ket.Integrations.Kinds.BackupTargets.R2 do
  @moduledoc "Kind `r2`: a Cloudflare R2 bucket (region `auto`, endpoint by account and jurisdiction)."
  alias Ket.Integrations.Kinds.BackupTargets

  use BackupTargets,
    title: "Cloudflare R2",
    description: "Backups to a Cloudflare R2 bucket.",
    schema: %{
      "type" => "object",
      "properties" =>
        BackupTargets.common()
        |> Map.merge(BackupTargets.credentials("An R2 API token's S3 access key"))
        |> Map.merge(%{
          "account_id" => %{
            "type" => "string",
            "title" => "Account ID",
            "pattern" => "^[A-Za-z0-9]{1,64}$"
          },
          "jurisdiction" => %{
            "type" => "string",
            "title" => "Jurisdiction",
            "enum" => ["default", "eu", "fedramp"],
            "default" => "default"
          },
          "endpoint" => BackupTargets.endpoint("Overrides the account endpoint")
        }),
      "required" => ["account_id", "bucket", "access_key_id", "secret_access_key"]
    }
end

defmodule Ket.Integrations.Kinds.BackupTargets.HFBucket do
  @moduledoc "Kind `hf_bucket`: a Hugging Face Storage Bucket through its S3 gateway (13 §6.5)."
  alias Ket.Integrations.Kinds.BackupTargets

  use BackupTargets,
    title: "Hugging Face Storage Bucket",
    description:
      "Backups to a private Hugging Face Storage Bucket through its S3-compatible gateway.",
    schema: %{
      "type" => "object",
      "properties" =>
        BackupTargets.common()
        |> Map.merge(
          BackupTargets.credentials("HFAK… key generated from a Hugging Face access token")
        )
        |> Map.merge(%{
          "namespace" => %{
            "type" => "string",
            "title" => "Namespace",
            "pattern" => "^[A-Za-z0-9._-]{1,96}$",
            "description" => "User or organization that owns the bucket"
          },
          "endpoint" => BackupTargets.endpoint("Overrides https://<namespace>.s3.hf.co")
        }),
      "required" => ["namespace", "bucket", "access_key_id", "secret_access_key"]
    }
end
