defmodule Ket.Backups.Destination do
  @moduledoc """
  Where a backup file goes (13 §6): `{kind: staging}` (the node's staging directory, kept until deleted),
  `{kind: download}` (staging, handed out by `backups.download`, deleted after the plan's `download_ttl_h`),
  `{kind: local, path}` (a directory on the node, instance admins) or `{kind: integration, integration_id,
  prefix?}` (an `s3`, `r2` or `hf_bucket` install with the `backup_target` capability, through
  `Ket.ObjectStore.S3`).

  Remote object keys: `<prefix>/<scope>/<yyyy>/<mm>/<bkp_id>.ketbak` with `<scope>` = `instance` or the scope's
  slugs (`<org>`, `<org>/<project>`, `<org>/<project>/<env>`). The file describes itself, so nothing relies on
  object metadata: listing a destination is `ListObjectsV2` plus a ranged GET of each file's header region.
  """

  alias Ket.Backups.{Backup, Format}
  alias Ket.Integrations.Kinds.BackupTargets
  alias Ket.ObjectStore.S3

  @kinds ~w(staging download local integration)
  @prefix ~r{\A[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*\z}

  @doc "Checks a destination map (string keys)."
  @spec normalize(term()) :: {:ok, map()} | {:error, Ket.Error.t()}
  def normalize(%{"kind" => k}) when k in ["staging", "download"], do: {:ok, %{"kind" => k}}

  def normalize(%{"kind" => "local", "path" => path}) when is_binary(path) do
    if Path.type(path) == :absolute and ".." not in Path.split(path),
      do: {:ok, %{"kind" => "local", "path" => path}},
      else: invalid("destination.path: an absolute directory")
  end

  def normalize(%{"kind" => "integration", "integration_id" => id} = d) when is_binary(id) do
    prefix = d["prefix"]

    if prefix in [nil, ""] or (is_binary(prefix) and prefix =~ @prefix),
      do:
        {:ok,
         Map.reject(
           %{"kind" => "integration", "integration_id" => id, "prefix" => prefix},
           &(elem(&1, 1) in [nil, ""])
         )},
      else: invalid("destination.prefix: path segments of letters, digits, . _ -")
  end

  def normalize(_),
    do:
      invalid(
        "destination: {kind: staging|download}, {kind: local, path} or {kind: integration, integration_id, prefix?}"
      )

  @doc "The destination kinds."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  defp invalid(message), do: {:error, Ket.Error.new(:invalid_input, message)}

  @doc "The target (`%{org_id, project_id, env_id}`) a catalog row's integration is resolved in."
  @spec target(Backup.t()) :: map()
  def target(row), do: %{org_id: row.org_id, project_id: row.project_id, env_id: row.env_id}

  @doc "True for a destination whose file lives on the node (staging, download, local)."
  @spec local?(map()) :: boolean()
  def local?(%{"kind" => "integration"}), do: false
  def local?(_), do: true

  @doc """
  The `Ket.ObjectStore.S3` client of an integration destination, seen from `target` (`%{org_id, project_id,
  env_id}`): the install must be visible there, enabled and provide `backup_target`. The destination's `prefix` is
  appended to the install's.
  """
  @spec store(map(), map()) :: {:ok, S3.t()} | {:error, Ket.Error.t()}
  def store(target, %{"kind" => "integration", "integration_id" => id} = d) do
    with {:ok, i} <- Ket.Integrations.get(target, id),
         :ok <- backup_target(i),
         {:ok, install} <- Ket.Integrations.resolved(i, Map.get(target, :env_id)) do
      s3 = BackupTargets.store(install)
      {:ok, %{s3 | prefix: join(s3.prefix, d["prefix"])}}
    end
  end

  def store(_target, _d), do: invalid("not an integration destination")

  defp backup_target(i) do
    if "backup_target" in (i.provides || []),
      do: :ok,
      else: invalid("integration #{i.name} does not provide backup_target")
  end

  defp join(a, b) when b in [nil, ""], do: a
  defp join("", b), do: b
  defp join(a, b), do: a <> "/" <> b

  @doc "The remote object key of catalog row `row` in `s3` (13 §6.2)."
  @spec object_key(S3.t(), Backup.t()) :: String.t()
  def object_key(s3, %Backup{} = row) do
    at = row.started_at || DateTime.utc_now()
    month = at.month |> Integer.to_string() |> String.pad_leading(2, "0")
    S3.key(s3, "#{scope_path(row)}/#{at.year}/#{month}/#{row.id}.ketbak")
  end

  defp scope_path(%{scope: "instance"}), do: "instance"

  defp scope_path(row) do
    [
      {&Ket.Tenancy.get_org/1, row.org_id},
      {&Ket.Tenancy.get_project/1, row.project_id},
      {&Ket.Tenancy.get_environment/1, row.env_id}
    ]
    |> Enum.take(%{"org" => 1, "project" => 2, "env" => 3}[row.scope] || 1)
    |> Enum.map_join("/", fn {get, id} -> slug(id && get.(id), id) end)
  end

  defp slug(%{slug: s}, _id) when is_binary(s), do: s
  defp slug(_, id), do: to_string(id)

  @doc "The node path of a local catalog row's file (staging, download, local, upload)."
  @spec local_path(Backup.t(), keyword()) :: Path.t()
  def local_path(%Backup{destination: %{"kind" => "local"}, location: loc}, _opts)
      when is_binary(loc), do: loc

  def local_path(%Backup{} = row, opts),
    do: Path.join(Ket.Backups.staging_dir(opts), row.id <> ".ketbak")

  @doc "Uploads the staged file of `row` to its integration destination; returns the object key."
  @spec upload(S3.t(), Backup.t(), Path.t(), keyword()) ::
          {:ok, String.t()} | {:error, Ket.Error.t()}
  def upload(s3, row, file, opts \\ []) do
    key = object_key(s3, row)

    with {:ok, _} <- S3.upload_file(s3, key, file, Keyword.take(opts, [:part_size, :multipart])),
         do: {:ok, key}
  end

  @doc "The first `region_size` bytes of a catalog row's file (local or remote)."
  @spec region(Backup.t(), map(), keyword()) :: {:ok, binary()} | {:error, Ket.Error.t()}
  def region(row, target, opts \\ []) do
    n = Format.region_size()

    if local?(row.destination) do
      read_local(local_path(row, opts), n)
    else
      with {:ok, s3} <- store(target, row.destination),
           do: S3.get_object(s3, row.location, range: {0, n - 1}, max: n)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read_local(path, n) do
    case File.open(path, [:read, :binary], &IO.binread(&1, n)) do
      {:ok, bin} when is_binary(bin) -> {:ok, bin}
      _ -> {:error, Ket.Error.new(:not_found, "the backup file is gone")}
    end
  end

  @doc "Copies a remote row's file to the local `path` (deep verification, streamed downloads); returns the size."
  @spec fetch(Backup.t(), map(), Path.t()) :: {:ok, non_neg_integer()} | {:error, Ket.Error.t()}
  def fetch(row, target, path) do
    with {:ok, s3} <- store(target, row.destination), do: S3.download(s3, row.location, path)
  end

  @doc "Deletes a catalog row's file from its destination (a gone file is fine)."
  @spec delete(Backup.t(), map(), keyword()) :: :ok | {:error, Ket.Error.t()}
  # sobelow_skip ["Traversal.FileModule"]
  def delete(row, target, opts \\ []) do
    cond do
      row.location == nil ->
        :ok

      local?(row.destination) ->
        _ = File.rm(local_path(row, opts))
        :ok

      true ->
        with {:ok, s3} <- store(target, row.destination), do: S3.delete(s3, row.location)
    end
  end

  @doc """
  The `.ketbak` files of an integration destination: `[%{key, size, header}]` (header parsed from a ranged GET of
  each file's header region; unreadable files are skipped and counted in `skipped`).
  """
  @spec list(map(), map()) ::
          {:ok, %{files: [map()], skipped: non_neg_integer()}} | {:error, Ket.Error.t()}
  def list(target, dest) do
    with {:ok, s3} <- store(target, dest),
         do: list_store(s3, if(s3.prefix == "", do: "", else: s3.prefix <> "/"))
  end

  @doc "`list/2` of a store under `prefix` (`ket backup list --from <url>`)."
  @spec list_store(S3.t(), String.t()) ::
          {:ok, %{files: [map()], skipped: non_neg_integer()}} | {:error, Ket.Error.t()}
  def list_store(s3, prefix) do
    n = Format.region_size()

    with {:ok, objects} <- S3.list(s3, prefix) do
      read = for o <- objects, String.ends_with?(o.key, ".ketbak"), do: listed(s3, o, n)

      {:ok,
       %{
         files: Enum.reject(read, &(&1 == :skipped)),
         skipped: Enum.count(read, &(&1 == :skipped))
       }}
    end
  end

  defp listed(s3, o, n) do
    with {:ok, region} <- S3.get_object(s3, o.key, range: {0, n - 1}, max: n),
         {:ok, info} <- Format.read_header({:binary, region}) do
      %{key: o.key, size: o.size, header: Format.public_header(info.header)}
    else
      _ -> :skipped
    end
  end
end
